# ─────────────────────────────────────────────────────────────────────────────
# combiner.jl — Universal Pack / Join / Batch / Assembly Station Runtime (V2.2b)
#
# Supports 3 clean operating modes:
#   - COMBINER_PACK  (0x00): Reversible containment via world.containment_parent / children
#   - COMBINER_JOIN  (0x01): Permanent assembly/merge consuming component entities
#   - COMBINER_BATCH (0x02): Homogeneous or keyed N-item batching with optional timeout
#
# Each incoming port (`carrier_in` = 1, `comp_in_i` = 1 + i) owns an independent
# staging buffer so slow upstream feeders never Head-of-Line deadlock faster ports.
# ─────────────────────────────────────────────────────────────────────────────

const COMBINER_PACK  = UInt8(0)
const COMBINER_JOIN  = UInt8(1)
const COMBINER_BATCH = UInt8(2)

const MERGE_FIRST = UInt8(0)
const MERGE_LAST  = UInt8(1)
const MERGE_SUM   = UInt8(2)
const MERGE_MAX   = UInt8(3)
const MERGE_MIN   = UInt8(4)

@inline function _combiner_mode_code(m::Symbol)::UInt8
    m === :pack  && return COMBINER_PACK
    m === :join  && return COMBINER_JOIN
    m === :batch && return COMBINER_BATCH
    throw(ArgumentError("Unsupported combiner_mode :$m; expected :pack, :join, or :batch"))
end

@inline function _merge_op_code(op::Symbol)::UInt8
    op === :first && return MERGE_FIRST
    op === :last  && return MERGE_LAST
    op === :sum   && return MERGE_SUM
    op === :max   && return MERGE_MAX
    op === :min   && return MERGE_MIN
    throw(ArgumentError("Unsupported attribute merge op :$op; expected :sum, :max, :min, :first, or :last"))
end

"""
    BOMPortSpec(port_idx, port_id, qty, buffer_capacity=0)

Bill-of-materials requirement for one component input port on a `combiner` zone.
`buffer_capacity <= 0` uses the zone's default capacity (unbounded unless bounded).
"""
struct BOMPortSpec
    port_idx        :: Int
    port_id         :: String
    qty             :: Int
    buffer_capacity :: Int
end
BOMPortSpec(port_id::AbstractString, qty::Int; port_idx::Int=2, buffer_capacity::Int=0) =
    BOMPortSpec(port_idx, String(port_id), qty, buffer_capacity)

"""
    AttributeMergeRule(attr, op)

Rule aggregating attribute `attr` from combined items onto the emitted carrier/assembly
using `op ∈ (:sum, :max, :min, :first, :last)`.
"""
struct AttributeMergeRule
    attr :: String
    op   :: Symbol
end

"""
    CombinerConfig

Immutable configuration for a `combiner` zone (`:pack`, `:join`, or `:batch`).
"""
struct CombinerConfig
    zone_id               :: Int
    mode                  :: Symbol
    bom                   :: Vector{BOMPortSpec}
    batch_size            :: Int
    min_batch_size        :: Int
    batch_timeout_sec     :: Float64
    permanent_batch       :: Bool
    match_attribute       :: String
    output_entity_type    :: String
    create_new_entity     :: Bool
    carrier_buffer_cap    :: Int
    attribute_merge_rules :: Vector{AttributeMergeRule}
end

function CombinerConfig(;
    zone_id::Int,
    mode::Symbol = :pack,
    bom::Vector{BOMPortSpec} = BOMPortSpec[],
    batch_size::Int = 4,
    min_batch_size::Int = 1,
    batch_timeout_sec::Float64 = 0.0,
    permanent_batch::Bool = false,
    match_attribute::AbstractString = "",
    output_entity_type::AbstractString = "",
    create_new_entity::Bool = false,
    carrier_buffer_cap::Int = 0,
    attribute_merge_rules::Vector{AttributeMergeRule} = AttributeMergeRule[],
)
    _combiner_mode_code(mode)
    batch_size >= 1 || throw(ArgumentError("batch_size must be >= 1"))
    min_batch_size >= 1 || throw(ArgumentError("min_batch_size must be >= 1"))
    batch_timeout_sec >= 0.0 || throw(ArgumentError("batch_timeout_sec must be >= 0.0"))
    return CombinerConfig(
        zone_id, mode, bom, batch_size, min(min_batch_size, batch_size),
        Float64(batch_timeout_sec), permanent_batch, String(match_attribute),
        String(output_entity_type), create_new_entity, carrier_buffer_cap,
        attribute_merge_rules,
    )
end

"""
    CombinerZoneState

Mutable per-zone runtime state holding independent per-port staging buffers,
keyed batch buckets, timeout timer handle, and transformation counters.
"""
mutable struct CombinerZoneState
    config               :: CombinerConfig
    mode_code            :: UInt8
    carrier_buf          :: Vector{UInt64}
    port_bufs            :: Vector{Vector{UInt64}}
    port_reqs            :: Vector{Int}
    port_caps            :: Vector{Int}
    port_ids             :: Vector{String}
    carrier_cap          :: Int
    keyed_buckets        :: Dict{Any, Vector{UInt64}}
    group_order          :: Vector{Any}
    upstream_port_map    :: Dict{Int, Int}
    timeout_event_id     :: UInt64
    batch_ready_fn       :: Any
    combined_count       :: Int
    packed_count         :: Int
    consumed_by_transform :: Int
    created_by_transform  :: Int
    merge_rules_compiled :: Vector{Tuple{String, UInt8}}
end

function CombinerZoneState(cfg::CombinerConfig)
    mcode = _combiner_mode_code(cfg.mode)
    nports = isempty(cfg.bom) ? 1 : length(cfg.bom)
    pbufs = [UInt64[] for _ in 1:nports]
    preqs = isempty(cfg.bom) ? [cfg.batch_size] : [max(0, b.qty) for b in cfg.bom]
    pcaps = if isempty(cfg.bom)
        [typemax(Int)]
    else
        [b.buffer_capacity > 0 ? max(b.qty, b.buffer_capacity) : typemax(Int) for b in cfg.bom]
    end
    pids = isempty(cfg.bom) ? ["comp_in_1"] : [b.port_id for b in cfg.bom]
    ccap = cfg.carrier_buffer_cap > 0 ? cfg.carrier_buffer_cap : typemax(Int)
    mrules = Tuple{String, UInt8}[(r.attr, _merge_op_code(r.op)) for r in cfg.attribute_merge_rules]
    return CombinerZoneState(
        cfg, mcode, UInt64[], pbufs, preqs, pcaps, pids, ccap,
        Dict{Any, Vector{UInt64}}(), Any[], Dict{Int, Int}(), UInt64(0), nothing,
        0, 0, 0, 0, mrules,
    )
end

"""
    CombinerRuntime <: SimCore.AbstractWorldExtension

World extension tracking all `combiner` zone runtimes without adding overhead to
worlds that have no combiners.
"""
mutable struct CombinerRuntime <: SimCore.AbstractWorldExtension
    zones :: Dict{Int, CombinerZoneState}
end
CombinerRuntime() = CombinerRuntime(Dict{Int, CombinerZoneState}())

@inline function _get_combiner_runtime(world::SimWorld)::CombinerRuntime
    return SimCore.get_extension!(world, CombinerRuntime) do
        CombinerRuntime()
    end
end

@inline function _get_combiner_state(world::SimWorld, zid::Int)::Union{Nothing, CombinerZoneState}
    crt = SimCore.get_extension(world, CombinerRuntime)
    crt === nothing && return nothing
    return get(crt.zones, zid, nothing)
end

@inline _is_combiner_zone(world::SimWorld, zid::Int)::Bool = _get_combiner_state(world, zid) !== nothing

"""
    register_combiner!(world::SimWorld, cfg::CombinerConfig) -> CombinerZoneState

Register (or replace) a `CombinerZoneState` for `cfg.zone_id` inside `world`.
"""
function register_combiner!(world::SimWorld, cfg::CombinerConfig)::CombinerZoneState
    crt = _get_combiner_runtime(world)
    cz = CombinerZoneState(cfg)
    crt.zones[cfg.zone_id] = cz
    return cz
end

"""
    register_combiner_input_port!(world::SimWorld, combiner_zid::Int, upstream_zid::Int, port_idx::Int)

Associate arrivals from `upstream_zid` into `combiner_zid` with 1-based input port
`port_idx` (`1` = `carrier_in`, `2` = `comp_in_1`, `3` = `comp_in_2`, ...).
"""
function register_combiner_input_port!(world::SimWorld, combiner_zid::Int, upstream_zid::Int, port_idx::Int)
    cz = _get_combiner_state(world, combiner_zid)
    cz === nothing && return nothing
    cz.upstream_port_map[upstream_zid] = max(1, port_idx)
    return cz
end

@inline function _combiner_waiting_count(cz::CombinerZoneState)::Int
    tot = length(cz.carrier_buf)
    @inbounds for b in cz.port_bufs
        tot += length(b)
    end
    if !isempty(cz.keyed_buckets)
        for v in values(cz.keyed_buckets)
            tot += length(v)
        end
    end
    return tot
end

@inline function _combiner_pending_for_zone(world::SimWorld, zid::Int)::Int
    z = get_zone_or_nothing(world, zid)
    z === nothing && return 0
    return length(z.pending_arrivals)
end

function _combiner_port_wait(world::SimWorld, zid::Int, cz::CombinerZoneState, from_zone_id::Int, port_idx_hint::Int=0)::Float64
    pidx = port_idx_hint > 0 ? port_idx_hint : (from_zone_id > 0 ? get(cz.upstream_port_map, from_zone_id, 1) : 1)
    pending_cnt = _combiner_pending_for_zone(world, zid)
    if cz.mode_code == COMBINER_BATCH
        cap = cz.carrier_cap < typemax(Int) ? cz.carrier_cap : cz.port_caps[1]
        cap == typemax(Int) && return 0.0
        cur = length(cz.port_bufs[1])
        for v in values(cz.keyed_buckets)
            cur += length(v)
        end
        return (cur + pending_cnt >= cap) ? Inf : 0.0
    end
    if pidx <= 1
        cz.carrier_cap == typemax(Int) && return 0.0
        return (length(cz.carrier_buf) + pending_cnt >= cz.carrier_cap) ? Inf : 0.0
    end
    ci = pidx - 1
    (ci < 1 || ci > length(cz.port_bufs)) && return 0.0
    cap = cz.port_caps[ci]
    cap == typemax(Int) && return 0.0
    return (length(cz.port_bufs[ci]) + pending_cnt >= cap) ? Inf : 0.0
end

@inline function _combiner_item_key(world::SimWorld, eid::UInt64, attr_key::String)
    isempty(attr_key) && return nothing
    attrs = get(world.entity_attributes, eid, nothing)
    attrs === nothing && return nothing
    return get(attrs, attr_key, nothing)
end

function _combiner_apply_merge_rules!(
    world::SimWorld,
    cz::CombinerZoneState,
    out_id::UInt64,
    src_ids::Vector{UInt64},
)
    if !isempty(cz.config.output_entity_type)
        SimCore.set_entity_attribute!(world, out_id, "type", cz.config.output_entity_type)
    end
    isempty(cz.merge_rules_compiled) && return nothing
    isempty(src_ids) && return nothing
    out_attrs = get!(world.entity_attributes, out_id, Dict{String, Any}())
    for (attr, op) in cz.merge_rules_compiled
        if op == MERGE_FIRST
            for id in src_ids
                d = get(world.entity_attributes, id, nothing)
                if d !== nothing && haskey(d, attr)
                    out_attrs[attr] = d[attr]
                    break
                end
            end
        elseif op == MERGE_LAST
            for i in length(src_ids):-1:1
                d = get(world.entity_attributes, src_ids[i], nothing)
                if d !== nothing && haskey(d, attr)
                    out_attrs[attr] = d[attr]
                    break
                end
            end
        elseif op == MERGE_SUM
            acc = 0.0
            any_found = false
            for id in src_ids
                d = get(world.entity_attributes, id, nothing)
                if d !== nothing && haskey(d, attr)
                    v = d[attr]
                    if v isa Real
                        acc += Float64(v)
                        any_found = true
                    end
                end
            end
            any_found && (out_attrs[attr] = acc)
        elseif op == MERGE_MAX
            best = nothing
            for id in src_ids
                d = get(world.entity_attributes, id, nothing)
                if d !== nothing && haskey(d, attr)
                    v = d[attr]
                    if best === nothing || v > best
                        best = v
                    end
                end
            end
            best !== nothing && (out_attrs[attr] = best)
        elseif op == MERGE_MIN
            best = nothing
            for id in src_ids
                d = get(world.entity_attributes, id, nothing)
                if d !== nothing && haskey(d, attr)
                    v = d[attr]
                    if best === nothing || v < best
                        best = v
                    end
                end
            end
            best !== nothing && (out_attrs[attr] = best)
        end
    end
    return nothing
end

function _combiner_pack_children!(world::SimWorld, parent_id::UInt64, members::Vector{UInt64})
    ch_parent = SimCore.EntityHandle(Int32(parent_id), UInt8(2))
    cvec = get!(world.containment_children, ch_parent, SimCore.EntityHandle[])
    for cid in members
        ch_child = SimCore.EntityHandle(Int32(cid), UInt8(2))
        world.containment_parent[ch_child] = ch_parent
        ch_child in cvec || push!(cvec, ch_child)
        # Child waits inside carrier rather than occupying an independent zone slot;
        # its original entry_times[cid], visuals, and attributes stay preserved for downstream unpack.
        delete!(world.des_agents, cid)
        !isempty(world.entity_kinematics) && delete!(world.entity_kinematics, cid)
        !isempty(world.entity_route_overrides) && delete!(world.entity_route_overrides, cid)
    end
    return nothing
end

function _combiner_arm_timeout!(world::SimWorld, fel::FutureEventList, zid::Int, cz::CombinerZoneState, t::Float64)
    (cz.mode_code == COMBINER_BATCH && cz.config.batch_timeout_sec > 0.0) || return nothing
    _combiner_waiting_count(cz) == 0 && return nothing
    cz.timeout_event_id != UInt64(0) && return nothing
    t_due = t + cz.config.batch_timeout_sec
    cz.timeout_event_id = schedule!(fel, ScheduledChange{:BatchTimeout}(zid, t_due), t_due)
    return nothing
end

function _combiner_cancel_timeout!(fel::FutureEventList, cz::CombinerZoneState)
    if cz.timeout_event_id != UInt64(0)
        cancel!(fel, cz.timeout_event_id)
        cz.timeout_event_id = UInt64(0)
    end
    return nothing
end

function _combiner_try_match_pack_or_join(
    world::SimWorld,
    cz::CombinerZoneState,
)::Union{Nothing, Tuple{UInt64, Vector{UInt64}, Float64, Int}}
    need_carrier = !(cz.mode_code == COMBINER_JOIN && cz.config.create_new_entity)
    nbom = length(cz.port_bufs)
    mkey = cz.config.match_attribute

    if !need_carrier
        # Join without dedicated carrier slot: draw strictly from BOM component ports
        if isempty(mkey)
            for i in 1:nbom
                length(cz.port_bufs[i]) < cz.port_reqs[i] && return nothing
            end
            members = UInt64[]
            arr_t = Inf
            max_prio = 0
            for i in 1:nbom
                buf = cz.port_bufs[i]
                for _ in 1:cz.port_reqs[i]
                    cid = popfirst!(buf)
                    ag = get_des_agent(world, cid)
                    if ag !== nothing
                        arr_t = min(arr_t, ag.arrival_time)
                        max_prio = max(max_prio, ag.priority)
                    end
                    push!(members, cid)
                end
            end
            return (UInt64(0), members, isfinite(arr_t) ? arr_t : 0.0, max_prio)
        else
            # Keyed join across component ports using candidates in port 1
            isempty(cz.port_bufs[1]) && return nothing
            for c_idx in eachindex(cz.port_bufs[1])
                cand = cz.port_bufs[1][c_idx]
                kval = _combiner_item_key(world, cand, mkey)
                kval === nothing && continue
                ok = true
                for i in 1:nbom
                    cnt = count(id -> _combiner_item_key(world, id, mkey) == kval, cz.port_bufs[i])
                    if cnt < cz.port_reqs[i]
                        ok = false
                        break
                    end
                end
                ok || continue
                members = UInt64[]
                arr_t = Inf
                max_prio = 0
                for i in 1:nbom
                    buf = cz.port_bufs[i]
                    taken = 0
                    j = 1
                    while taken < cz.port_reqs[i] && j <= length(buf)
                        if _combiner_item_key(world, buf[j], mkey) == kval
                            cid = buf[j]
                            deleteat!(buf, j)
                            ag = get_des_agent(world, cid)
                            if ag !== nothing
                                arr_t = min(arr_t, ag.arrival_time)
                                max_prio = max(max_prio, ag.priority)
                            end
                            push!(members, cid)
                            taken += 1
                        else
                            j += 1
                        end
                    end
                end
                return (UInt64(0), members, isfinite(arr_t) ? arr_t : 0.0, max_prio)
            end
            return nothing
        end
    end

    isempty(cz.carrier_buf) && return nothing

    if isempty(mkey)
        for i in 1:nbom
            length(cz.port_bufs[i]) < cz.port_reqs[i] && return nothing
        end
        carrier = popfirst!(cz.carrier_buf)
        cag = get_des_agent(world, carrier)
        arr_t = cag !== nothing ? cag.arrival_time : 0.0
        max_prio = cag !== nothing ? cag.priority : 0
        members = UInt64[]
        for i in 1:nbom
            buf = cz.port_bufs[i]
            for _ in 1:cz.port_reqs[i]
                cid = popfirst!(buf)
                ag = get_des_agent(world, cid)
                if ag !== nothing
                    max_prio = max(max_prio, ag.priority)
                end
                push!(members, cid)
            end
        end
        return (carrier, members, arr_t, max_prio)
    else
        # Find oldest carrier whose attribute value has required matching components in every BOM port
        for cpos in eachindex(cz.carrier_buf)
            carrier = cz.carrier_buf[cpos]
            kval = _combiner_item_key(world, carrier, mkey)
            kval === nothing && continue
            ok = true
            for i in 1:nbom
                cnt = count(id -> _combiner_item_key(world, id, mkey) == kval, cz.port_bufs[i])
                if cnt < cz.port_reqs[i]
                    ok = false
                    break
                end
            end
            ok || continue
            deleteat!(cz.carrier_buf, cpos)
            cag = get_des_agent(world, carrier)
            arr_t = cag !== nothing ? cag.arrival_time : 0.0
            max_prio = cag !== nothing ? cag.priority : 0
            members = UInt64[]
            for i in 1:nbom
                buf = cz.port_bufs[i]
                taken = 0
                j = 1
                while taken < cz.port_reqs[i] && j <= length(buf)
                    if _combiner_item_key(world, buf[j], mkey) == kval
                        cid = buf[j]
                        deleteat!(buf, j)
                        ag = get_des_agent(world, cid)
                        if ag !== nothing
                            max_prio = max(max_prio, ag.priority)
                        end
                        push!(members, cid)
                        taken += 1
                    else
                        j += 1
                    end
                end
            end
            return (carrier, members, arr_t, max_prio)
        end
        return nothing
    end
end

function _combiner_try_match_batch(
    world::SimWorld,
    cz::CombinerZoneState;
    allow_partial::Bool=false,
)::Union{Nothing, Tuple{Vector{UInt64}, Float64, Int}}
    target_bs = isempty(cz.port_reqs) ? cz.config.batch_size : max(1, cz.port_reqs[1])
    req = allow_partial ? min(cz.config.min_batch_size, target_bs) : target_bs
    mkey = cz.config.match_attribute
    if isempty(mkey)
        buf = cz.port_bufs[1]
        length(buf) < req && return nothing
        n_take = min(length(buf), target_bs)
        members = UInt64[]
        sizehint!(members, n_take)
        arr_t = Inf
        max_prio = 0
        for _ in 1:n_take
            cid = popfirst!(buf)
            ag = get_des_agent(world, cid)
            if ag !== nothing
                arr_t = min(arr_t, ag.arrival_time)
                max_prio = max(max_prio, ag.priority)
            end
            push!(members, cid)
        end
        return (members, isfinite(arr_t) ? arr_t : 0.0, max_prio)
    else
        for idx in eachindex(cz.group_order)
            gkey = cz.group_order[idx]
            bucket = get(cz.keyed_buckets, gkey, nothing)
            (bucket === nothing || length(bucket) < req) && continue
            n_take = min(length(bucket), target_bs)
            members = UInt64[]
            sizehint!(members, n_take)
            arr_t = Inf
            max_prio = 0
            for _ in 1:n_take
                cid = popfirst!(bucket)
                ag = get_des_agent(world, cid)
                if ag !== nothing
                    arr_t = min(arr_t, ag.arrival_time)
                    max_prio = max(max_prio, ag.priority)
                end
                push!(members, cid)
            end
            if isempty(bucket)
                delete!(cz.keyed_buckets, gkey)
                deleteat!(cz.group_order, idx)
            end
            return (members, isfinite(arr_t) ? arr_t : 0.0, max_prio)
        end
        # Fallback unkeyed items without match attribute if any arrived into port_bufs[1]
        buf = cz.port_bufs[1]
        if length(buf) >= req
            n_take = min(length(buf), target_bs)
            members = UInt64[]
            arr_t = Inf
            max_prio = 0
            for _ in 1:n_take
                cid = popfirst!(buf)
                ag = get_des_agent(world, cid)
                if ag !== nothing
                    arr_t = min(arr_t, ag.arrival_time)
                    max_prio = max(max_prio, ag.priority)
                end
                push!(members, cid)
            end
            return (members, isfinite(arr_t) ? arr_t : 0.0, max_prio)
        end
        return nothing
    end
end

function _combiner_try_assemble!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zid::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    t::Float64;
    allow_partial::Bool=false,
)::Bool
    started_any = false
    cz = _get_combiner_state(world, zid)
    cz === nothing && return false

    while !zone.is_paused && !(zone.off_shift && !zone.off_shift_pending) && zone.busy_servers < zone.num_servers
        out_id = UInt64(0)
        if cz.mode_code == COMBINER_BATCH
            res = _combiner_try_match_batch(world, cz; allow_partial=allow_partial)
            res === nothing && break
            members, arr_t, max_prio = res
            n_mem = length(members)
            src_all = copy(members)
            if cz.config.permanent_batch
                if cz.config.create_new_entity
                    out_id = SimCore.new_entity_id!(world, zid)
                    cz.created_by_transform += 1
                    record_first_entry_time!(world.entry_times, out_id, t)
                    _combiner_apply_merge_rules!(world, cz, out_id, src_all)
                    for cid in members
                        remove_des_agent!(world, cid)
                        delete!(world.entry_times, cid)
                    end
                    cz.consumed_by_transform += n_mem
                else
                    out_id = members[1]
                    _combiner_apply_merge_rules!(world, cz, out_id, src_all)
                    for i in 2:n_mem
                        cid = members[i]
                        remove_des_agent!(world, cid)
                        delete!(world.entry_times, cid)
                    end
                    cz.consumed_by_transform += max(0, n_mem - 1)
                end
            else
                out_id = SimCore.new_entity_id!(world, zid)
                cz.created_by_transform += 1
                record_first_entry_time!(world.entry_times, out_id, t)
                if isempty(cz.config.output_entity_type)
                    SimCore.set_entity_attribute!(world, out_id, "type", "batch")
                end
                _combiner_apply_merge_rules!(world, cz, out_id, src_all)
                _combiner_pack_children!(world, out_id, members)
                cz.packed_count += n_mem
            end
            world.des_agents[out_id] = DESAgent(arr_t, zid, max_prio, t)
            cz.combined_count += 1
            _combiner_cancel_timeout!(fel, cz)
        else
            res = _combiner_try_match_pack_or_join(world, cz)
            res === nothing && break
            carrier, members, arr_t, max_prio = res
            n_mem = length(members)
            src_all = carrier > UInt64(0) ? vcat([carrier], members) : copy(members)
            if cz.mode_code == COMBINER_PACK
                out_id = carrier
                _combiner_pack_children!(world, out_id, members)
                _combiner_apply_merge_rules!(world, cz, out_id, src_all)
                cz.packed_count += n_mem
            else
                if cz.config.create_new_entity || carrier == UInt64(0)
                    out_id = SimCore.new_entity_id!(world, zid)
                    cz.created_by_transform += 1
                    record_first_entry_time!(world.entry_times, out_id, t)
                    _combiner_apply_merge_rules!(world, cz, out_id, src_all)
                    if carrier > UInt64(0)
                        remove_des_agent!(world, carrier)
                        delete!(world.entry_times, carrier)
                        cz.consumed_by_transform += 1
                    end
                    for cid in members
                        remove_des_agent!(world, cid)
                        delete!(world.entry_times, cid)
                    end
                    cz.consumed_by_transform += n_mem
                else
                    out_id = carrier
                    _combiner_apply_merge_rules!(world, cz, out_id, src_all)
                    for cid in members
                        remove_des_agent!(world, cid)
                        delete!(world.entry_times, cid)
                    end
                    cz.consumed_by_transform += n_mem
                end
            end
            world.des_agents[out_id] = DESAgent(arr_t, zid, max_prio, t)
            cz.combined_count += 1
        end

        zone.queue_length = _combiner_waiting_count(cz)
        zone.busy_servers += 1
        if cz.batch_ready_fn !== nothing
            cz.batch_ready_fn(world, zid, out_id, t)
        end
        _begin_entity_setup_or_work!(world, fel, zone, cfg, rng, zid, out_id, t, configs)
        started_any = true
        # Only consume one partial batch per timeout trigger
        allow_partial && break
    end

    if cz.mode_code == COMBINER_BATCH && cz.config.batch_timeout_sec > 0.0 && _combiner_waiting_count(cz) > 0
        _combiner_arm_timeout!(world, fel, zid, cz, t)
    end

    if started_any
        _release_upstream!(world, fel, configs, zid, t)
    end
    return started_any
end

function _combiner_handle_arrival!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zone::ZoneState,
    cfg::ZoneConfig,
    e::EntityArrival,
    t::Float64,
    cz::CombinerZoneState;
    pipeline::Union{Nothing, StatsPipeline}=nothing,
)
    pidx = e.port_idx > UInt16(0) ? Int(e.port_idx) : 1
    port_wait = _combiner_port_wait(world, e.zone_id, cz, 0, pidx)
    is_first_entry = record_first_entry_time!(world.entry_times, e.entity_id, t)
    if port_wait > 0.0
        record_blocked!(world.stats)
        _record_blocked_optional!(pipeline)
        is_first_entry && delete!(world.entry_times, e.entity_id)
        e.is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, e.zone_id, cfg, t)
        return nothing
    end

    record_arrival!(world.stats)
    _record_arrival_optional!(pipeline)
    _record_zone_arrival!(world, e.zone_id)
    if is_first_entry
        sys_zs = get_system_zone_stats_fast(world)
        sys_zs !== nothing && record_arrival!(sys_zs)
    end

    add_des_agent!(world, e.entity_id, DESAgent(t, e.zone_id, e.priority, Inf))

    if cz.mode_code == COMBINER_BATCH
        mkey = cz.config.match_attribute
        kval = isempty(mkey) ? nothing : _combiner_item_key(world, e.entity_id, mkey)
        if kval !== nothing
            if !haskey(cz.keyed_buckets, kval)
                cz.keyed_buckets[kval] = UInt64[]
                push!(cz.group_order, kval)
            end
            push!(cz.keyed_buckets[kval], e.entity_id)
        else
            push!(cz.port_bufs[1], e.entity_id)
        end
    elseif pidx <= 1
        push!(cz.carrier_buf, e.entity_id)
    else
        ci = clamp(pidx - 1, 1, length(cz.port_bufs))
        push!(cz.port_bufs[ci], e.entity_id)
    end
    zone.queue_length = _combiner_waiting_count(cz)

    assembled = _combiner_try_assemble!(world, fel, configs, rng, e.zone_id, zone, cfg, t; allow_partial=false)
    if !assembled
        _combiner_arm_timeout!(world, fel, e.zone_id, cz, t)
    end

    e.is_external && _schedule_next_arrival!(world, fel, zone, configs, rng, e.zone_id, cfg, t)
    return nothing
end
