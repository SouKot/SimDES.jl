"""
    setup.jl — Sequence-Dependent Changeover / Setup Matrix Runtime (V2.2a)

Provides first-class `:SETUP` phase separation (`SetupComplete` / `EV_SETUP_COMPLETE`),
wildcard changeover table resolution, and setup interruption accounting so setup durations
never corrupt `Working` utilization metrics.
"""

mutable struct SetupRuntime <: AbstractWorldExtension
    pending_families :: Dict{Tuple{Int, UInt64}, Symbol}
end
SetupRuntime() = SetupRuntime(Dict{Tuple{Int, UInt64}, Symbol}())

@inline function _get_setup_runtime(world::SimWorld)::SetupRuntime
    return SimCore.get_extension!(world, SetupRuntime) do
        SetupRuntime()
    end
end

@inline function _extract_entity_setup_family(world::SimWorld, entity_id::UInt64, key::Symbol)::Symbol
    isempty(world.entity_attributes) && return Symbol("")
    attrs = get(world.entity_attributes, entity_id, nothing)
    attrs === nothing && return Symbol("")
    k_str = string(key)
    val = get(attrs, k_str, nothing)
    val === nothing && return Symbol("")
    s = strip(string(val))
    isempty(s) && return Symbol("")
    return Symbol(s)
end

"""
    evaluate_setup_duration(world, zone, cfg, zone_id, entity_id, rng) -> (dur::Float64, target_family::Symbol)

Compute sequence-dependent changeover duration (and target SKU/family symbol).
Priority:
1. Hook override `world.zone_setup_time[(zone_id, entity_id)]`
2. Declarative `cfg.setup_policy` matrix: exact `(from, to)` -> same family `0.0` ->
   `(:*, to)` -> `(from, :*)` -> `default_changeover`.
"""
function evaluate_setup_duration(world::SimWorld, zone::ZoneState, cfg::ZoneConfig,
                                 zone_id::Int, entity_id::UInt64, rng::AbstractRNG)::Tuple{Float64, Symbol}
    extra_setup = if !isempty(world.zone_setup_time) && haskey(world.zone_setup_time, (zone_id, entity_id))
        pop!(world.zone_setup_time, (zone_id, entity_id))
    else
        0.0
    end
    sp = cfg.setup_policy
    if sp === nothing
        return (max(0.0, extra_setup), Symbol(""))
    end
    to_fam = _extract_entity_setup_family(world, entity_id, sp.attribute_key)
    from_fam = zone.last_setup_family
    if to_fam === Symbol("")
        return (max(0.0, extra_setup), from_fam)
    end
    if from_fam === Symbol("") && !sp.first_part_setup
        return (max(0.0, extra_setup), to_fam)
    end
    from_key = from_fam === Symbol("") ? :__init__ : from_fam
    mat = sp.matrix
    spec = get(mat, (from_key, to_fam), nothing)
    if spec === nothing
        if from_key === to_fam
            return (max(0.0, extra_setup), to_fam)
        end
        spec = get(mat, (:*, to_fam), nothing)
        spec === nothing && (spec = get(mat, (from_key, :*), nothing))
        spec === nothing && (spec = sp.default_changeover)
    end
    mat_dur = spec === nothing ? 0.0 : sample_dist(spec, get_zone_rng(world, zone_id, rng))
    return (max(0.0, mat_dur + extra_setup), to_fam)
end
