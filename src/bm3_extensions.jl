# ─────────────────────────────────────────────────────────────────────────────
# bm3_extensions.jl — Declarative Service Rules, Multi-Step Routing Sequences,
# First-Available Routing, and Online Per-Sink / Per-Entity-Type Exit Stats.
#
# All runtime state lives inside modular SimCore.AbstractWorldExtension objects
# so simple single-type models incur zero extra allocations or branch overhead,
# and ConservativePDESEngine partitions/merges them cleanly across SubModels.
# ─────────────────────────────────────────────────────────────────────────────

# ── 1. Additional Declarative Routing Policies ────────────────────────────────

"""
    FirstAvailableRoute(candidates::Vector{Int}) <: RoutingPolicy

Ordered preference routing policy: scans `candidates` in order and routes to the
first downstream zone that currently has an idle server (`busy_servers < num_servers`)
and free capacity; if all candidates are busy, picks the candidate with the lowest
total load (`queue_length + busy_servers`), breaking ties in candidate order.

Ideal for heterogeneous parallel machines (e.g., preferring a newer `0.8×` machine
over an older `1.0×` machine whenever available).
"""
struct FirstAvailableRoute <: RoutingPolicy
    candidates :: Vector{Int}
end

"""
    SequenceTableRoute(fallback_dest::Int = 0, candidate_zones::Vector{Int} = Int[]) <: RoutingPolicy

Declarative multi-step routing policy driven by [`RoutingSequenceExtension`](@ref).
When an entity finishes at a zone using `SequenceTableRoute`, it advances its
1-based sequence step and routes to the next station's zone ID in its assigned
routing sequence (or `fallback_dest` / system exit once the sequence completes).
`candidate_zones` lists all possible target zones reachable via sequences so
PDES partitioning and upstream backpressure notifications discover every edge.
"""
struct SequenceTableRoute <: RoutingPolicy
    fallback_dest   :: Int
    candidate_zones :: Vector{Int}
end
SequenceTableRoute(fallback_dest::Int = 0) = SequenceTableRoute(fallback_dest, Int[])

@inline function _select_first_available_dest(world::SimWorld, cands::Vector{Int}, is_allowed_fn)::Int
    isempty(cands) && return 0
    # Pass 1: first candidate in priority order with an idle server and empty queue
    for cid in cands
        is_allowed_fn(cid) || continue
        z = get_zone_or_nothing(world, cid)
        z === nothing && return cid
        if !z.is_paused && !z.off_shift && z.num_servers > 0 &&
           z.busy_servers < z.num_servers && z.queue_length == 0
            return cid
        end
    end
    # Pass 2: fallback to lowest WIP (breaking ties by candidate order)
    best_dest = 0
    best_load = typemax(Int)
    for cid in cands
        is_allowed_fn(cid) || continue
        z = get_zone_or_nothing(world, cid)
        z === nothing && return cid
        load = z.queue_length * 1000 + z.busy_servers
        if load < best_load
            best_load = load
            best_dest = cid
        end
    end
    return best_dest > 0 ? best_dest : cands[1]
end

# ── 2. Declarative Per-Zone Service Time Rules (Zero-Alloc FailureDistSpec) ───

"""
    ZoneServiceRules

Per-zone declarative service-time overrides:
- `speed_factor::Float64`: multiplicative processing-time factor (e.g. `0.8` for a
  machine that is 20% faster than baseline; default `1.0`).
- `by_type::Dict{Symbol, FailureDistSpec}`: zero-allocation distribution overrides
  keyed by `Symbol(entity_type)` (falls back to `ZoneConfig.service_dist` when absent).
"""
struct ZoneServiceRules
    speed_factor :: Float64
    by_type      :: Dict{Symbol, FailureDistSpec}
end

"""
    ServiceTimeRuleExtension <: SimCore.AbstractWorldExtension

Dense integer-indexed storage for declarative per-entity-type service times and
machine `speed_factor` multipliers across zones.
"""
mutable struct ServiceTimeRuleExtension <: SimCore.AbstractWorldExtension
    by_zone    :: Vector{Union{Nothing, ZoneServiceRules}}
    str_to_sym :: Dict{String, Symbol}
end
ServiceTimeRuleExtension() = ServiceTimeRuleExtension(Union{Nothing, ZoneServiceRules}[], Dict{String, Symbol}())
ServiceTimeRuleExtension(by_zone::Vector{Union{Nothing, ZoneServiceRules}}) =
    ServiceTimeRuleExtension(by_zone, Dict{String, Symbol}())

@inline function _get_service_rule_ext(world::SimWorld)::Union{Nothing, ServiceTimeRuleExtension}
    isempty(world.extensions) && return nothing
    return SimCore.get_extension(world, ServiceTimeRuleExtension)
end

"""
    register_zone_service_rules!(world::SimWorld, zone_id::Int; speed_factor=1.0, by_type=Dict{Symbol, FailureDistSpec}())

Register declarative per-entity-type service-time distributions and/or a machine
`speed_factor` multiplier on `zone_id`. PDES-safe and zero-allocation at runtime.
"""
function register_zone_service_rules!(
    world::SimWorld,
    zone_id::Int;
    speed_factor::Real = 1.0,
    by_type::Dict{Symbol, FailureDistSpec} = Dict{Symbol, FailureDistSpec}(),
)
    zone_id > 0 || return nothing
    ext = SimCore.get_extension!(world, ServiceTimeRuleExtension) do
        ServiceTimeRuleExtension()
    end
    if zone_id > length(ext.by_zone)
        old_n = length(ext.by_zone)
        resize!(ext.by_zone, zone_id)
        for i in (old_n + 1):zone_id
            ext.by_zone[i] = nothing
        end
    end
    sf = max(1e-6, Float64(speed_factor))
    ext.by_zone[zone_id] = ZoneServiceRules(sf, copy(by_type))
    for k in keys(by_type)
        ext.str_to_sym[String(k)] = k
    end
    return ext.by_zone[zone_id]
end

@inline function _get_zone_service_rules(world::SimWorld, zone_id::Int)::Union{Nothing, ZoneServiceRules}
    ext = _get_service_rule_ext(world)
    ext === nothing && return nothing
    (zone_id > 0 && zone_id <= length(ext.by_zone)) || return nothing
    return @inbounds ext.by_zone[zone_id]
end

@inline function _intern_type_sym(cache::Dict{String, Symbol}, raw)::Symbol
    raw isa Symbol && return raw
    if raw isa String
        s = get(cache, raw, Symbol(""))
        s !== Symbol("") && return s
        sym = Symbol(raw)
        cache[raw] = sym
        return sym
    end
    return Symbol(string(raw))
end

@inline function _entity_type_symbol(world::SimWorld, entity_id::UInt64, cache::Dict{String, Symbol})::Symbol
    isempty(world.entity_attributes) && return Symbol("")
    attrs = get(world.entity_attributes, entity_id, nothing)
    attrs === nothing && return Symbol("")
    raw = get(attrs, "entity_type", get(attrs, "type", nothing))
    raw === nothing && return Symbol("")
    return _intern_type_sym(cache, raw)
end

@inline function _entity_type_symbol(world::SimWorld, entity_id::UInt64)::Symbol
    isempty(world.entity_attributes) && return Symbol("")
    attrs = get(world.entity_attributes, entity_id, nothing)
    attrs === nothing && return Symbol("")
    raw = get(attrs, "entity_type", get(attrs, "type", nothing))
    raw === nothing && return Symbol("")
    return raw isa Symbol ? raw : Symbol(string(raw))
end

# ── 3. Declarative Multi-Step Routing Sequences ───────────────────────────────

"""
    SequenceStepSpec

Single step inside a declarative multi-step entity routing sequence:
- `zone_id::Int`: target `SimDES` zone ID (`0` = exit system)
- `element_id::String`: human-readable station/element ID
- `service_override::Union{Nothing, FailureDistSpec}`: optional per-step service time
  override sampled at this visit (enabling re-entrant visits to the same cell with
  different processing times, e.g. Kelton Model 7-1 Part 2 at Cell 2).
"""
struct SequenceStepSpec
    zone_id          :: Int
    element_id       :: String
    service_override :: Union{Nothing, FailureDistSpec}
end

"""
    RoutingSequenceExtension <: SimCore.AbstractWorldExtension

World extension holding immutable named multi-step routing sequences and per-entity
1-based step cursors. Supports re-entrant job shops declaratively (zero hooks)
and migrates `(seq_id, step)` automatically across `ConservativePDESEngine` cuts.
"""
mutable struct RoutingSequenceExtension <: SimCore.AbstractWorldExtension
    sequences       :: Dict{Symbol, Vector{SequenceStepSpec}}
    type_to_seq     :: Dict{Symbol, Symbol}
    entity_progress :: Dict{UInt64, Tuple{Symbol, Int}}   # entity_id => (seq_id, current_1based_step)
    str_to_sym      :: Dict{String, Symbol}
end
RoutingSequenceExtension() = RoutingSequenceExtension(
    Dict{Symbol, Vector{SequenceStepSpec}}(),
    Dict{Symbol, Symbol}(),
    Dict{UInt64, Tuple{Symbol, Int}}(),
    Dict{String, Symbol}(),
)
RoutingSequenceExtension(
    sequences::Dict{Symbol, Vector{SequenceStepSpec}},
    type_to_seq::Dict{Symbol, Symbol},
    entity_progress::Dict{UInt64, Tuple{Symbol, Int}},
) = RoutingSequenceExtension(sequences, type_to_seq, entity_progress, Dict{String, Symbol}())

@inline function _get_routing_seq_ext(world::SimWorld)::Union{Nothing, RoutingSequenceExtension}
    isempty(world.extensions) && return nothing
    return SimCore.get_extension(world, RoutingSequenceExtension)
end

"""
    register_routing_sequence!(world::SimWorld, seq_id::Symbol, steps::Vector{SequenceStepSpec}; entity_type::Symbol = seq_id)

Register a named multi-step routing sequence on `world` and optionally associate it
as the default sequence for `entity_type`.
"""
function register_routing_sequence!(
    world::SimWorld,
    seq_id::Symbol,
    steps::Vector{SequenceStepSpec};
    entity_type::Symbol = seq_id,
)
    ext = SimCore.get_extension!(world, RoutingSequenceExtension) do
        RoutingSequenceExtension()
    end
    ext.sequences[seq_id] = copy(steps)
    ext.str_to_sym[String(seq_id)] = seq_id
    if entity_type !== Symbol("")
        ext.type_to_seq[entity_type] = seq_id
        ext.str_to_sym[String(entity_type)] = entity_type
    end
    return steps
end

function _resolve_entity_seq_state(ext::RoutingSequenceExtension, world::SimWorld, entity_id::UInt64)::Tuple{Symbol, Int}
    prog = get(ext.entity_progress, entity_id, nothing)
    prog !== nothing && return prog
    # Auto-bind from entity_attributes["routing_sequence"] or entity_type
    seq_sym = Symbol("")
    if !isempty(world.entity_attributes)
        attrs = get(world.entity_attributes, entity_id, nothing)
        if attrs !== nothing
            raw_seq = get(attrs, "routing_sequence", nothing)
            if raw_seq !== nothing
                s = _intern_type_sym(ext.str_to_sym, raw_seq)
                haskey(ext.sequences, s) && (seq_sym = s)
            end
            if seq_sym === Symbol("")
                et = _entity_type_symbol(world, entity_id, ext.str_to_sym)
                seq_sym = get(ext.type_to_seq, et, haskey(ext.sequences, et) ? et : Symbol(""))
            end
        end
    end
    if seq_sym !== Symbol("")
        ext.entity_progress[entity_id] = (seq_sym, 0)
        return (seq_sym, 0)
    end
    return (Symbol(""), 0)
end

"""
    get_entity_sequence(world::SimWorld, entity_id::UInt64) -> Symbol

Return the active routing sequence ID assigned to `entity_id` (or `Symbol("")` if none).
"""
function get_entity_sequence(world::SimWorld, entity_id::UInt64)::Symbol
    ext = _get_routing_seq_ext(world)
    ext === nothing && return Symbol("")
    seq_sym, _ = _resolve_entity_seq_state(ext, world, entity_id)
    return seq_sym
end

"""
    set_entity_sequence!(world::SimWorld, entity_id::UInt64, seq_id::Symbol; step::Int = 0)

Assign or switch `entity_id`'s active routing sequence to `seq_id` at 1-based `step`
(`0` means the next sequence dispatch enters step `1`).
"""
function set_entity_sequence!(world::SimWorld, entity_id::UInt64, seq_id::Symbol; step::Int = 0)
    ext = SimCore.get_extension!(world, RoutingSequenceExtension) do
        RoutingSequenceExtension()
    end
    ext.entity_progress[entity_id] = (seq_id, max(0, step))
    SimCore.set_entity_attribute!(world, entity_id, "routing_sequence", String(seq_id))
    SimCore.set_entity_attribute!(world, entity_id, "sequence_step", max(0, step))
    return nothing
end

"""
    get_entity_sequence_step(world::SimWorld, entity_id::UInt64) -> Int

Return the entity's current 1-based step index inside its routing sequence (`0` before step 1).
"""
function get_entity_sequence_step(world::SimWorld, entity_id::UInt64)::Int
    ext = _get_routing_seq_ext(world)
    ext === nothing && return 0
    _, st = _resolve_entity_seq_state(ext, world, entity_id)
    return st
end

"""
    set_entity_sequence_step!(world::SimWorld, entity_id::UInt64, step::Int)

Update `entity_id`'s current 1-based step index inside its assigned routing sequence.
"""
function set_entity_sequence_step!(world::SimWorld, entity_id::UInt64, step::Int)
    ext = _get_routing_seq_ext(world)
    ext === nothing && return nothing
    seq_sym, _ = _resolve_entity_seq_state(ext, world, entity_id)
    seq_sym === Symbol("") && return nothing
    s_new = max(0, step)
    ext.entity_progress[entity_id] = (seq_sym, s_new)
    SimCore.set_entity_attribute!(world, entity_id, "sequence_step", s_new)
    return nothing
end

"""
    peek_next_sequence_step(world::SimWorld, entity_id::UInt64) -> Union{Nothing, SequenceStepSpec}

Inspect the next [`SequenceStepSpec`](@ref) for `entity_id` without advancing its cursor.
"""
function peek_next_sequence_step(world::SimWorld, entity_id::UInt64)::Union{Nothing, SequenceStepSpec}
    ext = _get_routing_seq_ext(world)
    ext === nothing && return nothing
    seq_sym, cur_step = _resolve_entity_seq_state(ext, world, entity_id)
    seq_sym === Symbol("") && return nothing
    steps = get(ext.sequences, seq_sym, nothing)
    steps === nothing && return nothing
    nxt = cur_step + 1
    (nxt >= 1 && nxt <= length(steps)) || return nothing
    return @inbounds steps[nxt]
end

"""
    advance_entity_sequence!(world::SimWorld, entity_id::UInt64; fallback_dest::Int = 0, mutate::Bool = true) -> Int

Resolve (and optionally advance) the next destination zone ID for `entity_id` from
[`RoutingSequenceExtension`](@ref). Returns `fallback_dest` (`0` = exit) when finished.
"""
function advance_entity_sequence!(
    world::SimWorld,
    entity_id::UInt64;
    fallback_dest::Int = 0,
    mutate::Bool = true,
)::Int
    ext = _get_routing_seq_ext(world)
    ext === nothing && return fallback_dest
    seq_sym, cur_step = _resolve_entity_seq_state(ext, world, entity_id)
    seq_sym === Symbol("") && return fallback_dest
    steps = get(ext.sequences, seq_sym, nothing)
    steps === nothing && return fallback_dest
    nxt = cur_step + 1
    if nxt >= 1 && nxt <= length(steps)
        mutate && (ext.entity_progress[entity_id] = (seq_sym, nxt))
        return @inbounds steps[nxt].zone_id
    end
    mutate && (ext.entity_progress[entity_id] = (seq_sym, length(steps) + 1))
    return fallback_dest
end

@inline function _current_step_service_override(world::SimWorld, entity_id::UInt64)::Union{Nothing, FailureDistSpec}
    ext = _get_routing_seq_ext(world)
    ext === nothing && return nothing
    prog = get(ext.entity_progress, entity_id, nothing)
    prog === nothing && return nothing
    seq_sym, cur_step = prog
    cur_step >= 1 || return nothing
    steps = get(ext.sequences, seq_sym, nothing)
    steps === nothing && return nothing
    cur_step <= length(steps) || return nothing
    return @inbounds steps[cur_step].service_override
end

@inline function _cleanup_entity_sequence!(world::SimWorld, entity_id::UInt64)
    ext = _get_routing_seq_ext(world)
    ext !== nothing && delete!(ext.entity_progress, entity_id)
    return nothing
end

# ── 4. Online Per-Sink & Per-Entity-Type Exit Statistics (Zero History Arrays) ─

"""
    OnlineSojournBucket

O(1) online Welford / sum accumulator for departure count, mean sojourn time,
and wait time — zero per-entity history arrays.
"""
mutable struct OnlineSojournBucket
    count       :: Int
    sojourn_sum :: Float64
    sojourn_m2  :: Float64
    wait_sum    :: Float64
end
OnlineSojournBucket() = OnlineSojournBucket(0, 0.0, 0.0, 0.0)

@inline function _record_bucket!(b::OnlineSojournBucket, sojourn_s::Float64, wait_s::Float64 = 0.0)
    old_n = b.count
    old_mean = old_n > 0 ? (b.sojourn_sum / old_n) : 0.0
    new_n = old_n + 1
    b.count = new_n
    b.sojourn_sum += sojourn_s
    new_mean = b.sojourn_sum / new_n
    b.sojourn_m2 += (sojourn_s - old_mean) * (sojourn_s - new_mean)
    b.wait_sum += wait_s
    return b
end

@inline function _merge_bucket!(dst::OnlineSojournBucket, src::OnlineSojournBucket)
    src.count == 0 && return dst
    if dst.count == 0
        dst.count = src.count
        dst.sojourn_sum = src.sojourn_sum
        dst.sojourn_m2 = src.sojourn_m2
        dst.wait_sum = src.wait_sum
        return dst
    end
    n1 = dst.count
    n2 = src.count
    m1 = dst.sojourn_sum / n1
    m2 = src.sojourn_sum / n2
    delta = m2 - m1
    ntot = n1 + n2
    dst.count = ntot
    dst.sojourn_sum += src.sojourn_sum
    dst.sojourn_m2 += src.sojourn_m2 + delta * delta * (Float64(n1) * Float64(n2) / Float64(ntot))
    dst.wait_sum += src.wait_sum
    return dst
end

"""
    EntityTypeExitStatsExtension <: SimCore.AbstractWorldExtension

Online per-`entity_type` and per-sink exit departure & sojourn accumulators.
Respects warm-up resets (`reset_exit_stats!`) and merges losslessly across PDES shards.
"""
mutable struct EntityTypeExitStatsExtension <: SimCore.AbstractWorldExtension
    by_entity_type :: Dict{Symbol, OnlineSojournBucket}
    by_sink_zone   :: Dict{Int, OnlineSojournBucket}
    sink_names     :: Dict{Int, String}
    str_to_sym     :: Dict{String, Symbol}
end
EntityTypeExitStatsExtension() = EntityTypeExitStatsExtension(
    Dict{Symbol, OnlineSojournBucket}(),
    Dict{Int, OnlineSojournBucket}(),
    Dict{Int, String}(),
    Dict{String, Symbol}(),
)
EntityTypeExitStatsExtension(
    by_entity_type::Dict{Symbol, OnlineSojournBucket},
    by_sink_zone::Dict{Int, OnlineSojournBucket},
    sink_names::Dict{Int, String},
) = EntityTypeExitStatsExtension(by_entity_type, by_sink_zone, sink_names, Dict{String, Symbol}())

"""
    ensure_exit_stats_extension!(world::SimWorld) -> EntityTypeExitStatsExtension

Ensure [`EntityTypeExitStatsExtension`](@ref) is attached to `world`.
"""
@inline function ensure_exit_stats_extension!(world::SimWorld)::EntityTypeExitStatsExtension
    return SimCore.get_extension!(world, EntityTypeExitStatsExtension) do
        EntityTypeExitStatsExtension()
    end
end

"""
    register_sink_zone_name!(world::SimWorld, sink_zone_id::Int, sink_name::String)

Associate a human-readable sink element ID with `sink_zone_id` for per-sink KPI reporting.
"""
function register_sink_zone_name!(world::SimWorld, sink_zone_id::Int, sink_name::String)
    ext = ensure_exit_stats_extension!(world)
    ext.sink_names[sink_zone_id] = sink_name
    get!(ext.by_sink_zone, sink_zone_id) do
        OnlineSojournBucket()
    end
    return ext
end

@inline function _record_entity_exit_buckets!(
    world::SimWorld,
    entity_id::UInt64,
    sink_zone_id::Int,
    sojourn_s::Float64,
    wait_s::Float64 = 0.0,
)
    isempty(world.extensions) && return nothing
    ext = SimCore.get_extension(world, EntityTypeExitStatsExtension)
    ext === nothing && return nothing
    sys_zs = get_system_zone_stats_fast(world)
    (sys_zs !== nothing && !sys_zs.warmup_complete) && return nothing
    if sink_zone_id > 0
        sb = get!(ext.by_sink_zone, sink_zone_id) do
            OnlineSojournBucket()
        end
        _record_bucket!(sb, sojourn_s, wait_s)
    end
    et_sym = _entity_type_symbol(world, entity_id, ext.str_to_sym)
    if et_sym !== Symbol("")
        eb = get!(ext.by_entity_type, et_sym) do
            OnlineSojournBucket()
        end
        _record_bucket!(eb, sojourn_s, wait_s)
    end
    return nothing
end

"""
    reset_exit_stats!(world::SimWorld)

Clear online per-sink and per-entity-type exit buckets (called at warm-up completion).
"""
function reset_exit_stats!(world::SimWorld)
    isempty(world.extensions) && return nothing
    ext = SimCore.get_extension(world, EntityTypeExitStatsExtension)
    ext === nothing && return nothing
    for b in values(ext.by_entity_type)
        b.count = 0; b.sojourn_sum = 0.0; b.sojourn_m2 = 0.0; b.wait_sum = 0.0
    end
    for b in values(ext.by_sink_zone)
        b.count = 0; b.sojourn_sum = 0.0; b.sojourn_m2 = 0.0; b.wait_sum = 0.0
    end
    return nothing
end
