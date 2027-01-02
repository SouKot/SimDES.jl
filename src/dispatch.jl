"""
    dispatch.jl — DES Event Dispatch (Multiple Dispatch routing)

Each `dispatch!` method handles one `SimEvent` subtype.
Julia's multiple dispatch routes each event to the correct handler
with zero overhead — no if/elseif chains, no vtable lookups.

Performance: O(log n) FEL dequeue + O(1) FIFO queue ops per event.
Correctness: Exact Wq tracked via service_start_time in DESAgent.

Phase 2C additions:
  - Priority queuing: non-preemptive HOL (Head-Of-Line) via sorted Vector
  - Routing: ExitSystem / FixedRoute / ProbRoute after ProcessComplete
  - NHPP: thinning algorithm for time-varying arrival rates
  - Machine failures: configurable α/β with availability tracking
  - Fork-Join: parallel sub-task spawning and barrier synchronisation

Design ref: §7.11 (Event Handler Pattern), §7.12 (Cancel Support)
DEVS equivalents: δ_ext (EntityArrival) and δ_int (ProcessComplete)
"""

# ─────────────────────────────────────────────────────────────────────────────
# Core dispatch signature
# ─────────────────────────────────────────────────────────────────────────────

"""
    dispatch!(world, fel, configs, rng, event, t)

Route a simulation event to its handler. The correct method is selected
by Julia's multiple dispatch on the type of `event`.

# Arguments
- `world::SimWorld`: mutable simulation state
- `fel::FutureEventList`: future event list (handlers schedule new events here)
- `configs::Dict{Int, ZoneConfig}`: zone configurations (read-only)
- `rng::AbstractRNG`: random number generator (seeded per run)
- `event::SimEvent`: the event being dispatched
- `t::Float64`: current simulated time

# Adding custom events
```julia
struct MyEvent <: SimEvent; zone_id::Int end

function SimDES.dispatch!(world, fel, configs, rng, e::MyEvent, t)
    # your logic here
end
```
"""
function dispatch! end

# ─────────────────────────────────────────────────────────────────────────────
# Task 20 bridge helpers — optional StatsPipeline recording (non-breaking)
# ─────────────────────────────────────────────────────────────────────────────

@inline _record_arrival_optional!(::Nothing) = nothing
@inline _record_arrival_optional!(p::StatsPipeline) = (record_arrival!(p); nothing)

@inline _record_departure_optional!(::Nothing, ::Float64, ::Float64) = nothing
@inline _record_departure_optional!(p::StatsPipeline, wait_time::Float64, sojourn_time::Float64) =
    (record_departure!(p, wait_time, sojourn_time); nothing)

@inline _record_blocked_optional!(::Nothing) = nothing
@inline _record_blocked_optional!(p::StatsPipeline) = (record_blocked!(p); nothing)

@inline _record_queue_optional!(::Nothing, ::Int, ::Int, ::Float64) = nothing
@inline _record_queue_optional!(p::StatsPipeline, n_sys::Int, n_q::Int, dt::Float64) =
    (record_queue_length!(p, n_sys, n_q, dt); nothing)

@inline _record_util_optional!(::Nothing, ::Float64) = nothing
@inline _record_util_optional!(p::StatsPipeline, busy_dt::Float64) =
    (record_utilization!(p, busy_dt); nothing)

@inline _record_idle_optional!(::Nothing, ::Float64) = nothing
@inline _record_idle_optional!(p::StatsPipeline, idle_dt::Float64) =
    (record_idle!(p, idle_dt); nothing)

@inline _record_uptime_optional!(::Nothing, ::Float64) = nothing
@inline _record_uptime_optional!(p::StatsPipeline, dt::Float64) =
    (record_uptime!(p, dt); nothing)

@inline _record_downtime_optional!(::Nothing, ::Float64) = nothing
@inline _record_downtime_optional!(p::StatsPipeline, dt::Float64) =
    (record_downtime!(p, dt); nothing)

@inline function _remove_in_service!(zone::ZoneState, entity_id::UInt64)
    in_svc = zone.in_service
    @inbounds for i in eachindex(in_svc)
        if in_svc[i][1] == entity_id
            deleteat!(in_svc, i)
            return true
        end
    end
    return false
end

@inline function _remove_in_service_with_end!(zone::ZoneState, entity_id::UInt64)::Tuple{Bool, Float64}
    in_svc = zone.in_service
    @inbounds for i in eachindex(in_svc)
        if in_svc[i][1] == entity_id
            end_t = in_svc[i][2]
            deleteat!(in_svc, i)
            return (true, end_t)
        end
    end
    return (false, NaN)
end

@inline _mark_departure_optional!(::Nothing, ::UInt64) = nothing
@inline function _mark_departure_optional!(sync_bufs::HybridSyncBuffers, entity_id::UInt64)
    id = Int(entity_id)
    if id >= 1 && id <= length(sync_bufs.d_agent_in_service) && sync_bufs.d_agent_in_service[id]
        mark_departure!(sync_bufs, id)
    end
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# NullEvent — Chandy-Misra null message; no-op in Tier 1
# ─────────────────────────────────────────────────────────────────────────────

dispatch!(world, fel, configs, rng, ::NullEvent, t;
          pipeline::Union{Nothing,StatsPipeline}=nothing,
          sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing) = nothing

# ─────────────────────────────────────────────────────────────────────────────
# EntityArrival — entity enters zone (DEVS δ_ext)
# ─────────────────────────────────────────────────────────────────────────────

@inline function _update_time_averages_simple_zs!(
    world::SimWorld,
    zone::ZoneState,
    zs::Union{Nothing,SimStats},
    t::Float64,
    pipeline::Union{Nothing,StatsPipeline},
)
    dt = t - zone.last_event_time
    if dt > 0.0
        qlen = zone.queue_length
        busy = zone.busy_servers
        n_in_system = qlen + busy
        record_queue_length!(world.stats, n_in_system, dt)
        _record_queue_optional!(pipeline, n_in_system, qlen, dt)

        nom = zone.nominal_servers
        if nom <= 1
            if busy > 0
                wrk_f = 1.0
                stv_f = 0.0
                record_utilization!(world.stats, dt)
                _record_util_optional!(pipeline, dt)
            else
                wrk_f = 0.0
                stv_f = 1.0
                _record_idle_optional!(pipeline, dt)
            end
            _record_uptime_optional!(pipeline, dt)
            SimCore.record_simple_residency!(world.stats.residency, dt, wrk_f, stv_f, t, qlen)

            if zs !== nothing
                zs.warmup_complete = world.stats.warmup_complete
                record_queue_length!(zs, n_in_system, dt)
                record_uptime!(zs, dt)
                busy > 0 && record_utilization!(zs, dt)
                SimCore.record_simple_residency!(zs.residency, dt, wrk_f, stv_f, t, qlen)
            end
        else
            work_slots = clamp(busy, 0, nom)
            inv_nom = 1.0 / nom
            wrk_f = work_slots * inv_nom
            stv_f = (nom - work_slots) * inv_nom
            if work_slots > 0
                busy_dt = wrk_f * dt
                record_utilization!(world.stats, busy_dt)
                _record_util_optional!(pipeline, busy_dt)
                _record_idle_optional!(pipeline, dt - busy_dt)
            else
                _record_idle_optional!(pipeline, dt)
            end
            _record_uptime_optional!(pipeline, dt)
            SimCore.record_simple_residency!(world.stats.residency, dt, wrk_f, stv_f, t, qlen)

            if zs !== nothing
                zs.warmup_complete = world.stats.warmup_complete
                record_queue_length!(zs, n_in_system, dt)
                record_uptime!(zs, dt)
                work_slots > 0 && record_utilization!(zs, wrk_f * dt)
                SimCore.record_simple_residency!(zs.residency, dt, wrk_f, stv_f, t, qlen)
            end
        end
    end
    zone.last_event_time = t
    return nothing
end

@inline function _update_time_averages_simple!(
    world::SimWorld,
    zone::ZoneState,
    zone_id::Int,
    t::Float64,
    pipeline::Union{Nothing,StatsPipeline},
)
    return _update_time_averages_simple_zs!(world, zone, get_zone_stats_fast(world, zone_id), t, pipeline)
end

@inline function _can_use_simple_fast_path(world::SimWorld, zone::ZoneState)::Bool
    return zone.is_simple_station &&
           !zone.is_conveyor &&
           zone.conveyor_mode === :free_flow &&
           zone.process_mode === :standard &&
           !zone.is_paused &&
           !zone.off_shift &&
           !zone.off_shift_pending &&
           zone.shift_capacity_scale == 1.0 &&
           zone.num_servers == zone.nominal_servers &&
           isempty(world.extensions) &&
           !world.has_conveyor_zones &&
           isempty(world.entity_route_overrides) &&
           isempty(world.entity_attributes) &&
           isempty(world.zone_setup_time) &&
           isempty(world.zone_service_override) &&
           isempty(world.sub_entity_map) &&
           world.total_parked_count == 0 &&
           isempty(world.port_directory.wires) &&
           isempty(world.entity_kinematics) &&
           isempty(zone.pending_arrivals) &&
           isempty(zone.in_setup) &&
           isempty(zone.parked) &&
           isempty(zone.waiting_resource) &&
           isempty(zone.preempted) &&
           isempty(zone.preempted_setup)
end

@inline function _schedule_routed_arrival_simple!(
    world::SimWorld,
    fel::FutureEventList,
    entity_id::UInt64,
    dest::Int,
    priority::Int,
    t::Float64,
    src_zone::ZoneState,
)
    wire_delay = 0.0
    wire_delay_ps = Int64(0)
    if src_zone.single_wire_to == dest
        wire_delay = src_zone.single_wire_delay
        wire_delay_ps = src_zone.single_wire_delay_ps
    elseif !isempty(src_zone.wire_delays)
        wire_delay = max(0.0, get(src_zone.wire_delays, dest, 0.0))
        wire_delay > 0.0 && (wire_delay_ps = to_picoseconds(wire_delay))
    end
    if wire_delay > 0.0
        t_ps_arr = to_picoseconds(t) + wire_delay_ps
        t_arr = from_picoseconds(t_ps_arr)
        world.des_agents[entity_id] = DESAgent(t_arr, dest, priority, Inf)
        pe = PackedEvent(
            EV_ENTITY_ARRIVAL, 0x00, 0x0000, Int32(dest), Int32(priority), UInt32(0),
            entity_id, UInt64(0), t_arr, 0.0,
        )
        _schedule_packed_fast_ps!(fel, pe, t_arr, t_ps_arr)
        return nothing
    end
    dz = get_zone_or_nothing(world, dest)
    if dz === nothing
        pending = SimCore.get_zone_attribute(world, dest, "_pending_arrivals", nothing)
        if pending === nothing
            pending = Set{UInt64}()
            SimCore.set_zone_attribute!(world, dest, "_pending_arrivals", pending)
        end
        push!(pending, entity_id)
    elseif dz.is_conveyor || dz.capacity < typemax(Int) || dz.config_capacity < typemax(Int)
        push!(dz.pending_arrivals, entity_id)
    end
    world.des_agents[entity_id] = DESAgent(t, dest, priority, Inf)
    pe = PackedEvent(
        EV_ENTITY_ARRIVAL, 0x00, 0x0000, Int32(dest), Int32(priority), UInt32(0),
        entity_id, UInt64(0), t, 0.0,
    )
    _schedule_packed_fast!(fel, pe, t)
    return nothing
end

function _dispatch_simple_arrival!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int,ZoneConfig},
    rng::AbstractRNG,
    zone::ZoneState,
    cfg::ZoneConfig,
    eid::UInt64,
    zid::Int,
    prio::Int,
    is_external::Bool,
    t::Float64,
    pipeline::Union{Nothing,StatsPipeline},
)
    zs = get_zone_stats_fast(world, zid)
    _update_time_averages_simple_zs!(world, zone, zs, t, pipeline)

    is_first_entry = record_first_entry_time!(world.entry_times, eid, t)
    if zone.queue_length + zone.busy_servers >= zone.config_capacity
        record_blocked!(world.stats)
        _record_blocked_optional!(pipeline)
        is_first_entry && delete!(world.entry_times, eid)
    else
        record_arrival!(world.stats)
        _record_arrival_optional!(pipeline)
        zs !== nothing && record_arrival!(zs)
        if is_first_entry
            sys_zs = get_system_zone_stats_fast(world)
            sys_zs !== nothing && record_arrival!(sys_zs)
        end

        if zone.busy_servers < zone.num_servers
            zone.busy_servers += 1
            add_des_agent!(world, eid, DESAgent(t, zid, prio, t))
            st = max(0.0001, _sample_zone_service(zone, cfg, get_zone_rng(world, zid, rng)))
            t_done = t + st
            cev_id = _schedule_packed_fast!(
                fel,
                PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zid), Int32(0), UInt32(0), eid, UInt64(0), t_done, 0.0),
                t_done,
            )
            push!(zone.in_service, (eid, t_done, cev_id))
        else
            add_des_agent!(world, eid, DESAgent(t, zid, prio, Inf))
            zone.queue_length += 1
            push!(zone.queue, eid)
        end
    end

    is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, zid, cfg, t)
    return nothing
end

function _dispatch_simple_complete!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int,ZoneConfig},
    rng::AbstractRNG,
    zone::ZoneState,
    cfg::ZoneConfig,
    eid::UInt64,
    zid::Int,
    t::Float64,
    pipeline::Union{Nothing,StatsPipeline},
    sync_bufs::Union{Nothing,HybridSyncBuffers},
)
    zs = get_zone_stats_fast(world, zid)
    _update_time_averages_simple_zs!(world, zone, zs, t, pipeline)

    in_svc = zone.in_service
    n_svc = length(in_svc)
    if n_svc == 1 && @inbounds(in_svc[1][1] == eid)
        pop!(in_svc)
    elseif n_svc > 0
        _remove_in_service!(zone, eid)
    end

    agent = get_des_agent(world, eid)
    if agent !== nothing
        wait_time = (agent.service_start_time == Inf) ? 0.0 :
                    (agent.service_start_time - agent.arrival_time)
        zone_sojourn = t - agent.arrival_time

        record_departure!(world.stats, wait_time, zone_sojourn)
        _record_departure_optional!(pipeline, wait_time, zone_sojourn)
        zs !== nothing && record_departure!(zs, wait_time, zone_sojourn)

        is_exit = (zone.routing_kind == 0x00)
        if is_exit
            _record_system_exit!(world, eid, agent.arrival_time, t, wait_time)
        else
            _record_routed_wait!(world, wait_time)
            _schedule_routed_arrival_simple!(world, fel, eid, zone.fixed_route_to, agent.priority, t, zone)
        end

        sys_zs = get_system_zone_stats_fast(world)
        if sys_zs !== nothing
            pstats = if agent.priority == 0
                p0 = world.prio0_zone_stats
                if p0 === nothing
                    p0 = get!(world.zone_stats, -100) do
                        s = SimStats()
                        s.warmup_complete = sys_zs.warmup_complete
                        s
                    end
                    world.prio0_zone_stats = p0
                end
                p0
            else
                prio_key = -100 - agent.priority
                get!(world.zone_stats, prio_key) do
                    s = SimStats()
                    s.warmup_complete = sys_zs.warmup_complete
                    s
                end
            end
            pstats.warmup_complete = sys_zs.warmup_complete
            if is_exit
                record_departure!(pstats, wait_time, zone_sojourn)
            elseif pstats.warmup_complete
                pstats.wait_time_sum += wait_time
                pstats.sojourn_time_sum += zone_sojourn
            end
        end
        is_exit && _mark_departure_optional!(sync_bufs, eid)
    end

    zone.busy_servers = max(0, zone.busy_servers - 1)
    if zone.queue_length > 0 && zone.busy_servers < zone.num_servers
        zone.queue_length -= 1
        next_id = popfirst!(zone.queue)
        next_agent = get_des_agent(world, next_id)
        if next_agent !== nothing
            world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                  next_agent.current_zone,
                                                  next_agent.priority, t)
            zone.busy_servers += 1
            st = max(0.0001, _sample_zone_service(zone, cfg, get_zone_rng(world, zid, rng)))
            t_done = t + st
            cev_id = _schedule_packed_fast!(
                fel,
                PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zid), Int32(0), UInt32(0), next_id, UInt64(0), t_done, 0.0),
                t_done,
            )
            push!(zone.in_service, (next_id, t_done, cev_id))
        end
    end
    return nothing
end

"""
    dispatch!(world, fel, configs, rng, e::EntityArrival, t)

Handle an entity arriving at a zone.

Logic:
1. Update time-average stats for the interval [last_event_time, t]
2. Record system-entry time (preserved across zone transfers for total sojourn)
3. Check fork-join config: if fork zone, spawn sub-entities instead of queuing
4. If system is at capacity (M/M/1/K blocking) → reject entity
5. If server is free → start service immediately; set service_start_time = t (Wq = 0)
6. If all servers busy → join queue:
   - :fifo → push to tail (O(1))
   - :priority → insert at sorted position (non-preemptive HOL, O(n))
7. Schedule next arrival:
   - Homogeneous Poisson if arrival_rate > 0
   - NHPP thinning if arrival_schedule is set
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::EntityArrival, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone(world, e.zone_id)
    cfg  = _get_zone_cfg(world, zone, configs, e.zone_id)
    if _can_use_simple_fast_path(world, zone)
        return _dispatch_simple_arrival!(world, fel, configs, rng, zone, cfg,
                                         e.entity_id, e.zone_id, e.priority, e.is_external, t, pipeline)
    end
    return _dispatch_arrival_slow!(world, fel, configs, rng, zone, cfg, e, t, pipeline, sync_bufs)
end

@noinline function _dispatch_sink_arrival!(
    world::SimWorld, fel::FutureEventList,
    configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
    zone::ZoneState, cfg::ZoneConfig,
    e::EntityArrival, t::Float64,
    sync_bufs::Union{Nothing,HybridSyncBuffers},
)
    is_first_entry = record_first_entry_time!(world.entry_times, e.entity_id, t)
    _record_zone_arrival!(world, e.zone_id)
    if is_first_entry
        sys_zs = get_system_zone_stats_fast(world)
        sys_zs !== nothing && record_arrival!(sys_zs)
    end
    ag_sink = get_des_agent(world, e.entity_id)
    entry_t = get(world.entry_times, e.entity_id, t)
    total_soj = max(0.0, t - entry_t)
    _record_zone_departure!(world, e.zone_id, 0.0, total_soj)
    _record_entity_exit_buckets!(world, e.entity_id, e.zone_id, total_soj, 0.0)
    prio_s = ag_sink !== nothing ? ag_sink.priority : e.priority
    arr_hop_t = ag_sink !== nothing ? ag_sink.arrival_time : t
    sys_zs = get_system_zone_stats_fast(world)
    if sys_zs !== nothing
        pstats = if prio_s == 0
            p0 = world.prio0_zone_stats
            if p0 === nothing
                p0 = get!(world.zone_stats, -100) do
                    s = SimStats()
                    s.warmup_complete = sys_zs.warmup_complete
                    s
                end
                world.prio0_zone_stats = p0
            end
            p0
        else
            prio_key = -100 - prio_s
            get!(world.zone_stats, prio_key) do
                s = SimStats()
                s.warmup_complete = sys_zs.warmup_complete
                s
            end
        end
        pstats.warmup_complete = sys_zs.warmup_complete
        record_departure!(pstats, 0.0, max(0.0, t - arr_hop_t))
    end
    _record_system_exit!(world, e.entity_id, t, t, 0.0; skip_entity_buckets=true)
    _mark_departure_optional!(sync_bufs, e.entity_id)
    e.is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, e.zone_id, cfg, t)
    return nothing
end

@noinline function _dispatch_arrival_slow!(
    world::SimWorld, fel::FutureEventList,
    configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
    zone::ZoneState, cfg::ZoneConfig,
    e::EntityArrival, t::Float64,
    pipeline::Union{Nothing,StatsPipeline},
    sync_bufs::Union{Nothing,HybridSyncBuffers},
)
    pending = zone.pending_arrivals
    reserved = !isempty(pending) && (e.entity_id in pending)
    reserved && delete!(pending, e.entity_id)
    pending_count = length(pending)

    # ── Time-average stats for interval since last event
    _update_time_averages!(world, zone, e.zone_id, t; pipeline=pipeline)

    # ── Real :sink zone (zero-time exit preserving wire latency, transporters & multi-sink identity)
    if zone.process_mode === :sink
        return _dispatch_sink_arrival!(world, fel, configs, rng, zone, cfg, e, t, sync_bufs)
    end

    # ── Conveyor inlet: products are never placed on top of one another and never dropped;
    #    an arrival that cannot enter waits with its feeder, and a source stays stalled meanwhile.
    if zone.is_conveyor
        inlet_wait = _inlet_clear_delay(world, e.zone_id, zone, cfg, t)
        if zone.queue_length + zone.busy_servers + pending_count >= cfg.capacity || inlet_wait > 0.0 ||
           (!reserved && pending_count > 0)
            _hold_at_feeder!(world, zone, e, t)
            _wake_feeder!(world, fel, e.zone_id, zone, cfg, t)
            return
        end
    end

    # ── Fork-join: if this is a FORK zone, spawn sub-entities and return
    if cfg.fork_join !== nothing
        record_first_entry_time!(world.entry_times, e.entity_id, t)
        _handle_fork!(world, fel, configs, rng, e, cfg.fork_join, t)
        # Only self-schedule next external arrival if THIS arrival was external
        e.is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, e.zone_id, cfg, t)
        return
    end

    # ── Combiner: independent per-port staging buffers (pack / join / batch)
    cz_comb = _get_combiner_state(world, e.zone_id)
    if cz_comb !== nothing
        _combiner_handle_arrival!(world, fel, configs, rng, zone, cfg, e, t, cz_comb; pipeline=pipeline)
        return
    end

    # ── Storage rack: addressable (bay, level, depth) putaway + dwell gating (V2.2c)
    sr_rack = _get_storage_rack_state(world, e.zone_id)
    if sr_rack !== nothing
        _storage_rack_handle_arrival!(world, fel, configs, rng, zone, cfg, e, t, sr_rack)
        e.is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, e.zone_id, cfg, t)
        return
    end

    # ── Record system-entry time (first time we see this entity)
    is_first_entry = record_first_entry_time!(world.entry_times, e.entity_id, t)

    # ── Check finite buffer (M/M/1/K blocking)
    entities_in_system = zone.queue_length + zone.busy_servers + pending_count
    if entities_in_system >= cfg.capacity
        # Entity rejected — buffer full
        record_blocked!(world.stats)
        _record_blocked_optional!(pipeline)
        is_first_entry && delete!(world.entry_times, e.entity_id)   # entity never entered system
    else
        # Accepted arrival (not blocked)
        record_arrival!(world.stats)
        _record_arrival_optional!(pipeline)
        _record_zone_arrival!(world, e.zone_id)
        if is_first_entry
            sys_zs = get_system_zone_stats_fast(world)
            sys_zs !== nothing && record_arrival!(sys_zs)
        end

        pmode = zone.process_mode

        if pmode === :custom
            # Custom DEVS process mode: place entity in queue/station without auto-scheduling ProcessComplete
            agent = DESAgent(t, e.zone_id, e.priority, Inf)
            add_des_agent!(world, e.entity_id, agent)
            zone.queue_length += 1
            _enqueue_entity!(world, zone, cfg, e.entity_id, e.priority, t)
            if cfg.routing isa FixedRoute && !isempty(world.port_directory.wires)
                dzid = cfg.routing.to
                dz = get_zone_or_nothing(world, dzid)
                if dz !== nothing && haskey(configs, dzid)
                    _try_pull_from_upstream_queues!(world, fel, configs, rng, dzid, dz, _get_zone_cfg(world, dz, configs, dzid), t)
                end
            end
        elseif !zone.is_paused && zone.busy_servers < zone.num_servers
            # ── Server free → begin setup (if any) or service immediately (Wq = 0)
            zone.busy_servers += 1
            agent = DESAgent(t, e.zone_id, e.priority, t)   # service_start_time = t → Wq = 0
            add_des_agent!(world, e.entity_id, agent)
            cmode = zone.conveyor_mode

            if cmode === :indexing
                plen = zone.path_length
                spd  = zone.nominal_speed
                k = SimCore.EntityKinematics(e.zone_id, plen, 0.0, t; exit_event_id=UInt64(0))
                k.nominal_speed = spd
                world.entity_kinematics[e.entity_id] = k
                _ensure_index_pulse!(world, fel, e.zone_id, zone, cfg, t)
            elseif zone.is_conveyor
                # Free-flow belt that is halted by a blocked outlet carries new products at rest.
                halted = cmode === :free_flow && _belt_halted(world, e.zone_id)
                service_time = _compute_service_duration!(world, zone, rng, e.zone_id, e.entity_id, cfg)
                t_done = t + service_time
                cev_id = halted ? UInt64(0) :
                         schedule_packed!(
                             fel,
                             PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(e.zone_id), Int32(0), UInt32(0), e.entity_id, UInt64(0), t_done, 0.0),
                             t_done,
                         )
                if !halted
                    push!(zone.in_service, (e.entity_id, t_done, cev_id))
                end
                plen = zone.path_length
                spd  = zone.nominal_speed
                k = SimCore.EntityKinematics(e.zone_id, plen, spd, t; exit_event_id=cev_id)
                halted && (k.current_speed = 0.0)
                world.entity_kinematics[e.entity_id] = k
                if cmode === :accumulating
                    _recompute_accumulating_conveyor!(world, fel, configs, e.zone_id, cfg, t)
                end
            else
                _begin_entity_setup_or_work!(world, fel, zone, cfg, rng, e.zone_id, e.entity_id, t, configs)
                if cmode !== :free_flow || world.has_conveyor_zones || !isempty(world.entity_kinematics)
                    if !isempty(zone.in_service) && zone.in_service[end][1] == e.entity_id
                        plen = zone.path_length
                        spd  = zone.nominal_speed
                        cev_id = zone.in_service[end][3]
                        k = SimCore.EntityKinematics(e.zone_id, plen, spd, t; exit_event_id=cev_id)
                        world.entity_kinematics[e.entity_id] = k
                        if cmode === :accumulating
                            _recompute_accumulating_conveyor!(world, fel, configs, e.zone_id, cfg, t)
                        end
                    end
                end
            end
        else
            # ── All servers busy (or down) → join queue
            agent = DESAgent(t, e.zone_id, e.priority, Inf)
            add_des_agent!(world, e.entity_id, agent)
            zone.queue_length += 1
            _enqueue_entity!(world, zone, cfg, e.entity_id, e.priority, t)
        end
    end

    # ── Schedule next arrival from this zone's Poisson/NHPP process.
    e.is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, e.zone_id, cfg, t)
    zone.is_conveyor && _wake_feeder!(world, fel, e.zone_id, zone, cfg, t)
    reserved && zone.is_conveyor &&
        _release_upstream!(world, fel, configs, e.zone_id, t)
end

# ─────────────────────────────────────────────────────────────────────────────
# ProcessComplete — service finishes (DEVS δ_int)
# ─────────────────────────────────────────────────────────────────────────────

"""
    dispatch!(world, fel, configs, rng, e::ProcessComplete, t)

Handle a service completion at a station.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ProcessComplete, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone(world, e.station_id)
    cfg  = _get_zone_cfg(world, zone, configs, e.station_id)
    if !zone.infeed_held && _can_use_simple_fast_path(world, zone)
        if zone.routing_kind == 0x00
            return _dispatch_simple_complete!(world, fel, configs, rng, zone, cfg, e.entity_id, e.station_id, t, pipeline, sync_bufs)
        elseif zone.routing_kind == 0x01
            dz = get_zone_or_nothing(world, zone.fixed_route_to)
            if dz === nothing ||
               (!dz.is_conveyor && dz.capacity == typemax(Int) && dz.config_capacity == typemax(Int) &&
                dz.num_servers == dz.nominal_servers)
                return _dispatch_simple_complete!(world, fel, configs, rng, zone, cfg, e.entity_id, e.station_id, t, pipeline, sync_bufs)
            elseif _dest_wait(world, configs, zone.fixed_route_to, t; from_zone_id=e.station_id) == 0.0
                return _dispatch_simple_complete!(world, fel, configs, rng, zone, cfg, e.entity_id, e.station_id, t, pipeline, sync_bufs)
            end
        end
    end
    return _dispatch_complete_slow!(world, fel, configs, rng, zone, cfg, e, t, pipeline, sync_bufs)
end

@noinline function _dispatch_complete_slow!(
    world::SimWorld, fel::FutureEventList,
    configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
    zone::ZoneState, cfg::ZoneConfig,
    e::ProcessComplete, t::Float64,
    pipeline::Union{Nothing,StatsPipeline},
    sync_bufs::Union{Nothing,HybridSyncBuffers},
)
    # ── Time-average stats for interval since last event
    _update_time_averages!(world, zone, e.station_id, t; pipeline=pipeline)

    sz_sep = _get_separator_state(world, e.station_id)
    if sz_sep !== nothing
        return _separator_complete!(world, fel, configs, rng, e, zone, cfg, sz_sep, t; pipeline=pipeline, sync_bufs=sync_bufs)
    end

    # ── Any conveyor holds its outlet item while a fixed-route destination is full.
    cmode = zone.conveyor_mode
    is_conveyor = zone.is_conveyor
    # Every internal transfer is lossless: the product waits where it is until a destination accepts it.
    override = isempty(world.entity_route_overrides) ? nothing : get(world.entity_route_overrides, e.entity_id, nothing)
    lossless = zone.routing_kind != 0x00 || override !== nothing
    dz_div = _get_diverter_state(world, e.station_id)
    div_choice = nothing
    div_overflow = false
    outlet_wait = if dz_div !== nothing
        ag_div = get_des_agent(world, e.entity_id)
        if ag_div !== nothing
            c_dest, c_wait, c_ov = _diverter_resolve_outlet(world, configs, rng, e.station_id, cfg, e.entity_id, ag_div, dz_div, t; commit=true)
            div_choice = c_dest
            div_overflow = c_ov
            c_wait
        else
            0.0
        end
    elseif override !== nothing
        override > 0 ? _dest_wait(world, configs, Int(override), t; from_zone_id=e.station_id) : 0.0
    elseif zone.routing_kind == 0x00
        0.0
    elseif zone.routing_kind == 0x01 && isempty(world.entity_route_overrides)
        _dest_wait(world, configs, zone.fixed_route_to, t; from_zone_id=e.station_id)
    elseif zone.routing_kind == 0x03 && isempty(world.entity_route_overrides)
        Inf
    elseif cfg.routing isa SequenceTableRoute && isempty(world.entity_route_overrides)
        nxt_step = peek_next_sequence_step(world, e.entity_id)
        nxt_dest = nxt_step !== nothing ? nxt_step.zone_id : cfg.routing.fallback_dest
        nxt_dest > 0 ? _dest_wait(world, configs, nxt_dest, t; from_zone_id=e.station_id) : 0.0
    else
        lossless ? _outlet_wait(world, configs, e.station_id, cfg, t) : 0.0
    end
    if zone.infeed_held || zone.is_paused
        _hold_outlet!(world, fel, configs, e.entity_id, e.station_id, cfg, cmode, 0.5, t)
        return
    end
    if outlet_wait > 0.0
        _hold_outlet!(world, fel, configs, e.entity_id, e.station_id, cfg, cmode, outlet_wait, t)
        return
    end

    svc_end_t = NaN
    if !isempty(zone.in_service)
        _, svc_end_t = _remove_in_service_with_end!(zone, e.entity_id)
    end
    if !isempty(world.extensions)
        release_station_phase_resources!(world, fel, configs, rng, e.station_id, e.entity_id, PHASE_PROCESS, t)
        release_station_phase_resources!(world, fel, configs, rng, e.station_id, e.entity_id, PHASE_SETUP, t)
    end
    if !isempty(zone.parked)
        idx_pk = findfirst(==(e.entity_id), zone.parked)
        if idx_pk !== nothing
            deleteat!(zone.parked, idx_pk)
            world.total_parked_count = max(0, world.total_parked_count - 1)
        end
    end
    if isempty(zone.in_service)
        _failure_clock_exit_working!(world, fel, e.station_id, zone, cfg, t)
    end

    # ── Record departure stats and route/remove entity
    agent = get_des_agent(world, e.entity_id)
    if agent !== nothing
        # Save last_processed_attrs for sequence-dependent setup time queries
        if !isempty(world.entity_attributes) && haskey(world.entity_attributes, e.entity_id)
            world.last_processed_attrs[e.station_id] = copy(world.entity_attributes[e.entity_id])
        end
        !isempty(world.entity_kinematics) && delete!(world.entity_kinematics, e.entity_id)

        wait_time = (agent.service_start_time == Inf) ? 0.0 :
                    max(0.0, agent.service_start_time - agent.arrival_time)
        if !isnan(svc_end_t) && t > svc_end_t &&
           (zone.process_mode === :queue_buffer || (dz_div !== nothing && dz_div.config.switch_time_sec <= 0.0))
            wait_time += (t - svc_end_t)
        end
        zone_sojourn = t - agent.arrival_time

        # ── Check fork-join: is this entity a sub-task completing?
        if !isempty(world.sub_entity_map) && haskey(world.sub_entity_map, e.entity_id)
            _record_zone_departure!(world, e.station_id, wait_time, zone_sojourn)
            _handle_join!(world, fel, configs, rng, e.entity_id, t; pipeline=pipeline)
            remove_des_agent!(world, e.entity_id)
        else
            record_departure!(world.stats, wait_time, zone_sojourn)
            _record_departure_optional!(pipeline, wait_time, zone_sojourn)
            _record_zone_departure!(world, e.station_id, wait_time, zone_sojourn)
            !isempty(cfg.output_entity_type) && _apply_entity_type_template!(world, e.entity_id, cfg.output_entity_type)
            route_outcome = if dz_div !== nothing
                _diverter_record_exit!(dz_div, e.entity_id, div_choice, div_overflow, t)
                if div_choice === nothing || div_choice <= 0
                    _record_system_exit!(world, e.entity_id, agent.arrival_time, t, wait_time)
                    :exit
                else
                    _record_routed_wait!(world, wait_time)
                    _schedule_routed_arrival!(world, fel, e.entity_id, div_choice, agent.priority, t, e.station_id, zone; configs=configs, rng=rng)
                    :routed
                end
            elseif override === nothing && zone.routing_kind == 0x00
                _record_system_exit!(world, e.entity_id, agent.arrival_time, t, wait_time)
                :exit
            elseif override === nothing && zone.routing_kind == 0x01
                _record_routed_wait!(world, wait_time)
                _schedule_routed_arrival!(world, fel, e.entity_id, zone.fixed_route_to, agent.priority, t, e.station_id, zone; configs=configs, rng=rng)
                :routed
            else
                _route_entity!(world, fel, configs, rng, e.entity_id, agent, cfg, t, wait_time,
                               lossless ? _open_routing(world, configs, rng, cfg, t) : cfg.routing, zone)
            end
            sys_zs = get_system_zone_stats_fast(world)
            if sys_zs !== nothing
                pstats = if agent.priority == 0
                    p0 = world.prio0_zone_stats
                    if p0 === nothing
                        p0 = get!(world.zone_stats, -100) do
                            s = SimStats()
                            s.warmup_complete = sys_zs.warmup_complete
                            s
                        end
                        world.prio0_zone_stats = p0
                    end
                    p0
                else
                    prio_key = -100 - agent.priority
                    get!(world.zone_stats, prio_key) do
                        s = SimStats()
                        s.warmup_complete = sys_zs.warmup_complete
                        s
                    end
                end
                pstats.warmup_complete = sys_zs.warmup_complete
                if route_outcome === :exit
                    record_departure!(pstats, wait_time, zone_sojourn)
                elseif pstats.warmup_complete
                    pstats.wait_time_sum += wait_time
                    pstats.sojourn_time_sum += zone_sojourn
                end
            end
            route_outcome === :exit && _mark_departure_optional!(sync_bufs, e.entity_id)
        end
    end

    # ── Completed part cycle reliability update + deferred failures / off-shift transition
    zone.busy_servers = max(0, zone.busy_servers - 1)
    !zone.is_conveyor && _failure_clock_on_cycle!(world, fel, e.station_id, zone, cfg, rng, t)
    _apply_deferred_failures_after_cycle!(world, fel, e.station_id, zone, cfg, t)
    if zone.off_shift_pending && isempty(zone.in_service) && isempty(zone.in_setup)
        zone.off_shift_pending = false
        zone.off_shift && (zone.num_servers = 0)
        _failure_clock_on_shift_pause!(world, fel, e.station_id, zone, cfg, t)
    end

    # ── Serve preempted setup/work first, then next in queue, else try pull upstream
    if !zone.is_paused && !(zone.off_shift && !zone.off_shift_pending) && zone.busy_servers < zone.num_servers
        if !isempty(zone.preempted_setup) && _resume_preempted_setup!(world, fel, zone, cfg, rng, e.station_id, t, configs)
        elseif !isempty(zone.preempted) && _resume_preempted_work!(world, fel, zone, cfg, rng, e.station_id, t, configs)
        elseif _is_combiner_zone(world, e.station_id)
            _combiner_try_assemble!(world, fel, configs, rng, e.station_id, zone, cfg, t; allow_partial=false)
        elseif zone.queue_length > 0
            zone.queue_length -= 1
            next_id = _dequeue_next_entity!(world, zone, cfg)
            next_agent = get_des_agent(world, next_id)
            if next_agent !== nothing
                world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                      next_agent.current_zone,
                                                      next_agent.priority, t)
                zone.busy_servers += 1
                _begin_entity_setup_or_work!(world, fel, zone, cfg, rng, e.station_id, next_id, t, configs)
                if cmode === :accumulating || world.has_conveyor_zones || !isempty(world.entity_kinematics)
                    if !isempty(zone.in_service) && zone.in_service[end][1] == next_id
                        plen = zone.path_length
                        spd  = zone.nominal_speed
                        cev_id = zone.in_service[end][3]
                        world.entity_kinematics[next_id] =
                            SimCore.EntityKinematics(e.station_id, plen, spd, t; exit_event_id=cev_id)
                    end
                end
            end
        elseif !isempty(world.port_directory.wires)
            _try_pull_from_upstream_queues!(world, fel, configs, rng, e.station_id, zone, cfg, t)
        end
    end

    if cmode === :accumulating
        _recompute_accumulating_conveyor!(world, fel, configs, e.station_id, cfg, t)
    end
    if _needs_upstream_release(world)
        _release_upstream!(world, fel, configs, e.station_id, t, rng)
    end
    is_conveyor && _wake_feeder!(world, fel, e.station_id, zone, cfg, t)
end

# ─────────────────────────────────────────────────────────────────────────────
# SetupComplete — sequence-dependent changeover finished -> begin processing (V2.2a)
# ─────────────────────────────────────────────────────────────────────────────

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::SetupComplete, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone(world, e.station_id)
    cfg  = _get_zone_cfg(world, zone, configs, e.station_id)
    _update_time_averages!(world, zone, e.station_id, t; pipeline=pipeline)

    _remove_in_setup!(zone, e.entity_id)
    if !isempty(world.extensions)
        release_station_phase_resources!(world, fel, configs, rng, e.station_id, e.entity_id, PHASE_SETUP, t)
    end
    srt = _get_setup_runtime(world)
    fam = pop!(srt.pending_families, (e.station_id, e.entity_id), Symbol(""))
    if fam !== Symbol("")
        zone.last_setup_family = fam
    end

    if _station_has_resource_reqs(world, e.station_id, PHASE_PROCESS)
        st = _acquire_station_phase_resources!(world, fel, configs, rng, e.station_id, e.entity_id, PHASE_PROCESS, t)
        if st === :waiting
            !(e.entity_id in zone.waiting_resource) && push!(zone.waiting_resource, e.entity_id)
            return nothing
        end
    end

    service_time = _compute_service_duration!(world, zone, rng, e.station_id, e.entity_id, cfg)
    t_done = t + service_time
    cev_id = schedule_packed!(
        fel,
        PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(e.station_id), Int32(0), UInt32(0), e.entity_id, UInt64(0), t_done, 0.0),
        t_done,
    )
    push!(zone.in_service, (e.entity_id, t_done, cev_id))
    _failure_clock_enter_working!(world, fel, e.station_id, zone, cfg, rng, t)
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# ResourceFailure — machine/server goes down (DES-M-04 + Generalized V2.2a)
# ─────────────────────────────────────────────────────────────────────────────

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ResourceFailure, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone(world, e.resource_id)
    cfg  = _get_zone_cfg(world, zone, configs, e.resource_id)

    _update_time_averages!(world, zone, e.resource_id, t; pipeline=pipeline)

    if cfg.failures isa GeneralizedFailureModel
        profs = cfg.failures.profiles
        isempty(profs) && return nothing
        prof_idx = clamp(round(Int, Float64(e.severity)), 1, length(profs))
        prof = profs[prof_idx]
        frt, clks = _ensure_zone_failure_clocks!(world, e.resource_id, cfg.failures, rng)
        clk = clks[prof_idx]
        clk.pending_event_id = UInt64(0)
        clk.work_started_at = NaN
        clk.is_down && return nothing

        zrng = get_zone_rng(world, e.resource_id, rng)
        ttr = sample_dist(prof.ttr, zrng)
        clk.is_down = true
        clk.down_count += 1

        if prof.interruption_policy === INTERRUPT_FINISH_CURRENT && !isempty(zone.in_service)
            defq = get!(frt.deferred_failures, e.resource_id, Tuple{Int, Float64}[])
            push!(defq, (prof_idx, ttr))
            return nothing
        end

        _trigger_zone_down!(world, fel, configs, e.resource_id, zone, cfg, prof.interruption_policy, prof_idx, ttr, t)
        return nothing
    end

    # Legacy BernoulliFailure path
    if zone.busy_servers >= zone.num_servers && zone.busy_servers > 0
        if !isempty(zone.in_service)
            eid, finish_t, ev_id = pop!(zone.in_service)
            cancel!(fel, ev_id)
            push!(zone.preempted, (eid, max(0.0, finish_t - t)))
        end
        zone.busy_servers = max(0, zone.busy_servers - 1)
    end
    zone.failed_servers += 1
    zone.num_servers = max(0, zone.num_servers - 1)

    if cfg.failures isa BernoulliFailure
        zrng = get_zone_rng(world, e.resource_id, rng)
        repair_time = rand(zrng, Exponential(1.0 / cfg.failures.β))
        schedule!(fel, ScheduledChange{:Repair}(e.resource_id, t + repair_time),
                  t + repair_time)
    end
end

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:BatchTimeout}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone_or_nothing(world, e.zone_id)
    zone === nothing && return nothing
    cfg = _get_zone_cfg(world, zone, configs, e.zone_id)
    _update_time_averages!(world, zone, e.zone_id, t; pipeline=pipeline)
    cz = _get_combiner_state(world, e.zone_id)
    cz === nothing && return nothing
    cz.timeout_event_id = UInt64(0)
    _combiner_try_assemble!(world, fel, configs, rng, e.zone_id, zone, cfg, t; allow_partial=true)
    return nothing
end

"""
    dispatch!(world, fel, configs, rng, e::ScheduledChange{:Repair}, t)

Restore one server after a machine repair; resume preempted work or serve a waiting entity.
Supports both legacy `BernoulliFailure` and `GeneralizedFailureModel`.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:Repair}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone(world, e.zone_id)
    cfg  = _get_zone_cfg(world, zone, configs, e.zone_id)
    zrng = get_zone_rng(world, e.zone_id, rng)

    _update_time_averages!(world, zone, e.zone_id, t; pipeline=pipeline)

    zone.failed_servers = max(0, zone.failed_servers - 1)
    if zone.off_shift && !zone.off_shift_pending
        zone.num_servers = 0
    else
        sched_cap = clamp(round(Int, zone.nominal_servers * zone.shift_capacity_scale), 0, max(1, zone.nominal_servers))
        zone.num_servers = min(sched_cap, max(zone.num_servers + 1, sched_cap - zone.failed_servers))
    end

    if cfg.failures isa GeneralizedFailureModel
        frt, clks = _ensure_zone_failure_clocks!(world, e.zone_id, cfg.failures, rng)
        rq = get(frt.repairing_queue, e.zone_id, nothing)
        if rq !== nothing && !isempty(rq)
            _, prof_idx = popfirst!(rq)
            release_station_phase_resources!(world, fel, configs, rng, e.zone_id, UInt64(prof_idx) | (UInt64(1) << 62), PHASE_REPAIR, t)
            if 1 <= prof_idx <= length(clks)
                clk = clks[prof_idx]
                clk.is_down = false
                prof = cfg.failures.profiles[prof_idx]
                sample_v = sample_dist(prof.ttf, zrng)
                if prof.clock_mode === :cycle_count
                    clk.cycles_remaining = max(1, round(Int, sample_v))
                elseif prof.clock_mode === :calendar_time
                    clk.remaining_ttf = sample_v
                    if !(prof.pause_off_shift && zone.off_shift)
                        clk.work_started_at = t
                        clk.pending_event_id = schedule!(fel, ResourceFailure(e.zone_id, Float32(prof_idx), t + sample_v), t + sample_v)
                    end
                else
                    clk.remaining_ttf = sample_v
                end
            end
        end
        _wake_zone_capacity!(world, fel, configs, e.zone_id, zone, cfg, rng, t)
        _needs_upstream_release(world) &&
            _release_upstream!(world, fel, configs, e.zone_id, t, rng)
        return nothing
    end

    if !isempty(zone.preempted) && _resume_preempted_work!(world, fel, zone, cfg, rng, e.zone_id, t, configs)
    elseif zone.queue_length > 0 && zone.busy_servers < zone.num_servers
        zone.queue_length -= 1
        zone.busy_servers += 1
        next_id = _dequeue_next_entity!(world, zone, cfg)
        next_agent = get_des_agent(world, next_id)
        if next_agent !== nothing
            world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                  next_agent.current_zone,
                                                  next_agent.priority, t)
            service_time = _sample_zone_service(zone, cfg, zrng)
            t_done = t + service_time
            cev_id = schedule_packed!(
                fel,
                PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(e.zone_id), Int32(0), UInt32(0), next_id, UInt64(0), t_done, 0.0),
                t_done,
            )
            push!(zone.in_service, (next_id, t_done, cev_id))
        end
    end

    # Reschedule next failure using BernoulliFailure failure rate α
    if cfg.failures isa BernoulliFailure
        ttf = rand(zrng, Exponential(1.0 / cfg.failures.α))
        schedule!(fel, ResourceFailure(e.zone_id, 1.0f0, t + ttf), t + ttf)
    end
    (world.has_conveyor_zones || world.total_parked_count > 0 || !isempty(world.entity_kinematics)) &&
        _release_upstream!(world, fel, configs, e.zone_id, t)
end

# ─────────────────────────────────────────────────────────────────────────────
# ScheduledChange{:ShiftChange} — sparse shift boundary transition (V2.2a)
# ─────────────────────────────────────────────────────────────────────────────

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:ShiftChange}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    if e.zone_id == 0
        earliest_next = Inf
        for (sname, sched) in world.shift_schedules
            has_nonzone = let rext = SimCore.get_extension(world, ResourcePoolExtension), text = SimCore.get_extension(world, TransporterExtension)
                (rext !== nothing && haskey(rext.shift_bound_pools, sname)) ||
                (text !== nothing && haskey(text.shift_bound, sname))
            end
            has_nonzone || continue
            _apply_shift_to_nonzone_runtimes!(world, fel, configs, rng, sched, t)
            _, _, _, _, next_t = evaluate_shift_at(sched, t)
            if isfinite(next_t) && next_t > t + 1e-12
                earliest_next = min(earliest_next, next_t)
            end
        end
        if isfinite(earliest_next)
            schedule!(fel, ScheduledChange{:ShiftChange}(0, earliest_next), earliest_next)
        end
        return nothing
    end
    zone = get_zone_or_nothing(world, e.zone_id)
    zone === nothing && return nothing
    _update_time_averages!(world, zone, e.zone_id, t; pipeline=pipeline)
    cfg = _get_zone_cfg(world, zone, configs, e.zone_id)
    sname = cfg.shift_schedule_name
    sname === Symbol("") && return nothing
    sched = get(world.shift_schedules, sname, nothing)
    sched === nothing && return nothing
    _apply_shift_state_to_zone!(world, fel, configs, e.zone_id, sched, rng, t)
    _apply_shift_to_nonzone_runtimes!(world, fel, configs, rng, sched, t)
    _, _, _, _, next_t = evaluate_shift_at(sched, t)
    if isfinite(next_t) && next_t > t + 1e-12
        schedule!(fel, ScheduledChange{:ShiftChange}(e.zone_id, next_t), next_t)
    end
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# V2.2c Event Handlers: ResourceGrantedEvent, RackReadyEvent, TransporterArriveEvent
# ─────────────────────────────────────────────────────────────────────────────

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ResourceGrantedEvent, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    _handle_resource_granted_event!(world, fel, configs, rng, e, t)
    return nothing
end

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::RackReadyEvent, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get_zone_or_nothing(world, e.zone_id)
    zone === nothing && return nothing
    _update_time_averages!(world, zone, e.zone_id, t; pipeline=pipeline)
    sr = _get_storage_rack_state(world, e.zone_id)
    sr === nothing && return nothing
    cfg = _get_zone_cfg(world, zone, configs, e.zone_id)
    _storage_rack_try_dispatch!(world, fel, configs, rng, e.zone_id, zone, cfg, sr, t)
    return nothing
end

function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::TransporterArriveEvent, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    _handle_transporter_arrive_event!(world, fel, configs, rng, e, t)
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Fire & BMS Multi-Physics Interlocks (Phase P4)
# ─────────────────────────────────────────────────────────────────────────────

"""
    enqueue_control_bindings!(world, triggered, t; fel=nothing, zone_id=0)

Translate matured `SimCore.ActuatorBinding` actions into `SimCore.FluidCommand`s on
`world.fluid_commands` and apply or schedule `:open_door` egress unlatching consistently across
all DES engines (`:serial`, `:pdes`, `:ers`).
"""
function enqueue_control_bindings!(
    world::SimWorld,
    triggered::Vector{SimCore.ActuatorBinding},
    t::Float64;
    fel::Union{Nothing, FutureEventList} = nothing,
    zone_id::Int = 0,
)
    for b in triggered
        op = SimCore.actuator_action_to_opcode(b.action)
        is_start_fan = (b.action === :start_fan || b.action === :activate_fan)
        if op !== nothing
            f_arg = if b.action === :stop_fan
                0.0
            elseif is_start_fan && b.float_arg <= 0.0
                -1.0
            else
                b.float_arg
            end
            push!(world.fluid_commands, SimCore.FluidCommand(op, b.target_id, 0, f_arg, t))
        end
        if b.action === :open_door || b.action === :unlatch_gate
            if fel !== nothing && zone_id > 0
                schedule!(fel, ScheduledChange{:OpenDoor}(zone_id, t), t)
            elseif haskey(world.zone_states, zone_id)
                zone = get_zone(world, zone_id)
                unlatched_cap = Int(SimCore.get_zone_attribute(world, zone_id, "_unlatched_capacity", 0))
                zone.num_servers = max(1, zone.num_servers, unlatched_cap)
                SimCore.set_zone_attribute!(world, zone_id, "_gate_unlatched", true)
            end
        elseif b.action === :latch_gate && haskey(world.zone_states, zone_id)
            latched_cap = Int(SimCore.get_zone_attribute(world, zone_id, "_latched_capacity", 1))
            zone = get_zone(world, zone_id)
            zone.num_servers = max(1, latched_cap)
            SimCore.set_zone_attribute!(world, zone_id, "_gate_unlatched", false)
        end
    end
    return nothing
end

function _enqueue_control_bindings!(world::SimWorld, fel::FutureEventList,
                                    zone_id::Int, triggered::Vector{SimCore.ActuatorBinding}, t::Float64)
    return enqueue_control_bindings!(world, triggered, t; fel = fel, zone_id = zone_id)
end

function _process_control_network_step!(world::SimWorld, fel::FutureEventList,
                                        zone_id::Int, t::Float64)
    net = world.control_network
    net === nothing && return nothing
    triggered = SimCore.evaluate_control_network!(net, t)
    _enqueue_control_bindings!(world, fel, zone_id, triggered, t)
    t_next = SimCore.next_pending_delay_time(net)
    if isfinite(t_next) && t_next > t + 1.0e-12
        schedule!(fel, ScheduledChange{:ControlTick}(zone_id, t_next), t_next)
    end
    return nothing
end

"""
    dispatch!(world, fel, configs, rng, e::ScheduledChange{:DetectorTrip}, t)

Handles virtual fire/smoke detector trip from fluid domain. When `world.control_network`
is configured, evaluates `&CTRL` boolean/delay/deadband logic and emits targeted
`FluidCommand`s; otherwise preserves the legacy OpenDoor (+0.1s) + StartFan (+0.5s) interlocks.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:DetectorTrip}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone_id = e.zone_id
    if haskey(world.zone_states, zone_id)
        zone = get_zone(world, zone_id)
        _update_time_averages!(world, zone, zone_id, t; pipeline=pipeline)
    end

    if world.control_network !== nothing
        _process_control_network_step!(world, fel, zone_id, t)
    else
        # Legacy fallback when no ControlNetwork is attached
        schedule!(fel, ScheduledChange{:OpenDoor}(zone_id, t + 0.1), t + 0.1)
        schedule!(fel, ScheduledChange{:StartFan}(zone_id, t + 0.5), t + 0.5)
    end
end

"""
    dispatch!(world, fel, configs, rng, e::ScheduledChange{:ControlTick}, t)

Evaluates matured `TimeDelayNode` / delayed `ActuatorBinding` timers in `world.control_network`.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:ControlTick}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone_id = e.zone_id
    if haskey(world.zone_states, zone_id)
        zone = get_zone(world, zone_id)
        _update_time_averages!(world, zone, zone_id, t; pipeline=pipeline)
    end
    _process_control_network_step!(world, fel, zone_id, t)
end

"""
    dispatch!(world, fel, configs, rng, e::ScheduledChange{:OpenDoor}, t)

BMS door unlatch command: unlatches magnetic release door, restoring egress capacity.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:OpenDoor}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone_id = e.zone_id
    if haskey(world.zone_states, zone_id)
        zone = get_zone(world, zone_id)
        _update_time_averages!(world, zone, zone_id, t; pipeline=pipeline)
        unlatched_cap = Int(SimCore.get_zone_attribute(world, zone_id, "_unlatched_capacity", 0))
        zone.num_servers = max(1, zone.num_servers, unlatched_cap)
        SimCore.set_zone_attribute!(world, zone_id, "_gate_unlatched", true)
        emerg_tau = Float64(SimCore.get_zone_attribute(world, zone_id, "_emergency_service_time", 0.0))
        if emerg_tau > 0.0
            SimCore.set_zone_attribute!(world, zone_id, "_active_service_time", emerg_tau)
            if haskey(configs, zone_id)
                old_cfg = configs[zone_id]
                configs[zone_id] = ZoneConfig(
                    old_cfg.id,
                    zone.num_servers,
                    max(old_cfg.capacity, zone.num_servers),
                    deterministic_service(emerg_tau),
                    old_cfg.arrival,
                    old_cfg.lookahead,
                    old_cfg.downstream,
                    old_cfg.routing,
                    old_cfg.queue_discipline,
                    old_cfg.failures,
                    old_cfg.fork_join,
                    old_cfg.custom_discipline,
                    old_cfg.intake_mode,
                    old_cfg.conveyor_mode,
                    old_cfg.conveyor_pitch,
                    old_cfg.conveyor_index_interval,
                    old_cfg.process_mode,
                    old_cfg.path_length,
                    old_cfg.nominal_speed,
                    old_cfg.is_conveyor,
                    old_cfg.conveyor_gap,
                )
                _bind_zone_config!(world, zone, configs[zone_id])
            end
        end
    end
end

"""
    dispatch!(world, fel, configs, rng, e::ScheduledChange{:StartFan}, t)

BMS fan start command: initiates mechanical smoke extract ventilation.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::ScheduledChange{:StartFan}, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone_id = e.zone_id
    if haskey(world.zone_states, zone_id)
        zone = get_zone(world, zone_id)
        _update_time_averages!(world, zone, zone_id, t; pipeline=pipeline)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# TransferOut — entity moves between zones (legacy; routing now via RoutingPolicy)
# ─────────────────────────────────────────────────────────────────────────────

"""
    dispatch!(world, fel, configs, rng, e::TransferOut, t)

Entity leaves one zone and arrives at a downstream zone after the transit delay.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::TransferOut, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    dest_cfg = get(configs, e.dest_zone, nothing)
    dest_cfg === nothing && return   # unknown destination — drop silently

    transit = max(dest_cfg.lookahead, 0.0)
    schedule!(fel, EntityArrival(e.entity_id, e.dest_zone, t + transit), t + transit)
end

# ─────────────────────────────────────────────────────────────────────────────
# LoadingStart & LoadingComplete — Formal discrete loading (Milestone 2)
# ─────────────────────────────────────────────────────────────────────────────

"""
    dispatch!(world, fel, configs, rng, e::LoadingStart, t)

Handle start of cargo loading onto a carrier at a station or transfer berth.
Tracks active loading, locks station server capacity, and schedules LoadingComplete.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::LoadingStart, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get(world.zone_states, e.station_id, nothing)
    zone !== nothing && _update_time_averages!(world, zone, e.station_id, t; pipeline=pipeline)

    world.active_loading[e.carrier_id] = (e.item_id, e.station_id, t)
    if zone !== nothing
        zone.busy_servers += 1
        qidx = findfirst(==(e.item_id), zone.queue)
        if qidx !== nothing
            deleteat!(zone.queue, qidx)
            zone.queue_length = length(zone.queue)
        end
        ag = get_des_agent(world, e.item_id)
        if ag === nothing
            add_des_agent!(world, e.item_id, DESAgent(t, e.station_id, 0, t))
            _record_arrival_optional!(pipeline)
        else
            world.des_agents[e.item_id] = DESAgent(ag.arrival_time, e.station_id, ag.priority, t)
        end
    end

    dur = if e.duration >= 0.0
        e.duration
    elseif haskey(world.zone_service_override, (e.station_id, e.item_id))
        world.zone_service_override[(e.station_id, e.item_id)]
    elseif haskey(configs, e.station_id)
        _compute_service_duration!(world, rng, e.station_id, e.item_id, configs[e.station_id])
    else
        0.0
    end

    schedule!(fel, LoadingComplete(e.carrier_id, e.item_id, e.station_id, t + dur), t + dur)
end

"""
    dispatch!(world, fel, configs, rng, e::LoadingComplete, t)

Handle completion of cargo loading onto a carrier at a station or transfer berth.
Transfers item to carrier, records sojourn & departure stats on station (Little's Law L = λW),
and frees station server capacity.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::LoadingComplete, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get(world.zone_states, e.station_id, nothing)
    zone !== nothing && _update_time_averages!(world, zone, e.station_id, t; pipeline=pipeline)

    # 1. Update Carrier / Cargo ownership tables
    delete!(world.active_loading, e.carrier_id)
    world.cargo_carrier[e.item_id] = e.carrier_id
    cargo_list = get!(world.carrier_cargo, e.carrier_id) do
        UInt64[]
    end
    e.item_id in cargo_list || push!(cargo_list, e.item_id)

    # 2. Record station departure & sojourn stats for Little's Law
    agent = get_des_agent(world, e.item_id)
    if agent !== nothing
        wait_time = (agent.service_start_time == Inf) ? 0.0 : max(0.0, agent.service_start_time - agent.arrival_time)
        zone_sojourn = max(0.0, t - agent.arrival_time)
        record_departure!(world.stats, wait_time, zone_sojourn)
        _record_departure_optional!(pipeline, wait_time, zone_sojourn)
        _record_zone_departure!(world, e.station_id, wait_time, zone_sojourn)
        remove_des_agent!(world, e.item_id)
    end

    # Remove item kinematics if present
    haskey(world.entity_kinematics, e.item_id) && delete!(world.entity_kinematics, e.item_id)

    # 3. Free server / berth capacity
    if zone !== nothing
        zone.busy_servers = max(0, zone.busy_servers - 1)
        if zone.queue_length > 0 && haskey(configs, e.station_id)
            cfg = configs[e.station_id]
            zone.queue_length -= 1
            next_id = _dequeue_next_entity!(world, zone, cfg)
            next_agent = get_des_agent(world, next_id)
            if next_agent !== nothing
                world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                      next_agent.current_zone,
                                                      next_agent.priority, t)
                st = _compute_service_duration!(world, rng, e.station_id, next_id, cfg)
                schedule!(fel, ProcessComplete(next_id, e.station_id, t + st), t + st)
            end
        end
    end

    # 4. Release upstream if needed
    if world.has_conveyor_zones || world.total_parked_count > 0 || !isempty(world.entity_kinematics) ||
       !isempty(world.extensions)
        _release_upstream!(world, fel, configs, e.station_id, t, rng)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# UnloadingStart & UnloadingComplete — Formal discrete unloading (Milestone 2)
# ─────────────────────────────────────────────────────────────────────────────

"""
    dispatch!(world, fel, configs, rng, e::UnloadingStart, t)

Handle start of cargo unloading from a carrier into a station or destination zone.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::UnloadingStart, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    zone = get(world.zone_states, e.station_id, nothing)
    zone !== nothing && _update_time_averages!(world, zone, e.station_id, t; pipeline=pipeline)

    world.active_loading[e.carrier_id] = (e.item_id, e.station_id, t)

    dur = if e.duration >= 0.0
        e.duration
    elseif haskey(configs, e.station_id)
        _compute_service_duration!(world, rng, e.station_id, e.item_id, configs[e.station_id])
    else
        0.0
    end

    schedule!(fel, UnloadingComplete(e.carrier_id, e.item_id, e.station_id, t + dur), t + dur)
end

"""
    dispatch!(world, fel, configs, rng, e::UnloadingComplete, t)

Handle completion of cargo unloading from a carrier into a station or destination zone.
Detaches item from carrier and arrives item into destination zone.
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::UnloadingComplete, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    delete!(world.active_loading, e.carrier_id)
    delete!(world.cargo_carrier, e.item_id)
    if haskey(world.carrier_cargo, e.carrier_id)
        filter!(!=(e.item_id), world.carrier_cargo[e.carrier_id])
    end

    # Arrive entity into destination zone
    schedule!(fel, EntityArrival(e.item_id, e.station_id, t, 0, false), t)
end

# ─────────────────────────────────────────────────────────────────────────────
# Internal helpers
# ─────────────────────────────────────────────────────────────────────────────

@inline function _get_zone_cfg(world::SimWorld, zone::ZoneState, configs::Dict{Int,ZoneConfig}, zone_id::Int)::ZoneConfig
    if world._configs_synced_ref === configs
        cc = zone.cached_config
        cc !== nothing && return cc::ZoneConfig
    end
    cfg = get(configs, zone_id, nothing)
    if cfg !== nothing
        zone.cached_config !== cfg && _bind_zone_config!(world, zone, cfg)
        return cfg
    end
    return zone.cached_config::ZoneConfig
end

@inline function _sample_zone_service(zone::ZoneState, cfg::ZoneConfig, zrng::AbstractRNG)::Float64
    sk = zone.service_kind
    sk == 0x01 && return rand(zrng, Exponential(zone.service_param1))
    sk == 0x02 && return zone.service_param1
    sk == 0x03 && return rand(zrng, Erlang(zone.service_param2, zone.service_param1))
    return Float64(cfg.service_dist(zrng))
end

@inline function _routes_to(@nospecialize(r::RoutingPolicy), dest_id::Int)::Bool
    if r isa FixedRoute
        return r.to == dest_id
    elseif r isa ExitSystem
        return false
    elseif r isa ProbRoute
        for (d, p) in r.choices
            p > 0.0 && d === dest_id && return true
        end
        return false
    elseif r isa ShortestQueueRoute
        return dest_id in r.candidates
    elseif r isa RoundRobinRoute
        return dest_id in r.candidates
    elseif r isa DynamicPolicyRoute
        return dest_id in r.candidates
    elseif r isa LowestUtilizationRoute || r isa MostFreeCapacityRoute || r isa SequencePatternRoute || r isa FirstAvailableRoute
        return dest_id in r.candidates
    elseif r isa SequenceTableRoute
        return r.fallback_dest == dest_id || (dest_id in r.candidate_zones)
    elseif r isa AttributeRuleRoute
        r.default_zone == dest_id && return true
        for rule in r.rules
            rule.target_zone == dest_id && return true
        end
        return false
    elseif r isa PriorityBandRoute
        return r.default_zone == dest_id || (dest_id in r.candidates)
    end
    return false
end

@inline function _zone_routes_to(world::SimWorld, uzid::Int, @nospecialize(r::RoutingPolicy), dest_id::Int)::Bool
    _routes_to(r, dest_id) && return true
    sz = _get_separator_state(world, uzid)
    sz !== nothing && _separator_routes_to(sz, dest_id) && return true
    dz = _get_diverter_state(world, uzid)
    dz !== nothing && (haskey(dz.zone_to_port, dest_id) || dz.config.overflow_zone_id == dest_id) && return true
    return false
end

@inline function _dominant_station_state(world::SimWorld, zone::ZoneState, zone_id::Int)::SimCore.StationState
    nom = max(1, zone.nominal_servers)
    scheduled_cap = if zone.off_shift && !zone.off_shift_pending
        0
    elseif zone.off_shift_pending
        clamp(zone.busy_servers, 0, nom)
    else
        clamp(round(Int, nom * zone.shift_capacity_scale), 0, nom)
    end
    off_slots = max(0, nom - scheduled_cap)
    off_slots >= nom && return SimCore.STATE_OFF_SHIFT
    up_cap = min(scheduled_cap, zone.num_servers)
    zone.is_paused && up_cap > 0 && return SimCore.STATE_PAUSED
    fail_slots = max(0, scheduled_cap - up_cap)
    fail_slots > 0 && return SimCore.STATE_FAILED

    setup_slots = clamp(length(zone.in_setup), 0, up_cap)
    rem_up = up_cap - setup_slots
    n_blocked_items = zone.is_conveyor ?
        (_belt_halted(world, zone_id) ? min(zone.busy_servers, rem_up) : 0) :
        length(zone.parked)
    blocked_slots = clamp(n_blocked_items, 0, rem_up)
    blocked_slots > 0 && return SimCore.STATE_BLOCKED
    setup_slots > 0 && return SimCore.STATE_SETUP
    rem_up -= blocked_slots
    wait_res_slots = clamp(length(zone.waiting_resource), 0, rem_up)
    rem_up -= wait_res_slots
    work_slots = clamp(zone.busy_servers - setup_slots - blocked_slots - wait_res_slots, 0, rem_up)
    work_slots > 0 && return SimCore.STATE_WORKING
    wait_res_slots > 0 && return SimCore.STATE_WAITING_RESOURCE
    return SimCore.STATE_STARVED
end

"""
    _update_time_averages!(world, zone, zone_id, t)

Record time-weighted statistics for the period [zone.last_event_time, t].
Updates both global `world.stats` and per-zone `world.zone_stats[zone_id]`.
Called at the start of every event handler before mutating zone state.
"""
@inline function _update_time_averages!(world::SimWorld, zone::ZoneState, zone_id::Int, t::Float64;
                                        pipeline::Union{Nothing,StatsPipeline}=nothing)
    if !zone.off_shift && !zone.off_shift_pending && !zone.is_paused &&
       zone.shift_capacity_scale == 1.0 && zone.num_servers == zone.nominal_servers &&
       isempty(zone.in_setup) && isempty(zone.parked) && isempty(zone.waiting_resource) &&
       !zone.is_conveyor
        return _update_time_averages_simple!(world, zone, zone_id, t, pipeline)
    end
    return _update_time_averages_slow!(world, zone, zone_id, t, pipeline)
end

@noinline function _update_time_averages_slow!(world::SimWorld, zone::ZoneState, zone_id::Int, t::Float64,
                                               pipeline::Union{Nothing,StatsPipeline})
    dt = t - zone.last_event_time
    if dt > 0.0
        n_in_system = zone.queue_length + zone.busy_servers
        record_queue_length!(world.stats, n_in_system, dt)
        _record_queue_optional!(pipeline, n_in_system, zone.queue_length, dt)

        # Mutually-exclusive 8-state slot decomposition over nominal server capacity (V2.2a)
        nom = max(1, zone.nominal_servers)
        base_sched = if zone.off_shift
            0
        else
            clamp(round(Int, nom * zone.shift_capacity_scale), 0, nom)
        end
        busy_clamped = clamp(zone.busy_servers, 0, nom)
        scheduled_cap = max(base_sched, busy_clamped)
        off_slots = max(0, nom - scheduled_cap)
        up_cap = max(min(base_sched, zone.num_servers), busy_clamped)
        fail_slots = max(0, scheduled_cap - up_cap)

        paused_slots = 0
        setup_slots = 0
        blocked_slots = 0
        work_slots = 0
        wait_res_slots = 0
        starved_slots = 0

        if zone.is_paused
            paused_slots = up_cap
        else
            setup_slots = clamp(length(zone.in_setup), 0, up_cap)
            rem_up = up_cap - setup_slots
            n_blocked_items = zone.is_conveyor ?
                (_belt_halted(world, zone_id) ? min(zone.busy_servers, rem_up) : 0) :
                length(zone.parked)
            blocked_slots = clamp(n_blocked_items, 0, rem_up)
            rem_up -= blocked_slots
            wait_res_slots = clamp(length(zone.waiting_resource), 0, rem_up)
            rem_up -= wait_res_slots
            work_slots = clamp(zone.busy_servers - setup_slots - blocked_slots - wait_res_slots, 0, rem_up)
            rem_up -= work_slots
            starved_slots = max(0, rem_up)
        end

        inv_nom = 1.0 / nom
        off_f   = off_slots * inv_nom
        fail_f  = fail_slots * inv_nom
        pause_f = paused_slots * inv_nom
        blk_f   = blocked_slots * inv_nom
        set_f   = setup_slots * inv_nom
        wrk_f   = work_slots * inv_nom
        wres_f  = wait_res_slots * inv_nom
        stv_f   = starved_slots * inv_nom

        dom_state = off_slots >= nom ? SimCore.STATE_OFF_SHIFT :
                    paused_slots > 0 ? SimCore.STATE_PAUSED :
                    fail_slots > 0 ? SimCore.STATE_FAILED :
                    blocked_slots > 0 ? SimCore.STATE_BLOCKED :
                    setup_slots > 0 ? SimCore.STATE_SETUP :
                    work_slots > 0 ? SimCore.STATE_WORKING :
                    wait_res_slots > 0 ? SimCore.STATE_WAITING_RESOURCE :
                    SimCore.STATE_STARVED

        if work_slots > 0 && up_cap > 0
            frac_busy = work_slots / up_cap
            record_utilization!(world.stats, frac_busy * dt)
            _record_util_optional!(pipeline, frac_busy * dt)
            _record_idle_optional!(pipeline, dt - frac_busy * dt)
        else
            _record_idle_optional!(pipeline, dt)
        end

        frac_up = clamp(up_cap * inv_nom, 0.0, 1.0)
        if frac_up > 0.0
            _record_uptime_optional!(pipeline, frac_up * dt)
        end
        if frac_up < 1.0
            _record_downtime_optional!(pipeline, (1.0 - frac_up) * dt)
        end

        record_residency!(world.stats.residency, dt,
                          off_f, fail_f, pause_f, blk_f, set_f, wrk_f, wres_f, stv_f,
                          dom_state, t)
        world.stats.residency.max_queue_len = max(world.stats.residency.max_queue_len, zone.queue_length)

        # Per-zone stats (via dense vector on SimWorld when zone_id > 0).
        zs = get_zone_stats_fast(world, zone_id)
        if zs !== nothing
            zs.warmup_complete = world.stats.warmup_complete
            record_queue_length!(zs, n_in_system, dt)
            if up_cap > 0
                record_uptime!(zs, dt)
                if work_slots > 0
                    frac_busy = work_slots / up_cap
                    record_utilization!(zs, frac_busy * dt)
                end
            end
            record_residency!(zs.residency, dt,
                              off_f, fail_f, pause_f, blk_f, set_f, wrk_f, wres_f, stv_f,
                              dom_state, t)
            zs.residency.max_queue_len = max(zs.residency.max_queue_len, zone.queue_length)
        end
    end
    zone.last_event_time = t
    return nothing
end

"""
    compute_bottleneck_scores(world::SimWorld) -> Dict{Int, Float64}

Compute Roser-Nakano-Tanaka active-period bottleneck scores (`0.0..100.0%`) for
all positive zones in `world` over scheduled non-off-shift time.
"""
function compute_bottleneck_scores(world::SimWorld)::Dict{Int, Float64}
    scores = Dict{Int, Float64}()
    for (zid, zs) in world.zone_stats
        zid > 0 || continue
        r = zs.residency
        sched_t = max(0.0, r.elapsed_time - r.off_shift_time)
        active_t = r.working_time + r.setup_time + r.failed_time + r.waiting_resource_time
        scores[zid] = sched_t > 0.0 ? clamp(100.0 * active_t / sched_t, 0.0, 100.0) : 0.0
    end
    return scores
end

"""
    _record_system_exit!(world, entity_id, fallback_entry_t, t)

Record true end-to-end system sojourn W = t_exit - t_entry into `world.zone_stats[0]` if present.
"""
@noinline function _record_system_exit_ext!(
    world::SimWorld,
    entity_id::UInt64,
    total_sojourn::Float64,
    final_wait::Float64,
    skip_entity_buckets::Bool,
)
    !skip_entity_buckets && _record_entity_exit_buckets!(world, entity_id, 0, total_sojourn, final_wait)
    _cleanup_entity_sequence!(world, entity_id)
    return nothing
end

@inline function _record_system_exit!(
    world::SimWorld,
    entity_id::UInt64,
    fallback_entry_t::Float64,
    t::Float64,
    final_wait::Float64 = 0.0;
    skip_entity_buckets::Bool = false,
)
    entry_t = pop!(world.entry_times, entity_id, fallback_entry_t)
    total_sojourn = max(0.0, t - entry_t)
    sys_zs = get_system_zone_stats_fast(world)
    if sys_zs !== nothing
        record_departure!(sys_zs, final_wait, total_sojourn)
    end
    if !isempty(world.extensions)
        _record_system_exit_ext!(world, entity_id, total_sojourn, final_wait, skip_entity_buckets)
    end
    if !isempty(world.containment_children)
        ch_p = SimCore.EntityHandle(Int32(entity_id), UInt8(2))
        cvec = pop!(world.containment_children, ch_p, nothing)
        if cvec !== nothing
            for ch in cvec
                delete!(world.containment_parent, ch)
                cid = UInt64(ch.id)
                delete!(world.entry_times, cid)
                !isempty(world.entity_attributes) && delete!(world.entity_attributes, cid)
                !isempty(world.entity_visuals) && delete!(world.entity_visuals, cid)
            end
        end
    end
    remove_des_agent!(world, entity_id)   # hot path: skip 3 wasted Dict ops
end

@inline function _record_routed_wait!(world::SimWorld, wait_time::Float64)
    sys_zs = get_system_zone_stats_fast(world)
    if sys_zs !== nothing && sys_zs.warmup_complete
        sys_zs.wait_time_sum += wait_time
    end
end

"""
    _route_entity!(world, fel, configs, rng, entity_id, agent, cfg, t, wait_time=0.0)

Route or remove an entity based on the zone's `RoutingPolicy`.
- `ExitSystem`: record total sojourn W, remove entity from world
- `FixedRoute(to)`: schedule `EntityArrival` at the next zone; update current_zone
- `ProbRoute(choices)`: sample destination, then route or exit
- `ShortestQueueRoute(candidates)`: pick candidate zone with minimum `(queue_length + busy_servers)`
- `RoundRobinRoute(candidates)`: cycle across candidate zones
- `DynamicPolicyRoute(candidates, fn)`: invoke `fn(world, entity_id, agent, candidates)`
"""
function _resolve_routing_target(
    world::SimWorld,
    configs::Dict{Int,ZoneConfig},
    rng::AbstractRNG,
    zone_id::Int,
    cfg::ZoneConfig,
    entity_id::UInt64,
    agent::DESAgent,
    @nospecialize(routing::RoutingPolicy),
    t::Float64,
)::Int
    if routing isa FixedRoute
        return routing.to
    elseif routing isa ExitSystem
        return 0
    elseif routing isa BlockAtOutlet
        return -1
    elseif routing isa ProbRoute
        d = sample_destination(routing, get_zone_rng(world, zone_id, rng))
        return d === nothing ? 0 : d
    elseif routing isa ShortestQueueRoute
        isempty(routing.candidates) && return 0
        best_dest = routing.candidates[1]
        best_load = typemax(Int)
        for cid in routing.candidates
            z = get_zone_or_nothing(world, cid)
            z === nothing && continue
            load = z.queue_length * 1000 + z.busy_servers
            load < best_load && (best_load = load; best_dest = cid)
        end
        return best_dest
    elseif routing isa RoundRobinRoute
        isempty(routing.candidates) && return 0
        idx = mod1(routing.cursor + 1, length(routing.candidates))
        routing.cursor = idx
        return routing.candidates[idx]
    elseif routing isa DynamicPolicyRoute
        isempty(routing.candidates) && return 0
        dest = applicable(routing.policy_fn, world, entity_id, agent, routing.candidates, rng, t) ?
            routing.policy_fn(world, entity_id, agent, routing.candidates, rng, t) :
            routing.policy_fn(world, entity_id, agent, routing.candidates)
        return (dest === nothing || dest <= 0) ? 0 : Int(dest)
    elseif routing isa LowestUtilizationRoute
        return _select_lowest_util_dest(world, routing.candidates, _ -> true)
    elseif routing isa MostFreeCapacityRoute
        return _select_most_free_dest(world, routing.candidates, _ -> true)
    elseif routing isa FirstAvailableRoute
        return _select_first_available_dest(world, routing.candidates, _ -> true)
    elseif routing isa SequenceTableRoute
        return advance_entity_sequence!(world, entity_id; fallback_dest=routing.fallback_dest, mutate=true)
    elseif routing isa SequencePatternRoute
        return _sample_sequence_pattern_dest(routing; advance=true)
    elseif routing isa AttributeRuleRoute
        return _eval_attribute_rule_route(world, routing, entity_id)
    elseif routing isa PriorityBandRoute
        return _eval_priority_band_route(routing, agent)
    end
    return 0
end

@inline function _route_entity!(world::SimWorld, fel::FutureEventList,
                        configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                        entity_id::UInt64, agent::DESAgent,
                        cfg::ZoneConfig, t::Float64, wait_time::Float64=0.0,
                        @nospecialize(routing::RoutingPolicy=cfg.routing),
                        src_zone::Union{Nothing,ZoneState}=nothing)
    # I-2: Check for hook-level one-shot route_to! override first
    if !isempty(world.entity_route_overrides) && haskey(world.entity_route_overrides, entity_id)
        dest_override = pop!(world.entity_route_overrides, entity_id)
        if dest_override <= 0 || !haskey(configs, dest_override)
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        else
            _record_routed_wait!(world, wait_time)
            _schedule_routed_arrival!(world, fel, entity_id, dest_override, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
            return :routed
        end
    end

    if routing isa BlockAtOutlet
        return :blocked
    elseif routing isa ExitSystem
        _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
        return :exit

    elseif routing isa FixedRoute
        dest = routing.to
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed

    elseif routing isa ProbRoute
        dest = sample_destination(routing, get_zone_rng(world, cfg.id, rng))
        if dest === nothing
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        else
            _record_routed_wait!(world, wait_time)
            _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
            return :routed
        end

    elseif routing isa ShortestQueueRoute
        cands = routing.candidates
        if isempty(cands)
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        best_dest = cands[1]
        best_load = typemax(Int)
        for cid in cands
            z = get_zone_or_nothing(world, cid)
            if z !== nothing
                load = z.queue_length * 1000 + z.busy_servers
                if load < best_load
                    best_load = load
                    best_dest = cid
                end
            end
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, best_dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed

    elseif routing isa RoundRobinRoute
        cands = routing.candidates
        if isempty(cands)
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        idx = mod1(routing.cursor + 1, length(cands))
        routing.cursor = idx
        dest = cands[idx]
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed

    elseif routing isa DynamicPolicyRoute
        cands = routing.candidates
        if isempty(cands)
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        dest = applicable(routing.policy_fn, world, entity_id, agent, cands, rng, t) ?
            routing.policy_fn(world, entity_id, agent, cands, rng, t) :
            routing.policy_fn(world, entity_id, agent, cands)
        if dest === nothing || dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa LowestUtilizationRoute
        dest = _select_lowest_util_dest(world, routing.candidates, _ -> true)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa MostFreeCapacityRoute
        dest = _select_most_free_dest(world, routing.candidates, _ -> true)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa FirstAvailableRoute
        dest = _select_first_available_dest(world, routing.candidates, _ -> true)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa SequenceTableRoute
        dest = advance_entity_sequence!(world, entity_id; fallback_dest=routing.fallback_dest, mutate=true)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa SequencePatternRoute
        dest = _sample_sequence_pattern_dest(routing; advance=true)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa AttributeRuleRoute
        dest = _eval_attribute_rule_route(world, routing, entity_id)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    elseif routing isa PriorityBandRoute
        dest = _eval_priority_band_route(routing, agent)
        if dest <= 0
            _record_system_exit!(world, entity_id, agent.arrival_time, t, wait_time)
            return :exit
        end
        _record_routed_wait!(world, wait_time)
        _schedule_routed_arrival!(world, fel, entity_id, dest, agent.priority, t, cfg.id, src_zone; configs=configs, rng=rng)
        return :routed
    end
    return :unknown
end

function _schedule_routed_arrival!(world::SimWorld, fel::FutureEventList,
                                   entity_id::UInt64, dest::Int, priority::Int, t::Float64,
                                   from_zone::Int = 0, src_zone::Union{Nothing, ZoneState} = nothing;
                                   configs::Union{Nothing, Dict{Int, ZoneConfig}} = nothing,
                                   rng::AbstractRNG = default_rng(),
                                   bypass_transport::Bool = false)
    if !bypass_transport && from_zone > 0
        wt = _get_wire_transport(world, from_zone, dest)
        if wt !== nothing
            cfgs = configs === nothing ? Dict{Int, ZoneConfig}() : configs
            submit_wire_transport!(world, fel, cfgs, rng, wt, entity_id, priority, t)
            return nothing
        end
    end
    wire_delay = 0.0
    wire_delay_ps = Int64(0)
    if from_zone > 0
        sz = src_zone !== nothing ? src_zone : get_zone_or_nothing(world, from_zone)
        if sz !== nothing
            if sz.single_wire_to == dest
                wire_delay = sz.single_wire_delay
                wire_delay_ps = sz.single_wire_delay_ps
            elseif !isempty(sz.wire_delays)
                wire_delay = max(0.0, get(sz.wire_delays, dest, 0.0))
                wire_delay > 0.0 && (wire_delay_ps = to_picoseconds(wire_delay))
            end
        elseif !isempty(world.zone_attributes)
            wire_delay = max(0.0, Float64(SimCore.get_zone_attribute(world, from_zone, "_wire_delay_to_$(dest)", 0.0)))
            wire_delay > 0.0 && (wire_delay_ps = to_picoseconds(wire_delay))
        end
    end
    t_ps_arr = typemin(Int64)
    t_arr = if wire_delay > 0.0
        t_ps_arr = to_picoseconds(t) + wire_delay_ps
        from_picoseconds(t_ps_arr)
    else
        t
    end
    if wire_delay == 0.0
        dz = get_zone_or_nothing(world, dest)
        if dz !== nothing
            if dz.is_conveyor || dz.capacity < typemax(Int) || dz.config_capacity < typemax(Int) || !isempty(world.extensions)
                push!(dz.pending_arrivals, entity_id)
            end
        else
            pending = SimCore.get_zone_attribute(world, dest, "_pending_arrivals", nothing)
            if pending === nothing
                pending = Set{UInt64}()
                SimCore.set_zone_attribute!(world, dest, "_pending_arrivals", pending)
            end
            push!(pending, entity_id)
        end
    end
    pidx_u16 = UInt16(0)
    if from_zone > 0
        cz = _get_combiner_state(world, dest)
        if cz !== nothing
            pidx_u16 = UInt16(get(cz.upstream_port_map, from_zone, 1))
        end
    end
    world.des_agents[entity_id] = DESAgent(t_arr, dest, priority, Inf)
    pe = PackedEvent(
        EV_ENTITY_ARRIVAL, 0x00, pidx_u16, Int32(dest), Int32(priority), UInt32(0),
        entity_id, UInt64(0), t_arr, 0.0,
    )
    if t_ps_arr == typemin(Int64)
        _schedule_packed_fast!(fel, pe, t_arr)
    else
        _schedule_packed_fast_ps!(fel, pe, t_arr, t_ps_arr)
    end
    return nothing
end

"""
    _schedule_next_arrival!(world, fel, configs, rng, zone_id, cfg, t)

Schedule the next entity arrival for a zone based on `cfg.arrival::ArrivalProcess`:
- `NoArrival`: no-op
- `PoissonArrival(λ)`: homogeneous Poisson with rate λ
- `NHPPArrival(sched)`: NHPP via thinning (Lewis & Shedler 1979)
"""
@inline function _schedule_next_arrival!(world::SimWorld, fel::FutureEventList, zone::ZoneState,
                                          configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                                          zone_id::Int, cfg::ZoneConfig, t::Float64)
    ak = zone.arrival_kind
    ak == 0x00 && return nothing
    if ak == 0x01
        zrng = get_zone_rng(world, zone_id, rng)
        Δt = rand(zrng, Exponential(zone.arrival_rate_inv))
        t_next = t + Δt
        pe = PackedEvent(
            EV_ENTITY_ARRIVAL, 0x01, 0x0000, Int32(zone_id), Int32(0), UInt32(0),
            new_entity_id!(world, zone_id), UInt64(0), t_next, 0.0,
        )
        _schedule_packed_fast!(fel, pe, t_next)
        return nothing
    end
    arr = cfg.arrival
    if arr isa NHPPArrival
        return _schedule_next_arrival!(world, fel, rng, zone_id, arr, t)
    end
    return _schedule_next_arrival!(world, fel, rng, zone_id, arr, t)
end

@inline function _schedule_next_arrival!(world::SimWorld, fel::FutureEventList,
                                          configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                                          zone_id::Int, cfg::ZoneConfig, t::Float64)
    arr = cfg.arrival
    if arr isa NoArrival
        return nothing
    elseif arr isa PoissonArrival
        return _schedule_next_arrival!(world, fel, rng, zone_id, arr, t)
    elseif arr isa NHPPArrival
        return _schedule_next_arrival!(world, fel, rng, zone_id, arr, t)
    end
    return _schedule_next_arrival!(world, fel, rng, zone_id, arr, t)
end

# Dispatch on ArrivalProcess subtype — zero-overhead, closed extension point
_schedule_next_arrival!(::SimWorld, ::FutureEventList, ::AbstractRNG,
                        ::Int, ::NoArrival, ::Float64) = nothing

function _schedule_next_arrival!(world::SimWorld, fel::FutureEventList,
                                  rng::AbstractRNG, zone_id::Int,
                                  a::PoissonArrival, t::Float64)
    zrng = get_zone_rng(world, zone_id, rng)
    Δt = rand(zrng, Exponential(1.0 / a.rate))
    t_next = t + Δt
    pe = PackedEvent(
        EV_ENTITY_ARRIVAL, 0x01, 0x0000, Int32(zone_id), Int32(0), UInt32(0),
        new_entity_id!(world, zone_id), UInt64(0), t_next, 0.0,
    )
    schedule_packed!(fel, pe, t_next)
    return nothing
end

function _schedule_next_arrival!(world::SimWorld, fel::FutureEventList,
                                  rng::AbstractRNG, zone_id::Int,
                                  a::NHPPArrival, t::Float64)
    zrng = get_zone_rng(world, zone_id, rng)
    t_next = next_nhpp_arrival(a.schedule, t, zrng)
    if isfinite(t_next)
        pe = PackedEvent(
            EV_ENTITY_ARRIVAL, 0x01, 0x0000, Int32(zone_id), Int32(0), UInt32(0),
            new_entity_id!(world, zone_id), UInt64(0), t_next, 0.0,
        )
        schedule_packed!(fel, pe, t_next)
    end
    return nothing
end

"""
    _priority_enqueue!(world, zone, entity_id, priority, t)

Insert `entity_id` into `zone.queue` maintaining non-increasing priority order.
Within the same priority, entities are ordered by arrival time (FIFO).

Implements non-preemptive Head-Of-Line (HOL) priority discipline.
Complexity: O(n) insertion via `searchsortedfirst`.
"""
function _priority_enqueue!(world::SimWorld, zone::ZoneState,
                             entity_id::UInt64, priority::Int, t::Float64)
    q = zone.queue
    if isempty(q)
        push!(q, entity_id)
        return
    end
    # Find insertion point: first position with strictly lower priority
    insert_pos = length(q) + 1
    for (i, qid) in enumerate(q)
        qa = get_des_agent(world, qid)
        qa === nothing && continue
        if qa.priority < priority
            insert_pos = i
            break
        end
    end
    insert!(q, insert_pos, entity_id)
end

function _eval_custom_comparator(fn::Function, world::SimWorld, id_a::UInt64, id_b::UInt64)::Bool
    ea = SimCore.get_entity_state(world, id_a)
    eb = SimCore.get_entity_state(world, id_b)
    try
        return Bool(Base.invokelatest(fn, ea, eb))
    catch
        return ea.arrival_time < eb.arrival_time
    end
end

function _numeric_attr(world::SimWorld, id::UInt64, key::String, fallback::Float64=Inf)::Float64
    val = SimCore.get_entity_attribute(world, id, key, fallback)
    return val isa Real ? Float64(val) : fallback
end

function _sort_queue_by_discipline!(world::SimWorld, zone::ZoneState, cfg::ZoneConfig)
    length(zone.queue) <= 1 && return nothing
    if cfg.custom_discipline !== nothing
        fn = cfg.custom_discipline
        sort!(zone.queue, lt = (a, b) -> _eval_custom_comparator(fn, world, a, b))
    elseif cfg.queue_discipline == EDD
        sort!(zone.queue, lt = (a, b) -> begin
            da = _numeric_attr(world, a, "due_date", Inf)
            db = _numeric_attr(world, b, "due_date", Inf)
            if da != db
                return da < db
            end
            aga = get_des_agent(world, a)
            agb = get_des_agent(world, b)
            ta = aga !== nothing ? aga.arrival_time : 0.0
            tb = agb !== nothing ? agb.arrival_time : 0.0
            return ta < tb
        end)
    elseif cfg.queue_discipline == SPT
        sort!(zone.queue, lt = (a, b) -> begin
            sa = _numeric_attr(world, a, "estimated_service", _numeric_attr(world, a, "service_time", Inf))
            sb = _numeric_attr(world, b, "estimated_service", _numeric_attr(world, b, "service_time", Inf))
            if sa != sb
                return sa < sb
            end
            aga = get_des_agent(world, a)
            agb = get_des_agent(world, b)
            ta = aga !== nothing ? aga.arrival_time : 0.0
            tb = agb !== nothing ? agb.arrival_time : 0.0
            return ta < tb
        end)
    elseif cfg.queue_discipline == PRIORITY_HOL
        sort!(zone.queue, lt = (a, b) -> begin
            aga = get_des_agent(world, a)
            agb = get_des_agent(world, b)
            pa = aga !== nothing ? aga.priority : 0
            pb = agb !== nothing ? agb.priority : 0
            if pa != pb
                return pa > pb
            end
            ta = aga !== nothing ? aga.arrival_time : 0.0
            tb = agb !== nothing ? agb.arrival_time : 0.0
            return ta < tb
        end)
    end
    return nothing
end

function _enqueue_entity!(world::SimWorld, zone::ZoneState, cfg::ZoneConfig,
                          entity_id::UInt64, priority::Int, t::Float64)
    if cfg.custom_discipline !== nothing || cfg.queue_discipline in (EDD, SPT)
        push!(zone.queue, entity_id)
        _sort_queue_by_discipline!(world, zone, cfg)
    elseif cfg.queue_discipline == PRIORITY_HOL && priority != 0
        _priority_enqueue!(world, zone, entity_id, priority, t)
    elseif cfg.queue_discipline == LIFO
        pushfirst!(zone.queue, entity_id)
    else
        push!(zone.queue, entity_id)
    end
    return nothing
end

function _dequeue_next_entity!(world::SimWorld, zone::ZoneState, cfg::ZoneConfig)::UInt64
    if cfg.custom_discipline !== nothing || cfg.queue_discipline in (EDD, SPT)
        _sort_queue_by_discipline!(world, zone, cfg)
    end
    return popfirst!(zone.queue)
end

"""
    _record_zone_arrival!(world, zone_id)

Record an arrival in the per-zone SimStats (if registered).
"""
@inline function _record_zone_arrival!(world::SimWorld, zone_id::Int)
    zs = get_zone_stats_fast(world, zone_id)
    zs !== nothing && record_arrival!(zs)
end

"""
    _record_zone_departure!(world, zone_id, wait_time, sojourn)

Record a departure in the per-zone SimStats (if registered).
"""
@inline function _record_zone_departure!(world::SimWorld, zone_id::Int,
                                          wait_time::Float64, sojourn::Float64)
    zs = get_zone_stats_fast(world, zone_id)
    zs !== nothing && record_departure!(zs, wait_time, sojourn)
end

"""
    _handle_fork!(world, fel, configs, rng, e, fj_cfg, t)

Fork: spawn parallel sub-entities at each sub-zone.
Records a join barrier keyed by `e.entity_id` tracking how many sub-tasks remain.
"""
function _handle_fork!(world::SimWorld, fel::FutureEventList,
                        configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                        e::EntityArrival, fj_cfg::ForkJoinConfig, t::Float64)
    n_tasks = length(fj_cfg.sub_zones)
    # Register join barrier: (total_tasks, completed=0, system_entry_time)
    world.join_barriers[e.entity_id] = (n_tasks, 0, t)
    if fj_cfg.final_zone > 0
        world.join_final_zones[e.entity_id] = fj_cfg.final_zone
    end

    for sub_zone_id in fj_cfg.sub_zones
        sub_id = new_entity_id!(world, e.zone_id)
        world.sub_entity_map[sub_id] = e.entity_id   # sub → parent mapping
        # Sub-entity arrivals: is_external=false — must NOT trigger next arrival at sub-zone
        schedule!(fel, EntityArrival(sub_id, sub_zone_id, t, e.priority, false), t)
    end
end

"""
    _handle_join!(world, fel, configs, rng, sub_entity_id, t)

Join: decrement join barrier counter for the parent entity.
When all sub-tasks complete, route to `final_zone` if configured, otherwise record terminal sojourn.
"""
function _handle_join!(world::SimWorld, fel::FutureEventList,
                        configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                        sub_entity_id::UInt64, t::Float64;
                        pipeline::Union{Nothing,StatsPipeline}=nothing)
    parent_id = world.sub_entity_map[sub_entity_id]
    delete!(world.sub_entity_map, sub_entity_id)

    barrier = get(world.join_barriers, parent_id, nothing)
    barrier === nothing && return

    total, done, entry_t = barrier
    done += 1
    if done >= total
        final_zone = pop!(world.join_final_zones, parent_id, 0)
        delete!(world.join_barriers, parent_id)
        if final_zone > 0
            schedule!(fel, EntityArrival(parent_id, final_zone, t, 0, false), t)
        else
            # All sub-tasks complete at terminal join — record total fork-join sojourn
            join_sojourn = t - entry_t
            record_arrival!(world.stats)    # count this as one order arrival
            _record_arrival_optional!(pipeline)
            record_departure!(world.stats, 0.0, join_sojourn)   # Wq=0 for fork-join
            _record_departure_optional!(pipeline, 0.0, join_sojourn)
            delete!(world.entry_times, parent_id)   # clean up entry_times
        end
    else
        world.join_barriers[parent_id] = (total, done, entry_t)
    end
end

"""
    _mean_service_time(cfg) -> Float64

Extract mean service time (E[S] = 1/μ) from zone configuration.
"""
_mean_service_time(cfg::ZoneConfig) = mean(cfg.service_dist.dist)

# ─────────────────────────────────────────────────────────────────────────────
# Hook runtime M-1: Service overrides, CustomUserEvent, Conveyor Physics & Hook Commands
# ─────────────────────────────────────────────────────────────────────────────

@inline function _remove_in_setup!(zone::ZoneState, entity_id::UInt64)
    for idx in eachindex(zone.in_setup)
        if zone.in_setup[idx][1] == entity_id
            deleteat!(zone.in_setup, idx)
            break
        end
    end
    return nothing
end

@inline function _station_has_resource_reqs(world::SimWorld, zone_id::Int, phase::UInt8)::Bool
    isempty(world.extensions) && return false
    ext = SimCore.get_extension(world, ResourcePoolExtension)
    ext === nothing && return false
    reqs = get(ext.station_requirements, zone_id, nothing)
    (reqs === nothing || isempty(reqs)) && return false
    for r in reqs
        r.phase == phase && return true
    end
    return false
end

function _acquire_station_phase_resources!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zone_id::Int,
    entity_id::UInt64,
    phase::UInt8,
    t::Float64;
    setup_dur::Float64 = 0.0,
    target_fam::Symbol = Symbol(""),
    rem_t::Float64 = NaN,
    prof_idx::Int = 0,
    ttr::Float64 = 0.0,
)::Symbol
    ext = SimCore.get_extension(world, ResourcePoolExtension)
    ext === nothing && return :ready
    reqs = get(ext.station_requirements, zone_id, nothing)
    (reqs === nothing || isempty(reqs)) && return :ready

    matching = ResourceRequirement[]
    for r in reqs
        r.phase == phase && push!(matching, r)
    end
    isempty(matching) && return :ready

    jkey = (zone_id, entity_id, phase)
    job = WaitingStationJob(zone_id, entity_id, phase, length(matching), setup_dur, target_fam, rem_t, prof_idx, ttr)
    ext.waiting_jobs[jkey] = job

    req_id_ref = Ref{UInt64}(UInt64(0))
    for r in matching
        pool = get_resource_pool_runtime(world, r.pool_id)
        pool === nothing && (job.pending_reqs -= 1; continue)
        net = pool.path_network_id !== Symbol("") ? get_path_network(world, pool.path_network_id) : nothing
        node_idx = _resolve_station_resource_node(world, zone_id, net)
        st = request_resource!(
            world, fel, configs, rng, r.pool_id;
            zone_id = zone_id, entity_id = entity_id, phase = phase,
            qty = r.qty, required_skill = r.required_skill,
            priority = r.priority, preempt = r.preempt,
            target_node_idx = node_idx, t = t, out_request_id = req_id_ref,
        )
        if st === :granted_immediate
            job.pending_reqs -= 1
        else
            ext.request_to_job[req_id_ref[]] = jkey
        end
    end

    if job.pending_reqs <= 0
        delete!(ext.waiting_jobs, jkey)
        return :ready
    end
    return :waiting
end

function _on_station_resources_ready!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    job::WaitingStationJob,
    t::Float64,
)
    zone = get_zone_or_nothing(world, job.zone_id)
    zone === nothing && return nothing
    cfg = _get_zone_cfg(world, zone, configs, job.zone_id)
    _update_time_averages!(world, zone, job.zone_id, t)

    widx = findfirst(==(job.entity_id), zone.waiting_resource)
    widx !== nothing && deleteat!(zone.waiting_resource, widx)

    if job.phase == PHASE_REPAIR
        frt = _get_failure_runtime(world)
        rq = get!(frt.repairing_queue, job.zone_id, Tuple{Float64, Int}[])
        t_rep = t + max(1e-9, job.ttr)
        push!(rq, (t_rep, job.prof_idx))
        sort!(rq; by = first)
        schedule!(fel, ScheduledChange{:Repair}(job.zone_id, t_rep), t_rep)
        return nothing
    elseif job.phase == PHASE_SETUP
        dur = job.setup_dur
        fam = job.target_fam
        for idx in eachindex(zone.preempted_setup)
            if zone.preempted_setup[idx][1] == job.entity_id
                _, rem_s, pfam = zone.preempted_setup[idx]
                deleteat!(zone.preempted_setup, idx)
                pfam !== Symbol("") && (fam = pfam)
                dur = rem_s < 0.0 ? evaluate_setup_duration(world, zone, cfg, job.zone_id, job.entity_id, rng)[1] : max(0.0, rem_s)
                break
            end
        end
        fam !== Symbol("") && (_get_setup_runtime(world).pending_families[(job.zone_id, job.entity_id)] = fam)
        t_setup_done = t + dur
        sev_id = schedule_packed!(
            fel,
            PackedEvent(EV_SETUP_COMPLETE, 0x00, 0x0000, Int32(job.zone_id), Int32(0), UInt32(0), job.entity_id, UInt64(0), t_setup_done, 0.0),
            t_setup_done,
        )
        push!(zone.in_setup, (job.entity_id, t_setup_done, sev_id))
        return nothing
    else
        rem_t = job.rem_t
        for idx in eachindex(zone.preempted)
            if zone.preempted[idx][1] == job.entity_id
                _, r_rem = zone.preempted[idx]
                deleteat!(zone.preempted, idx)
                rem_t = r_rem
                break
            end
        end
        job.target_fam !== Symbol("") && (zone.last_setup_family = job.target_fam)
        service_time = isnan(rem_t) || rem_t < 0.0 ? _compute_service_duration!(world, zone, rng, job.zone_id, job.entity_id, cfg) : max(0.0, rem_t)
        t_done = t + service_time
        cev_id = schedule_packed!(
            fel,
            PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(job.zone_id), Int32(0), UInt32(0), job.entity_id, UInt64(0), t_done, 0.0),
            t_done,
        )
        push!(zone.in_service, (job.entity_id, t_done, cev_id))
        !zone.is_conveyor && _failure_clock_enter_working!(world, fel, job.zone_id, zone, cfg, rng, t)
        return nothing
    end
end

function _begin_entity_setup_or_work!(
    world::SimWorld,
    fel::FutureEventList,
    zone::ZoneState,
    cfg::ZoneConfig,
    rng::AbstractRNG,
    zone_id::Int,
    entity_id::UInt64,
    t::Float64,
    configs::Dict{Int, ZoneConfig} = Dict{Int, ZoneConfig}(),
)
    setup_dur, target_fam = if !zone.is_conveyor && (cfg.setup_policy !== nothing || (!isempty(world.zone_setup_time) && haskey(world.zone_setup_time, (zone_id, entity_id))))
        evaluate_setup_duration(world, zone, cfg, zone_id, entity_id, rng)
    else
        (0.0, Symbol(""))
    end
    if setup_dur > 0.0
        if _station_has_resource_reqs(world, zone_id, PHASE_SETUP)
            st = _acquire_station_phase_resources!(world, fel, configs, rng, zone_id, entity_id, PHASE_SETUP, t; setup_dur=setup_dur, target_fam=target_fam)
            if st === :waiting
                !(entity_id in zone.waiting_resource) && push!(zone.waiting_resource, entity_id)
                return nothing
            end
        end
        if target_fam !== Symbol("")
            _get_setup_runtime(world).pending_families[(zone_id, entity_id)] = target_fam
        end
        t_setup_done = t + setup_dur
        sev_id = schedule_packed!(
            fel,
            PackedEvent(EV_SETUP_COMPLETE, 0x00, 0x0000, Int32(zone_id), Int32(0), UInt32(0), entity_id, UInt64(0), t_setup_done, 0.0),
            t_setup_done,
        )
        push!(zone.in_setup, (entity_id, t_setup_done, sev_id))
        return nothing
    end
    if _station_has_resource_reqs(world, zone_id, PHASE_PROCESS)
        st = _acquire_station_phase_resources!(world, fel, configs, rng, zone_id, entity_id, PHASE_PROCESS, t; target_fam=target_fam)
        if st === :waiting
            !(entity_id in zone.waiting_resource) && push!(zone.waiting_resource, entity_id)
            return nothing
        end
    end
    if target_fam !== Symbol("")
        zone.last_setup_family = target_fam
    end
    service_time = _compute_service_duration!(world, zone, rng, zone_id, entity_id, cfg)
    t_done = t + service_time
    cev_id = schedule_packed!(
        fel,
        PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zone_id), Int32(0), UInt32(0), entity_id, UInt64(0), t_done, 0.0),
        t_done,
    )
    push!(zone.in_service, (entity_id, t_done, cev_id))
    !zone.is_conveyor && _failure_clock_enter_working!(world, fel, zone_id, zone, cfg, rng, t)
    return nothing
end

function _resume_preempted_work!(
    world::SimWorld,
    fel::FutureEventList,
    zone::ZoneState,
    cfg::ZoneConfig,
    rng::AbstractRNG,
    zone_id::Int,
    t::Float64,
    configs::Dict{Int, ZoneConfig} = Dict{Int, ZoneConfig}(),
)
    idx = 0
    for i in eachindex(zone.preempted)
        if !(zone.preempted[i][1] in zone.waiting_resource)
            idx = i
            break
        end
    end
    idx == 0 && return false
    zone.busy_servers < zone.num_servers || return false
    next_id, rem_t = zone.preempted[idx]
    deleteat!(zone.preempted, idx)
    zone.busy_servers += 1
    next_agent = get_des_agent(world, next_id)
    if next_agent !== nothing
        world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                              next_agent.current_zone,
                                              next_agent.priority, t)
    end
    if _station_has_resource_reqs(world, zone_id, PHASE_PROCESS)
        st = _acquire_station_phase_resources!(world, fel, configs, rng, zone_id, next_id, PHASE_PROCESS, t; rem_t=rem_t)
        if st === :waiting
            push!(zone.preempted, (next_id, rem_t))
            !(next_id in zone.waiting_resource) && push!(zone.waiting_resource, next_id)
            return true
        end
    end
    actual_rem = rem_t < 0.0 ? _compute_service_duration!(world, zone, rng, zone_id, next_id, cfg) : max(0.0, rem_t)
    t_done = t + actual_rem
    cev_id = schedule_packed!(
        fel,
        PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zone_id), Int32(0), UInt32(0), next_id, UInt64(0), t_done, 0.0),
        t_done,
    )
    push!(zone.in_service, (next_id, t_done, cev_id))
    !zone.is_conveyor && _failure_clock_enter_working!(world, fel, zone_id, zone, cfg, rng, t)
    return true
end

function _resume_preempted_setup!(
    world::SimWorld,
    fel::FutureEventList,
    zone::ZoneState,
    cfg::ZoneConfig,
    rng::AbstractRNG,
    zone_id::Int,
    t::Float64,
    configs::Dict{Int, ZoneConfig} = Dict{Int, ZoneConfig}(),
)
    idx = 0
    for i in eachindex(zone.preempted_setup)
        if !(zone.preempted_setup[i][1] in zone.waiting_resource)
            idx = i
            break
        end
    end
    idx == 0 && return false
    zone.busy_servers < zone.num_servers || return false
    next_id, rem_t, fam = zone.preempted_setup[idx]
    deleteat!(zone.preempted_setup, idx)
    zone.busy_servers += 1
    next_agent = get_des_agent(world, next_id)
    if next_agent !== nothing
        world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                              next_agent.current_zone,
                                              next_agent.priority, t)
    end
    actual_rem = if rem_t < 0.0
        d, tf = evaluate_setup_duration(world, zone, cfg, zone_id, next_id, rng)
        tf !== Symbol("") && (fam = tf)
        d
    else
        max(0.0, rem_t)
    end
    if actual_rem > 0.0
        if _station_has_resource_reqs(world, zone_id, PHASE_SETUP)
            st = _acquire_station_phase_resources!(world, fel, configs, rng, zone_id, next_id, PHASE_SETUP, t; setup_dur=actual_rem, target_fam=fam)
            if st === :waiting
                push!(zone.preempted_setup, (next_id, actual_rem, fam))
                !(next_id in zone.waiting_resource) && push!(zone.waiting_resource, next_id)
                return true
            end
        end
        fam !== Symbol("") && (_get_setup_runtime(world).pending_families[(zone_id, next_id)] = fam)
        t_sdone = t + actual_rem
        sev_id = schedule_packed!(
            fel,
            PackedEvent(EV_SETUP_COMPLETE, 0x00, 0x0000, Int32(zone_id), Int32(0), UInt32(0), next_id, UInt64(0), t_sdone, 0.0),
            t_sdone,
        )
        push!(zone.in_setup, (next_id, t_sdone, sev_id))
    else
        if _station_has_resource_reqs(world, zone_id, PHASE_PROCESS)
            st = _acquire_station_phase_resources!(world, fel, configs, rng, zone_id, next_id, PHASE_PROCESS, t; target_fam=fam)
            if st === :waiting
                push!(zone.preempted, (next_id, -1.0))
                !(next_id in zone.waiting_resource) && push!(zone.waiting_resource, next_id)
                return true
            end
        end
        fam !== Symbol("") && (zone.last_setup_family = fam)
        service_time = _compute_service_duration!(world, zone, rng, zone_id, next_id, cfg)
        t_done = t + service_time
        cev_id = schedule_packed!(
            fel,
            PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zone_id), Int32(0), UInt32(0), next_id, UInt64(0), t_done, 0.0),
            t_done,
        )
        push!(zone.in_service, (next_id, t_done, cev_id))
        !zone.is_conveyor && _failure_clock_enter_working!(world, fel, zone_id, zone, cfg, rng, t)
    end
    return true
end

function _scrap_interrupted_entity!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    zid::Int,
    zone::ZoneState,
    eid::UInt64,
    t::Float64,
)
    world.stats.residency.scrapped_count += 1
    zs = get_zone_stats_fast(world, zid)
    zs !== nothing && (zs.residency.scrapped_count += 1)
    !isempty(world.entity_kinematics) && delete!(world.entity_kinematics, eid)
    pd = world.port_directory
    h = get(pd.zone_to_handle, zid, SimCore.INVALID_HANDLE)
    scrap_links = isvalid(h) ? get(pd.wires, (h, :scrap_out), nothing) : nothing
    if scrap_links !== nothing && !isempty(scrap_links)
        dest_z = get(pd.handle_to_zone, scrap_links[1].peer_handle, 0)
        if dest_z > 0
            ag = get_des_agent(world, eid)
            prio = ag !== nothing ? ag.priority : 0
            _schedule_routed_arrival!(world, fel, eid, dest_z, prio, t, zid, zone)
            return nothing
        end
    end
    delete!(world.entry_times, eid)
    remove_des_agent!(world, eid)
    return nothing
end

function _trigger_zone_down!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    zid::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    pol::InterruptionPolicy,
    prof_idx::Int,
    ttr::Float64,
    t::Float64,
)
    !zone.is_conveyor && _failure_clock_exit_working!(world, fel, zid, zone, cfg, t)
    zone.failed_servers += 1
    zone.num_servers = max(0, zone.num_servers - 1)
    while zone.busy_servers > zone.num_servers && (!isempty(zone.in_service) || !isempty(zone.in_setup))
        if !isempty(zone.in_service)
            eid, finish_t, ev_id = pop!(zone.in_service)
            cancel!(fel, ev_id)
            release_station_phase_resources!(world, fel, configs, default_rng(), zid, eid, PHASE_PROCESS, t)
            if pol === INTERRUPT_PREEMPT_RESTART
                push!(zone.preempted, (eid, -1.0))
            elseif pol === INTERRUPT_PREEMPT_SCRAP
                _scrap_interrupted_entity!(world, fel, configs, zid, zone, eid, t)
            else
                push!(zone.preempted, (eid, max(0.0, finish_t - t)))
            end
            zone.busy_servers = max(0, zone.busy_servers - 1)
        elseif !isempty(zone.in_setup)
            eid, finish_t, ev_id = pop!(zone.in_setup)
            cancel!(fel, ev_id)
            release_station_phase_resources!(world, fel, configs, default_rng(), zid, eid, PHASE_SETUP, t)
            srt = _get_setup_runtime(world)
            fam = pop!(srt.pending_families, (zid, eid), zone.last_setup_family)
            if pol === INTERRUPT_PREEMPT_SCRAP
                _scrap_interrupted_entity!(world, fel, configs, zid, zone, eid, t)
            else
                rem_s = pol === INTERRUPT_PREEMPT_RESTART ? -1.0 : max(0.0, finish_t - t)
                push!(zone.preempted_setup, (eid, rem_s, fam))
            end
            zone.busy_servers = max(0, zone.busy_servers - 1)
        else
            break
        end
    end
    if _station_has_resource_reqs(world, zid, PHASE_REPAIR)
        rep_eid = UInt64(prof_idx) | (UInt64(1) << 62)
        st = _acquire_station_phase_resources!(world, fel, configs, default_rng(), zid, rep_eid, PHASE_REPAIR, t; prof_idx=prof_idx, ttr=ttr)
        st === :waiting && return nothing
    end
    frt = _get_failure_runtime(world)
    rq = get!(frt.repairing_queue, zid, Tuple{Float64, Int}[])
    t_rep = t + max(1e-9, ttr)
    push!(rq, (t_rep, prof_idx))
    sort!(rq; by = first)
    schedule!(fel, ScheduledChange{:Repair}(zid, t_rep), t_rep)
    return nothing
end

function _apply_deferred_failures_after_cycle!(
    world::SimWorld,
    fel::FutureEventList,
    zid::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    t::Float64,
)
    cfg.failures isa GeneralizedFailureModel || return nothing
    frt = SimCore.get_extension(world, FailureRuntime)
    frt === nothing && return nothing
    defq = get(frt.deferred_failures, zid, nothing)
    (defq === nothing || isempty(defq)) && return nothing
    while !isempty(defq)
        prof_idx, ttr = popfirst!(defq)
        zone.failed_servers += 1
        zone.num_servers = max(0, zone.num_servers - 1)
        rq = get!(frt.repairing_queue, zid, Tuple{Float64, Int}[])
        t_rep = t + max(1e-9, ttr)
        push!(rq, (t_rep, prof_idx))
        sort!(rq; by = first)
        schedule!(fel, ScheduledChange{:Repair}(zid, t_rep), t_rep)
    end
    return nothing
end

function _wake_zone_capacity!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    zid::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    rng::AbstractRNG,
    t::Float64,
)
    while !zone.is_paused && !(zone.off_shift && !zone.off_shift_pending) && zone.busy_servers < zone.num_servers
        if !isempty(zone.preempted_setup) && _resume_preempted_setup!(world, fel, zone, cfg, rng, zid, t, configs)
        elseif !isempty(zone.preempted) && _resume_preempted_work!(world, fel, zone, cfg, rng, zid, t, configs)
        elseif _is_combiner_zone(world, zid)
            _combiner_try_assemble!(world, fel, configs, rng, zid, zone, cfg, t; allow_partial=false) || break
        elseif zone.queue_length > 0
            zone.queue_length -= 1
            next_id = _dequeue_next_entity!(world, zone, cfg)
            next_agent = get_des_agent(world, next_id)
            next_agent === nothing && continue
            world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                  next_agent.current_zone,
                                                  next_agent.priority, t)
            zone.busy_servers += 1
            _begin_entity_setup_or_work!(world, fel, zone, cfg, rng, zid, next_id, t, configs)
        elseif !isempty(world.port_directory.wires)
            b_before = zone.busy_servers
            _try_pull_from_upstream_queues!(world, fel, configs, rng, zid, zone, cfg, t)
            zone.busy_servers == b_before && break
        else
            break
        end
    end
    return nothing
end

@noinline function _sample_ext_service_duration(
    world::SimWorld,
    zone::ZoneState,
    zrng::AbstractRNG,
    zone_id::Int,
    entity_id::UInt64,
    cfg::ZoneConfig,
    is_passthrough::Bool,
)::Float64
    sampled = NaN
    ste = _get_service_rule_ext(world)
    rules = (ste !== nothing && zone_id > 0 && zone_id <= length(ste.by_zone)) ? (@inbounds ste.by_zone[zone_id]) : nothing
    if !is_passthrough && !zone.is_conveyor
        step_ov = _current_step_service_override(world, entity_id)
        if step_ov !== nothing
            sampled = sample_dist(step_ov, zrng)
        end
    end
    if isnan(sampled) && rules !== nothing && !isempty(rules.by_type)
        et_sym = _entity_type_symbol(world, entity_id, ste.str_to_sym)
        if et_sym !== Symbol("")
            spec = get(rules.by_type, et_sym, nothing)
            spec !== nothing && (sampled = sample_dist(spec, zrng))
        end
    end
    if isnan(sampled)
        sampled = _sample_zone_service(zone, cfg, zrng)
    end
    if rules !== nothing && rules.speed_factor != 1.0
        sampled *= rules.speed_factor
    end
    return sampled
end

function _compute_service_duration!(
    world::SimWorld,
    zone::ZoneState,
    rng::AbstractRNG,
    zone_id::Int,
    entity_id::UInt64,
    cfg::ZoneConfig
)::Float64
    is_passthrough = (zone.process_mode === :queue_buffer || _is_diverter_zone(world, zone_id))
    base_st = if !isempty(world.zone_service_override) && haskey(world.zone_service_override, (zone_id, entity_id))
        pop!(world.zone_service_override, (zone_id, entity_id))
    else
        zrng = get_zone_rng(world, zone_id, rng)
        if isempty(world.extensions)
            _sample_zone_service(zone, cfg, zrng)
        else
            _sample_ext_service_duration(world, zone, zrng, zone_id, entity_id, cfg, is_passthrough)
        end
    end
    extra_setup = if cfg.setup_policy === nothing && !isempty(world.zone_setup_time) && haskey(world.zone_setup_time, (zone_id, entity_id))
        pop!(world.zone_setup_time, (zone_id, entity_id))
    else
        0.0
    end
    if base_st <= 0.0 && extra_setup == 0.0 && is_passthrough
        return 0.0
    end
    return max(0.0001, base_st + extra_setup)
end

@inline function _compute_service_duration!(
    world::SimWorld,
    rng::AbstractRNG,
    zone_id::Int,
    entity_id::UInt64,
    cfg::ZoneConfig
)::Float64
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return _compute_service_duration!(world, z, rng, zone_id, entity_id, cfg)
    base_st = if !isempty(world.zone_service_override) && haskey(world.zone_service_override, (zone_id, entity_id))
        pop!(world.zone_service_override, (zone_id, entity_id))
    else
        Float64(cfg.service_dist(get_zone_rng(world, zone_id, rng)))
    end
    extra_setup = if !isempty(world.zone_setup_time) && haskey(world.zone_setup_time, (zone_id, entity_id))
        pop!(world.zone_setup_time, (zone_id, entity_id))
    else
        0.0
    end
    return max(0.0001, base_st + extra_setup)
end

@inline function _is_conveyor_zone(world::SimWorld, zone_id::Int, cfg::ZoneConfig)::Bool
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return z.is_conveyor
    return cfg.is_conveyor || (!isempty(world.zone_attributes) &&
                               Bool(SimCore.get_zone_attribute(world, zone_id, "_is_conveyor", false)))
end

# Centre-to-centre distance between neighbouring products: footprint (pitch) plus the commanded gap.
@inline function _conveyor_spacing(world::SimWorld, zone_id::Int, zone::ZoneState)::Float64
    zone.conveyor_mode === :free_flow && return zone.conveyor_pitch
    return zone.conveyor_pitch + zone.conveyor_gap
end

@inline function _conveyor_spacing(world::SimWorld, zone_id::Int, cfg::ZoneConfig)::Float64
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return _conveyor_spacing(world, zone_id, z)
    cmode = SimCore.get_zone_attribute(world, zone_id, "_conveyor_mode", cfg.conveyor_mode)
    pitch = Float64(SimCore.get_zone_attribute(world, zone_id, "_conveyor_pitch", cfg.conveyor_pitch))
    cmode === :free_flow && return pitch
    return pitch + Float64(SimCore.get_zone_attribute(world, zone_id, "_conveyor_gap", cfg.conveyor_gap))
end

# A free-flow belt is halted when its items were frozen by a blocked outlet.
function _belt_halted(world::SimWorld, zone_id::Int)::Bool
    isempty(world.entity_kinematics) && return false
    for (_, k) in world.entity_kinematics
        k.zone_id == zone_id && k.current_speed == 0.0 && k.exit_event_id == 0 && return true
    end
    return false
end

# Seconds until the conveyor inlet can take another product: 0 = clear now, Inf = not before a release.
function _inlet_clear_delay(world::SimWorld, zone_id::Int, zone::ZoneState, cfg::ZoneConfig, t::Float64)::Float64
    isempty(world.entity_kinematics) && return 0.0
    rear = Inf
    rear_speed = 0.0
    for (_, k) in world.entity_kinematics
        k.zone_id == zone_id || continue
        d = SimCore.kinematics_distance(k, t)
        if d < rear
            rear = d
            rear_speed = k.current_speed
        end
    end
    spacing = _conveyor_spacing(world, zone_id, zone)
    rear >= spacing - 1e-9 && return 0.0
    cmode = zone.conveyor_mode
    if cmode === :indexing
        zone.index_pulse_active || return Inf
        return max(1e-4, zone.conveyor_index_interval)
    end
    return rear_speed > 0.0 ? (spacing - rear) / rear_speed : Inf
end

@inline function _inlet_clear_delay(world::SimWorld, zone_id::Int, cfg::ZoneConfig, t::Float64)::Float64
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return _inlet_clear_delay(world, zone_id, z, cfg, t)
    isempty(world.entity_kinematics) && return 0.0
    rear = Inf
    rear_speed = 0.0
    for (_, k) in world.entity_kinematics
        k.zone_id == zone_id || continue
        d = SimCore.kinematics_distance(k, t)
        if d < rear
            rear = d
            rear_speed = k.current_speed
        end
    end
    spacing = _conveyor_spacing(world, zone_id, cfg)
    rear >= spacing - 1e-9 && return 0.0
    cmode = SimCore.get_zone_attribute(world, zone_id, "_conveyor_mode", cfg.conveyor_mode)
    if cmode === :indexing
        Bool(SimCore.get_zone_attribute(world, zone_id, "_index_pulse_active", false)) || return Inf
        return max(1e-4, Float64(SimCore.get_zone_attribute(world, zone_id, "_conveyor_index_interval", cfg.conveyor_index_interval)))
    end
    return rear_speed > 0.0 ? (spacing - rear) / rear_speed : Inf
end

const _NO_DESTS = Int[]
function _routing_dests(@nospecialize(r::RoutingPolicy))
    if r isa ExitSystem
        return (_NO_DESTS, true)
    elseif r isa BlockAtOutlet
        return (_NO_DESTS, false)
    elseif r isa FixedRoute
        return ([r.to], false)
    elseif r isa ShortestQueueRoute
        return (r.candidates, false)
    elseif r isa RoundRobinRoute
        return (r.candidates, false)
    elseif r isa DynamicPolicyRoute
        return (r.candidates, false)
    elseif r isa LowestUtilizationRoute || r isa MostFreeCapacityRoute || r isa SequencePatternRoute || r isa FirstAvailableRoute
        return (r.candidates, false)
    elseif r isa SequenceTableRoute
        return (r.candidate_zones, r.fallback_dest <= 0)
    elseif r isa AttributeRuleRoute
        dests = Int[]
        can_exit = r.default_zone <= 0
        for rule in r.rules
            rule.target_zone > 0 && !(rule.target_zone in dests) && push!(dests, rule.target_zone)
            rule.target_zone <= 0 && (can_exit = true)
        end
        r.default_zone > 0 && !(r.default_zone in dests) && push!(dests, r.default_zone)
        return (dests, can_exit)
    elseif r isa PriorityBandRoute
        dests = copy(r.candidates)
        can_exit = r.default_zone <= 0
        r.default_zone > 0 && !(r.default_zone in dests) && push!(dests, r.default_zone)
        return (dests, can_exit)
    elseif r isa ProbRoute
        dests = Int[]
        can_exit = sum(p for (_, p) in r.choices; init=0.0) < 1.0 - 1e-12
        for (d, p) in r.choices
            p > 0.0 || continue
            d === nothing ? (can_exit = true) : push!(dests, d)
        end
        return dests, can_exit
    end
    return (_NO_DESTS, true)
end

# Seconds until `dest_id` can accept a product: 0 = open, Inf = not before it releases capacity.
@inline function _dest_wait(world::SimWorld, configs::Dict{Int, ZoneConfig}, dest_id::Int, t::Float64; from_zone_id::Int=0)::Float64
    if isempty(world.extensions)
        dz = get_zone_or_nothing(world, dest_id)
        dz === nothing && return 0.0
        if !dz.is_conveyor && dz.capacity == typemax(Int) && dz.config_capacity == typemax(Int) &&
           dz.num_servers == dz.nominal_servers
            return 0.0
        end
        dcfg = _get_zone_cfg(world, dz, configs, dest_id)
        cap = min(dz.capacity, dcfg.capacity)
        pending_count = length(dz.pending_arrivals)
        failed = max(0, dcfg.num_servers - dz.num_servers)
        (dz.queue_length + dz.busy_servers + pending_count) >= cap - failed && return Inf
        if dz.is_conveyor
            pending_count > 0 && return Inf
            return _inlet_clear_delay(world, dest_id, dz, dcfg, t)
        end
        return 0.0
    end
    return _dest_wait_ext(world, configs, dest_id, t, from_zone_id, 0)
end

@noinline function _dest_wait_ext(world::SimWorld, configs::Dict{Int, ZoneConfig}, dest_id::Int, t::Float64, from_zone_id::Int, depth::Int)::Float64
    cz = _get_combiner_state(world, dest_id)
    if cz !== nothing
        return _combiner_port_wait(world, dest_id, cz, from_zone_id)
    end
    dz = get_zone_or_nothing(world, dest_id)
    sr_dest = _get_storage_rack_state(world, dest_id)
    if sr_dest !== nothing
        pending_count = dz !== nothing ? length(dz.pending_arrivals) : 0
        (sr_dest.occupied_count + pending_count) >= rack_capacity(sr_dest) && return Inf
        return 0.0
    end
    dz === nothing && return 0.0
    dz.process_mode === :sink && return 0.0
    dcfg = _get_zone_cfg(world, dz, configs, dest_id)
    cap = min(dz.capacity, dcfg.capacity)
    pending_count = length(dz.pending_arrivals)
    # A failed server takes its slot out of service.
    failed = max(0, dcfg.num_servers - dz.num_servers)
    (dz.queue_length + dz.busy_servers + pending_count) >= cap - failed && return Inf
    if dz.is_conveyor
        pending_count > 0 && return Inf
        return _inlet_clear_delay(world, dest_id, dz, dcfg, t)
    end
    # Zero-delay empty diverter: do not pull an entity out of an upstream queue while ALL
    # downstream targets are blocked (prevents premature queue drain and preserves exact L_q / W_q).
    if depth < 4 && dz.queue_length == 0 && dz.busy_servers == 0 && pending_count == 0
        dz_div = _get_diverter_state(world, dest_id)
        if dz_div !== nothing && dz_div.config.switch_time_sec <= 0.0 && dcfg.arrival isa NoArrival
            div_dests, can_exit = _routing_dests(dcfg.routing)
            if !can_exit
                min_w = Inf
                checked_any = false
                for d2 in div_dests
                    d2 <= 0 && (return 0.0)
                    checked_any = true
                    w2 = _dest_wait_ext(world, configs, d2, t, dest_id, depth + 1)
                    w2 == 0.0 && return 0.0
                    w2 < min_w && (min_w = w2)
                end
                if !checked_any
                    for (_, p_zid) in dz_div.config.out_ports
                        p_zid <= 0 && (return 0.0)
                        checked_any = true
                        w2 = _dest_wait_ext(world, configs, p_zid, t, dest_id, depth + 1)
                        w2 == 0.0 && return 0.0
                        w2 < min_w && (min_w = w2)
                    end
                end
                if dz_div.config.blocked_behavior === :overflow_port && dz_div.config.overflow_zone_id > 0
                    checked_any = true
                    w_ov = _dest_wait_ext(world, configs, dz_div.config.overflow_zone_id, t, dest_id, depth + 1)
                    w_ov == 0.0 && return 0.0
                    w_ov < min_w && (min_w = w_ov)
                end
                checked_any && return min_w
            end
        end
    end
    return 0.0
end

# Wait imposed by a hook-chosen destination (`route_to!`) on a product waiting at the outlet; nothing if none.
function _override_wait(world::SimWorld, configs::Dict{Int, ZoneConfig}, station_id::Int,
                        cfg::ZoneConfig, t::Float64)::Union{Nothing, Float64}
    isempty(world.entity_route_overrides) && return nothing
    sz = get_zone_or_nothing(world, station_id)
    is_conv = sz !== nothing ? sz.is_conveyor : _is_conveyor_zone(world, station_id, cfg)
    parked = sz !== nothing ? sz.parked : SimCore.get_zone_attribute(world, station_id, "_parked", nothing)
    best = nothing
    for (uid, dest) in world.entity_route_overrides
        agent = get_des_agent(world, uid)
        (agent === nothing || agent.current_zone != station_id) && continue
        waiting = parked !== nothing && !isempty(parked) && (uid in parked)
        if !waiting && is_conv
            k = get(world.entity_kinematics, uid, nothing)
            waiting = k !== nothing && k.zone_id == station_id && k.exit_event_id == 0 && k.base_distance >= k.path_length - 1e-6
        end
        waiting || continue
        w = dest > 0 ? _dest_wait(world, configs, Int(dest), t) : 0.0
        best = best === nothing ? w : max(best, w)
    end
    return best
end

function _held_override_to(world::SimWorld, zone_id::Int, freed_zone_id::Int)::Bool
    isempty(world.entity_route_overrides) && return false
    for (uid, dest) in world.entity_route_overrides
        dest == freed_zone_id || continue
        agent = get_des_agent(world, uid)
        agent !== nothing && agent.current_zone == zone_id && return true
    end
    return false
end

# Seconds until some destination of the station's routing can accept a product.
function _outlet_wait(world::SimWorld, configs::Dict{Int, ZoneConfig}, station_id::Int,
                      cfg::ZoneConfig, t::Float64)::Float64
    sz = _get_separator_state(world, station_id)
    if sz !== nothing && _separator_has_pending(sz)
        return _separator_outlet_wait(world, configs, sz, t)
    end
    dz_div = _get_diverter_state(world, station_id)
    if dz_div !== nothing
        z_cur = get_zone_or_nothing(world, station_id)
        if z_cur !== nothing && !isempty(z_cur.parked)
            uid = z_cur.parked[1]
            ag = get_des_agent(world, uid)
            if ag !== nothing
                _, c_wait, _ = _diverter_resolve_outlet(world, configs, default_rng(), station_id, cfg, uid, ag, dz_div, t; commit=false)
                return c_wait
            end
        end
    end
    ow = _override_wait(world, configs, station_id, cfg, t)
    ow === nothing || return ow
    cfg.routing isa BlockAtOutlet && return Inf
    cfg.routing isa FixedRoute && return _dest_wait(world, configs, cfg.routing.to, t; from_zone_id=station_id)
    if cfg.routing isa SequenceTableRoute
        z_cur = get_zone_or_nothing(world, station_id)
        if z_cur !== nothing && !isempty(z_cur.parked)
            uid = z_cur.parked[1]
            nxt_step = peek_next_sequence_step(world, uid)
            nxt_dest = nxt_step !== nothing ? nxt_step.zone_id : cfg.routing.fallback_dest
            return nxt_dest > 0 ? _dest_wait(world, configs, nxt_dest, t; from_zone_id=station_id) : 0.0
        end
    end
    dests, can_exit = _routing_dests(cfg.routing)
    can_exit && return 0.0
    isempty(dests) && return Inf
    best = Inf
    for d in dests
        w = _dest_wait(world, configs, d, t; from_zone_id=station_id)
        w < best && (best = w)
        best == 0.0 && break
    end
    return best
end

# Resolves a multi-destination routing to one that can accept the product now.
function _open_routing(world::SimWorld, configs::Dict{Int, ZoneConfig}, rng::AbstractRNG,
                       cfg::ZoneConfig, t::Float64)::RoutingPolicy
    r = cfg.routing
    is_open(d) = _dest_wait(world, configs, d, t; from_zone_id=cfg.id) == 0.0
    (r isa FixedRoute || r isa ExitSystem || r isa BlockAtOutlet || r isa SequenceTableRoute) && return r
    dests, _ = _routing_dests(r)
    all(is_open, dests) && return r   # nothing blocked: keep the routing's own sampling
    if r isa ProbRoute
        opts = Tuple{Union{Int,Nothing}, Float64}[]
        total = 0.0
        for (d, p) in r.choices
            (p > 0.0 && (d === nothing || is_open(d))) || continue
            push!(opts, (d, p)); total += p
        end
        resid = 1.0 - sum(p for (_, p) in r.choices; init=0.0)
        if resid > 1e-12
            push!(opts, (nothing, resid)); total += resid
        end
        isempty(opts) && return r
        u = rand(get_zone_rng(world, cfg.id, rng)) * total
        cum = 0.0
        for (d, p) in opts
            cum += p
            u < cum && return d === nothing ? ExitSystem() : FixedRoute(d)
        end
        d = opts[end][1]
        return d === nothing ? ExitSystem() : FixedRoute(d)
    elseif r isa RoundRobinRoute
        n = length(r.candidates)
        for i in 1:n
            idx = mod1(r.cursor + i, n)
            if is_open(r.candidates[idx])
                r.cursor = idx
                return FixedRoute(r.candidates[idx])
            end
        end
    elseif r isa ShortestQueueRoute
        open = filter(is_open, r.candidates)
        isempty(open) || return ShortestQueueRoute(open)
    elseif r isa DynamicPolicyRoute
        open = filter(is_open, r.candidates)
        isempty(open) || return DynamicPolicyRoute(open, r.policy_fn)
    elseif r isa LowestUtilizationRoute
        open = filter(is_open, r.candidates)
        isempty(open) || return LowestUtilizationRoute(open)
    elseif r isa MostFreeCapacityRoute
        open = filter(is_open, r.candidates)
        isempty(open) || return MostFreeCapacityRoute(open)
    elseif r isa FirstAvailableRoute
        open = filter(is_open, r.candidates)
        isempty(open) || return FirstAvailableRoute(open)
    end
    return r
end

function _attr_list!(world::SimWorld, zone_id::Int, key::String, ::Type{T}) where {T}
    v = SimCore.get_zone_attribute(world, zone_id, key, nothing)
    if v === nothing
        v = T[]
        SimCore.set_zone_attribute!(world, zone_id, key, v)
    end
    return v::Vector{T}
end

function _has_parked(world::SimWorld, zone_id::Int)::Bool
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return !isempty(z.parked)
    p = SimCore.get_zone_attribute(world, zone_id, "_parked", nothing)
    return p !== nothing && !isempty(p)
end

# An arrival that cannot enter a conveyor waits with its feeder; the source stays stalled meanwhile.
function _hold_at_feeder!(world::SimWorld, zone::ZoneState, e::EntityArrival, t::Float64)
    if record_first_entry_time!(world.entry_times, e.entity_id, t)
        sys_zs = get_system_zone_stats_fast(world)
        sys_zs !== nothing && record_arrival!(sys_zs)
    end
    push!(zone.feeder_wait, e)
    return nothing
end

function _hold_at_feeder!(world::SimWorld, e::EntityArrival, t::Float64)
    z = get_zone_or_nothing(world, e.zone_id)
    if z !== nothing
        return _hold_at_feeder!(world, z, e, t)
    end
    if record_first_entry_time!(world.entry_times, e.entity_id, t)
        sys_zs = get_system_zone_stats_fast(world)
        sys_zs !== nothing && record_arrival!(sys_zs)
    end
    push!(_attr_list!(world, e.zone_id, "_feeder_wait", EntityArrival), e)
    return nothing
end

# Schedules the next held arrival for the moment the conveyor can take it.
function _wake_feeder!(world::SimWorld, fel::FutureEventList, zone_id::Int, zone::ZoneState, cfg::ZoneConfig, t::Float64)
    held = zone.feeder_wait
    isempty(held) && return nothing
    pending_count = length(zone.pending_arrivals)
    zone.queue_length + zone.busy_servers + pending_count >= cfg.capacity && return nothing
    pending_count > 0 && return nothing
    w = _inlet_clear_delay(world, zone_id, zone, cfg, t)
    isfinite(w) || return nothing
    due = t + w
    pending_retry = zone.feeder_retry_at
    t + 1e-12 < pending_retry <= due + 1e-12 && return nothing
    zone.feeder_retry_at = due
    schedule!(fel, SimCore.CustomUserEvent(zone_id, "", :_feeder_retry, due), due)
    return nothing
end

@inline function _wake_feeder!(world::SimWorld, fel::FutureEventList, zone_id::Int, cfg::ZoneConfig, t::Float64)
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return _wake_feeder!(world, fel, zone_id, z, cfg, t)
    return nothing
end

# Freezes every product on a free-flow belt; a rigid belt cannot move any product past a stopped one.
function _halt_belt!(world::SimWorld, fel::FutureEventList, zone_id::Int, t::Float64)
    for (_, k) in world.entity_kinematics
        k.zone_id == zone_id || continue
        k.base_distance = SimCore.kinematics_distance(k, t)
        k.last_update_time = t
        k.current_speed = 0.0
        if k.exit_event_id != 0
            cancel!(fel, k.exit_event_id)
            k.exit_event_id = UInt64(0)
        end
    end
    return nothing
end

function _resume_belt!(world::SimWorld, fel::FutureEventList, zone_id::Int, cfg::ZoneConfig, t::Float64)
    z = get_zone_or_nothing(world, zone_id)
    spd  = max(0.001, z !== nothing ? z.nominal_speed : Float64(SimCore.get_zone_attribute(world, zone_id, "_nominal_speed", cfg.nominal_speed)))
    for (uid, k) in world.entity_kinematics
        (k.zone_id == zone_id && k.current_speed == 0.0 && k.exit_event_id == 0) || continue
        k.last_update_time = t
        k.current_speed = spd
        dt = max(0.0, k.path_length - k.base_distance) / spd
        k.exit_event_id = schedule!(fel, ProcessComplete(uid, zone_id, t + dt), t + dt)
    end
    return nothing
end

function _ensure_index_pulse!(world::SimWorld, fel::FutureEventList, zone_id::Int, zone::ZoneState, cfg::ZoneConfig, t::Float64)
    zone.index_pulse_active && return nothing
    zone.index_pulse_active = true
    iv = max(1e-4, zone.conveyor_index_interval)
    schedule!(fel, SimCore.CustomUserEvent(zone_id, "", :_index_pulse, t + iv; interval=iv), t + iv)
    return nothing
end

@inline function _ensure_index_pulse!(world::SimWorld, fel::FutureEventList, zone_id::Int, cfg::ZoneConfig, t::Float64)
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && return _ensure_index_pulse!(world, fel, zone_id, z, cfg, t)
    Bool(SimCore.get_zone_attribute(world, zone_id, "_index_pulse_active", false)) && return nothing
    SimCore.set_zone_attribute!(world, zone_id, "_index_pulse_active", true)
    iv = max(1e-4, Float64(SimCore.get_zone_attribute(world, zone_id, "_conveyor_index_interval", cfg.conveyor_index_interval)))
    schedule!(fel, SimCore.CustomUserEvent(zone_id, "", :_index_pulse, t + iv; interval=iv), t + iv)
    return nothing
end

function _schedule_outlet_retry!(fel::FutureEventList, zone_id::Int, wait::Float64, t::Float64)
    isfinite(wait) || return nothing
    schedule!(fel, SimCore.CustomUserEvent(zone_id, "", :_outlet_retry, t + wait), t + wait)
    return nothing
end

# The finished product stays where it is (belt or server slot) until a destination can accept it.
function _hold_outlet!(world::SimWorld, fel::FutureEventList, configs::Dict{Int, ZoneConfig},
                       entity_id::UInt64, zone_id::Int, cfg::ZoneConfig, cmode::Symbol,
                       wait::Float64, t::Float64)
    z = get_zone_or_nothing(world, zone_id)
    z !== nothing && _update_time_averages!(world, z, zone_id, t)
    is_conv = z !== nothing ? z.is_conveyor : _is_conveyor_zone(world, zone_id, cfg)
    if is_conv
        k = get(world.entity_kinematics, entity_id, nothing)
        if k !== nothing
            k.base_distance = k.path_length
            k.current_speed = 0.0
            k.last_update_time = t
            k.exit_event_id = UInt64(0)
        end
        if cmode === :accumulating
            _recompute_accumulating_conveyor!(world, fel, configs, zone_id, cfg, t)
        elseif cmode !== :indexing
            _halt_belt!(world, fel, zone_id, t)
        end
    else
        parked = z !== nothing ? z.parked : _attr_list!(world, zone_id, "_parked", UInt64)
        if !(entity_id in parked)
            push!(parked, entity_id)
            world.total_parked_count += 1
        end
    end
    _schedule_outlet_retry!(fel, zone_id, wait, t)
    return nothing
end

# Retries a held outlet handoff once a destination can accept the product.
function _release_outlet!(world::SimWorld, fel::FutureEventList, configs::Dict{Int, ZoneConfig},
                          zone_id::Int, cfg::ZoneConfig, t::Float64,
                          rng::AbstractRNG=default_rng())
    sz = _get_separator_state(world, zone_id)
    z = get_zone_or_nothing(world, zone_id)
    if sz !== nothing && _separator_has_pending(sz) && z !== nothing
        _update_time_averages!(world, z, zone_id, t)
        _separator_drain_pending!(world, fel, configs, rng, zone_id, z, cfg, sz, t)
        return nothing
    end
    wait = _outlet_wait(world, configs, zone_id, cfg, t)
    if wait > 0.0
        _schedule_outlet_retry!(fel, zone_id, wait, t)
        return nothing
    end
    z !== nothing && _update_time_averages!(world, z, zone_id, t)
    is_conv = z !== nothing ? z.is_conveyor : _is_conveyor_zone(world, zone_id, cfg)
    if !is_conv
        parked = z !== nothing ? z.parked : SimCore.get_zone_attribute(world, zone_id, "_parked", nothing)
        if parked !== nothing && !isempty(parked)
            world.total_parked_count = max(0, world.total_parked_count - length(parked))
            for uid in parked
                schedule!(fel, ProcessComplete(uid, zone_id, t), t)
            end
            empty!(parked)
        end
        return nothing
    end
    cmode = z !== nothing ? z.conveyor_mode : SimCore.get_zone_attribute(world, zone_id, "_conveyor_mode", cfg.conveyor_mode)
    restarted = false
    if cmode === :accumulating
        restarted = any(k -> k.zone_id == zone_id && k.current_speed == 0.0, values(world.entity_kinematics))
        _recompute_accumulating_conveyor!(world, fel, configs, zone_id, cfg, t)
    elseif cmode === :indexing
        for (uid, k) in world.entity_kinematics
            if k.zone_id == zone_id && k.exit_event_id == 0 && k.base_distance >= k.path_length - 1e-6
                k.last_update_time = t
                k.exit_event_id = schedule!(fel, ProcessComplete(uid, zone_id, t), t)
                restarted = true
            end
        end
        if any(k -> k.zone_id == zone_id, values(world.entity_kinematics))
            idx_active = z !== nothing ? z.index_pulse_active : Bool(SimCore.get_zone_attribute(world, zone_id, "_index_pulse_active", false))
            restarted |= !idx_active
            _ensure_index_pulse!(world, fel, zone_id, cfg, t)
        end
    else
        restarted = _belt_halted(world, zone_id)
        _resume_belt!(world, fel, zone_id, cfg, t)
    end
    # A belt that moves again opens room for its feeders; an event avoids recursion around loops.
    restarted && schedule!(fel, SimCore.CustomUserEvent(zone_id, "", :_upstream_wake, t), t)
    return nothing
end

function _recompute_accumulating_conveyor!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    zone_id::Int,
    cfg::ZoneConfig,
    t::Float64
)
    z = get_zone_or_nothing(world, zone_id)
    spacing = _conveyor_spacing(world, zone_id, cfg)
    plen  = z !== nothing ? z.path_length : Float64(SimCore.get_zone_attribute(world, zone_id, "_path_length", cfg.path_length))
    spd   = max(0.001, z !== nothing ? z.nominal_speed : Float64(SimCore.get_zone_attribute(world, zone_id, "_nominal_speed", cfg.nominal_speed)))
    wait = _outlet_wait(world, configs, zone_id, cfg, t)
    blocked_out = wait > 0.0

    # Collect all items currently on this conveyor into ZoneState.conveyor_scratch (zero alloc in steady state)
    items = z !== nothing ? empty!(z.conveyor_scratch) : Tuple{UInt64, SimCore.EntityKinematics, Float64}[]
    for (uid, k) in world.entity_kinematics
        if k.zone_id == zone_id
            d_now = SimCore.kinematics_distance(k, t)
            push!(items, (uid, k, d_now))
        end
    end
    if isempty(items)
        return nothing
    end

    # Sort from front (closest to outlet, highest distance) to back (lowest distance)
    sort!(items, by = x -> (-x[3], x[1]))

    next_stop = Inf
    for (idx, (uid, k, d_now)) in enumerate(items)
        # Resting slot when the outlet is blocked: packed behind the leader at `spacing`.
        stop_pos = max(0.0, plen - (idx - 1) * spacing)
        k.base_distance = d_now
        k.last_update_time = t
        if k.exit_event_id != 0
            cancel!(fel, k.exit_event_id)
            k.exit_event_id = UInt64(0)
        end

        if !blocked_out
            k.current_speed = spd
            dt = max(0.0, plen - d_now) / spd
            k.exit_event_id = schedule!(fel, ProcessComplete(uid, zone_id, t + dt), t + dt)
        elseif d_now >= stop_pos - 1e-6
            k.base_distance = min(d_now, stop_pos)
            k.current_speed = 0.0
        else
            k.current_speed = spd
            next_stop = min(next_stop, (stop_pos - d_now) / spd)
        end
    end
    if isfinite(next_stop)
        # One pending check per belt: every product that is still moving re-arms it when it fires.
        due = t + next_stop
        pending = z !== nothing ? z.accum_check_at : Float64(SimCore.get_zone_attribute(world, zone_id, "_accum_check_at", -1.0))
        if !(t + 1e-12 < pending <= due + 1e-12)
            if z !== nothing
                z.accum_check_at = due
            else
                SimCore.set_zone_attribute!(world, zone_id, "_accum_check_at", due)
            end
            schedule!(fel, SimCore.CustomUserEvent(zone_id, "", :_accum_check, due), due)
        end
    end
    blocked_out && _schedule_outlet_retry!(fel, zone_id, wait, t)
    empty!(items)
    return nothing
end

@inline function _needs_upstream_release(world::SimWorld)::Bool
    (world.has_conveyor_zones || world.total_parked_count > 0 || !isempty(world.entity_kinematics)) && return true
    isempty(world.extensions) && return false
    return haskey(world.extensions, StorageRackExtension) || haskey(world.extensions, TransporterExtension)
end

function _release_upstream!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    freed_zone_id::Int,
    t::Float64,
    rng::AbstractRNG = default_rng();
    depth::Int = 0,
)
    depth == 0 && _wake_dropoff_transporters!(world, fel, configs, rng, freed_zone_id, t)
    sr_ext = isempty(world.extensions) ? nothing : SimCore.get_extension(world, StorageRackExtension)
    has_racks = sr_ext !== nothing && !isempty(sr_ext.racks_by_zone)
    if !world.has_conveyor_zones && world.total_parked_count == 0 && isempty(world.entity_kinematics) && !has_racks
        return nothing
    end
    dz_ext = (depth < 4 && !isempty(world.extensions)) ? SimCore.get_extension(world, DiverterRuntime) : nothing
    has_divs = dz_ext !== nothing && !isempty(dz_ext.zones)

    for (uzid, uzone) in world.zone_states
        (uzid == freed_zone_id || uzid <= 0) && continue
        haskey(configs, uzid) || continue
        ucfg = _get_zone_cfg(world, uzone, configs, uzid)
        if has_racks
            sr_up = get(sr_ext.racks_by_zone, uzid, nothing)
            if sr_up !== nothing
                if sr_up.occupied_count > 0 &&
                   (_zone_routes_to(world, uzid, ucfg.routing, freed_zone_id) || _held_override_to(world, uzid, freed_zone_id))
                    _storage_rack_try_dispatch!(world, fel, configs, rng, uzid, uzone, ucfg, sr_up, t)
                end
                continue
            end
        end
        has_parked_u = !isempty(uzone.parked)
        is_conv_u = uzone.is_conveyor
        dz_u = has_divs ? get(dz_ext.zones, uzid, nothing) : nothing
        is_zero_div = dz_u !== nothing && dz_u.config.switch_time_sec <= 0.0
        (has_parked_u || is_conv_u || is_zero_div) || continue
        routes_here = _zone_routes_to(world, uzid, ucfg.routing, freed_zone_id) || _held_override_to(world, uzid, freed_zone_id)
        routes_here || continue
        if is_conv_u || has_parked_u
            _release_outlet!(world, fel, configs, uzid, ucfg, t, rng)
        elseif is_zero_div
            _release_upstream!(world, fel, configs, uzid, t, rng; depth=depth + 1)
        end
    end
    return nothing
end

function _try_pull_from_upstream_queues!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    station_id::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    t::Float64
)
    zone.busy_servers >= zone.num_servers && return nothing
    pending_count = length(zone.pending_arrivals)
    zone.queue_length + zone.busy_servers + pending_count >= cfg.capacity && return nothing
    # A belt is fed only through its inlet; pulling from a queue would skip admission and carry no position.
    zone.is_conveyor && return nothing
    # Diverters are push-fed routing hubs and must never steal queued items from upstream push stations.
    _is_diverter_zone(world, station_id) && return nothing
    pd = world.port_directory
    h = get(pd.zone_to_handle, station_id, SimCore.INVALID_HANDLE)
    !isvalid(h) && return nothing

    imode = zone.intake_mode
    imode === :custom && return nothing   # handled by user's on_pull hook

    pulled = if imode === :round_robin
        _des_pull_round_robin!(world, h, :in_flow)
    elseif imode === :longest_queue
        _des_pull_longest!(world, h, :in_flow)
    elseif imode === :highest_fill
        _des_pull_highest_fill!(world, h, :in_flow)
    else
        _des_pull_slot_order!(world, h, :in_flow)
    end

    if isvalid(pulled)
        uid = UInt64(pulled.id)
        zone.busy_servers += 1
        ag = get_des_agent(world, uid)
        arr_t = ag !== nothing ? ag.arrival_time : t
        prio  = ag !== nothing ? ag.priority : 0
        world.des_agents[uid] = DESAgent(arr_t, station_id, prio, t)
        _begin_entity_setup_or_work!(world, fel, zone, cfg, rng, station_id, uid, t, configs)
    end
    return nothing
end

"""
    dispatch!(world, fel, configs, rng, e::CustomUserEvent, t)

Handle a user-scheduled event (`schedule_event!`, `schedule_at!`, `schedule_every!`, `after!`).
"""
function dispatch!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig}, rng::AbstractRNG,
                   e::SimCore.CustomUserEvent, t::Float64;
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing)
    z = e.zone_id > 0 ? get_zone_or_nothing(world, e.zone_id) : nothing
    if z !== nothing
        _update_time_averages!(world, z, e.zone_id, t; pipeline=pipeline)
    end

    if e.tag === :_accum_check && e.zone_id > 0 && haskey(configs, e.zone_id)
        cfg = z !== nothing ? _get_zone_cfg(world, z, configs, e.zone_id) : configs[e.zone_id]
        _recompute_accumulating_conveyor!(world, fel, configs, e.zone_id, cfg, t)
        return nothing
    elseif e.tag === :_index_pulse && e.zone_id > 0 && haskey(configs, e.zone_id)
        cfg = z !== nothing ? _get_zone_cfg(world, z, configs, e.zone_id) : configs[e.zone_id]
        cmode = z !== nothing ? z.conveyor_mode : SimCore.get_zone_attribute(world, e.zone_id, "_conveyor_mode", cfg.conveyor_mode)
        if cmode === :indexing
            step = _conveyor_spacing(world, e.zone_id, cfg)
            items = z !== nothing ? empty!(z.conveyor_scratch) : Tuple{UInt64, SimCore.EntityKinematics, Float64}[]
            for (uid, k) in world.entity_kinematics
                k.zone_id == e.zone_id && push!(items, (uid, k, 0.0))
            end
            # Rigid bed: nothing advances while a product waits at a blocked outlet.
            held = any(it -> it[2].exit_event_id == 0 && SimCore.kinematics_distance(it[2], t) >= it[2].path_length - 1e-9, items)
            has_remaining = false
            if !held
                for (uid, k, _) in items
                    k.exit_event_id != 0 && continue
                    new_d = min(k.path_length, SimCore.kinematics_distance(k, t) + step)
                    k.base_distance = new_d
                    k.last_update_time = t
                    k.current_speed = 0.0
                    if new_d >= k.path_length - 1e-9
                        k.exit_event_id = schedule!(fel, ProcessComplete(uid, e.zone_id, t), t)
                    else
                        has_remaining = true
                    end
                end
            end
            empty!(items)
            if has_remaining
                iv = max(1e-4, z !== nothing ? z.conveyor_index_interval : Float64(SimCore.get_zone_attribute(world, e.zone_id, "_conveyor_index_interval", cfg.conveyor_index_interval)))
                schedule!(fel, SimCore.CustomUserEvent(e.zone_id, e.element_id, :_index_pulse, t + iv; interval=iv), t + iv)
            else
                if z !== nothing
                    z.index_pulse_active = false
                else
                    SimCore.set_zone_attribute!(world, e.zone_id, "_index_pulse_active", false)
                end
            end
        else
            if z !== nothing
                z.index_pulse_active = false
            else
                SimCore.set_zone_attribute!(world, e.zone_id, "_index_pulse_active", false)
            end
        end
        return nothing
    elseif e.tag === :_sep_release && e.zone_id > 0 && haskey(configs, e.zone_id)
        cfg = z !== nothing ? _get_zone_cfg(world, z, configs, e.zone_id) : configs[e.zone_id]
        sz = _get_separator_state(world, e.zone_id)
        if sz !== nothing && z !== nothing
            sz.release_scheduled = false
            _separator_drain_pending!(world, fel, configs, rng, e.zone_id, z, cfg, sz, t; pipeline=pipeline)
        end
        return nothing
    elseif e.tag === :_outlet_retry && e.zone_id > 0 && haskey(configs, e.zone_id)
        cfg = z !== nothing ? _get_zone_cfg(world, z, configs, e.zone_id) : configs[e.zone_id]
        _release_outlet!(world, fel, configs, e.zone_id, cfg, t, rng)
        return nothing
    elseif e.tag === :_upstream_wake && e.zone_id > 0 && haskey(configs, e.zone_id)
        cfg = z !== nothing ? _get_zone_cfg(world, z, configs, e.zone_id) : configs[e.zone_id]
        _release_upstream!(world, fel, configs, e.zone_id, t)
        _wake_feeder!(world, fel, e.zone_id, cfg, t)
        return nothing
    elseif e.tag === :_feeder_retry && e.zone_id > 0 && haskey(configs, e.zone_id)
        fcfg = z !== nothing ? _get_zone_cfg(world, z, configs, e.zone_id) : configs[e.zone_id]
        held = z !== nothing ? z.feeder_wait : SimCore.get_zone_attribute(world, e.zone_id, "_feeder_wait", nothing)
        if held !== nothing && !isempty(held)
            fzone = z !== nothing ? z : get_zone(world, e.zone_id)
            if fzone.queue_length + fzone.busy_servers < fcfg.capacity && _inlet_clear_delay(world, e.zone_id, fzone, fcfg, t) == 0.0
                dispatch!(world, fel, configs, rng, popfirst!(held), t; pipeline=pipeline, sync_bufs=sync_bufs)
            else
                _wake_feeder!(world, fel, e.zone_id, fzone, fcfg, t)
            end
        end
        return nothing
    end

    if e.callback !== nothing
        zrng = get_zone_rng(world, e.zone_id, rng)
        ctx = SimCore.HookContext(world, 0, e.zone_id, e.element_id, t;
                                  rng=zrng, fel=fel, configs=configs,
                                  event_tag=e.tag, event_payload=e.payload)
        SimCore.with_hook_context(ctx) do _
            Base.invokelatest(e.callback)
        end
        apply_hook_commands!(world, fel, configs, zrng, ctx)
    end

    # Reschedule if recurring (schedule_every!)
    if e.interval > 0.0
        next_t = t + e.interval
        next_ev = SimCore.CustomUserEvent(e.zone_id, e.element_id, e.tag, next_t, e.payload, e.interval, e.callback)
        cev_id = schedule!(fel, next_ev, next_t)
        if e.zone_id > 0
            evs = get!(world.active_user_events, e.zone_id, Set{UInt64}())
            push!(evs, cev_id)
        end
    end
    return nothing
end

@noinline function _dispatch_packed_other!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pe::PackedEvent,
    t::Float64,
    pipeline::Union{Nothing, StatsPipeline},
    sync_bufs::Union{Nothing, HybridSyncBuffers},
)
    k = pe.kind
    res = if k === EV_SETUP_COMPLETE
        ev = SetupComplete(pe.entity_id, Int(pe.zone_id), pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_TRANSFER_OUT
        ev = TransferOut(pe.entity_id, Int(pe.zone_id), pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_RESOURCE_FAILURE
        ev = ResourceFailure(Int(pe.zone_id), Float32(pe.aux_float), pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_SCHEDULED_CHANGE
        sid = pe.sym_id
        zid = Int(pe.zone_id)
        if sid == UInt32(1)
            dispatch!(world, fel, configs, rng, ScheduledChange{:Repair}(zid, pe.time), t; pipeline=pipeline, sync_bufs=sync_bufs)
        elseif sid == UInt32(2)
            dispatch!(world, fel, configs, rng, ScheduledChange{:DetectorTrip}(zid, pe.time), t; pipeline=pipeline, sync_bufs=sync_bufs)
        elseif sid == UInt32(3)
            dispatch!(world, fel, configs, rng, ScheduledChange{:OpenDoor}(zid, pe.time), t; pipeline=pipeline, sync_bufs=sync_bufs)
        elseif sid == UInt32(4)
            dispatch!(world, fel, configs, rng, ScheduledChange{:StartFan}(zid, pe.time), t; pipeline=pipeline, sync_bufs=sync_bufs)
        else
            dispatch!(world, fel, configs, rng, ScheduledChange{event_symbol(sid)}(zid, pe.time), t; pipeline=pipeline, sync_bufs=sync_bufs)
        end
    elseif k === EV_NULL
        nothing
    elseif k === EV_LOADING_START
        ev = LoadingStart(pe.secondary_id, pe.entity_id, Int(pe.zone_id), pe.time, pe.aux_float)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_LOADING_COMPLETE
        ev = LoadingComplete(pe.secondary_id, pe.entity_id, Int(pe.zone_id), pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_UNLOADING_START
        ev = UnloadingStart(pe.secondary_id, pe.entity_id, Int(pe.zone_id), pe.time, pe.aux_float)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_UNLOADING_COMPLETE
        ev = UnloadingComplete(pe.secondary_id, pe.entity_id, Int(pe.zone_id), pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_RESOURCE_GRANTED
        ev = ResourceGrantedEvent(Int(pe.priority), Int(pe.sym_id), pe.entity_id, Int(pe.zone_id), pe.secondary_id, pe.flags, pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_RACK_READY
        ev = RackReadyEvent(Int(pe.zone_id), pe.entity_id, Int(pe.priority), pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_TRANSPORTER_ARRIVE
        ev = TransporterArriveEvent(Int(pe.zone_id), Int(pe.priority), pe.flags, Int(pe.sym_id), pe.entity_id, pe.secondary_id, pe.time)
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_CUSTOM_USER
        ev = if (pe.flags & 0x02) != 0x00
            SimCore._load_ext_event(pe.secondary_id)::CustomUserEvent
        else
            CustomUserEvent(Int(pe.zone_id), "", event_symbol(pe.sym_id), pe.time, nothing, pe.aux_float, nothing)
        end
        dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    else
        ext = SimCore._load_ext_event(pe.secondary_id)
        dispatch!(world, fel, configs, rng, ext, t; pipeline=pipeline, sync_bufs=sync_bufs)
    end
    _refresh_all_fast_flags!(world)
    return res
end

@inline function _dispatch_packed_pos!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pe::PackedEvent,
    t::Float64,
    pipeline::Union{Nothing, StatsPipeline},
    sync_bufs::Union{Nothing, HybridSyncBuffers},
)
    k = pe.kind
    if k === EV_ENTITY_ARRIVAL
        zid = Int(pe.zone_id)
        zone = get_zone(world, zid)
        cfg = _get_zone_cfg(world, zone, configs, zid)
        if world._fast_loop_ready && zone.fast_ready && isempty(zone.pending_arrivals)
            return _dispatch_simple_arrival!(world, fel, configs, rng, zone, cfg,
                                             pe.entity_id, zid, Int(pe.priority), (pe.flags & 0x01) != 0x00, t, pipeline)
        end
        ev = EntityArrival(pe.entity_id, zid, pe.time, Int(pe.priority), (pe.flags & 0x01) != 0x00, pe.reserved)
        res = _dispatch_arrival_slow!(world, fel, configs, rng, zone, cfg, ev, t, pipeline, sync_bufs)
        world._fast_loop_ready = _world_is_simple(world)
        zone.fast_ready = _compute_zone_fast_ready(zone)
        return res
    elseif k === EV_PROCESS_COMPLETE
        zid = Int(pe.zone_id)
        zone = get_zone(world, zid)
        cfg = _get_zone_cfg(world, zone, configs, zid)
        if world._fast_loop_ready && zone.fast_ready && !zone.infeed_held
            if zone.routing_kind == 0x00
                return _dispatch_simple_complete!(world, fel, configs, rng, zone, cfg, pe.entity_id, zid, t, pipeline, sync_bufs)
            elseif zone.routing_kind == 0x01
                dz = get_zone_or_nothing(world, zone.fixed_route_to)
                if dz === nothing ||
                   (!dz.is_conveyor && dz.capacity == typemax(Int) && dz.config_capacity == typemax(Int) &&
                    dz.num_servers == dz.nominal_servers)
                    return _dispatch_simple_complete!(world, fel, configs, rng, zone, cfg, pe.entity_id, zid, t, pipeline, sync_bufs)
                elseif _dest_wait(world, configs, zone.fixed_route_to, t; from_zone_id=zid) == 0.0
                    return _dispatch_simple_complete!(world, fel, configs, rng, zone, cfg, pe.entity_id, zid, t, pipeline, sync_bufs)
                end
            end
        end
        ev = ProcessComplete(pe.entity_id, zid, pe.time)
        res = _dispatch_complete_slow!(world, fel, configs, rng, zone, cfg, ev, t, pipeline, sync_bufs)
        world._fast_loop_ready = _world_is_simple(world)
        zone.fast_ready = _compute_zone_fast_ready(zone)
        return res
    else
        return _dispatch_packed_other!(world, fel, configs, rng, pe, t, pipeline, sync_bufs)
    end
end

"""
    dispatch_packed!(world, fel, configs, rng, pe::PackedEvent, t; pipeline=nothing, sync_bufs=nothing)

Direct tag-switched dispatch from an `isbits` `PackedEvent`, avoiding heap boxing and
dynamic multiple dispatch (`jl_apply_generic`) in `sim_loop!` and `ConservativePDESEngine`.
Custom `SimEvent` subtypes fall back cleanly via `_load_ext_event`.
"""
@inline function dispatch_packed!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pe::PackedEvent,
    t::Float64;
    pipeline::Union{Nothing, StatsPipeline} = nothing,
    sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
)
    k = pe.kind
    if k === EV_ENTITY_ARRIVAL
        ev = EntityArrival(pe.entity_id, Int(pe.zone_id), pe.time, Int(pe.priority), (pe.flags & 0x01) != 0x00, pe.reserved)
        return dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    elseif k === EV_PROCESS_COMPLETE
        ev = ProcessComplete(pe.entity_id, Int(pe.zone_id), pe.time)
        return dispatch!(world, fel, configs, rng, ev, t; pipeline=pipeline, sync_bufs=sync_bufs)
    else
        return _dispatch_packed_other!(world, fel, configs, rng, pe, t, pipeline, sync_bufs)
    end
end

"""
    apply_hook_commands!(world, fel, configs, rng, ctx::HookContext)

Execute structural simulation commands buffered in `ctx.commands` during a hook invocation.
"""
function apply_hook_commands!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    ctx::SimCore.HookContext
)
    t = ctx.t
    # 1. Priority override on current item
    if ctx.priority_override !== nothing && ctx.entity_id > 0
        new_p = ctx.priority_override
        ag = get_des_agent(world, ctx.entity_id)
        if ag !== nothing
            world.des_agents[ctx.entity_id] = DESAgent(ag.arrival_time, ag.current_zone, new_p, ag.service_start_time)
            if haskey(world.zone_states, ag.current_zone) && haskey(configs, ag.current_zone)
                _sort_queue_by_discipline!(world, world.zone_states[ag.current_zone], configs[ag.current_zone])
            end
        end
    end

    # 2. Route override on current item
    if ctx.route_override !== nothing && ctx.entity_id > 0
        if ctx.route_override === :exit
            world.entity_route_overrides[ctx.entity_id] = -1
        elseif ctx.route_override isa Integer && ctx.route_override > 0
            world.entity_route_overrides[ctx.entity_id] = Int(ctx.route_override)
        end
    end

    isempty(ctx.commands) && return nothing

    for cmd in ctx.commands
        op = cmd.op
        if op == SimCore.OP_SET_SERVICE_TIME || op == SimCore.OP_ADD_SETUP_TIME
            # If the entity already started service at time t, reschedule its ProcessComplete event!
            uid = UInt64(max(0, cmd.target_id))
            zid = Int(cmd.int_arg)
            if uid > 0 && zid > 0 && haskey(configs, zid)
                # Cancel any existing ProcessComplete for (uid, zid) in FEL
                for (cev, _) in fel.queue
                    if cev.packed.kind === EV_PROCESS_COMPLETE && cev.packed.entity_id == uid && Int(cev.packed.zone_id) == zid
                        cancel!(fel, cev.id)
                    end
                end
                st = _compute_service_duration!(world, rng, zid, uid, configs[zid])
                cev_id = schedule!(fel, ProcessComplete(uid, zid, t + st), t + st)
                if haskey(world.entity_kinematics, uid)
                    world.entity_kinematics[uid].exit_event_id = cev_id
                end
            end

        elseif op == SimCore.OP_START_SERVICE
            uid = UInt64(max(0, cmd.target_id))
            zid = Int(cmd.int_arg)
            dur = max(0.0001, cmd.float_arg)
            if uid > 0 && zid > 0 && haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                qidx = findfirst(==(uid), zs.queue)
                if qidx !== nothing
                    deleteat!(zs.queue, qidx)
                    zs.queue_length = length(zs.queue)
                end
                zs.busy_servers += 1
                ag = get_des_agent(world, uid)
                arr_t = ag !== nothing ? ag.arrival_time : t
                prio  = ag !== nothing ? ag.priority : 0
                world.des_agents[uid] = DESAgent(arr_t, zid, prio, t)
                cev_id = schedule!(fel, ProcessComplete(uid, zid, t + dur), t + dur)
                push!(zs.in_service, (uid, t + dur, cev_id))
            end

        elseif op == SimCore.OP_COMPLETE_SERVICE
            uid = UInt64(max(0, cmd.target_id))
            zid = Int(cmd.int_arg)
            if uid > 0 && zid > 0
                for (cev, _) in fel.queue
                    if cev.packed.kind === EV_PROCESS_COMPLETE && cev.packed.entity_id == uid && Int(cev.packed.zone_id) == zid
                        cancel!(fel, cev.id)
                    end
                end
                schedule!(fel, ProcessComplete(uid, zid, t), t)
            end

        elseif op == SimCore.OP_SCHEDULE_EVENT
            zid = Int(cmd.target_id)
            delay = max(0.0, cmd.float_arg)
            interval = max(0.0, cmd.float_arg2)
            payload, cb = cmd.any_arg isa Tuple ? cmd.any_arg : (cmd.any_arg, nothing)
            ev = SimCore.CustomUserEvent(zid, cmd.str_arg, cmd.sym_arg, t + delay, payload, interval, cb)
            cev_id = schedule!(fel, ev, t + delay)
            if zid > 0
                evs = get!(world.active_user_events, zid, Set{UInt64}())
                push!(evs, cev_id)
            end

        elseif op == SimCore.OP_CANCEL_EVENT
            cancel!(fel, UInt64(max(0, cmd.target_id)))

        elseif op == SimCore.OP_FORWARD_ENTITY
            uid = UInt64(max(0, cmd.target_id))
            dest_z = Int(cmd.int_arg)
            delay = max(0.0, cmd.float_arg)
            zid = ctx.zone_id
            if haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                qidx = findfirst(==(uid), zs.queue)
                if qidx !== nothing
                    deleteat!(zs.queue, qidx)
                    zs.queue_length = length(zs.queue)
                else
                    zs.busy_servers = max(0, zs.busy_servers - 1)
                end
            end
            ag = get_des_agent(world, uid)
            prio = ag !== nothing ? ag.priority : 0
            if dest_z > 0 && haskey(configs, dest_z)
                world.des_agents[uid] = DESAgent(t + delay, dest_z, prio, Inf)
                schedule!(fel, EntityArrival(uid, dest_z, t + delay, prio, false), t + delay)
            else
                _record_system_exit!(world, uid, ag !== nothing ? ag.arrival_time : t, t)
            end

        elseif op == SimCore.OP_SET_CONVEYOR_MODE
            zid = Int(cmd.target_id)
            if zid > 0 && haskey(configs, zid)
                if cmd.sym_arg === :accumulating
                    _recompute_accumulating_conveyor!(world, fel, configs, zid, configs[zid], t)
                end
            end

        elseif op == SimCore.OP_SET_SPEED
            if cmd.int_arg == 1
                # Conveyor speed updated -> reschedule exit events for items on conveyor
                zid = Int(cmd.target_id)
                new_spd = cmd.float_arg
                cmode = SimCore.get_zone_attribute(world, zid, "_conveyor_mode", :free_flow)
                if cmode === :accumulating && haskey(configs, zid)
                    _recompute_accumulating_conveyor!(world, fel, configs, zid, configs[zid], t)
                else
                    for (uid, k) in world.entity_kinematics
                        if k.zone_id == zid
                            if k.exit_event_id != 0
                                cancel!(fel, k.exit_event_id)
                                k.exit_event_id = UInt64(0)
                            end
                            if new_spd > 0.0
                                rem = max(0.0, k.path_length - k.base_distance)
                                dt = rem / new_spd
                                k.exit_event_id = schedule!(fel, ProcessComplete(uid, zid, t + dt), t + dt)
                            end
                        end
                    end
                end
            else
                uid = UInt64(max(0, cmd.target_id))
                new_spd = cmd.float_arg
                k = get(world.entity_kinematics, uid, nothing)
                if k !== nothing
                    if k.exit_event_id != 0
                        cancel!(fel, k.exit_event_id)
                        k.exit_event_id = UInt64(0)
                    end
                    if new_spd > 0.0
                        rem = max(0.0, k.path_length - k.base_distance)
                        dt = rem / new_spd
                        k.exit_event_id = schedule!(fel, ProcessComplete(uid, k.zone_id, t + dt), t + dt)
                    end
                end
            end

        elseif op == SimCore.OP_STEP_DISTANCE
            zid = Int(cmd.target_id)
            for (uid, k) in collect(world.entity_kinematics)
                if k.zone_id == zid && k.base_distance >= k.path_length - 1e-6
                    if k.exit_event_id == 0
                        k.exit_event_id = schedule!(fel, ProcessComplete(uid, zid, t), t)
                    end
                end
            end

        elseif op == SimCore.OP_SPAWN_TO_PORT || op == SimCore.OP_CLONE_ENTITY
            uid = UInt64(max(0, cmd.target_id))
            dest_z = Int(cmd.int_arg)
            prio = Int(SimCore.get_entity_attribute(world, uid, "priority", 0))
            if dest_z > 0 && haskey(configs, dest_z)
                schedule!(fel, EntityArrival(uid, dest_z, t, prio, false), t)
            end

        elseif op == SimCore.OP_DESTROY_ENTITY
            uid = UInt64(max(0, cmd.target_id))
            zid = Int(cmd.int_arg)
            if haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                qidx = findfirst(==(uid), zs.queue)
                if qidx !== nothing
                    deleteat!(zs.queue, qidx)
                    zs.queue_length = length(zs.queue)
                end
            end
            for (cev, _) in fel.queue
                if (cev.packed.kind === EV_PROCESS_COMPLETE || cev.packed.kind === EV_ENTITY_ARRIVAL) && cev.packed.entity_id == uid
                    cancel!(fel, cev.id)
                end
            end
            remove_des_agent!(world, uid)

        elseif op == SimCore.OP_TRIGGER_FAILURE
            zid = Int(cmd.target_id)
            rep_dur = max(0.001, cmd.float_arg)
            if zid > 0 && haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                zcfg = _get_zone_cfg(world, zs, configs, zid)
                _update_time_averages!(world, zs, zid, t)
                !zs.is_conveyor && _failure_clock_exit_working!(world, fel, zid, zs, zcfg, t)
                if zs.busy_servers >= zs.num_servers && zs.busy_servers > 0
                    if !isempty(zs.in_service)
                        eid, finish_t, ev_id = pop!(zs.in_service)
                        cancel!(fel, ev_id)
                        push!(zs.preempted, (eid, max(0.0, finish_t - t)))
                    elseif !isempty(zs.in_setup)
                        eid, finish_t, ev_id = pop!(zs.in_setup)
                        cancel!(fel, ev_id)
                        srt = _get_setup_runtime(world)
                        fam = pop!(srt.pending_families, (zid, eid), zs.last_setup_family)
                        push!(zs.preempted_setup, (eid, max(0.0, finish_t - t), fam))
                    end
                    zs.busy_servers = max(0, zs.busy_servers - 1)
                end
                zs.failed_servers += 1
                zs.num_servers = max(0, zs.num_servers - 1)
                schedule!(fel, ScheduledChange{:Repair}(zid, t + rep_dur), t + rep_dur)
            end

        elseif op == SimCore.OP_TRIGGER_REPAIR
            zid = Int(cmd.target_id)
            if zid > 0 && haskey(world.zone_states, zid)
                schedule!(fel, ScheduledChange{:Repair}(zid, t), t)
            end

        elseif op == SimCore.OP_FLUSH_QUEUE
            zid = Int(cmd.target_id)
            dest_z = Int(cmd.int_arg)
            if zid > 0 && haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                flushed = copy(zs.queue)
                empty!(zs.queue)
                zs.queue_length = 0
                for uid in flushed
                    ag = get_des_agent(world, uid)
                    prio = ag !== nothing ? ag.priority : 0
                    if dest_z > 0 && haskey(configs, dest_z)
                        world.des_agents[uid] = DESAgent(t, dest_z, prio, Inf)
                        schedule!(fel, EntityArrival(uid, dest_z, t, prio, false), t)
                    else
                        _record_system_exit!(world, uid, ag !== nothing ? ag.arrival_time : t, t)
                    end
                end
            end

        elseif op == SimCore.OP_LOAD_ITEM
            cid = UInt64(max(0, cmd.target_id))
            iid = UInt64(max(0, cmd.int_arg))
            zid = Int(cmd.float_arg2)
            dur = max(0.0, cmd.float_arg)
            schedule!(fel, SimCore.LoadingStart(cid, iid, zid, t, dur), t)

        elseif op == SimCore.OP_UNLOAD_ITEM
            cid = UInt64(max(0, cmd.target_id))
            iid = UInt64(max(0, cmd.int_arg))
            zid = Int(cmd.float_arg2)
            dur = max(0.0, cmd.float_arg)
            schedule!(fel, SimCore.UnloadingStart(cid, iid, zid, t, dur), t)

        elseif op == SimCore.OP_DIVERT_ITEM
            iid = UInt64(max(0, cmd.target_id))
            dest_z = Int(cmd.int_arg)
            world.entity_route_overrides[iid] = dest_z

        elseif op == SimCore.OP_PAUSE_CONVEYOR
            zid = Int(cmd.target_id)
            pause_zone!(world, zid, t)

        elseif op == SimCore.OP_RESUME_CONVEYOR
            zid = Int(cmd.target_id)
            if zid > 0 && haskey(configs, zid)
                resume_zone!(world, fel, configs, zid, t)
            end

        elseif op in (SimCore.OP_SET_FIRE_HRR, SimCore.OP_EXTINGUISH_FIRE,
                      SimCore.OP_SET_VENT_FLOW, SimCore.OP_OPEN_VENT,
                      SimCore.OP_CLOSE_VENT, SimCore.OP_ACTIVATE_SUPPRESSION,
                      SimCore.OP_UNLATCH_GATE, SimCore.OP_LATCH_GATE)
            tid = Int(cmd.target_id)
            pd = world.port_directory
            h1 = SimCore.EntityHandle(Int32(tid), UInt8(1))
            target_sym = if !isempty(cmd.str_arg)
                Symbol(cmd.str_arg)
            elseif haskey(pd.handle_to_name, h1)
                Symbol(pd.handle_to_name[h1])
            elseif haskey(pd.zone_to_handle, tid) && haskey(pd.handle_to_name, pd.zone_to_handle[tid])
                Symbol(pd.handle_to_name[pd.zone_to_handle[tid]])
            else
                h3 = SimCore.EntityHandle(Int32(tid), UInt8(3))
                haskey(pd.handle_to_name, h3) ? Symbol(pd.handle_to_name[h3]) : Symbol("entity_", tid)
            end
            push!(world.fluid_commands, SimCore.FluidCommand(op, target_sym, tid, cmd.float_arg, t))

        elseif op == SimCore.OP_HOLD_ENTITY
            uid = UInt64(max(0, cmd.target_id))
            zid = Int(cmd.int_arg)
            if uid > 0
                for (cev, _) in fel.queue
                    if (cev.packed.kind === EV_PROCESS_COMPLETE || cev.packed.kind === EV_ENTITY_ARRIVAL) && cev.packed.entity_id == uid
                        cancel!(fel, cev.id)
                    end
                end
                if zid <= 0
                    ag = get_des_agent(world, uid)
                    ag !== nothing && (zid = ag.current_zone)
                end
                if zid > 0 && haskey(world.zone_states, zid)
                    zs = world.zone_states[zid]
                    qidx = findfirst(==(uid), zs.queue)
                    if qidx !== nothing
                        deleteat!(zs.queue, qidx)
                        zs.queue_length = length(zs.queue)
                    elseif _remove_in_service!(zs, uid)
                        zs.busy_servers = max(0, zs.busy_servers - 1)
                    else
                        ag = get_des_agent(world, uid)
                        if ag !== nothing && ag.current_zone == zid && ag.service_start_time < Inf && zs.busy_servers > 0
                            zs.busy_servers = max(0, zs.busy_servers - 1)
                        end
                    end
                end
                k = get(world.entity_kinematics, uid, nothing)
                if k !== nothing
                    k.base_distance = SimCore.kinematics_distance(k, t)
                    k.last_update_time = t
                    k.current_speed = 0.0
                    k.exit_event_id = UInt64(0)
                end
                world.held_entities[uid] = zid
            end

        elseif op == SimCore.OP_RELEASE_ENTITY
            uid = UInt64(max(0, cmd.target_id))
            dest_z = Int(cmd.int_arg)
            prev_z = pop!(world.held_entities, uid, ctx.zone_id)
            if uid > 0
                ag = get_des_agent(world, uid)
                prio = ag !== nothing ? ag.priority : 0
                if dest_z > 0 && haskey(configs, dest_z)
                    !isempty(world.entity_kinematics) && delete!(world.entity_kinematics, uid)
                    world.des_agents[uid] = DESAgent(t, dest_z, prio, Inf)
                    schedule!(fel, EntityArrival(uid, dest_z, t, prio, false), t)
                else
                    resume_z = prev_z > 0 ? prev_z : (ag !== nothing ? ag.current_zone : ctx.zone_id)
                    if resume_z > 0 && haskey(world.zone_states, resume_z)
                        world.zone_states[resume_z].busy_servers += 1
                    end
                    k = get(world.entity_kinematics, uid, nothing)
                    if k !== nothing && k.nominal_speed > 0.0
                        k.last_update_time = t
                        k.current_speed = k.nominal_speed
                        rem = max(0.0, k.path_length - k.base_distance)
                        dt_rem = rem / k.nominal_speed
                        t_done = t + dt_rem
                        cev_id = schedule_packed!(
                            fel,
                            PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(resume_z), Int32(0), UInt32(0), uid, UInt64(0), t_done, 0.0),
                            t_done,
                        )
                        k.exit_event_id = cev_id
                        if resume_z > 0 && haskey(world.zone_states, resume_z)
                            push!(world.zone_states[resume_z].in_service, (uid, t_done, cev_id))
                        end
                    elseif resume_z > 0 && haskey(configs, resume_z)
                        cev_id = schedule_packed!(
                            fel,
                            PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(resume_z), Int32(0), UInt32(0), uid, UInt64(0), t, 0.0),
                            t,
                        )
                        if resume_z > 0 && haskey(world.zone_states, resume_z)
                            push!(world.zone_states[resume_z].in_service, (uid, t, cev_id))
                        end
                    end
                end
            end

        elseif op == SimCore.OP_PREEMPT_SERVER
            zid = Int(cmd.target_id)
            if zid > 0 && haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                if !isempty(zs.in_service)
                    best_idx = length(zs.in_service)
                    best_prio = typemax(Int)
                    for idx in length(zs.in_service):-1:1
                        cand_uid = zs.in_service[idx][1]
                        cand_ag = get_des_agent(world, cand_uid)
                        cand_p = cand_ag !== nothing ? cand_ag.priority : 0
                        if cand_p < best_prio
                            best_prio = cand_p
                            best_idx = idx
                        end
                    end
                    eid, finish_t, ev_id = zs.in_service[best_idx]
                    deleteat!(zs.in_service, best_idx)
                    ev_id != 0 && cancel!(fel, ev_id)
                    push!(zs.preempted, (eid, max(0.0, finish_t - t)))
                    zs.busy_servers = max(0, zs.busy_servers - 1)
                end
            end

        elseif op == SimCore.OP_SET_DISTANCE
            uid = UInt64(max(0, cmd.target_id))
            k = get(world.entity_kinematics, uid, nothing)
            if k !== nothing
                if k.exit_event_id != 0
                    cancel!(fel, k.exit_event_id)
                    k.exit_event_id = UInt64(0)
                end
                k.base_distance = clamp(cmd.float_arg, 0.0, k.path_length)
                k.last_update_time = t
                cmode = SimCore.get_zone_attribute(world, k.zone_id, "_conveyor_mode", :free_flow)
                if cmode === :accumulating && haskey(configs, k.zone_id)
                    _recompute_accumulating_conveyor!(world, fel, configs, k.zone_id, configs[k.zone_id], t)
                elseif k.current_speed > 0.0
                    rem = max(0.0, k.path_length - k.base_distance)
                    dt_rem = rem / k.current_speed
                    t_done = t + dt_rem
                    k.exit_event_id = schedule_packed!(
                        fel,
                        PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(k.zone_id), Int32(0), UInt32(0), uid, UInt64(0), t_done, 0.0),
                        t_done,
                    )
                end
            end

        elseif op == SimCore.OP_SEIZE_CAPACITY
            zid = Int(cmd.target_id)
            units = max(1, Int(cmd.int_arg))
            if zid > 0 && haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                if zs.busy_servers + units <= zs.num_servers
                    zs.busy_servers += units
                end
            end

        elseif op == SimCore.OP_RELEASE_CAPACITY
            zid = Int(cmd.target_id)
            units = max(1, Int(cmd.int_arg))
            if zid > 0 && haskey(world.zone_states, zid)
                zs = world.zone_states[zid]
                zs.busy_servers = max(0, zs.busy_servers - units)
                if haskey(configs, zid)
                    cfg = _get_zone_cfg(world, zs, configs, zid)
                    _update_time_averages!(world, zs, zid, t)
                    while zs.busy_servers < zs.num_servers
                        if !isempty(zs.preempted)
                            next_id, rem_t = popfirst!(zs.preempted)
                            zs.busy_servers += 1
                            next_agent = get_des_agent(world, next_id)
                            if next_agent !== nothing
                                world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                                      next_agent.current_zone,
                                                                      next_agent.priority, t)
                            end
                            t_done = t + max(0.0, rem_t)
                            cev_id = schedule_packed!(
                                fel,
                                PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zid), Int32(0), UInt32(0), next_id, UInt64(0), t_done, 0.0),
                                t_done,
                            )
                            push!(zs.in_service, (next_id, t_done, cev_id))
                        elseif zs.queue_length > 0
                            zs.queue_length -= 1
                            zs.busy_servers += 1
                            next_id = _dequeue_next_entity!(world, zs, cfg)
                            next_agent = get_des_agent(world, next_id)
                            if next_agent !== nothing
                                world.des_agents[next_id] = DESAgent(next_agent.arrival_time,
                                                                      next_agent.current_zone,
                                                                      next_agent.priority, t)
                            end
                            st = _compute_service_duration!(world, zs, rng, zid, next_id, cfg)
                            t_done = t + st
                            cev_id = schedule_packed!(
                                fel,
                                PackedEvent(EV_PROCESS_COMPLETE, 0x00, 0x0000, Int32(zid), Int32(0), UInt32(0), next_id, UInt64(0), t_done, 0.0),
                                t_done,
                            )
                            push!(zs.in_service, (next_id, t_done, cev_id))
                        else
                            break
                        end
                    end
                    if zs.busy_servers < zs.num_servers && !isempty(world.port_directory.wires)
                        _try_pull_from_upstream_queues!(world, fel, configs, rng, zid, zs, cfg, t)
                    end
                    if world.has_conveyor_zones || world.total_parked_count > 0 || !isempty(world.entity_kinematics)
                        _release_upstream!(world, fel, configs, zid, t)
                    end
                end
            end

        elseif op == SimCore.OP_SET_PROCESS_MODE
            zid = Int(cmd.target_id)
            if zid > 0
                SimCore.set_zone_attribute!(world, zid, "_process_mode", cmd.sym_arg)
                zs = get_zone_or_nothing(world, zid)
                zs !== nothing && (zs.process_mode = cmd.sym_arg)
            end

        elseif op == SimCore.OP_CANCEL_ALL_EVENTS
            zid = Int(cmd.target_id)
            evs = get(world.active_user_events, zid, nothing)
            if evs !== nothing
                for eid in evs
                    cancel!(fel, eid)
                end
                empty!(evs)
            end

        elseif op == SimCore.OP_NONE
            # Deliberate no-op

        elseif op == SimCore.OP_ROUTE_TO_ZONE || op == SimCore.OP_ROUTE_TO_PORT || op == SimCore.OP_EXIT_SYSTEM
            uid = cmd.target_id > 0 ? UInt64(cmd.target_id) : ctx.entity_id
            if uid > 0
                if op == SimCore.OP_EXIT_SYSTEM
                    world.entity_route_overrides[uid] = -1
                elseif cmd.int_arg > 0
                    world.entity_route_overrides[uid] = Int(cmd.int_arg)
                end
            end

        elseif op in (SimCore.OP_SET_AGENT_GOAL, SimCore.OP_SET_AGENT_SPEED,
                      SimCore.OP_TRIGGER_EVACUATION, SimCore.OP_RELEASE_FROM_QUEUE,
                      SimCore.OP_SET_FLOW_OVERRIDE, SimCore.OP_TRIGGER_BOUNDARY_EVENT,
                      SimCore.OP_SET_AGENT_FLAG, SimCore.OP_SET_AGENT_TRAIT)
            push!(world.crowd_commands, cmd)

        elseif op in (SimCore.OP_SHOW_AGENT_BUBBLE, SimCore.OP_SHOW_AGENT_PATH,
                      SimCore.OP_SET_FLUID_COLORMAP, SimCore.OP_SET_SMOKE_OPACITY,
                      SimCore.OP_TOGGLE_FLUID_SLICE, SimCore.OP_FLASH_ALARM_BEACON,
                      SimCore.OP_FOCUS_CAMERA_ON, SimCore.OP_SET_HUD_BANNER,
                      SimCore.OP_SIGNAL_PULSE)
            push!(world.visual_fx_commands, cmd)

        else
            push!(world.hook_errors, Dict{String, Any}(
                "source" => "dispatch",
                "op" => string(op),
                "element_id" => ctx.element_id,
                "t" => t,
                "message" => "Unsupported HookOpCode: $(op)",
            ))
        end
    end
    empty!(ctx.commands)
    return nothing
end

"""
    pause_zone!(world::SimWorld, zid::Int, t::Float64)

Pause a conveyor or processing zone at time `t`, freezing active kinematics.
"""
function pause_zone!(world::SimWorld, zid::Int, t::Float64)
    zs = get_zone_or_nothing(world, zid)
    zs === nothing && return nothing
    zs.is_paused && return nothing
    _update_time_averages!(world, zs, zid, t)
    zs.is_paused = true
    zs.paused_at = t
    for (_, k) in world.entity_kinematics
        if k.zone_id == zid
            k.base_distance = kinematics_distance(k, t)
            k.last_update_time = t
            k.current_speed = 0.0
        end
    end
    return nothing
end

"""
    resume_zone!(world::SimWorld, fel::FutureEventList, configs::Dict{Int,ZoneConfig}, zid::Int, t::Float64)

Resume a paused conveyor or processing zone at time `t`, rescheduling remaining travel times.
"""
function resume_zone!(world::SimWorld, fel::FutureEventList, configs::Dict{Int,ZoneConfig}, zid::Int, t::Float64)
    zs = get_zone_or_nothing(world, zid)
    zs === nothing && return nothing
    zs.is_paused || return nothing
    _update_time_averages!(world, zs, zid, t)
    zs.is_paused = false
    zs.paused_at = -1.0
    for (uid, k) in world.entity_kinematics
        if k.zone_id == zid
            if k.exit_event_id != UInt64(0)
                cancel!(fel, k.exit_event_id)
                k.exit_event_id = UInt64(0)
            end
            spd = k.nominal_speed > 0.0 ? k.nominal_speed : zs.nominal_speed
            k.current_speed = spd
            k.last_update_time = t
            rem = max(0.0, k.path_length - k.base_distance)
            dt = spd > 0.0 ? rem / spd : 0.0
            k.exit_event_id = schedule!(fel, ProcessComplete(uid, zid, t + dt), t + dt)
        end
    end
    if haskey(configs, zid)
        zs.is_conveyor && _wake_feeder!(world, fel, zid, zs, configs[zid], t)
        _release_upstream!(world, fel, configs, zid, t)
    end
    return nothing
end

