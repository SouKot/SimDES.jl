"""
    failures.jl — Generalized MTBF/MTTR Reliability Engine (V2.2a)

Supports multi-mode failure profiles (`GeneralizedFailureModel`), three clock bases
(`:operating_time`, `:calendar_time`, `:cycle_count`), multiple statistical
distributions (`:exponential`, `:weibull`, `:lognormal`, `:gamma`, `:triangular`,
`:uniform`, `:normal`, `:constant`), and all four `InterruptionPolicy` behaviors
(`INTERRUPT_FINISH_CURRENT`, `INTERRUPT_PREEMPT_RESUME`, `INTERRUPT_PREEMPT_RESTART`,
`INTERRUPT_PREEMPT_SCRAP`).
"""

using Distributions: Gamma

"""
    sample_dist(d::FailureDistSpec, rng::AbstractRNG) -> Float64

Draw a strictly positive duration sample (`>= 1e-9`) from a [`FailureDistSpec`](@ref)
across `:constant`, `:exponential`, `:weibull`, `:lognormal`, `:gamma`, `:triangular`,
`:uniform`, or `:normal` distributions.
"""
@inline function sample_dist(d::FailureDistSpec, rng::AbstractRNG)::Float64
    k = d.kind
    if k === :constant
        return max(1e-9, d.p1)
    elseif k === :exponential
        mean_v = max(1e-9, d.p1)
        return max(1e-9, -mean_v * log(1.0 - rand(rng)))
    elseif k === :weibull
        shape = max(1e-6, d.p1)
        scale = max(1e-9, d.p2)
        loc   = d.p3
        return max(1e-9, loc + scale * (-log(1.0 - rand(rng)))^(1.0 / shape))
    elseif k === :lognormal
        mean_v = max(1e-9, d.p1)
        std_v  = max(1e-9, d.p2)
        sigma2 = log(1.0 + (std_v * std_v) / (mean_v * mean_v))
        mu_ln  = log(mean_v) - 0.5 * sigma2
        return max(1e-9, exp(mu_ln + sqrt(sigma2) * randn(rng)))
    elseif k === :lognormal_log
        mu_ln = d.p1
        sigma = max(0.0, d.p2)
        return max(1e-9, d.p3 + exp(mu_ln + sigma * randn(rng)))
    elseif k === :gamma
        shape = max(1e-6, d.p1)
        scale = max(1e-9, d.p2)
        return max(1e-9, rand(rng, Gamma(shape, scale)))
    elseif k === :triangular
        a = d.p1
        c = clamp(d.p2, a, max(a, d.p3))
        b = max(c, d.p3)
        b <= a + 1e-12 && return max(1e-9, a)
        u = rand(rng)
        fc = (c - a) / (b - a)
        val = u < fc ? (a + sqrt(u * (b - a) * (c - a))) : (b - sqrt((1.0 - u) * (b - a) * (b - c)))
        return max(1e-9, val)
    elseif k === :uniform
        lo = min(d.p1, d.p2)
        hi = max(d.p1, d.p2)
        return max(1e-9, lo + (hi - lo) * rand(rng))
    elseif k === :normal
        return max(1e-9, d.p1 + max(0.0, d.p2) * randn(rng))
    else
        return max(1e-9, d.p1)
    end
end

mutable struct FailureClockState
    profile_idx      :: Int
    remaining_ttf    :: Float64
    work_started_at  :: Float64
    pending_event_id :: UInt64
    cycles_remaining :: Int
    is_down          :: Bool
    down_count       :: Int
end

FailureClockState(idx::Int) = FailureClockState(idx, Inf, NaN, UInt64(0), 0, false, 0)

"""
    FailureRuntime <: AbstractWorldExtension

Stores per-zone failure clock states, active repair profiles, and deferred
`:finish_current` breakdowns cleanly outside core `SimWorld` fields.
"""
mutable struct FailureRuntime <: AbstractWorldExtension
    clocks            :: Dict{Int, Vector{FailureClockState}}
    repairing_queue   :: Dict{Int, Vector{Tuple{Float64, Int}}}   # zid => sorted (ready_t, prof_idx)
    deferred_failures :: Dict{Int, Vector{Tuple{Int, Float64}}}    # zid => (prof_idx, ttr)
end

FailureRuntime() = FailureRuntime(
    Dict{Int, Vector{FailureClockState}}(),
    Dict{Int, Vector{Tuple{Float64, Int}}}(),
    Dict{Int, Vector{Tuple{Int, Float64}}}(),
)

@inline function _get_failure_runtime(world::SimWorld)::FailureRuntime
    return SimCore.get_extension!(world, FailureRuntime) do
        FailureRuntime()
    end
end

function _ensure_zone_failure_clocks!(world::SimWorld, zid::Int, gm::GeneralizedFailureModel, rng::AbstractRNG)
    frt = _get_failure_runtime(world)
    clks = get(frt.clocks, zid, nothing)
    if clks !== nothing && length(clks) == length(gm.profiles)
        return frt, clks
    end
    zrng = get_zone_rng(world, zid, rng)
    clks = FailureClockState[]
    for (idx, prof) in enumerate(gm.profiles)
        c = FailureClockState(idx)
        sample_v = sample_dist(prof.ttf, zrng)
        if prof.clock_mode === :cycle_count
            c.cycles_remaining = max(1, round(Int, sample_v))
        else
            c.remaining_ttf = sample_v
        end
        push!(clks, c)
    end
    frt.clocks[zid] = clks
    return frt, clks
end

"""
    init_failure_clocks!(world, fel, configs, rng, t=0.0)

Seed initial failure timers for all zones configured with `GeneralizedFailureModel`.
(`BernoulliFailure` continues using caller/compiler seeding for full backwards compatibility.)
"""
function init_failure_clocks!(world::SimWorld, fel::FutureEventList,
                              configs::Dict{Int, ZoneConfig}, rng::AbstractRNG, t::Float64 = 0.0)
    for (zid, cfg) in configs
        cfg.failures isa GeneralizedFailureModel || continue
        z = get_zone_or_nothing(world, zid)
        z === nothing && continue
        frt, clks = _ensure_zone_failure_clocks!(world, zid, cfg.failures, rng)
        for (idx, prof) in enumerate(cfg.failures.profiles)
            clk = clks[idx]
            if prof.clock_mode === :calendar_time && clk.pending_event_id == UInt64(0) && !clk.is_down
                t_fail = t + clk.remaining_ttf
                clk.pending_event_id = schedule!(fel, ResourceFailure(zid, Float32(idx), t_fail), t_fail)
            end
        end
        if z.busy_servers > 0 && !z.off_shift && !z.is_paused
            _failure_clock_enter_working!(world, fel, zid, z, cfg, rng, t)
        end
    end
    return nothing
end

function _failure_clock_enter_working!(world::SimWorld, fel::FutureEventList,
                                       zid::Int, zone::ZoneState, cfg::ZoneConfig,
                                       rng::AbstractRNG, t::Float64)
    cfg.failures isa GeneralizedFailureModel || return nothing
    zone.off_shift && return nothing
    zone.is_paused && return nothing
    isempty(zone.in_service) && return nothing
    frt, clks = _ensure_zone_failure_clocks!(world, zid, cfg.failures, rng)
    for (idx, prof) in enumerate(cfg.failures.profiles)
        prof.clock_mode === :operating_time || continue
        clk = clks[idx]
        clk.is_down && continue
        clk.pending_event_id != UInt64(0) && continue
        rem = clk.remaining_ttf > 0.0 ? clk.remaining_ttf : 1e-6
        clk.work_started_at = t
        t_fail = t + rem
        clk.pending_event_id = schedule!(fel, ResourceFailure(zid, Float32(idx), t_fail), t_fail)
    end
    return nothing
end

function _failure_clock_exit_working!(world::SimWorld, fel::FutureEventList,
                                      zid::Int, zone::ZoneState, cfg::ZoneConfig, t::Float64)
    cfg.failures isa GeneralizedFailureModel || return nothing
    frt = SimCore.get_extension(world, FailureRuntime)
    frt === nothing && return nothing
    clks = get(frt.clocks, zid, nothing)
    clks === nothing && return nothing
    for (idx, prof) in enumerate(cfg.failures.profiles)
        prof.clock_mode === :operating_time || continue
        clk = clks[idx]
        if clk.pending_event_id != UInt64(0)
            if !isnan(clk.work_started_at)
                elapsed = max(0.0, t - clk.work_started_at)
                clk.remaining_ttf = max(1e-9, clk.remaining_ttf - elapsed)
            end
            cancel!(fel, clk.pending_event_id)
            clk.pending_event_id = UInt64(0)
            clk.work_started_at = NaN
        end
    end
    return nothing
end

function _failure_clock_on_shift_pause!(world::SimWorld, fel::FutureEventList,
                                        zid::Int, zone::ZoneState, cfg::ZoneConfig, t::Float64)
    cfg.failures isa GeneralizedFailureModel || return nothing
    _failure_clock_exit_working!(world, fel, zid, zone, cfg, t)
    frt = SimCore.get_extension(world, FailureRuntime)
    frt === nothing && return nothing
    clks = get(frt.clocks, zid, nothing)
    clks === nothing && return nothing
    for (idx, prof) in enumerate(cfg.failures.profiles)
        if prof.clock_mode === :calendar_time && prof.pause_off_shift && clk_valid(clks[idx])
            clk = clks[idx]
            rem = max(1e-9, clk.remaining_ttf - max(0.0, t - clk.work_started_at))
            clk.remaining_ttf = rem
            cancel!(fel, clk.pending_event_id)
            clk.pending_event_id = UInt64(0)
            clk.work_started_at = t
        end
    end
    return nothing
end
@inline clk_valid(clk::FailureClockState)::Bool = !clk.is_down && clk.pending_event_id != UInt64(0) && !isnan(clk.work_started_at)

function _failure_clock_on_shift_resume!(world::SimWorld, fel::FutureEventList,
                                         zid::Int, zone::ZoneState, cfg::ZoneConfig, rng::AbstractRNG, t::Float64)
    cfg.failures isa GeneralizedFailureModel || return nothing
    frt, clks = _ensure_zone_failure_clocks!(world, zid, cfg.failures, rng)
    for (idx, prof) in enumerate(cfg.failures.profiles)
        clk = clks[idx]
        if prof.clock_mode === :calendar_time && prof.pause_off_shift && !clk.is_down && clk.pending_event_id == UInt64(0)
            clk.work_started_at = t
            t_fail = t + max(1e-9, clk.remaining_ttf)
            clk.pending_event_id = schedule!(fel, ResourceFailure(zid, Float32(idx), t_fail), t_fail)
        end
    end
    if !isempty(zone.in_service) && !zone.off_shift && !zone.is_paused
        _failure_clock_enter_working!(world, fel, zid, zone, cfg, rng, t)
    end
    return nothing
end

function _failure_clock_on_cycle!(world::SimWorld, fel::FutureEventList,
                                  zid::Int, zone::ZoneState, cfg::ZoneConfig,
                                  rng::AbstractRNG, t::Float64)
    cfg.failures isa GeneralizedFailureModel || return nothing
    zone.completed_cycles += 1
    frt, clks = _ensure_zone_failure_clocks!(world, zid, cfg.failures, rng)
    for (idx, prof) in enumerate(cfg.failures.profiles)
        prof.clock_mode === :cycle_count || continue
        clk = clks[idx]
        (clk.is_down || clk.pending_event_id != UInt64(0)) && continue
        clk.cycles_remaining -= 1
        if clk.cycles_remaining <= 0
            clk.pending_event_id = schedule!(fel, ResourceFailure(zid, Float32(idx), t), t)
        end
    end
    return nothing
end
