"""
    loop.jl — Main simulation event loop

`sim_loop!` is the heart of the DES engine. It:
1. Dequeues the minimum-time event from the FEL
2. Calls `throttle!` to honour SimClock speed setting
3. Dispatches to the correct handler via multiple dispatch
4. Repeats until `t_end` or the FEL is empty

Design ref: §7.5 (Option A — serial loop), §7.8 (SimClock integration)
"""

"""
    sim_loop!(world, fel, configs, clock, rng; t_end=Inf, warmup_n=0, pipeline=nothing,
              sync_bufs=nothing, trace=nothing) -> SimStats

Run the DES engine until simulated time `t_end` or the FEL empties.

Returns `world.stats` (a `SimStats` with all collected metrics).

# Arguments
- `world::SimWorld`: mutable simulation state
- `fel::FutureEventList`: future event list (pre-seeded with first arrivals)
- `configs::Dict{Int,ZoneConfig}`: zone configurations
- `clock::SimClock`: speed controller
- `rng::AbstractRNG`: seeded random number generator
- `t_end::Float64`: simulation end time (simulated seconds)
- `warmup_n::Int`: if `> 0`, automatically set `world.stats.warmup_complete = true`
  after this many departures. Default `0` = manual warmup control (backward compat).
- `pipeline::Union{Nothing,StatsPipeline}`: optional streaming statistics pipeline
- `sync_bufs::Union{Nothing,HybridSyncBuffers}`: optional hybrid crowd/fluid coupling buffers
- `trace::Union{Nothing,SimTrace}`: optional opt-in trace recorder for `plot_queue_history`,
  `plot_gantt`, `plot_dashboard`, and `animate_sim` (zero overhead when `nothing`).

# Example (M/M/1 with automatic warmup after 5,000 departures)
```julia
world   = SimWorld()
fel     = FutureEventList()
cfg     = ZoneConfig(id=1, service_dist=exponential_service(3.0),
                     arrival=PoissonArrival(2.0))
configs = Dict(1 => cfg)
build_world!(world, cfg)
clock   = SimClock(Inf)
rng     = Random.MersenneTwister(42)

schedule!(fel, EntityArrival(new_entity_id!(world), 1, rand(rng, Exponential(0.5))), 0.0)

trace = SimTrace()
stats = sim_loop!(world, fel, configs, clock, rng; t_end=10_000.0, warmup_n=5_000, trace=trace)
sm    = sim_summary(stats)
println("L=\$(sm.L)  Wq=\$(sm.Wq)  util=\$(sm.utilization)")
```
"""
function sim_loop!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig},
                   clock::SimClock, rng::AbstractRNG;
                   t_end::Float64 = Inf,
                   warmup_n::Int  = 0,
                   pipeline::Union{Nothing,StatsPipeline}=nothing,
                   sync_bufs::Union{Nothing,HybridSyncBuffers}=nothing,
                   trace::Union{Nothing,SimTrace}=nothing)
    if trace !== nothing && !trace.initialized
        init_trace!(trace, world, world.time)
    end

    prev_cfg_ref = world._configs_synced_ref
    prev_fast = world._fast_loop_ready
    _sync_world_configs!(world, configs)
    try
        q = fel.queue
        cancelled = fel.cancelled
        while true
            node = if Base.isempty(cancelled)
                Base.isempty(q) && break
                pop_node!(q)
            else
                n = safe_dequeue_node!(fel)
                n === nothing && break
                n
            end

            t = node.t
            pe = node.event.packed
            if t > t_end
                SimCore.release_packed_event!(pe)
                break
            end

            throttle!(clock, t)          # honour speed setting (pause / real-time / fastest)
            if trace !== nothing
                _record_trace_snapshots_before!(trace, world, t)
            end
            world.time = t

            _dispatch_packed_pos!(world, fel, configs, rng, pe, t, pipeline, sync_bufs)
            SimCore.release_packed_event!(pe)

            # Automated warmup: flip flag after warmup_n departures
            # world.stats.total_departures is always incremented by record_departure!,
            # even before warmup_complete is true, so this is a reliable trigger.
            if warmup_n > 0 && !world.stats.warmup_complete &&
               world.stats.total_departures >= warmup_n
                world.stats.warmup_complete = true
            end

            if trace !== nothing
                record_trace_event!(trace, world, t)
            end
        end
    finally
        world._configs_synced_ref = prev_cfg_ref
        world._fast_loop_ready = prev_fast
    end

    if isfinite(t_end)
        for (zid, zone) in world.zone_states
            if zone.last_event_time < t_end
                _update_time_averages!(world, zone, zid, t_end; pipeline=pipeline)
            end
        end
    end

    if trace !== nothing
        horizon = isfinite(t_end) ? t_end : world.time
        finalize_trace!(trace, world, horizon)
    end

    return world.stats
end

"""
    step_sim!(world, fel, configs, rng; clock=nothing, pipeline=nothing, sync_bufs=nothing) -> Union{NamedTuple, Nothing}

Execute a single discrete event from the Future Event List (FEL).
Advances `world.time` to the event's timestamp, applies optional clock throttling,
and routes the event through Julia's multiple dispatch.

Returns `(event = cev.inner, t = t)` or `nothing` if the FEL is empty.

# Interactive REPL Example
```julia
# Advance simulation by exactly one event:
step_info = step_sim!(world, fel, configs, rng)
if step_info !== nothing
    println("Processed \$(typeof(step_info.event)) at simulated t = \$(step_info.t)")
end
```
"""
function step_sim!(world::SimWorld, fel::FutureEventList,
                   configs::Dict{Int,ZoneConfig},
                   rng::AbstractRNG;
                   clock::Union{Nothing, SimClock} = nothing,
                   pipeline::Union{Nothing, StatsPipeline} = nothing,
                   sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
                   trace::Union{Nothing, SimTrace} = nothing)
    result = safe_dequeue!(fel)
    result === nothing && return nothing

    cev, t = result
    if clock !== nothing
        throttle!(clock, t)
    end
    if trace !== nothing
        !trace.initialized && init_trace!(trace, world, world.time)
        _record_trace_snapshots_before!(trace, world, t)
    end
    world.time = t

    ev_out = (cev.packed.flags & 0x02) != 0x00 ? cev.inner : nothing
    dispatch_packed!(world, fel, configs, rng, cev.packed, t; pipeline=pipeline, sync_bufs=sync_bufs)
    ev_ret = ev_out === nothing ? cev.inner : ev_out
    SimCore.release_packed_event!(cev.packed)
    if trace !== nothing
        record_trace_event!(trace, world, t)
    end
    return (event = ev_ret, t = t)
end

