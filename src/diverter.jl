# ─────────────────────────────────────────────────────────────────────────────
# diverter.jl — Zero-Code Multi-Output Decision & Routing Hub Runtime (V2.2b)
#
# Supports 8 strategies:
#   :probabilistic, :round_robin, :shortest_queue, :lowest_utilization,
#   :most_free_capacity, :sequence_pattern, :attribute_rules, :by_priority, :custom_hook
# Plus explicit `blocked_behavior`:
#   :block_upstream | :reroute_open | :overflow_port
# ─────────────────────────────────────────────────────────────────────────────

"""
    DiverterConfig

Immutable configuration wrapping a `diverter` zone's output ports, overflow behavior,
switch time, and declarative strategy label.
"""
struct DiverterConfig
    zone_id          :: Int
    strategy         :: Symbol
    blocked_behavior :: Symbol               # :block_upstream | :reroute_open | :overflow_port
    overflow_zone_id :: Int
    switch_time_sec  :: Float64
    out_ports        :: Vector{Tuple{String, Int}}   # ordered (port_id, dest_zone_id)
end

function DiverterConfig(;
    zone_id::Int,
    strategy::Symbol = :probabilistic,
    blocked_behavior::Symbol = :block_upstream,
    overflow_zone_id::Int = 0,
    switch_time_sec::Real = 0.0,
    out_ports::Vector{Tuple{String, Int}} = Tuple{String, Int}[],
)
    blocked_behavior in (:block_upstream, :reroute_open, :overflow_port) ||
        throw(ArgumentError("blocked_behavior must be :block_upstream, :reroute_open, or :overflow_port"))
    return DiverterConfig(
        zone_id, strategy, blocked_behavior, overflow_zone_id,
        max(0.0, Float64(switch_time_sec)), out_ports,
    )
end

"""
    DiverterZoneState

Mutable per-zone telemetry & committed-branch state for a `diverter` zone.
"""
mutable struct DiverterZoneState
    config          :: DiverterConfig
    counts_by_port  :: Dict{String, Int}
    zone_to_port    :: Dict{Int, String}
    committed_dest  :: Dict{UInt64, Int}     # ensures :block_upstream never re-rolls stochastic splits
    on_route_fn     :: Any
    overflow_count  :: Int
    total_routed    :: Int
    last_port       :: String
    last_route_time :: Float64
end

function DiverterZoneState(cfg::DiverterConfig)
    counts = Dict{String, Int}()
    zmap = Dict{Int, String}()
    for (pid, zid) in cfg.out_ports
        counts[pid] = 0
        zid > 0 && (zmap[zid] = pid)
    end
    return DiverterZoneState(cfg, counts, zmap, Dict{UInt64, Int}(), nothing, 0, 0, "", -1.0)
end

"""
    DiverterRuntime <: SimCore.AbstractWorldExtension

World extension holding per-zone `DiverterZoneState` telemetry & blocked-behavior policies.
"""
mutable struct DiverterRuntime <: SimCore.AbstractWorldExtension
    zones :: Dict{Int, DiverterZoneState}
end
DiverterRuntime() = DiverterRuntime(Dict{Int, DiverterZoneState}())

@inline function _get_diverter_runtime(world::SimWorld)::DiverterRuntime
    return SimCore.get_extension!(world, DiverterRuntime) do
        DiverterRuntime()
    end
end

@inline function _get_diverter_state(world::SimWorld, zid::Int)::Union{Nothing, DiverterZoneState}
    d = SimCore.get_extension(world, DiverterRuntime)
    d === nothing && return nothing
    return get(d.zones, zid, nothing)
end

@inline _is_diverter_zone(world::SimWorld, zid::Int)::Bool = _get_diverter_state(world, zid) !== nothing

"""
    register_diverter!(world::SimWorld, cfg::DiverterConfig) -> DiverterZoneState

Register a multi-branch [`DiverterConfig`](@ref) on `world` for `cfg.zone_id`, enabling
declarative routing, switch delays, and blocked-branch policies.
"""
function register_diverter!(world::SimWorld, cfg::DiverterConfig)::DiverterZoneState
    drt = _get_diverter_runtime(world)
    dz = DiverterZoneState(cfg)
    drt.zones[cfg.zone_id] = dz
    return dz
end

@inline function _attr_op_match(val, op::Symbol, target)::Bool
    val === nothing && return op === :ne
    if op === :eq
        return val == target
    elseif op === :ne
        return val != target
    elseif op === :lt
        return (val isa Real && target isa Real) ? (val < target) : (string(val) < string(target))
    elseif op === :le
        return (val isa Real && target isa Real) ? (val <= target) : (string(val) <= string(target))
    elseif op === :gt
        return (val isa Real && target isa Real) ? (val > target) : (string(val) > string(target))
    elseif op === :ge
        return (val isa Real && target isa Real) ? (val >= target) : (string(val) >= string(target))
    elseif op === :in
        target isa AbstractVector || target isa AbstractSet || target isa Tuple ? (val in target) : occursin(string(val), string(target))
    elseif op === :contains
        return occursin(lowercase(string(target)), lowercase(string(val)))
    end
    return false
end

function _eval_attribute_rule_route(world::SimWorld, r::AttributeRuleRoute, entity_id::UInt64)::Int
    attrs = isempty(world.entity_attributes) ? nothing : get(world.entity_attributes, entity_id, nothing)
    for rule in r.rules
        val = attrs === nothing ? nothing : get(attrs, rule.attr, nothing)
        if _attr_op_match(val, rule.op, rule.value)
            return rule.target_zone
        end
    end
    return r.default_zone
end

function _eval_priority_band_route(r::PriorityBandRoute, agent::DESAgent)::Int
    n = min(length(r.min_priorities), length(r.candidates))
    for i in 1:n
        if agent.priority >= r.min_priorities[i]
            return r.candidates[i]
        end
    end
    return r.default_zone
end

@inline function _select_lowest_util_dest(world::SimWorld, cands::Vector{Int}, is_allowed_fn)::Int
    isempty(cands) && return 0
    best_dest = 0
    best_util = Inf
    best_wip = typemax(Int)
    for cid in cands
        is_allowed_fn(cid) || continue
        z = get_zone_or_nothing(world, cid)
        z === nothing && return cid
        util = z.busy_servers / max(1, z.num_servers)
        wip = z.queue_length + z.busy_servers
        if util < best_util - 1e-12 || (abs(util - best_util) <= 1e-12 && wip < best_wip)
            best_util = util
            best_wip = wip
            best_dest = cid
        end
    end
    return best_dest
end

@inline function _select_most_free_dest(world::SimWorld, cands::Vector{Int}, is_allowed_fn)::Int
    isempty(cands) && return 0
    best_dest = 0
    best_free = -1
    best_wip = typemax(Int)
    for cid in cands
        is_allowed_fn(cid) || continue
        z = get_zone_or_nothing(world, cid)
        z === nothing && return cid
        cfg_c = z.cached_config
        cap = cfg_c !== nothing ? cfg_c.capacity : typemax(Int)
        wip = z.queue_length + z.busy_servers
        free_cap = cap == typemax(Int) ? typemax(Int) : max(0, cap - wip)
        if free_cap > best_free || (free_cap == best_free && wip < best_wip)
            best_free = free_cap
            best_wip = wip
            best_dest = cid
        end
    end
    return best_dest
end

function _sample_sequence_pattern_dest(r::SequencePatternRoute; advance::Bool=true)::Int
    isempty(r.candidates) && return 0
    n = length(r.candidates)
    idx = clamp(r.cursor, 1, n)
    dest = r.candidates[idx]
    if advance
        pat = idx <= length(r.pattern) ? max(1, r.pattern[idx]) : 1
        r.step_count += 1
        if r.step_count >= pat
            r.step_count = 0
            r.cursor = mod1(idx + 1, n)
        end
    end
    return dest
end

function _pick_primary_route_dest(
    world::SimWorld,
    rng::AbstractRNG,
    cfg::ZoneConfig,
    entity_id::UInt64,
    agent::DESAgent,
    dz::Union{Nothing, DiverterZoneState};
    mutate::Bool=true,
)::Union{Int, Nothing}
    if dz !== nothing && haskey(dz.committed_dest, entity_id)
        return dz.committed_dest[entity_id]
    end
    if dz !== nothing && dz.on_route_fn !== nothing && !haskey(world.entity_route_overrides, entity_id)
        dz.on_route_fn(world, cfg.id, entity_id, world.time)
    end
    if !isempty(world.entity_route_overrides) && haskey(world.entity_route_overrides, entity_id)
        return Int(world.entity_route_overrides[entity_id])
    end

    r = cfg.routing
    dest = if r isa ExitSystem
        nothing
    elseif r isa FixedRoute
        r.to
    elseif r isa ProbRoute
        sample_destination(r, get_zone_rng(world, cfg.id, rng))
    elseif r isa ShortestQueueRoute
        cands = r.candidates
        isempty(cands) && return nothing
        best = cands[1]; best_load = typemax(Int)
        for cid in cands
            z = get_zone_or_nothing(world, cid)
            if z !== nothing
                load = z.queue_length * 1000 + z.busy_servers
                load < best_load && (best_load = load; best = cid)
            end
        end
        best
    elseif r isa RoundRobinRoute
        isempty(r.candidates) && return nothing
        idx = mod1(r.cursor + 1, length(r.candidates))
        mutate && (r.cursor = idx)
        r.candidates[idx]
    elseif r isa LowestUtilizationRoute
        isempty(r.candidates) && return nothing
        d = _select_lowest_util_dest(world, r.candidates, _ -> true)
        d > 0 ? d : r.candidates[1]
    elseif r isa MostFreeCapacityRoute
        isempty(r.candidates) && return nothing
        d = _select_most_free_dest(world, r.candidates, _ -> true)
        d > 0 ? d : r.candidates[1]
    elseif r isa FirstAvailableRoute
        isempty(r.candidates) && return nothing
        d = _select_first_available_dest(world, r.candidates, _ -> true)
        d > 0 ? d : r.candidates[1]
    elseif r isa SequenceTableRoute
        if r.fallback_dest > 0 && !isempty(dz.config.out_ports)
            next_st = peek_next_sequence_step(world, entity_id)
            if next_st !== nothing && any(p -> p[2] == next_st.zone_id, dz.config.out_ports)
                d = advance_entity_sequence!(world, entity_id; fallback_dest=r.fallback_dest, mutate=mutate)
                d > 0 ? d : nothing
            else
                # Loop / transit tap-off pass-through: keep sequence step unchanged until reaching the target station's diverter
                r.fallback_dest
            end
        else
            d = advance_entity_sequence!(world, entity_id; fallback_dest=r.fallback_dest, mutate=mutate)
            d > 0 ? d : nothing
        end
    elseif r isa SequencePatternRoute
        isempty(r.candidates) && return nothing
        _sample_sequence_pattern_dest(r; advance=mutate)
    elseif r isa AttributeRuleRoute
        _eval_attribute_rule_route(world, r, entity_id)
    elseif r isa PriorityBandRoute
        _eval_priority_band_route(r, agent)
    elseif r isa DynamicPolicyRoute
        isempty(r.candidates) && return nothing
        applicable(r.policy_fn, world, entity_id, agent, r.candidates, rng, world.time) ?
            r.policy_fn(world, entity_id, agent, r.candidates, rng, world.time) :
            r.policy_fn(world, entity_id, agent, r.candidates)
    else
        nothing
    end
    return dest
end

function _diverter_resolve_outlet(
    world::SimWorld,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    station_id::Int,
    cfg::ZoneConfig,
    entity_id::UInt64,
    agent::DESAgent,
    dz::DiverterZoneState,
    t::Float64;
    commit::Bool=true,
)::Tuple{Union{Int, Nothing}, Float64, Bool}
    # If item already has a committed primary choice (for :block_upstream), honor it deterministically
    if haskey(dz.committed_dest, entity_id)
        cd = dz.committed_dest[entity_id]
        w = cd <= 0 ? 0.0 : _dest_wait(world, configs, cd, t; from_zone_id=station_id)
        return (cd <= 0 ? nothing : cd, w, false)
    end

    primary = _pick_primary_route_dest(world, rng, cfg, entity_id, agent, dz; mutate=commit)
    w_prim = (primary === nothing || primary <= 0) ? 0.0 : _dest_wait(world, configs, primary, t; from_zone_id=station_id)

    bb = dz.config.blocked_behavior
    if w_prim == 0.0
        if !isempty(world.entity_route_overrides) && haskey(world.entity_route_overrides, entity_id)
            commit && pop!(world.entity_route_overrides, entity_id)
        end
        return (primary, 0.0, false)
    end

    if bb === :block_upstream
        if commit && primary !== nothing
            dz.committed_dest[entity_id] = primary
        end
        return (primary, w_prim, false)
    elseif bb === :overflow_port
        ov = dz.config.overflow_zone_id
        if ov > 0
            w_ov = _dest_wait(world, configs, ov, t; from_zone_id=station_id)
            if w_ov == 0.0
                return (ov, 0.0, true)
            end
            return (ov, min(w_prim, w_ov), true)
        end
        return (primary, w_prim, false)
    else
        # :reroute_open — scan all configured output ports / candidates for an open target
        dests, _ = _routing_dests(cfg.routing)
        for (_, pid_dest) in dz.config.out_ports
            (pid_dest > 0 && !(pid_dest in dests)) && push!(dests, pid_dest)
        end
        best_wait = w_prim
        for d in dests
            w = _dest_wait(world, configs, d, t; from_zone_id=station_id)
            if w == 0.0
                return (d, 0.0, false)
            end
            w < best_wait && (best_wait = w)
        end
        return (primary, best_wait, false)
    end
end

function _diverter_record_exit!(dz::DiverterZoneState, entity_id::UInt64, dest::Union{Int, Nothing}, was_overflow::Bool, t::Float64 = 0.0)
    delete!(dz.committed_dest, entity_id)
    dz.total_routed += 1
    was_overflow && (dz.overflow_count += 1)
    if dest !== nothing && dest > 0
        pid = get(dz.zone_to_port, dest, "")
        if !isempty(pid)
            dz.counts_by_port[pid] = get(dz.counts_by_port, pid, 0) + 1
            dz.last_port = pid
            dz.last_route_time = t
        end
    else
        for (pid, zid) in dz.config.out_ports
            if zid <= 0
                dz.counts_by_port[pid] = get(dz.counts_by_port, pid, 0) + 1
                dz.last_port = pid
                dz.last_route_time = t
                break
            end
        end
    end
    return nothing
end
