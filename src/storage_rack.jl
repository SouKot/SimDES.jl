# ─────────────────────────────────────────────────────────────────────────────
# storage_rack.jl — 3D Addressable Bay × Level × Depth Storage Rack Runtime (V2.2c)
#
# Supports 7 putaway policies, 6 retrieval policies, 3 depth disciplines
# (:single_deep, :lifo_deep, :fifo_flow), minimum dwell / curing time via
# RackReadyEvent, lift/reach timing, optional resource pool putaway/retrieval,
# exact 3D (bay, level, depth) world coordinates, and downstream backpressure.
# ─────────────────────────────────────────────────────────────────────────────

"""
    RackSlot

One addressable cell `(bay, level, depth)` inside a `StorageRackRuntime`.
"""
mutable struct RackSlot
    slot_idx    :: Int
    bay         :: Int
    level       :: Int
    depth       :: Int
    entity_id   :: UInt64
    sku         :: String
    stored_at   :: Float64
    ready_at    :: Float64
    reserved_by :: UInt64
end

"""
    StorageRackConfig(; zone_id, bays=4, levels=3, depth=1, depth_mode=:single_deep,
                      putaway_policy=:first_open, retrieval_policy=:fifo,
                      sku_zone_map=Dict(), min_dwell_sec=0.0, ...)

Immutable 3D warehouse rack configuration (`bays × levels × depth`) with putaway/retrieval
policies, lift/reach timings, and optional ABC `sku_zone_map` slotting.
"""
struct StorageRackConfig
    zone_id                  :: Int
    bays                     :: Int
    levels                   :: Int
    depth                    :: Int
    bay_width_m              :: Float64
    level_height_m           :: Float64
    slot_depth_m             :: Float64
    double_sided             :: Bool
    depth_mode               :: Symbol   # :single_deep | :lifo_deep | :fifo_flow
    putaway_policy           :: Symbol   # :first_open | :closest_to_infeed | :lowest_level_first | :same_sku_bay | :by_sku_zone | :random_open | :custom_hook
    retrieval_policy         :: Symbol   # :fifo | :lifo | :fefo | :oldest_dwell | :by_sku_match | :custom_hook
    sku_attr                 :: String
    expiry_attr              :: String
    sku_zone_map             :: Dict{String, Tuple{Int, Int}}
    min_dwell_sec            :: Float64
    base_lift_time_sec       :: Float64
    lift_time_per_level_sec  :: Float64
    reach_time_per_depth_sec :: Float64
    putaway_resource_pool    :: Symbol
    retrieve_resource_pool   :: Symbol
    infeed_side              :: Symbol   # :west | :east
    base_pos                 :: NTuple{3, Float64}
    rotation_z               :: Float64
end

function StorageRackConfig(;
    zone_id::Int,
    bays::Int = 4,
    levels::Int = 3,
    depth::Int = 1,
    bay_width_m::Real = 1.2,
    level_height_m::Real = 1.4,
    slot_depth_m::Real = 1.2,
    double_sided::Bool = false,
    depth_mode::Symbol = :single_deep,
    putaway_policy::Symbol = :first_open,
    retrieval_policy::Symbol = :fifo,
    sku_attr::AbstractString = "sku",
    expiry_attr::AbstractString = "expiry",
    sku_zone_map::Dict{String, Tuple{Int, Int}} = Dict{String, Tuple{Int, Int}}(),
    min_dwell_sec::Real = 0.0,
    base_lift_time_sec::Real = 0.0,
    lift_time_per_level_sec::Real = 0.0,
    reach_time_per_depth_sec::Real = 0.0,
    putaway_resource_pool::Union{Symbol, AbstractString} = Symbol(""),
    retrieve_resource_pool::Union{Symbol, AbstractString} = Symbol(""),
    infeed_side::Symbol = :west,
    base_pos::NTuple{3, Float64} = (0.0, 0.0, 0.0),
    rotation_z::Real = 0.0,
)
    d = max(1, depth)
    dm = d == 1 ? :single_deep : depth_mode
    pp = putaway_resource_pool isa Symbol ? putaway_resource_pool : Symbol(putaway_resource_pool)
    rp = retrieve_resource_pool isa Symbol ? retrieve_resource_pool : Symbol(retrieve_resource_pool)
    return StorageRackConfig(
        zone_id, max(1, bays), max(1, levels), d,
        max(0.2, Float64(bay_width_m)),
        max(0.2, Float64(level_height_m)),
        max(0.2, Float64(slot_depth_m)),
        double_sided, dm, putaway_policy, retrieval_policy,
        String(sku_attr), String(expiry_attr), copy(sku_zone_map),
        max(0.0, Float64(min_dwell_sec)),
        max(0.0, Float64(base_lift_time_sec)),
        max(0.0, Float64(lift_time_per_level_sec)),
        max(0.0, Float64(reach_time_per_depth_sec)),
        pp, rp, infeed_side, base_pos, Float64(rotation_z),
    )
end

"""
    StorageRackRuntime

Mutable runtime state of an addressable 3D storage rack registered via
[`register_storage_rack!`](@ref), tracking slot occupancy, SKU tags, dwell times, and FIFO order.
"""
mutable struct StorageRackRuntime
    cfg             :: StorageRackConfig
    slots           :: Vector{RackSlot}
    occupied_count  :: Int
    total_putaways  :: Int
    total_retrievals:: Int
    total_dwell_s   :: Float64
    item_to_slot    :: Dict{UInt64, Int}
    reserved_slots  :: Dict{Tuple{Int, Int, Int}, UInt64}
    fifo_seq        :: UInt64
    slot_seq        :: Vector{UInt64}
    preferred_sku   :: String
end

mutable struct StorageRackExtension <: SimCore.AbstractWorldExtension
    racks_by_zone :: Dict{Int, StorageRackRuntime}
end
StorageRackExtension() = StorageRackExtension(Dict{Int, StorageRackRuntime}())

@inline function _get_storage_rack_ext(world::SimWorld)::StorageRackExtension
    return SimCore.get_extension!(world, StorageRackExtension) do
        StorageRackExtension()
    end
end

@inline function _get_storage_rack_state(world::SimWorld, zone_id::Int)::Union{Nothing, StorageRackRuntime}
    isempty(world.extensions) && return nothing
    ext = SimCore.get_extension(world, StorageRackExtension)
    ext === nothing && return nothing
    return get(ext.racks_by_zone, zone_id, nothing)
end

"""
    register_storage_rack!(world::SimWorld, cfg::StorageRackConfig) -> StorageRackRuntime

Register a [`StorageRackRuntime`](@ref) for `cfg.zone_id` on `world` and allocate all
`bays * levels * depth` [`RackSlot`](@ref) records.
"""
function register_storage_rack!(world::SimWorld, cfg::StorageRackConfig)::StorageRackRuntime
    ext = _get_storage_rack_ext(world)
    slots = RackSlot[]
    n_tot = cfg.bays * cfg.levels * cfg.depth
    sizehint!(slots, n_tot)
    idx = 0
    for b in 1:cfg.bays
        for l in 1:cfg.levels
            for d in 1:cfg.depth
                idx += 1
                push!(slots, RackSlot(idx, b, l, d, UInt64(0), "", -1.0, Inf, UInt64(0)))
            end
        end
    end
    sr = StorageRackRuntime(
        cfg, slots, 0, 0, 0, 0.0,
        Dict{UInt64, Int}(),
        Dict{Tuple{Int, Int, Int}, UInt64}(),
        UInt64(0), zeros(UInt64, n_tot), "",
    )
    ext.racks_by_zone[cfg.zone_id] = sr
    return sr
end

@inline function _rack_slot_idx(cfg::StorageRackConfig, bay::Int, level::Int, depth::Int)::Int
    return ((bay - 1) * cfg.levels + (level - 1)) * cfg.depth + depth
end

"""
    rack_slot_at(sr::StorageRackRuntime, bay::Int, level::Int, depth::Int = 1) -> Union{Nothing, RackSlot}

Return the [`RackSlot`](@ref) at `(bay, level, depth)` (1-based), or `nothing` if out of bounds.
"""
@inline function rack_slot_at(sr::StorageRackRuntime, bay::Int, level::Int, depth::Int = 1)::Union{Nothing, RackSlot}
    cfg = sr.cfg
    (1 <= bay <= cfg.bays && 1 <= level <= cfg.levels && 1 <= depth <= cfg.depth) || return nothing
    return @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, depth)]
end

"""
    rack_capacity(sr::StorageRackRuntime) -> Int

Total number of storage slots (`bays * levels * depth`) in rack `sr`.
"""
@inline rack_capacity(sr::StorageRackRuntime)::Int = length(sr.slots)

"""
    rack_occupancy(sr::StorageRackRuntime) -> Int

Current number of occupied slots in rack `sr`.
"""
@inline rack_occupancy(sr::StorageRackRuntime)::Int = sr.occupied_count

"""
    rack_open_count(sr::StorageRackRuntime) -> Int

Current number of free storage slots available in rack `sr`.
"""
@inline rack_open_count(sr::StorageRackRuntime)::Int = max(0, length(sr.slots) - sr.occupied_count)

"""
    rack_has_open_slot(sr::StorageRackRuntime) -> Bool

Return `true` if rack `sr` has at least one unoccupied slot.
"""
@inline rack_has_open_slot(sr::StorageRackRuntime)::Bool = sr.occupied_count < length(sr.slots)

"""
    rack_slot_world_pos(sr, slot) -> NTuple{3, Float64}

Compute exact 3D `(x, y, z)` center of `(bay, level, depth)` on top of the rack crossbar.
"""
function rack_slot_world_pos(sr::StorageRackRuntime, slot::RackSlot)::NTuple{3, Float64}
    cfg = sr.cfg
    tot_w = cfg.bays * cfg.bay_width_m
    tot_d = cfg.depth * cfg.slot_depth_m
    cx = tot_w * 0.5
    cy = tot_d * 0.5
    lx = (slot.bay - 0.5) * cfg.bay_width_m - cx
    ly = (slot.depth - 0.5) * cfg.slot_depth_m - cy
    lz = (slot.level - 1) * cfg.level_height_m + 0.14
    rz = cfg.rotation_z
    if abs(rz) > 1e-9
        c = cos(rz); s = sin(rz)
        rx = lx * c - ly * s
        ry = lx * s + ly * c
    else
        rx = lx
        ry = ly
    end
    return (cfg.base_pos[1] + cx + rx, cfg.base_pos[2] + cy + ry, cfg.base_pos[3] + lz)
end

function _lane_putaway_depth(sr::StorageRackRuntime, bay::Int, level::Int)::Int
    cfg = sr.cfg
    if cfg.depth == 1 || cfg.depth_mode === :single_deep
        for d in 1:cfg.depth
            s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, d)]
            (s.entity_id == UInt64(0) && s.reserved_by == UInt64(0)) && return d
        end
        return 0
    elseif cfg.depth_mode === :lifo_deep
        # Push-back / drive-in: enter from aisle side (d=1), deepest accessible unblocked slot
        deepest = 0
        for d in 1:cfg.depth
            s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, d)]
            (s.entity_id != UInt64(0) || s.reserved_by != UInt64(0)) && break
            deepest = d
        end
        return deepest
    elseif cfg.depth_mode === :fifo_flow
        # Gravity flow lane: enter at rear, item rolls forward to front-most empty slot
        for d in 1:cfg.depth
            s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, d)]
            (s.entity_id == UInt64(0) && s.reserved_by == UInt64(0)) && return d
        end
        return 0
    end
    return 0
end

function _lane_retrieve_depth(sr::StorageRackRuntime, bay::Int, level::Int, t::Float64)::Int
    cfg = sr.cfg
    if cfg.depth == 1 || cfg.depth_mode === :single_deep
        for d in 1:cfg.depth
            s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, d)]
            (s.entity_id != UInt64(0) && s.ready_at <= t) && return d
        end
        return 0
    elseif cfg.depth_mode === :lifo_deep
        # Front-most occupied slot in lane (must be ready)
        for d in 1:cfg.depth
            s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, d)]
            if s.entity_id != UInt64(0)
                return s.ready_at <= t ? d : 0
            end
        end
        return 0
    elseif cfg.depth_mode === :fifo_flow
        # Gravity flow lane: only d=1 front stop is extractable
        s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, level, 1)]
        return (s.entity_id != UInt64(0) && s.ready_at <= t) ? 1 : 0
    end
    return 0
end

function _lane_has_sku(sr::StorageRackRuntime, bay::Int, sku::AbstractString)::Bool
    isempty(sku) && return false
    cfg = sr.cfg
    for l in 1:cfg.levels, d in 1:cfg.depth
        s = @inbounds sr.slots[_rack_slot_idx(cfg, bay, l, d)]
        s.entity_id != UInt64(0) && s.sku == sku && return true
    end
    return false
end

"""
    select_putaway_slot(sr::StorageRackRuntime, world::SimWorld, entity_id::UInt64, rng::AbstractRNG) -> Int

Select an open slot index (`1..capacity`) according to `sr.cfg.putaway_policy` and `depth_mode`.
Returns `0` if full.
"""
function select_putaway_slot(sr::StorageRackRuntime, world::SimWorld, entity_id::UInt64, rng::AbstractRNG)::Int
    cfg = sr.cfg
    rack_has_open_slot(sr) || return 0
    sku = string(SimCore.get_entity_attribute(world, entity_id, cfg.sku_attr, ""))
    pol = cfg.putaway_policy

    if cfg.depth == 1
        candidates = Int[]
        sizehint!(candidates, length(sr.slots))
        for (i, s) in enumerate(sr.slots)
            (s.entity_id == UInt64(0) && s.reserved_by == UInt64(0)) && push!(candidates, i)
        end
        isempty(candidates) && return 0

        if pol === :first_open
            return candidates[1]
        elseif pol === :closest_to_infeed
            target_b = cfg.infeed_side === :east ? cfg.bays : 1
            best_i = candidates[1]
            best_score = typemax(Int)
            for idx in candidates
                s = sr.slots[idx]
                sc = abs(s.bay - target_b) * 100 + s.level
                if sc < best_score
                    best_score = sc
                    best_i = idx
                end
            end
            return best_i
        elseif pol === :lowest_level_first
            best_i = candidates[1]
            best_score = typemax(Int)
            for idx in candidates
                s = sr.slots[idx]
                sc = s.level * 1000 + s.bay
                if sc < best_score
                    best_score = sc
                    best_i = idx
                end
            end
            return best_i
        elseif pol === :same_sku_bay
            if !isempty(sku)
                for idx in candidates
                    s = sr.slots[idx]
                    _lane_has_sku(sr, s.bay, sku) && return idx
                end
            end
            return candidates[1]
        elseif pol === :by_sku_zone
            rng_bays = get(cfg.sku_zone_map, sku, nothing)
            if rng_bays !== nothing
                b_lo, b_hi = rng_bays
                for idx in candidates
                    s = sr.slots[idx]
                    (b_lo <= s.bay <= b_hi) && return idx
                end
            end
            return candidates[1]
        elseif pol === :random_open
            return candidates[rand(rng, 1:length(candidates))]
        end
        return candidates[1]
    end

    # Multi-deep rack candidate lanes
    lane_cands = Int[]
    for b in 1:cfg.bays, l in 1:cfg.levels
        d = _lane_putaway_depth(sr, b, l)
        d > 0 && push!(lane_cands, _rack_slot_idx(cfg, b, l, d))
    end
    isempty(lane_cands) && return 0

    if pol === :lowest_level_first
        sort!(lane_cands; by = i -> (sr.slots[i].level, sr.slots[i].bay))
    elseif pol === :closest_to_infeed
        tb = cfg.infeed_side === :east ? cfg.bays : 1
        sort!(lane_cands; by = i -> (abs(sr.slots[i].bay - tb), sr.slots[i].level))
    elseif pol === :same_sku_bay && !isempty(sku)
        for idx in lane_cands
            _lane_has_sku(sr, sr.slots[idx].bay, sku) && return idx
        end
    elseif pol === :by_sku_zone
        rng_bays = get(cfg.sku_zone_map, sku, nothing)
        if rng_bays !== nothing
            for idx in lane_cands
                (rng_bays[1] <= sr.slots[idx].bay <= rng_bays[2]) && return idx
            end
        end
    elseif pol === :random_open
        return lane_cands[rand(rng, 1:length(lane_cands))]
    end
    return lane_cands[1]
end

"""
    select_retrieve_slot(sr::StorageRackRuntime, world::SimWorld, t::Float64; preferred_sku="") -> Int

Select an occupied, ready (`ready_at <= t`) slot index according to `sr.cfg.retrieval_policy`.
Returns `0` if none are ready.
"""
function select_retrieve_slot(
    sr::StorageRackRuntime,
    world::SimWorld,
    t::Float64;
    preferred_sku::AbstractString = sr.preferred_sku,
)::Int
    sr.occupied_count == 0 && return 0
    cfg = sr.cfg
    pol = cfg.retrieval_policy

    ready = Int[]
    if cfg.depth == 1 || cfg.depth_mode === :single_deep
        for (i, s) in enumerate(sr.slots)
            (s.entity_id != UInt64(0) && s.ready_at <= t) && push!(ready, i)
        end
    else
        for b in 1:cfg.bays, l in 1:cfg.levels
            d = _lane_retrieve_depth(sr, b, l, t)
            d > 0 && push!(ready, _rack_slot_idx(cfg, b, l, d))
        end
    end
    isempty(ready) && return 0

    if !isempty(preferred_sku) || pol === :by_sku_match
        psk = String(preferred_sku)
        filtered = Int[i for i in ready if sr.slots[i].sku == psk]
        if !isempty(filtered)
            ready = filtered
        elseif !isempty(psk) && pol === :by_sku_match
            return 0
        end
    end

    if pol === :lifo
        best_i = ready[1]
        best_seq = sr.slot_seq[best_i]
        for i in ready
            if sr.slot_seq[i] > best_seq
                best_seq = sr.slot_seq[i]
                best_i = i
            end
        end
        return best_i
    elseif pol === :fefo
        best_i = ready[1]
        best_exp = Float64(SimCore.get_entity_attribute(world, sr.slots[best_i].entity_id, cfg.expiry_attr, Inf))
        for i in ready
            exp_v = Float64(SimCore.get_entity_attribute(world, sr.slots[i].entity_id, cfg.expiry_attr, Inf))
            if exp_v < best_exp || (exp_v == best_exp && sr.slot_seq[i] < sr.slot_seq[best_i])
                best_exp = exp_v
                best_i = i
            end
        end
        return best_i
    elseif pol === :oldest_dwell
        best_i = ready[1]
        best_t = sr.slots[best_i].stored_at
        for i in ready
            st = sr.slots[i].stored_at
            if st < best_t || (st == best_t && sr.slot_seq[i] < sr.slot_seq[best_i])
                best_t = st
                best_i = i
            end
        end
        return best_i
    else # :fifo default (and :oldest tie-broken by monotonic sequence)
        best_i = ready[1]
        best_seq = sr.slot_seq[best_i]
        for i in ready
            if sr.slot_seq[i] < best_seq
                best_seq = sr.slot_seq[i]
                best_i = i
            end
        end
        return best_i
    end
end

function _free_rack_slot!(sr::StorageRackRuntime, slot_idx::Int, t::Float64)::UInt64
    cfg = sr.cfg
    slot = @inbounds sr.slots[slot_idx]
    eid = slot.entity_id
    eid == UInt64(0) && return UInt64(0)
    sr.total_retrievals += 1
    sr.total_dwell_s += max(0.0, t - slot.stored_at)
    sr.occupied_count = max(0, sr.occupied_count - 1)
    delete!(sr.item_to_slot, eid)
    slot.entity_id = UInt64(0)
    slot.sku = ""
    slot.stored_at = -1.0
    slot.ready_at = Inf
    sr.slot_seq[slot_idx] = UInt64(0)

    # Gravity flow lane: slide rear slots forward 1 step toward d=1
    if cfg.depth > 1 && cfg.depth_mode === :fifo_flow && slot.depth == 1
        b = slot.bay; l = slot.level
        for d in 1:(cfg.depth - 1)
            dst_idx = _rack_slot_idx(cfg, b, l, d)
            src_idx = _rack_slot_idx(cfg, b, l, d + 1)
            dst_s = sr.slots[dst_idx]
            src_s = sr.slots[src_idx]
            dst_s.entity_id = src_s.entity_id
            dst_s.sku = src_s.sku
            dst_s.stored_at = src_s.stored_at
            dst_s.ready_at = src_s.ready_at
            sr.slot_seq[dst_idx] = sr.slot_seq[src_idx]
            if dst_s.entity_id != UInt64(0)
                sr.item_to_slot[dst_s.entity_id] = dst_idx
            end
            src_s.entity_id = UInt64(0)
            src_s.sku = ""
            src_s.stored_at = -1.0
            src_s.ready_at = Inf
            sr.slot_seq[src_idx] = UInt64(0)
        end
    end
    return eid
end

function _storage_rack_handle_arrival!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zone::ZoneState,
    cfg::ZoneConfig,
    e::EntityArrival,
    t::Float64,
    sr::StorageRackRuntime,
)
    is_first_entry = record_first_entry_time!(world.entry_times, e.entity_id, t)
    pending = zone.pending_arrivals
    !isempty(pending) && delete!(pending, e.entity_id)

    slot_idx = select_putaway_slot(sr, world, e.entity_id, get_zone_rng(world, e.zone_id, rng))
    if slot_idx == 0
        record_blocked!(world.stats)
        is_first_entry && delete!(world.entry_times, e.entity_id)
        return nothing
    end

    record_arrival!(world.stats)
    _record_zone_arrival!(world, e.zone_id)
    if is_first_entry
        sys_zs = get_system_zone_stats_fast(world)
        sys_zs !== nothing && record_arrival!(sys_zs)
    end

    slot = @inbounds sr.slots[slot_idx]
    slot.reserved_by == e.entity_id && (slot.reserved_by = UInt64(0))
    sku = string(SimCore.get_entity_attribute(world, e.entity_id, sr.cfg.sku_attr, ""))
    lift_dur = sr.cfg.base_lift_time_sec +
               (slot.level - 1) * sr.cfg.lift_time_per_level_sec +
               (slot.depth - 1) * sr.cfg.reach_time_per_depth_sec
    ready_t = t + max(lift_dur, sr.cfg.min_dwell_sec)

    sr.fifo_seq += UInt64(1)
    sr.slot_seq[slot_idx] = sr.fifo_seq
    slot.entity_id = e.entity_id
    slot.sku = sku
    slot.stored_at = t
    slot.ready_at = ready_t
    sr.occupied_count += 1
    sr.total_putaways += 1
    sr.item_to_slot[e.entity_id] = slot_idx

    zone.queue_length = sr.occupied_count
    agent = DESAgent(t, e.zone_id, e.priority, t)
    add_des_agent!(world, e.entity_id, agent)

    # Record spatial address on entity attributes for inspection/hooks
    SimCore.set_entity_attribute!(world, e.entity_id, "_rack_bay", slot.bay)
    SimCore.set_entity_attribute!(world, e.entity_id, "_rack_level", slot.level)
    SimCore.set_entity_attribute!(world, e.entity_id, "_rack_depth", slot.depth)

    if ready_t > t + 1e-12
        schedule_packed!(fel, pack_event(RackReadyEvent(e.zone_id, e.entity_id, slot_idx, ready_t)), ready_t)
    else
        _storage_rack_try_dispatch!(world, fel, configs, rng, e.zone_id, zone, cfg, sr, t)
    end
    return nothing
end

function _rack_resolve_dest(world::SimWorld, configs::Dict{Int, ZoneConfig}, rng::AbstractRNG, zone_id::Int, cfg::ZoneConfig, entity_id::UInt64, t::Float64)
    if !isempty(world.entity_route_overrides) && haskey(world.entity_route_overrides, entity_id)
        return Int(world.entity_route_overrides[entity_id])
    end
    r = cfg.routing
    r isa FixedRoute && return r.to
    r isa ExitSystem && return 0
    r isa BlockAtOutlet && return -1
    if r isa ProbRoute
        d = sample_destination(r, get_zone_rng(world, zone_id, rng))
        return d === nothing ? 0 : d
    end
    agent = get_des_agent(world, entity_id)
    if agent !== nothing && (r isa ShortestQueueRoute || r isa RoundRobinRoute || r isa LowestUtilizationRoute || r isa MostFreeCapacityRoute || r isa SequencePatternRoute || r isa AttributeRuleRoute || r isa PriorityBandRoute || r isa DynamicPolicyRoute)
        # Defer to standard routing resolver
        return _resolve_routing_target(world, configs, rng, zone_id, cfg, entity_id, agent, r, t)
    end
    return 0
end

function _storage_rack_try_dispatch!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zone_id::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    sr::StorageRackRuntime,
    t::Float64,
)::Bool
    dispatched_any = false
    while sr.occupied_count > 0
        zone.is_paused && break
        sidx = select_retrieve_slot(sr, world, t)
        sidx == 0 && break
        eid = sr.slots[sidx].entity_id
        dest_z = _rack_resolve_dest(world, configs, rng, zone_id, cfg, eid, t)
        dest_z < 0 && break

        if dest_z > 0
            has_wire_tr = _get_wire_transport(world, zone_id, dest_z) !== nothing
            w = _dest_wait(world, configs, dest_z, t; from_zone_id = zone_id)
            if w > 0.0 && !has_wire_tr
                break
            elseif has_wire_tr
                wt = _get_wire_transport(world, zone_id, dest_z)
                fl = wt !== nothing ? get_transporter_runtime(world, wt.fleet_id) : nothing
                if fl !== nothing && length(fl.job_queue) >= max(8, fl.fleet_size * 4)
                    break
                end
            end
        end

        _free_rack_slot!(sr, sidx, t)
        zone.queue_length = sr.occupied_count
        ag = get_des_agent(world, eid)
        sojourn = ag !== nothing ? max(0.0, t - ag.arrival_time) : 0.0
        _record_zone_departure!(world, zone_id, sojourn, sojourn)
        record_departure!(world.stats, sojourn, sojourn)

        if !isempty(world.entity_route_overrides)
            delete!(world.entity_route_overrides, eid)
        end

        if dest_z == 0
            _record_system_exit!(world, eid, ag !== nothing ? ag.arrival_time : t, t, sojourn)
        else
            prio = ag !== nothing ? ag.priority : 0
            _schedule_routed_arrival!(world, fel, eid, dest_z, prio, t, zone_id, zone; configs=configs, rng=rng)
        end
        dispatched_any = true
        # Release upstream once capacity opens
        _release_upstream!(world, fel, configs, zone_id, t)
    end
    return dispatched_any
end
