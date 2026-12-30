"""
    trace.jl — Lightweight opt-in simulation trace recorder for analysis & Makie plotting

Pass a `SimTrace` instance via `sim_loop!(...; trace=trace)` or `step_sim!(...; trace=trace)`
to capture exact step-function queue/WIP series, 7-state SEMI E10 Gantt intervals, and
optional periodic snapshots for animation. When `trace === nothing` (the default),
there is zero recording overhead.
"""

@inline function _station_state_symbol(st::SimCore.StationState)::Symbol
    st == SimCore.STATE_OFF_SHIFT        && return :off_shift
    st == SimCore.STATE_FAILED           && return :failed
    st == SimCore.STATE_PAUSED           && return :paused
    st == SimCore.STATE_BLOCKED          && return :blocked
    st == SimCore.STATE_SETUP            && return :setup
    st == SimCore.STATE_WORKING          && return :working
    st == SimCore.STATE_WAITING_RESOURCE && return :waiting_resource
    return :starved
end

const _GanttRecord = NamedTuple{(:zone_id, :state, :t_start, :t_end),
                                Tuple{Int, Symbol, Float64, Float64}}
const _SnapshotItem = NamedTuple{(:id, :zone_id, :progress, :x, :y),
                                 Tuple{UInt64, Int, Float64, Float64, Float64}}
const _TraceSnapshot = NamedTuple{(:t, :items, :zone_counts),
                                  Tuple{Float64, Vector{_SnapshotItem}, Dict{Int, Int}}}

"""
    SimTrace(; zone_ids=Int[], record_queues=true, record_states=true, sample_interval=0.0)

Opt-in recorder capturing queue/WIP trajectories, exact 7-state SEMI E10 station
Gantt intervals, and optional periodic flow snapshots during `sim_loop!` or `step_sim!`.

# Keyword Arguments
- `zone_ids::Vector{Int} = Int[]`: positive zone IDs to track. An empty vector tracks
  every positive zone registered in `world.zone_states`.
- `record_queues::Bool = true`: record step transitions of waiting queue length `Q(t)`
  and total zone WIP `N(t) = queue_length + busy_servers`.
- `record_states::Bool = true`: record exact contiguous 7-state station intervals
  (`:working`, `:setup`, `:waiting_resource`, `:starved`, `:blocked`, `:failed`,
  `:off_shift`, `:paused`).
- `sample_interval::Float64 = 0.0`: when `> 0.0`, capture periodic snapshots at multiples
  of `sample_interval` for `animate_sim`.

# Example
```julia
trace = SimTrace()
sim_loop!(world, fel, configs, SimClock(Inf), Xoshiro(42); t_end=1000.0, trace=trace)
times, q = queue_series(trace, 1)
println("Time-weighted mean Q(t) = ", time_weighted_mean(times, q; t_end=trace.t_end))
```
"""
mutable struct SimTrace
    zone_ids        :: Vector{Int}
    record_queues   :: Bool
    record_states   :: Bool
    sample_interval :: Float64
    initialized     :: Bool
    finalized       :: Bool
    t_start         :: Float64
    t_end           :: Float64
    warmup_time     :: Float64
    next_sample_t   :: Float64
    queue_times     :: Dict{Int, Vector{Float64}}
    queue_lengths   :: Dict{Int, Vector{Int}}
    wip_lengths     :: Dict{Int, Vector{Int}}
    gantt           :: Vector{_GanttRecord}
    _active_state   :: Dict{Int, Symbol}
    _active_t_start :: Dict{Int, Float64}
    snapshots       :: Vector{_TraceSnapshot}
end

function SimTrace(; zone_ids::AbstractVector{<:Integer} = Int[],
                    record_queues::Bool = true,
                    record_states::Bool = true,
                    sample_interval::Real = 0.0)
    sample_interval >= 0.0 || throw(ArgumentError("sample_interval must be >= 0.0 (got $sample_interval)"))
    return SimTrace(
        Int.(collect(zone_ids)),
        record_queues,
        record_states,
        Float64(sample_interval),
        false,
        false,
        0.0,
        0.0,
        NaN,
        0.0,
        Dict{Int, Vector{Float64}}(),
        Dict{Int, Vector{Int}}(),
        Dict{Int, Vector{Int}}(),
        _GanttRecord[],
        Dict{Int, Symbol}(),
        Dict{Int, Float64}(),
        _TraceSnapshot[],
    )
end

function _capture_trace_snapshot!(trace::SimTrace, world::SimWorld, t::Float64)
    items = _SnapshotItem[]
    zone_counts = Dict{Int, Int}()
    for zid in trace.zone_ids
        zone = get_zone_or_nothing(world, zid)
        zone === nothing && continue
        zone_counts[zid] = zone.queue_length + zone.busy_servers
    end
    for (eid, kin) in world.entity_kinematics
        zid  = kin.zone_id
        dist = kinematics_distance(kin, t)
        prog = kinematics_progress(kin, t)
        push!(items, (id = eid, zone_id = zid, progress = prog, x = dist, y = Float64(zid)))
    end
    push!(trace.snapshots, (t = t, items = items, zone_counts = zone_counts))
    return nothing
end

"""
    init_trace!(trace::SimTrace, world::SimWorld, t0::Float64 = world.time) -> SimTrace

Initialize `trace` from the current state of `world` at time `t0`. Called automatically
by `sim_loop!` and `step_sim!` when `trace` has not been initialized yet.
"""
function init_trace!(trace::SimTrace, world::SimWorld, t0::Float64 = world.time)::SimTrace
    if isempty(trace.zone_ids)
        zids = Int[zid for zid in keys(world.zone_states) if zid > 0]
        sort!(zids)
        trace.zone_ids = zids
    end
    trace.t_start = t0
    trace.t_end = t0
    trace.finalized = false
    trace.initialized = true
    trace.warmup_time = world.stats.warmup_complete ? t0 : NaN
    empty!(trace.queue_times)
    empty!(trace.queue_lengths)
    empty!(trace.wip_lengths)
    empty!(trace.gantt)
    empty!(trace._active_state)
    empty!(trace._active_t_start)
    empty!(trace.snapshots)

    for zid in trace.zone_ids
        zone = get_zone_or_nothing(world, zid)
        zone === nothing && continue
        if trace.record_queues
            trace.queue_times[zid]   = Float64[t0]
            trace.queue_lengths[zid] = Int[zone.queue_length]
            trace.wip_lengths[zid]   = Int[zone.queue_length + zone.busy_servers]
        end
        if trace.record_states
            st = _station_state_symbol(_dominant_station_state(world, zone, zid))
            trace._active_state[zid]   = st
            trace._active_t_start[zid] = t0
        end
    end

    if trace.sample_interval > 0.0
        _capture_trace_snapshot!(trace, world, t0)
        trace.next_sample_t = t0 + trace.sample_interval
    end
    return trace
end

function _record_trace_snapshots_before!(trace::SimTrace, world::SimWorld, t::Float64)
    trace.sample_interval > 0.0 || return nothing
    dt = trace.sample_interval
    while trace.next_sample_t < t
        _capture_trace_snapshot!(trace, world, trace.next_sample_t)
        trace.next_sample_t += dt
    end
    return nothing
end

"""
    record_trace_event!(trace::SimTrace, world::SimWorld, t::Float64) -> Nothing

Record post-event queue, WIP, and 7-state transitions into `trace` at simulated time `t`.
Called automatically by `sim_loop!` and `step_sim!` when `trace !== nothing`.
"""
function record_trace_event!(trace::SimTrace, world::SimWorld, t::Float64)
    !trace.initialized && init_trace!(trace, world, t)
    if t > trace.t_end
        trace.t_end = t
    end
    if isnan(trace.warmup_time) && world.stats.warmup_complete
        trace.warmup_time = t
    end

    for zid in trace.zone_ids
        zone = get_zone_or_nothing(world, zid)
        zone === nothing && continue

        if trace.record_queues
            ts   = get!(() -> Float64[trace.t_start], trace.queue_times, zid)
            qs   = get!(() -> Int[0], trace.queue_lengths, zid)
            wips = get!(() -> Int[0], trace.wip_lengths, zid)
            q    = zone.queue_length
            wip  = zone.queue_length + zone.busy_servers
            if q != qs[end] || wip != wips[end]
                if t == ts[end]
                    qs[end]   = q
                    wips[end] = wip
                else
                    push!(ts, t)
                    push!(qs, q)
                    push!(wips, wip)
                end
            end
        end

        if trace.record_states
            st = _station_state_symbol(_dominant_station_state(world, zone, zid))
            if !haskey(trace._active_state, zid)
                trace._active_state[zid]   = st
                trace._active_t_start[zid] = t
            else
                prev_st = trace._active_state[zid]
                if st != prev_st
                    t0 = trace._active_t_start[zid]
                    if t > t0
                        push!(trace.gantt, (zone_id = zid, state = prev_st, t_start = t0, t_end = t))
                    end
                    trace._active_state[zid]   = st
                    trace._active_t_start[zid] = t
                end
            end
        end
    end

    if trace.sample_interval > 0.0
        dt = trace.sample_interval
        while trace.next_sample_t <= t
            _capture_trace_snapshot!(trace, world, trace.next_sample_t)
            trace.next_sample_t += dt
        end
    end
    return nothing
end

"""
    finalize_trace!(trace::SimTrace, world::SimWorld, t_end::Float64 = world.time) -> SimTrace

Close all open 7-state Gantt intervals and extend queue/WIP step series cleanly to `t_end`.
Called automatically at the end of `sim_loop!`.
"""
function finalize_trace!(trace::SimTrace, world::SimWorld, t_end::Float64 = world.time)::SimTrace
    trace.finalized && return trace
    !trace.initialized && init_trace!(trace, world, t_end)
    horizon = max(t_end, trace.t_end)
    if trace.sample_interval > 0.0
        dt = trace.sample_interval
        while trace.next_sample_t <= horizon
            _capture_trace_snapshot!(trace, world, trace.next_sample_t)
            trace.next_sample_t += dt
        end
    end

    for zid in trace.zone_ids
        if trace.record_queues && haskey(trace.queue_times, zid)
            ts   = trace.queue_times[zid]
            qs   = trace.queue_lengths[zid]
            wips = trace.wip_lengths[zid]
            if !isempty(ts) && horizon > ts[end]
                push!(ts, horizon)
                push!(qs, qs[end])
                push!(wips, wips[end])
            end
        end
        if trace.record_states && haskey(trace._active_state, zid)
            t0 = trace._active_t_start[zid]
            if horizon > t0
                push!(trace.gantt, (zone_id = zid, state = trace._active_state[zid],
                                    t_start = t0, t_end = horizon))
                trace._active_t_start[zid] = horizon
            end
        end
    end

    trace.t_end = horizon
    trace.finalized = true
    return trace
end

"""
    queue_series(trace::SimTrace, zone_id::Int) -> (times::Vector{Float64}, lengths::Vector{Int})

Return the step-function `(times, queue_lengths)` trajectory recorded for waiting items
in `zone_id`.
"""
function queue_series(trace::SimTrace, zone_id::Int)
    haskey(trace.queue_times, zone_id) ||
        throw(KeyError("Zone $zone_id was not recorded in SimTrace (tracked: $(trace.zone_ids))"))
    return (trace.queue_times[zone_id], trace.queue_lengths[zone_id])
end

"""
    wip_series(trace::SimTrace, zone_id::Int) -> (times::Vector{Float64}, wip::Vector{Int})

Return the step-function `(times, wip)` trajectory (`queue_length + busy_servers`) recorded
for `zone_id`. Its `time_weighted_mean` matches `mean_queue_length(world.zone_stats[zone_id])`.
"""
function wip_series(trace::SimTrace, zone_id::Int)
    haskey(trace.queue_times, zone_id) ||
        throw(KeyError("Zone $zone_id was not recorded in SimTrace (tracked: $(trace.zone_ids))"))
    return (trace.queue_times[zone_id], trace.wip_lengths[zone_id])
end

"""
    zone_gantt_records(trace::SimTrace; zone_ids=Int[], t_end=trace.t_end) -> Vector{NamedTuple}

Return contiguous 7-state Gantt interval records `(zone_id, state, t_start, t_end)` from `trace`.
If `trace` has not been finalized yet, currently open intervals are included up to `t_end`.
"""
function zone_gantt_records(trace::SimTrace;
                            zone_ids::AbstractVector{<:Integer} = Int[],
                            t_end::Real = trace.t_end)::Vector{_GanttRecord}
    filter_set = isempty(zone_ids) ? nothing : Set{Int}(Int.(zone_ids))
    out = _GanttRecord[]
    for rec in trace.gantt
        (filter_set === nothing || rec.zone_id in filter_set) && push!(out, rec)
    end
    if !trace.finalized
        horizon = Float64(t_end)
        for zid in trace.zone_ids
            (filter_set === nothing || zid in filter_set) || continue
            haskey(trace._active_state, zid) || continue
            t0 = trace._active_t_start[zid]
            if horizon > t0
                push!(out, (zone_id = zid, state = trace._active_state[zid],
                            t_start = t0, t_end = horizon))
            end
        end
    end
    return out
end

"""
    time_weighted_mean(times::AbstractVector{<:Real}, values::AbstractVector{<:Real};
                       t_start=first(times), t_end=last(times)) -> Float64

Compute the exact Riemann time-weighted mean ``\\frac{1}{T}\\int_{t_{\\text{start}}}^{t_{\\text{end}}} y(t)\\,dt``
of a right-continuous step function defined by transition timestamps `times` and levels `values`.

# Example
```julia
times = [0.0, 2.0, 10.0]
q     = [0,   5,   1]
time_weighted_mean(times, q; t_end=10.0)  # (0*2 + 5*8) / 10 = 4.0
```
"""
function time_weighted_mean(times::AbstractVector{<:Real},
                            values::AbstractVector{<:Real};
                            t_start::Real = isempty(times) ? 0.0 : first(times),
                            t_end::Real   = isempty(times) ? 0.0 : last(times))::Float64
    n = length(times)
    n == length(values) || throw(DimensionMismatch("times ($n) and values ($(length(values))) must have equal length"))
    n == 0 && return NaN
    lo_bound = Float64(t_start)
    hi_bound = Float64(t_end)
    dur = hi_bound - lo_bound
    dur <= 0.0 && return Float64(values[end])

    acc = 0.0
    @inbounds for i in 1:n
        seg_lo = Float64(times[i])
        seg_hi = i < n ? Float64(times[i + 1]) : hi_bound
        a = max(seg_lo, lo_bound)
        b = min(seg_hi, hi_bound)
        if b > a
            acc += Float64(values[i]) * (b - a)
        end
    end
    return acc / dur
end
