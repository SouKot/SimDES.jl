"""
    ers_engine.jl — `ErsDESEngine`: run SimDES zone networks on the InControl ERS engine.

Phase 1B of the ERS + Godot + SimFluid proof-of-concept. `ErsDESEngine <: AbstractDESEngine`
takes the same inputs as `ConservativePDESEngine` (a `SimWorld`, the `ZoneConfig`s and a
partition of zones into submodels) and builds an ERS model:

- one ERS `Simulator` per submodel partition,
- an ERS dependency and a promise (minimum transit delay) for every partition pair linked
  by a routing edge,
- one ERS entity per job, carrying an `ErsJob` data component,
- station logic (external arrivals, FIFO queue, multi-server service, routing) as Julia
  handlers for ERS local events; jobs crossing a partition boundary move with a two-phase
  ERS sync event (`SendEntityTo` / `ReceiveEntityFrom`).

`step_des_engine_until!` advances the ERS container to `t_target` and copies queue
lengths, servers, jobs in the system and `SimStats` back into the `SimWorld`, so the
GodotBridge snapshot/delta builders and the hybrid runtime work unchanged.

# Supported subset (checked at construction; anything else throws `ArgumentError`)
- arrivals: `NoArrival`, `PoissonArrival`, `NHPPArrival`, or any arrival process with a
  `sampler(rng)` field returning inter-arrival times (GodotBridge `CustomArrivalProcess`),
- service: any `ServiceDist`, sampled from a per-zone `Xoshiro` stream,
- `FIFO` queues, `num_servers >= 1`, routing `ExitSystem`, `FixedRoute`, `ProbRoute`,
- finite `capacity` (loss) only on zones that receive no routed flow,
- transit delays from `set_wire_delay!` or the destination's `lookahead`; every edge that
  crosses a partition needs a delay of at least one tick.
Not supported yet: conveyors, fork-join, failures, priority/LIFO/EDD/SPT/custom
disciplines, custom process modes, dynamic/shortest-queue/round-robin routing, zone hooks,
`StatsPipeline` and hybrid sync buffers.

# Time semantics
ERS uses integer ticks (`precision` per second, default 1 µs). An ERS update runs events
strictly before its end time, while SimDES runs events at `t ≤ t_target`; the engine
keeps the ERS clock one tick past `t_target` so the two agree.
"""

"""
    ErsJob

ERS data component attached to every job entity.
"""
struct ErsJob
    uid             :: UInt64
    entry_t         :: Float64   # system entry time [s]
    zone_arrival_t  :: Float64   # arrival time at the current zone [s]
    service_start_t :: Float64   # service start at the current zone, Inf while queued [s]
    zone            :: Int32
    priority        :: Int32
end

mutable struct ErsConvItem
    ent       :: UInt64   # ERS entity handle
    uid       :: UInt64   # stable HERMES job uid
    base_dist :: Float64  # distance along belt [m] at `ref_t`
    ref_t     :: Float64  # timestamp of last kinematic update [s]
    speed     :: Float64  # current speed [m/s] (0.0 when stopped/accumulated)
    dest      :: Int      # resolved destination zone (0 = unresolved, -1 = exit system)
end

mutable struct ErsZoneRuntime
    id               :: Int
    cfg              :: ZoneConfig
    part             :: Int                 # owning partition index
    num_servers      :: Int
    capacity         :: Int
    busy             :: Int
    queue            :: Vector{UInt64}      # ERS entity ids, FIFO from `qhead`
    qhead            :: Int
    in_service       :: Vector{UInt64}      # ERS entity ids being served
    parked_out       :: Vector{Tuple{UInt64, Int}}  # finished entities held waiting for downstream inlet
    last_t           :: Float64
    rng              :: Xoshiro
    seq              :: UInt64              # job id sequence for jobs created here
    stats            :: SimStats            # per-zone statistics (world.zone_stats[id])
    dests            :: Vector{Int}         # possible destinations (for transit lookup)
    routing_override :: Union{Nothing, RoutingPolicy} # dynamic Phase 1C route override
    upstream_feeders :: Vector{Int}         # intra-partition upstream zones feeding this zone
    # Conveyor state (used when `is_conveyor == true`)
    is_conveyor      :: Bool
    conveyor_mode    :: Symbol              # :free_flow or :accumulating
    path_length      :: Float64
    nominal_speed    :: Float64
    pitch            :: Float64             # minimum center-to-center spacing [m] (product + gap)
    min_headway      :: Float64             # minimum inlet time spacing [s] = pitch / nominal_speed
    last_inlet_t     :: Float64
    belt_items       :: Vector{ErsConvItem} # ordered front-to-back (1 = closest to outlet)
    inlet_queue      :: Vector{Tuple{UInt64, Bool}} # (ent, first_entry) waiting in transfer chute for inlet
    belt_epoch       :: UInt64
    belt_event_key   :: UInt64
end

mutable struct ErsPartition
    index     :: Int
    sim       :: ERS.Simulator
    sim_id    :: Int32
    sm        :: Ptr{Cvoid}
    zone_ids  :: Vector{Int}
    sys_stats :: SimStats             # contribution to world.stats
    exit_stats:: SimStats             # contribution to world.zone_stats[0]
    events    :: Int64
end

mutable struct ErsDESEngine <: AbstractDESEngine
    container      :: ERS.ModelContainer
    precision      :: UInt64
    t0             :: Float64                           # world time at ERS tick 0
    partitions     :: Vector{ErsPartition}
    zones          :: Dict{Int, ErsZoneRuntime}
    zone_to_part   :: Dict{Int, Int}
    part_of_sm     :: Dict{Ptr{Cvoid}, Int}
    transit        :: Dict{Tuple{Int, Int}, UInt64}    # (from, to) => ticks
    promises       :: Dict{Tuple{Int, Int}, UInt64}    # (part_a, part_b) => ticks
    h_gen          :: UInt64
    h_done         :: UInt64
    h_arrive       :: UInt64
    h_send         :: UInt64
    h_recv         :: UInt64
    h_belt         :: UInt64
    total_events   :: Int64
    track_system   :: Bool                              # world.zone_stats[0] exists
    pipeline_warned:: Bool
end

const _ERS_UNLIMITED = typemax(Int)

# ── Validation ───────────────────────────────────────────────────────────────

function _ers_routing_dests(r::RoutingPolicy)::Vector{Int}
    r isa ExitSystem && return Int[]
    r isa FixedRoute && return [r.to]
    r isa ProbRoute  && return Int[d for (d, _) in r.choices if d !== nothing]
    throw(ArgumentError("ErsDESEngine does not support routing $(typeof(r)) yet"))
end

function _ers_arrival_supported(a)::Bool
    return a isa NoArrival || a isa PoissonArrival || a isa NHPPArrival || hasproperty(a, :sampler)
end

function _validate_for_ers(world::SimWorld, configs::Dict{Int, ZoneConfig})
    problems = String[]
    problem_zones = Int[]
    for zid in sort!(collect(keys(configs)))
        cfg = configs[zid]
        function p(msg)
            push!(problems, "zone $zid: $msg")
            push!(problem_zones, zid)
        end
        cfg.num_servers >= 1 || p("num_servers must be >= 1")
        _ers_arrival_supported(cfg.arrival) || p("arrival process $(typeof(cfg.arrival)) not supported")
        cfg.routing isa Union{ExitSystem, FixedRoute, ProbRoute} || p("routing $(typeof(cfg.routing)) not supported")
        cfg.queue_discipline == FIFO || p("queue discipline $(cfg.queue_discipline) not supported (FIFO only)")
        cfg.custom_discipline === nothing || p("custom queue comparator not supported")
        cfg.failures isa NoFailure || p("machine failures not supported")
        cfg.fork_join === nothing || p("fork-join not supported")
        cfg.process_mode === :standard || p("process_mode :$(cfg.process_mode) not supported")
        cfg.intake_mode === :slot_order || p("intake_mode :$(cfg.intake_mode) not supported")
        (cfg.conveyor_mode === :free_flow || cfg.conveyor_mode === :accumulating) ||
            p("conveyor mode :$(cfg.conveyor_mode) not supported (supported: :free_flow, :accumulating)")
        for d in (cfg.routing isa Union{FixedRoute, ProbRoute} ? _ers_routing_dests(cfg.routing) : Int[])
            haskey(configs, d) || p("routes to unknown zone $d")
        end
    end
    if !isempty(problems)
        for (i, msg) in enumerate(problems)
            ERS.record_ers_log!(:error, "Validation failed — $msg"; source = :ers_validator, sim_time = world.time, zone_id = problem_zones[i])
        end
        throw(ArgumentError("ErsDESEngine cannot run this model:\n  " * join(problems, "\n  ")))
    end
    return nothing
end

@inline function _ers_wire_delay(world::SimWorld, configs::Dict{Int, ZoneConfig}, u::Int, v::Int)::Float64
    d = get_wire_delay(world, u, v)
    (d == 0.0 && haskey(configs, v)) && (d = max(0.0, configs[v].lookahead))
    return d
end

# ── Construction ─────────────────────────────────────────────────────────────

"""
    ErsDESEngine(world, configs, submodel_zones = [all zones];
                 initial_fel = nothing, precision = 1_000_000, seed = world.master_seed,
                 max_workers = nothing) -> ErsDESEngine

Build an ERS model for the zone network. `submodel_zones` partitions the zones into ERS
simulators (e.g. `PDESPartitionPlan.submodel_zones` from the GodotBridge compiler).
Initializes ERS on first use (`max_workers` = hardware planner's DES thread budget).

`initial_fel` may hold the pre-scheduled external `EntityArrival`s of zones with an
arrival process (as created by the compilers); zones without one get their first
arrival sampled here. Other pre-scheduled event types are rejected.
"""
function ErsDESEngine(
    world::SimWorld,
    configs::Dict{Int, ZoneConfig},
    submodel_zones::Vector{Vector{Int}} = [sort!(collect(keys(configs)))];
    initial_fel::Union{Nothing, FutureEventList} = nothing,
    precision::Integer = 1_000_000,
    seed::Integer = world.master_seed,
    max_workers::Union{Nothing, Integer} = nothing,
)
    _validate_for_ers(world, configs)

    # Partition consistency
    zone_to_part = Dict{Int, Int}()
    for (k, zids) in enumerate(submodel_zones), z in zids
        haskey(configs, z) || throw(ArgumentError("partition $k lists unknown zone $z"))
        haskey(zone_to_part, z) && throw(ArgumentError("zone $z appears in more than one partition"))
        zone_to_part[z] = k
    end
    missing_z = setdiff(keys(configs), keys(zone_to_part))
    isempty(missing_z) || throw(ArgumentError("zones $(sort!(collect(missing_z))) are not in any partition"))

    ERS.is_initialized() || ERS.initialize!(; max_workers = max_workers)
    ERS.register_component!(ErsJob; name = "hermes_ers_job")

    P = UInt64(precision)
    mc = ERS.create_container(; precision = P, seed = seed)

    # Transit delays (ticks) on every routing edge; promises between partitions
    transit = Dict{Tuple{Int, Int}, UInt64}()
    promises = Dict{Tuple{Int, Int}, UInt64}()
    for (u, cfg) in configs, v in _ers_routing_dests(cfg.routing)
        t = ERS.to_ticks(_ers_wire_delay(world, configs, u, v), P)
        transit[(u, v)] = t
        pu, pv = zone_to_part[u], zone_to_part[v]
        if pu != pv
            t == 0 && throw(ArgumentError(
                "edge $u -> $v crosses partitions $pu -> $pv with zero transit delay; " *
                "merge the zones into one partition or give the edge a positive wire delay"))
            promises[(pu, pv)] = min(get(promises, (pu, pv), typemax(UInt64)), t)
        end
    end

    track_system = haskey(world.zone_stats, 0)
    sys_warm = world.stats.warmup_complete

    partitions = ErsPartition[]
    for (k, zids) in enumerate(submodel_zones)
        sim = ERS.add_simulator!(mc, "hermes_part_$k")
        s1 = SimStats(); s1.warmup_complete = sys_warm
        s0 = SimStats(); s0.warmup_complete = track_system ? world.zone_stats[0].warmup_complete : sys_warm
        push!(partitions, ErsPartition(k, sim, ERS.simulator_id(sim), ERS.submodel_ptr(sim),
                                       sort(zids), s1, s0, 0))
    end
    for ((pa, pb), t) in promises
        A, B = partitions[pa], partitions[pb]
        ERS.add_dependency!(mc, A.sim, B.sim)
        ERS.with_submodel(sm -> ERS.set_promise!(B.sim_id, t), A.sim)
    end

    zones = Dict{Int, ErsZoneRuntime}()
    for (zid, cfg) in configs
        zst = SimStats()
        zst.warmup_complete = haskey(world.zone_stats, zid) ? world.zone_stats[zid].warmup_complete : sys_warm
        is_conv = cfg.is_conveyor || Bool(SimCore.get_zone_attribute(world, zid, "_is_conveyor", false))
        path_len = max(0.1, Float64(cfg.path_length))
        nom_spd = max(0.01, Float64(cfg.nominal_speed))
        eff_pitch = max(0.05, Float64(cfg.conveyor_pitch) + max(0.0, Float64(cfg.conveyor_gap)))
        min_hw = eff_pitch / nom_spd
        eff_cap = is_conv ? max(1, cfg.capacity) : cfg.capacity
        zones[zid] = ErsZoneRuntime(zid, cfg, zone_to_part[zid], cfg.num_servers, eff_cap, 0,
                                    UInt64[], 1, UInt64[], Tuple{UInt64, Int}[], world.time,
                                    Xoshiro(hash(UInt64(seed), UInt64(zid))), UInt64(0), zst,
                                    _ers_routing_dests(cfg.routing), nothing, Int[],
                                    is_conv, cfg.conveyor_mode, path_len, nom_spd, eff_pitch, min_hw,
                                    -Inf, ErsConvItem[], Tuple{UInt64, Bool}[], UInt64(0), UInt64(0))
    end
    for (u, zu) in zones
        for v in zu.dests
            if haskey(zones, v) && zones[v].part == zu.part
                push!(zones[v].upstream_feeders, u)
            end
        end
    end

    part_of_sm = Dict{Ptr{Cvoid}, Int}(p.sm => p.index for p in partitions)

    eng = ErsDESEngine(mc, P, world.time, partitions, zones, zone_to_part, part_of_sm, transit, promises,
                       UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                       Int64(0), track_system, false)
    _register_ers_handlers!(eng)
    _seed_initial_arrivals!(eng, world, initial_fel)

    n_conv = count(z -> z.is_conveyor, values(zones))
    ERS.record_ers_log!(
        :info,
        "Built ErsDESEngine with $(length(partitions)) SubModel(s), $(length(zones)) zone(s) ($n_conv conveyor(s)), precision=$(P) ticks/s, seed=$(seed)";
        source = :ers_partition,
        sim_time = world.time,
    )
    for p in partitions
        ERS.record_ers_log!(
            :info,
            "SubModel $(p.index) (sim_id=$(p.sim_id), tag='hermes_part_$(p.index)'): zones=$(p.zone_ids)";
            source = :ers_partition,
            sim_time = world.time,
        )
    end
    for (pa, pb) in sort!(collect(keys(promises)))
        t_ticks = promises[(pa, pb)]
        ms = round(ERS.from_ticks(t_ticks, P) * 1000.0; digits = 3)
        ERS.record_ers_log!(
            :info,
            "SetPromise SubModel $(pa) -> SubModel $(pb): $(t_ticks) ticks ($(ms) ms conservative lookahead)";
            source = :ers_partition,
            sim_time = world.time,
        )
    end
    return eng
end

Base.close(eng::ErsDESEngine) = close(eng.container)

# ── Event handlers (run on ERS worker threads, one thread per partition) ─────

@inline _ers_now(eng::ErsDESEngine, part::ErsPartition)::Float64 =
    eng.t0 + ERS.from_ticks(ERS.simulator_time(part.sim), eng.precision)

@inline _ers_part(eng::ErsDESEngine, sm::Ptr{Cvoid}) = @inbounds eng.partitions[eng.part_of_sm[sm]]

function _register_ers_handlers!(eng::ErsDESEngine)
    eng.h_gen = ERS.register_handler!((sm, zid) -> _ers_on_generate!(eng, sm, Int(zid)))
    eng.h_done = ERS.register_handler!((sm, ent, zid) -> _ers_on_service_done!(eng, sm, ent, Int(zid)))
    eng.h_arrive = ERS.register_handler!((sm, ent, zid) -> _ers_on_transfer_arrival!(eng, sm, ent, Int(zid)))
    eng.h_send = ERS.register_handler!((sm, ent, zid) -> ERS.send_entity!(sm, ERS.current_sync_target(), ent))
    eng.h_recv = ERS.register_handler!((sm, inflight, zid) -> _ers_on_receive!(eng, sm, inflight, Int(zid)))
    eng.h_belt = ERS.register_handler!((sm, zid, epoch) -> _ers_on_belt_event!(eng, sm, Int(zid), epoch))
    return eng
end

function _ers_next_interarrival(a, rng::AbstractRNG, t::Float64)::Float64
    if a isa PoissonArrival
        return rand(rng, Exponential(1.0 / a.rate))
    elseif a isa NHPPArrival
        tn = next_nhpp_arrival(a.schedule, t, rng)
        return isfinite(tn) ? tn - t : Inf
    elseif hasproperty(a, :sampler)
        return max(0.0001, Float64(a.sampler(rng)))
    end
    return Inf
end

function _ers_schedule_generate!(eng::ErsDESEngine, z::ErsZoneRuntime, t::Float64)
    dt = _ers_next_interarrival(z.cfg.arrival, z.rng, t)
    isfinite(dt) || return nothing
    ERS.schedule_local!(eng.h_gen, z.id; delay = ERS.to_ticks(dt, eng.precision))
    return nothing
end

function _seed_initial_arrivals!(eng::ErsDESEngine, world::SimWorld, fel::Union{Nothing, FutureEventList})
    seeded = Dict{Int, Float64}()
    if fel !== nothing
        for n in fel.queue.nodes
            n.event.id in fel.cancelled && continue
            ev = n.event.inner
            if ev isa EntityArrival && ev.is_external && haskey(eng.zones, ev.zone_id)
                seeded[ev.zone_id] = min(get(seeded, ev.zone_id, Inf), n.t)
            else
                throw(ArgumentError("ErsDESEngine cannot take over pre-scheduled $(typeof(ev)) events"))
            end
        end
        empty!(fel.queue)
        empty!(fel.cancelled)
    end
    t0 = world.time
    for (zid, z) in eng.zones
        z.cfg.arrival isa NoArrival && !haskey(seeded, zid) && continue
        part = eng.partitions[z.part]
        ERS.with_submodel(part.sim) do sm
            if haskey(seeded, zid)
                ERS.schedule_local!(eng.h_gen, zid; delay = ERS.to_ticks(max(0.0, seeded[zid] - t0), eng.precision))
            else
                _ers_schedule_generate!(eng, z, t0)
            end
        end
    end
    return nothing
end

@inline function _ers_update_time_averages!(z::ErsZoneRuntime, part::ErsPartition, t::Float64)
    dt = t - z.last_t
    if dt > 0.0
        n_sys = (length(z.queue) - z.qhead + 1) + z.busy
        record_queue_length!(part.sys_stats, n_sys, dt)
        record_queue_length!(z.stats, n_sys, dt)
        record_uptime!(z.stats, dt)
        if z.busy > 0
            frac = z.busy / z.num_servers
            record_utilization!(part.sys_stats, frac * dt)
            record_utilization!(z.stats, frac * dt)
        end
    end
    z.last_t = t
    return nothing
end

@inline _ers_queue_len(z::ErsZoneRuntime) = length(z.queue) - z.qhead + 1

function _ers_begin_service!(eng::ErsDESEngine, sm::Ptr{Cvoid}, z::ErsZoneRuntime, ent::UInt64, job::ErsJob, t::Float64)
    ERS.set_component!(sm, ent, ErsJob(job.uid, job.entry_t, job.zone_arrival_t, t, job.zone, job.priority))
    push!(z.in_service, ent)
    st = max(0.0001, z.cfg.service_dist(z.rng))
    ERS.schedule_local!(eng.h_done, ent, z.id; delay = ERS.to_ticks(st, eng.precision))
    return nothing
end

# ── Conveyor kinematics & backpressure (free-flow + accumulating) ────────────

@inline function _ers_item_dist(it::ErsConvItem, path_length::Float64, t::Float64)::Float64
    return clamp(it.base_dist + max(0.0, t - it.ref_t) * it.speed, 0.0, path_length)
end

@inline function _ers_conveyor_inlet_clear(z::ErsZoneRuntime, t::Float64)::Bool
    length(z.belt_items) < z.capacity || return false
    (t - z.last_inlet_t) >= (z.min_headway - 1e-9) || return false
    if !isempty(z.belt_items)
        tail_d = _ers_item_dist(z.belt_items[end], z.path_length, t)
        tail_d >= (z.pitch - 1e-6) || return false
    end
    return true
end

@inline function _ers_can_accept(eng::ErsDESEngine, part::ErsPartition, dest_id::Int, t::Float64)::Bool
    dest_id <= 0 && return true
    d = eng.zones[dest_id]
    d.part != part.index && return true
    if d.is_conveyor
        return isempty(d.inlet_queue) && _ers_conveyor_inlet_clear(d, t)
    end
    return (_ers_queue_len(d) + d.busy) < d.capacity
end

function _ers_has_waiting_upstream_feeder(eng::ErsDESEngine, z::ErsZoneRuntime, t::Float64)::Bool
    for uzid in z.upstream_feeders
        u = eng.zones[uzid]
        if u.is_conveyor
            if !isempty(u.belt_items)
                lead = u.belt_items[1]
                if lead.dest == z.id && _ers_item_dist(lead, u.path_length, t) >= u.path_length - 1e-6
                    return true
                end
            end
        elseif !isempty(u.parked_out)
            for (_, dst) in u.parked_out
                dst == z.id && return true
            end
        end
    end
    return false
end

function _ers_transfer_out!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, from_zid::Int,
                            ent::UInt64, job::ErsJob, wait::Float64, dest::Union{Nothing, Int}, t::Float64)
    if dest === nothing
        eng.track_system && record_departure!(part.exit_stats, wait, max(0.0, t - job.entry_t))
        ERS.destroy_entity!(sm, ent)
        return nothing
    end
    (eng.track_system && part.exit_stats.warmup_complete) && (part.exit_stats.wait_time_sum += wait)
    delay = get(eng.transit, (from_zid, dest), UInt64(0))
    dpart = eng.zone_to_part[dest]
    if dpart == part.index
        if delay == 0
            _ers_arrive!(eng, sm, part, eng.zones[dest], ent, t, false)
        else
            ERS.schedule_local!(eng.h_arrive, ent, dest; delay = delay)
        end
    else
        ERS.schedule_sync!(eng.partitions[dpart].sim_id, eng.h_send, eng.h_recv, ent, dest; delay = delay)
    end
    return nothing
end

function _ers_conveyor_admit!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, z::ErsZoneRuntime,
                              ent::UInt64, t::Float64, first_entry::Bool)
    _ers_update_time_averages!(z, part, t)
    record_arrival!(z.stats)
    record_arrival!(part.sys_stats)
    first_entry && eng.track_system && record_arrival!(part.exit_stats)
    job = ERS.get_component(sm, ent, ErsJob)
    job = ErsJob(job.uid, job.entry_t, t, t, Int32(z.id), job.priority)
    ERS.set_component!(sm, ent, job)
    push!(z.belt_items, ErsConvItem(ent, job.uid, 0.0, t, z.nominal_speed, 0))
    z.last_inlet_t = t
    z.busy = length(z.belt_items)
    return nothing
end

function _ers_release_server_slot!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, z::ErsZoneRuntime, t::Float64)
    if _ers_queue_len(z) > 0
        nxt = z.queue[z.qhead]
        z.qhead += 1
        if z.qhead > 64 && z.qhead > (length(z.queue) >> 1)   # compact the FIFO buffer
            deleteat!(z.queue, 1:(z.qhead - 1))
            z.qhead = 1
        end
        _ers_begin_service!(eng, sm, z, nxt, ERS.get_component(sm, nxt, ErsJob), t)
    else
        z.busy = max(0, z.busy - 1)
    end
    _ers_wake_upstream_feeders!(eng, sm, part, z.id, t)
    return nothing
end

function _ers_pull_one_from_feeders!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, z::ErsZoneRuntime, t::Float64)::Bool
    _ers_conveyor_inlet_clear(z, t) || return false
    for uzid in z.upstream_feeders
        u = eng.zones[uzid]
        if u.is_conveyor
            if !isempty(u.belt_items)
                lead = u.belt_items[1]
                if lead.dest == z.id && _ers_item_dist(lead, u.path_length, t) >= u.path_length - 1e-6
                    _ers_recompute_belt!(eng, sm, part, u, t)
                    return true
                end
            end
        elseif !isempty(u.parked_out)
            pidx = findfirst(p -> p[2] == z.id, u.parked_out)
            if pidx !== nothing
                ent, _ = u.parked_out[pidx]
                deleteat!(u.parked_out, pidx)
                _ers_update_time_averages!(u, part, t)
                sidx = findfirst(==(ent), u.in_service)
                sidx === nothing || deleteat!(u.in_service, sidx)
                job = ERS.get_component(sm, ent, ErsJob)
                wait = job.service_start_t - job.zone_arrival_t
                sojourn = t - job.zone_arrival_t
                record_departure!(u.stats, wait, sojourn)
                record_departure!(part.sys_stats, wait, sojourn)
                _ers_transfer_out!(eng, sm, part, u.id, ent, job, wait, z.id, t)
                _ers_release_server_slot!(eng, sm, part, u, t)
                return true
            end
        end
    end
    return false
end

function _ers_wake_upstream_feeders!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, zid::Int, t::Float64)
    z = eng.zones[zid]
    for uzid in z.upstream_feeders
        u = eng.zones[uzid]
        if u.is_conveyor
            if !isempty(u.belt_items)
                lead = u.belt_items[1]
                if (lead.dest == zid || lead.dest == 0) && _ers_item_dist(lead, u.path_length, t) >= u.path_length - 1e-6
                    _ers_recompute_belt!(eng, sm, part, u, t)
                end
            end
        end
    end
    return nothing
end

function _ers_recompute_belt!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, z::ErsZoneRuntime, t::Float64)
    # 1. Advance all belt items to current time `t`
    for it in z.belt_items
        it.base_dist = _ers_item_dist(it, z.path_length, t)
        it.ref_t = t
    end

    # 2. Discharge lead item(s) at `path_length` whenever downstream can accept
    discharged = false
    while !isempty(z.belt_items) && z.belt_items[1].base_dist >= z.path_length - 1e-6
        lead = z.belt_items[1]
        if lead.dest == 0
            d = _ers_destination(z)
            lead.dest = d === nothing ? -1 : d
        end
        dest_opt = lead.dest < 0 ? nothing : lead.dest
        delay = dest_opt === nothing ? UInt64(0) : get(eng.transit, (z.id, dest_opt), UInt64(0))
        can_go = (dest_opt === nothing) || (delay > 0) || _ers_can_accept(eng, part, dest_opt, t)
        if can_go
            _ers_update_time_averages!(z, part, t)
            popfirst!(z.belt_items)
            z.busy = length(z.belt_items)
            job = ERS.get_component(sm, lead.ent, ErsJob)
            nom_transit = z.path_length / z.nominal_speed
            sojourn = max(0.0, t - job.zone_arrival_t)
            wait = max(0.0, sojourn - nom_transit)
            record_departure!(z.stats, wait, sojourn)
            record_departure!(part.sys_stats, wait, sojourn)
            _ers_transfer_out!(eng, sm, part, z.id, lead.ent, job, wait, dest_opt, t)
            discharged = true
        else
            # Blocked at outlet: ensure downstream conveyor (if any) has its wake timer active
            if dest_opt !== nothing && eng.zones[dest_opt].is_conveyor && eng.zones[dest_opt].part == part.index
                _ers_schedule_belt_timer!(eng, eng.zones[dest_opt], t)
            end
            lead.base_dist = z.path_length
            lead.speed = 0.0
            break
        end
    end

    # 3. Compute exact speeds front-to-back
    if !isempty(z.belt_items)
        lead = z.belt_items[1]
        if lead.base_dist >= z.path_length - 1e-6
            lead.base_dist = z.path_length
            lead.speed = 0.0
        else
            lead.speed = z.nominal_speed
        end
        for i in 2:length(z.belt_items)
            prev = z.belt_items[i - 1]
            cur = z.belt_items[i]
            if z.conveyor_mode === :free_flow
                cur.speed = z.belt_items[1].speed
            else
                stop_d = max(0.0, prev.base_dist - z.pitch)
                if prev.speed == 0.0 && cur.base_dist >= stop_d - 1e-6
                    cur.base_dist = min(cur.base_dist, stop_d)
                    cur.speed = 0.0
                else
                    cur.speed = z.nominal_speed
                end
            end
        end
    end

    # 4. Admit one waiting item at inlet if clear (chute queue first, else blocked upstream feeder)
    if _ers_conveyor_inlet_clear(z, t)
        if !isempty(z.inlet_queue)
            ent, first_entry = popfirst!(z.inlet_queue)
            _ers_conveyor_admit!(eng, sm, part, z, ent, t, first_entry)
            # Re-evaluate speed of newly admitted tail item if belt is stopped
            if length(z.belt_items) >= 2 && z.conveyor_mode === :free_flow
                z.belt_items[end].speed = z.belt_items[1].speed
            end
        elseif discharged || _ers_has_waiting_upstream_feeder(eng, z, t)
            _ers_pull_one_from_feeders!(eng, sm, part, z, t)
        end
    end

    # 5. Schedule the single earliest next kinematic event on this belt
    _ers_schedule_belt_timer!(eng, z, t)
    return nothing
end

function _ers_schedule_belt_timer!(eng::ErsDESEngine, z::ErsZoneRuntime, t::Float64)
    if z.belt_event_key != 0
        ERS.cancel_event!(z.belt_event_key)
        z.belt_event_key = UInt64(0)
    end
    z.belt_epoch += 1

    next_dt = Inf
    if !isempty(z.belt_items)
        lead = z.belt_items[1]
        if lead.speed > 0.0
            d_rem = max(0.0, z.path_length - _ers_item_dist(lead, z.path_length, t))
            next_dt = min(next_dt, d_rem / lead.speed)
        end
        if z.conveyor_mode === :accumulating
            for i in 2:length(z.belt_items)
                prev = z.belt_items[i - 1]
                cur = z.belt_items[i]
                if prev.speed == 0.0 && cur.speed > 0.0
                    stop_d = max(0.0, prev.base_dist - z.pitch)
                    d_rem = max(0.0, stop_d - _ers_item_dist(cur, z.path_length, t))
                    next_dt = min(next_dt, d_rem / cur.speed)
                end
            end
        end
    end

    if (!isempty(z.inlet_queue) || _ers_has_waiting_upstream_feeder(eng, z, t)) && length(z.belt_items) < z.capacity
        dt_hw = max(0.0, (z.last_inlet_t + z.min_headway) - t)
        dt_tail = 0.0
        if !isempty(z.belt_items)
            tail = z.belt_items[end]
            td = _ers_item_dist(tail, z.path_length, t)
            if td < z.pitch - 1e-6
                dt_tail = tail.speed > 0.0 ? (z.pitch - td) / tail.speed : Inf
            end
        end
        if isfinite(dt_tail)
            next_dt = min(next_dt, max(dt_hw, dt_tail))
        end
    end

    if isfinite(next_dt)
        ticks = max(UInt64(1), ERS.to_ticks(next_dt, eng.precision))
        z.belt_event_key = ERS.schedule_local!(eng.h_belt, z.id, z.belt_epoch; delay = ticks)
    end
    return nothing
end

function _ers_on_belt_event!(eng::ErsDESEngine, sm::Ptr{Cvoid}, zid::Int, epoch::UInt64)
    part = _ers_part(eng, sm)
    z = eng.zones[zid]
    epoch == z.belt_epoch || return nothing
    part.events += 1
    z.belt_event_key = UInt64(0)
    _ers_recompute_belt!(eng, sm, part, z, _ers_now(eng, part))
    return nothing
end

"""Job `ent` (already carrying an `ErsJob`) arrives at zone `z` at time `t`."""
function _ers_arrive!(eng::ErsDESEngine, sm::Ptr{Cvoid}, part::ErsPartition, z::ErsZoneRuntime,
                      ent::UInt64, t::Float64, first_entry::Bool)
    if z.is_conveyor
        if isempty(z.inlet_queue) && _ers_conveyor_inlet_clear(z, t)
            _ers_conveyor_admit!(eng, sm, part, z, ent, t, first_entry)
            _ers_recompute_belt!(eng, sm, part, z, t)
        else
            push!(z.inlet_queue, (ent, first_entry))
            _ers_recompute_belt!(eng, sm, part, z, t)
        end
        return nothing
    end
    _ers_update_time_averages!(z, part, t)
    if _ers_queue_len(z) + z.busy >= z.capacity
        record_blocked!(z.stats)
        record_blocked!(part.sys_stats)
        ERS.destroy_entity!(sm, ent)
        return nothing
    end
    record_arrival!(z.stats)
    record_arrival!(part.sys_stats)
    first_entry && eng.track_system && record_arrival!(part.exit_stats)
    job = ERS.get_component(sm, ent, ErsJob)
    job = ErsJob(job.uid, job.entry_t, t, Inf, Int32(z.id), job.priority)
    if z.busy < z.num_servers
        z.busy += 1
        _ers_begin_service!(eng, sm, z, ent, job, t)
    else
        ERS.set_component!(sm, ent, job)
        push!(z.queue, ent)
    end
    return nothing
end

function _ers_on_generate!(eng::ErsDESEngine, sm::Ptr{Cvoid}, zid::Int)
    part = _ers_part(eng, sm)
    part.events += 1
    z = eng.zones[zid]
    t = _ers_now(eng, part)
    z.seq += 1
    uid = (UInt64(zid & 0xFFFF) << 40) | (z.seq & 0x000000FFFFFFFFFF)
    ent = ERS.create_entity(sm)
    ERS.add_component!(sm, ent, ErsJob(uid, t, t, Inf, Int32(zid), Int32(0)))
    _ers_arrive!(eng, sm, part, z, ent, t, true)
    _ers_schedule_generate!(eng, z, t)
    return nothing
end

function _ers_on_transfer_arrival!(eng::ErsDESEngine, sm::Ptr{Cvoid}, ent::UInt64, zid::Int)
    part = _ers_part(eng, sm)
    part.events += 1
    _ers_arrive!(eng, sm, part, eng.zones[zid], ent, _ers_now(eng, part), false)
    return nothing
end

function _ers_on_receive!(eng::ErsDESEngine, sm::Ptr{Cvoid}, inflight::UInt64, zid::Int)
    part = _ers_part(eng, sm)
    part.events += 1
    ent = ERS.receive_entity!(sm, ERS.current_sync_sender(), inflight)
    _ers_arrive!(eng, sm, part, eng.zones[zid], ent, _ers_now(eng, part), false)
    return nothing
end

function _ers_destination(z::ErsZoneRuntime)::Union{Nothing, Int}
    r = something(z.routing_override, z.cfg.routing)
    r isa ExitSystem && return nothing
    r isa FixedRoute && return r.to
    return sample_destination(r::ProbRoute, z.rng)
end

"""
    set_ers_routing_override!(eng::ErsDESEngine, zone_id::Int, policy::Union{Nothing, RoutingPolicy})

Dynamically override the routing policy of `zone_id` inside an active `ErsDESEngine`
(e.g., when a `SimFluid` virtual smoke/heat detector trips). Pass `nothing` to restore
the static compiled routing policy.
"""
function set_ers_routing_override!(eng::ErsDESEngine, zone_id::Int, policy::Union{Nothing, RoutingPolicy})
    z = get(eng.zones, zone_id, nothing)
    z === nothing && throw(KeyError(zone_id))
    if policy !== nothing
        for d in _ers_routing_dests(policy)
            haskey(eng.zones, d) || throw(ArgumentError("override routes to unknown zone $d"))
            pu, pv = eng.zone_to_part[zone_id], eng.zone_to_part[d]
            if pu != pv
                get(eng.transit, (zone_id, d), UInt64(0)) > 0 ||
                    throw(ArgumentError("cross-partition override $zone_id -> $d requires positive transit delay"))
                haskey(eng.promises, (pu, pv)) ||
                    throw(ArgumentError("cross-partition override $zone_id -> $d has no registered ERS dependency/promise"))
            end
        end
    end
    z.routing_override = policy
    if z.is_conveyor && !isempty(z.belt_items)
        for it in z.belt_items
            it.dest = 0
        end
    end
    return z
end

"""
    reroute_ers_avoid_zones!(eng::ErsDESEngine, hazard_zones) -> Dict{Int, RoutingPolicy}

Dynamically reroute all probabilistic diverters in `eng` away from any destination zone in
`hazard_zones`, keeping safe destinations (with relative weights preserved). Returns the map
`zone_id => applied_policy` of overridden diverters.
"""
function reroute_ers_avoid_zones!(eng::ErsDESEngine, hazard_zones)::Dict{Int, RoutingPolicy}
    hset = Set{Int}(hazard_zones)
    overrides = Dict{Int, RoutingPolicy}()
    isempty(hset) && return overrides
    t_now = eng.t0 + (eng.container.ptr != C_NULL ? ERS.from_ticks(ERS.current_time(eng.container), eng.precision) : 0.0)
    for zid in sort!(collect(keys(eng.zones)))
        z = eng.zones[zid]
        base_r = z.cfg.routing
        if base_r isa ProbRoute
            safe = [(d, w) for (d, w) in base_r.choices if d === nothing || !(d in hset)]
            if length(safe) < length(base_r.choices) && !isempty(safe)
                new_pol = if length(safe) == 1
                    d_only = safe[1][1]
                    d_only === nothing ? ExitSystem() : FixedRoute(d_only)
                else
                    ProbRoute(safe)
                end
                set_ers_routing_override!(eng, zid, new_pol)
                overrides[zid] = new_pol
                ERS.record_ers_log!(
                    :warning,
                    "Hazard reroute: zone $(zid) diverted away from hazard zone(s) $(sort!(collect(hset))) -> $(typeof(new_pol))";
                    source = :ers_fluid_coupling,
                    sim_time = t_now,
                    zone_id = zid,
                )
            end
        end
    end
    return overrides
end

function _ers_on_service_done!(eng::ErsDESEngine, sm::Ptr{Cvoid}, ent::UInt64, zid::Int)
    part = _ers_part(eng, sm)
    part.events += 1
    z = eng.zones[zid]
    t = _ers_now(eng, part)
    _ers_update_time_averages!(z, part, t)

    dest = _ers_destination(z)
    if dest !== nothing && eng.zone_to_part[dest] == part.index &&
       get(eng.transit, (zid, dest), UInt64(0)) == 0 &&
       eng.zones[dest].is_conveyor && !_ers_can_accept(eng, part, dest, t)
        # Blocking-after-service: hold finished job on server until downstream conveyor inlet clears
        push!(z.parked_out, (ent, dest))
        _ers_schedule_belt_timer!(eng, eng.zones[dest], t)
        return nothing
    end

    idx = findfirst(==(ent), z.in_service)
    idx === nothing || deleteat!(z.in_service, idx)

    job = ERS.get_component(sm, ent, ErsJob)
    wait = job.service_start_t - job.zone_arrival_t
    sojourn = t - job.zone_arrival_t
    record_departure!(z.stats, wait, sojourn)
    record_departure!(part.sys_stats, wait, sojourn)

    _ers_transfer_out!(eng, sm, part, zid, ent, job, wait, dest, t)
    _ers_release_server_slot!(eng, sm, part, z, t)
    return nothing
end

# ── Stepping and synchronization back to the SimWorld ───────────────────────

function _ers_push_warmup_flags!(eng::ErsDESEngine, world::SimWorld)
    for p in eng.partitions
        p.sys_stats.warmup_complete = world.stats.warmup_complete
        p.exit_stats.warmup_complete = eng.track_system ? world.zone_stats[0].warmup_complete : world.stats.warmup_complete
    end
    for (zid, z) in eng.zones
        haskey(world.zone_stats, zid) && (z.stats.warmup_complete = world.zone_stats[zid].warmup_complete)
    end
    return nothing
end

function _ers_copy_stats!(dst::SimStats, srcs)
    warm = dst.warmup_complete
    _reset_simstats!(dst, warm)
    for s in srcs
        _add_simstats!(dst, s)
    end
    return dst
end

"""
    sync_ers_to_world!(engine, world)

Copy zone states, jobs in the system and statistics from the ERS model into `world`.
"""
function sync_ers_to_world!(eng::ErsDESEngine, world::SimWorld)
    _ers_copy_stats!(world.stats, (p.sys_stats for p in eng.partitions))
    eng.track_system && _ers_copy_stats!(world.zone_stats[0], (p.exit_stats for p in eng.partitions))

    empty!(world.des_agents)
    empty!(world.entry_times)
    empty!(world.entity_kinematics)
    for (zid, z) in eng.zones
        if haskey(world.zone_stats, zid)
            _ers_copy_stats!(world.zone_stats[zid], (z.stats,))
        end
        zs = get(world.zone_states, zid, nothing)
        if zs !== nothing
            zs.queue_length = z.is_conveyor ? length(z.inlet_queue) : _ers_queue_len(z)
            zs.busy_servers = z.is_conveyor ? length(z.belt_items) : z.busy
            zs.last_event_time = z.last_t
            empty!(zs.queue)
        end
        sm = eng.partitions[z.part].sm
        ERS.with_submodel(eng.partitions[z.part].sim) do _
            if z.is_conveyor
                for it in z.belt_items
                    j = ERS.get_component(sm, it.ent, ErsJob)
                    j === nothing && continue
                    world.des_agents[j.uid] = DESAgent(j.zone_arrival_t, zid, Int(j.priority), j.service_start_t)
                    world.entry_times[j.uid] = j.entry_t
                    world.entity_kinematics[j.uid] = SimCore.EntityKinematics(
                        zid, z.path_length, it.base_dist, it.speed, z.nominal_speed,
                        it.ref_t, UInt64(0), false, (0.0, 0.0, 0.0)
                    )
                end
            else
                for ent in z.in_service
                    j = ERS.get_component(sm, ent, ErsJob)
                    j === nothing && continue
                    world.des_agents[j.uid] = DESAgent(j.zone_arrival_t, zid, Int(j.priority), j.service_start_t)
                    world.entry_times[j.uid] = j.entry_t
                end
                for ent in @view(z.queue[z.qhead:end])
                    j = ERS.get_component(sm, ent, ErsJob)
                    j === nothing && continue
                    world.des_agents[j.uid] = DESAgent(j.zone_arrival_t, zid, Int(j.priority), j.service_start_t)
                    world.entry_times[j.uid] = j.entry_t
                    zs !== nothing && push!(zs.queue, j.uid)
                end
            end
        end
    end
    eng.total_events = sum(p.events for p in eng.partitions; init = Int64(0))
    return world
end

function step_des_engine_until!(
    engine::ErsDESEngine,
    world::SimWorld,
    configs::Dict{Int, ZoneConfig},
    t_target::Float64;
    rng::AbstractRNG = default_rng(),
    pipeline::Union{Nothing, StatsPipeline} = nothing,
    sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
)::Int64
    if sync_bufs !== nothing && (!isempty(sync_bufs.pending_departures) || any(sync_bufs.d_zone_entry_flag))
        throw(ArgumentError("ErsDESEngine does not support hybrid sync buffers yet"))
    end
    if pipeline !== nothing && !engine.pipeline_warned
        @warn "ErsDESEngine does not feed StatsPipeline yet; statistics are available in world.stats / world.zone_stats"
        engine.pipeline_warned = true
    end
    _ers_push_warmup_flags!(engine, world)
    before = sum(p.events for p in engine.partitions; init = Int64(0))
    # Keep the ERS clock one tick past t_target so events at exactly t_target run now.
    target = ERS.to_ticks(t_target - engine.t0, engine.precision) + UInt64(1)
    now = ERS.current_time(engine.container)
    target > now && ERS.update!(engine.container, target - now)
    world.time = t_target
    sync_ers_to_world!(engine, world)
    return engine.total_events - before
end

wants_detector_hazard_zones(::ErsDESEngine)::Bool = true

function on_detector_trip!(
    engine::ErsDESEngine,
    world::SimWorld,
    hazard_zids::Set{Int},
    t::Float64,
)
    overrides = reroute_ers_avoid_zones!(engine, hazard_zids)
    SimCore.set_zone_attribute!(world, 0, "_ers_detector_tripped", true)
    SimCore.set_zone_attribute!(world, 0, "_ers_trip_time", Float64(t))
    SimCore.set_zone_attribute!(world, 0, "_ers_rerouted_zones", overrides)
    return overrides
end

"""
    ers_submodel_telemetry(eng::ErsDESEngine) -> Vector{Dict{String, Any}}

Return per-SubModel runtime clocks, zone assignments, active jobs, and executed events
from `eng` (returns empty vector if container has been closed).
"""
function ers_submodel_telemetry(eng::ErsDESEngine)::Vector{Dict{String, Any}}
    eng.container.ptr == C_NULL && return Dict{String, Any}[]
    out = Vector{Dict{String, Any}}(undef, length(eng.partitions))
    for (i, p) in enumerate(eng.partitions)
        t_ticks = ERS.simulator_time(p.sim)
        jobs_in = 0
        for zid in p.zone_ids
            z = get(eng.zones, zid, nothing)
            z === nothing && continue
            if z.is_conveyor
                jobs_in += length(z.belt_items) + length(z.inlet_queue)
            else
                jobs_in += z.busy + (length(z.queue) - z.qhead + 1) + length(z.parked_out)
            end
        end
        out[i] = Dict{String, Any}(
            "index"            => p.index,
            "sim_id"           => Int(p.sim_id),
            "name"             => "hermes_part_$(p.index)",
            "zones"            => copy(p.zone_ids),
            "current_time_s"   => eng.t0 + ERS.from_ticks(t_ticks, eng.precision),
            "current_ticks"    => Int(t_ticks),
            "jobs_in_submodel" => jobs_in,
            "events_executed"  => Int(p.events),
        )
    end
    return out
end

"""
    ers_promise_telemetry(eng::ErsDESEngine) -> Vector{Dict{String, Any}}

Return directed cross-SubModel `SetPromise` lookahead edges registered in `eng`.
"""
function ers_promise_telemetry(eng::ErsDESEngine)::Vector{Dict{String, Any}}
    out = Dict{String, Any}[]
    for (pa, pb) in sort!(collect(keys(eng.promises)))
        t_ticks = eng.promises[(pa, pb)]
        push!(out, Dict{String, Any}(
            "from_submodel" => pa,
            "to_submodel"   => pb,
            "promise_ticks" => Int(t_ticks),
            "promise_ms"    => round(ERS.from_ticks(t_ticks, eng.precision) * 1000.0; digits = 3),
        ))
    end
    return out
end
