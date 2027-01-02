"""
    shifts.jl — Shift Schedule & Capacity-Scaling Runtime (V2.2a)

Evaluates cyclic & exception-aware `SimCore.ShiftSchedule` definitions via sparse
`ScheduledChange{:ShiftChange}` boundary events (zero polling), modulates active server
capacity (`round(Int, nominal * capacity_scale)`), and enforces `InterruptionPolicy`.
"""

mutable struct ShiftRuntime <: AbstractWorldExtension
    schedule_zones    :: Dict{Symbol, Vector{Int}}
    next_event_by_sch :: Dict{Symbol, UInt64}
end

ShiftRuntime() = ShiftRuntime(Dict{Symbol, Vector{Int}}(), Dict{Symbol, UInt64}())

@inline function _get_shift_runtime(world::SimWorld)::ShiftRuntime
    return SimCore.get_extension!(world, ShiftRuntime) do
        ShiftRuntime()
    end
end

function _apply_shift_state_to_zone!(world::SimWorld, fel::FutureEventList, configs::Dict{Int, ZoneConfig},
                                     zid::Int, sched::ShiftSchedule, rng::AbstractRNG, t::Float64)
    z = get_zone_or_nothing(world, zid)
    z === nothing && return nothing
    cfg = _get_zone_cfg(world, z, configs, zid)
    active, scale, _kind, _label, _next_t = evaluate_shift_at(sched, t)
    z.shift_capacity_scale = scale
    target_cap = active ? round(Int, z.nominal_servers * scale) : 0
    z.off_shift = (!active || target_cap <= 0)
    avail = max(0, target_cap - z.failed_servers)

    if z.busy_servers > avail
        if sched.interruption_policy === INTERRUPT_FINISH_CURRENT
            z.off_shift_pending = z.off_shift
            z.num_servers = avail
        else
            z.off_shift_pending = false
            excess = z.busy_servers - avail
            while excess > 0 && (!isempty(z.in_service) || !isempty(z.in_setup))
                if !isempty(z.in_service)
                    eid, finish_t, ev_id = pop!(z.in_service)
                    cancel!(fel, ev_id)
                    if sched.interruption_policy === INTERRUPT_PREEMPT_RESTART
                        push!(z.preempted, (eid, -1.0))
                    elseif sched.interruption_policy === INTERRUPT_PREEMPT_SCRAP
                        _scrap_interrupted_entity!(world, fel, configs, zid, z, eid, t)
                    else
                        push!(z.preempted, (eid, max(0.0, finish_t - t)))
                    end
                    z.busy_servers = max(0, z.busy_servers - 1)
                    excess -= 1
                elseif !isempty(z.in_setup)
                    eid, finish_t, ev_id = pop!(z.in_setup)
                    cancel!(fel, ev_id)
                    srt = _get_setup_runtime(world)
                    fam = pop!(srt.pending_families, (zid, eid), z.last_setup_family)
                    if sched.interruption_policy === INTERRUPT_PREEMPT_SCRAP
                        _scrap_interrupted_entity!(world, fel, configs, zid, z, eid, t)
                    else
                        rem_setup = sched.interruption_policy === INTERRUPT_PREEMPT_RESTART ? -1.0 : max(0.0, finish_t - t)
                        push!(z.preempted_setup, (eid, rem_setup, fam))
                    end
                    z.busy_servers = max(0, z.busy_servers - 1)
                    excess -= 1
                else
                    break
                end
            end
            z.num_servers = avail
        end
        if isempty(z.in_service) || z.off_shift
            _failure_clock_on_shift_pause!(world, fel, zid, z, cfg, t)
        end
    else
        z.off_shift_pending = false
        z.num_servers = avail
        if !z.off_shift
            _failure_clock_on_shift_resume!(world, fel, zid, z, cfg, rng, t)
            _wake_zone_capacity!(world, fel, configs, zid, z, cfg, rng, t)
        else
            _failure_clock_on_shift_pause!(world, fel, zid, z, cfg, t)
        end
    end
    return nothing
end

function _apply_shift_to_nonzone_runtimes!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    sched::ShiftSchedule,
    t::Float64,
)
    active, scale, _k, _l, _nt = evaluate_shift_at(sched, t)
    rext = SimCore.get_extension(world, ResourcePoolExtension)
    if rext !== nothing
        pnames = get(rext.shift_bound_pools, sched.name, nothing)
        if pnames !== nothing
            for psym in pnames
                pool = get(rext.pools_by_id, psym, nothing)
                pool !== nothing && apply_resource_pool_shift!(world, fel, configs, rng, pool, active, scale, t)
            end
        end
    end
    text = SimCore.get_extension(world, TransporterExtension)
    if text !== nothing
        fnames = get(text.shift_bound, sched.name, nothing)
        if fnames !== nothing
            for fsym in fnames
                fleet = get(text.fleets_by_id, fsym, nothing)
                fleet !== nothing && apply_transporter_shift!(world, fel, configs, rng, fleet, active, scale, t)
            end
        end
    end
    return nothing
end

"""
    init_shift_schedules!(world, fel, configs, t=0.0; rng=default_rng())

Bind every zone (and any `ResourcePoolRuntime` / `TransporterRuntime`) with a configured
shift schedule to `world.shift_schedules`, set initial capacity scale / `off_shift`, and
schedule sparse `ScheduledChange{:ShiftChange}` boundary events.
"""
function init_shift_schedules!(world::SimWorld, fel::FutureEventList,
                               configs::Dict{Int, ZoneConfig}, t::Float64 = 0.0;
                               rng::AbstractRNG = default_rng())
    isempty(world.shift_schedules) && return nothing
    sh_rt = _get_shift_runtime(world)
    zone_bound_scheds = Set{Symbol}()
    for (zid, cfg) in configs
        sname = cfg.shift_schedule_name
        sname === Symbol("") && continue
        sched = get(world.shift_schedules, sname, nothing)
        sched === nothing && continue
        push!(zone_bound_scheds, sname)
        zlist = get!(sh_rt.schedule_zones, sname, Int[])
        !(zid in zlist) && push!(zlist, zid)
        _apply_shift_state_to_zone!(world, fel, configs, zid, sched, rng, t)
        _apply_shift_to_nonzone_runtimes!(world, fel, configs, rng, sched, t)
        _, _, _, _, next_t = evaluate_shift_at(sched, t)
        if isfinite(next_t) && next_t > t + 1e-12
            schedule!(fel, ScheduledChange{:ShiftChange}(zid, next_t), next_t)
        end
    end

    earliest_nonzone_t = Inf
    for (sname, sched) in world.shift_schedules
        sname in zone_bound_scheds && continue
        _apply_shift_to_nonzone_runtimes!(world, fel, configs, rng, sched, t)
        _, _, _, _, next_t = evaluate_shift_at(sched, t)
        if isfinite(next_t) && next_t > t + 1e-12
            earliest_nonzone_t = min(earliest_nonzone_t, next_t)
        end
    end
    if isfinite(earliest_nonzone_t)
        schedule!(fel, ScheduledChange{:ShiftChange}(0, earliest_nonzone_t), earliest_nonzone_t)
    end
    return nothing
end
