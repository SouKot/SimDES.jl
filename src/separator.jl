# ─────────────────────────────────────────────────────────────────────────────
# separator.jl — Universal Unpack / Dismantle / Clone Station Runtime (V2.2b)
#
# Supports 3 clean operating modes:
#   - SEPARATOR_UNPACK    (0x00): Reversible take_out! restoring original child IDs
#   - SEPARATOR_DISMANTLE (0x01): Permanent BOM teardown spawning child entities
#   - SEPARATOR_CLONE     (0x02): Original parent + N cloned copies onto output ports
#
# Outputs sit in per-port `pending_out[p]` queues and drain asynchronously as each
# downstream target accepts items, with full `STATE_BLOCKED` accounting while held.
# ─────────────────────────────────────────────────────────────────────────────

const SEPARATOR_UNPACK    = UInt8(0)
const SEPARATOR_DISMANTLE = UInt8(1)
const SEPARATOR_CLONE     = UInt8(2)

@inline function _separator_mode_code(m::Symbol)::UInt8
    m === :unpack    && return SEPARATOR_UNPACK
    m === :dismantle && return SEPARATOR_DISMANTLE
    m === :clone     && return SEPARATOR_CLONE
    throw(ArgumentError("Unsupported separator_mode :$m; expected :unpack, :dismantle, or :clone"))
end

"""
    DismantleEntry(port_idx, port_id, entity_type, qty, copy_attrs=true)

Bill-of-materials output specification for `:dismantle` mode on a `separator` zone.
"""
struct DismantleEntry
    port_idx    :: Int
    port_id     :: String
    entity_type :: String
    qty         :: Int
    copy_attrs  :: Bool
end
DismantleEntry(port_id::AbstractString, entity_type::AbstractString, qty::Int; port_idx::Int=2, copy_attrs::Bool=true) =
    DismantleEntry(port_idx, String(port_id), String(entity_type), qty, copy_attrs)

"""
    SeparatorConfig

Immutable configuration for a `separator` zone (`:unpack`, `:dismantle`, or `:clone`).
"""
struct SeparatorConfig
    zone_id               :: Int
    mode                  :: Symbol
    out_targets           :: Vector{Int}        # [parent_out, member_out, extra...]
    out_port_ids          :: Vector{String}
    unpack_qty            :: Int                # 0 = unpack all children
    destroy_empty_carrier :: Bool
    release_order         :: Symbol             # :members_first | :carrier_first
    unpack_lifo           :: Bool
    release_interval_sec  :: Float64
    clone_count           :: Int
    copy_attributes       :: Bool
    keep_parent           :: Bool
    dismantle_table       :: Vector{DismantleEntry}
end

function SeparatorConfig(;
    zone_id::Int,
    mode::Symbol = :unpack,
    out_targets::Vector{Int} = Int[0, 0],
    out_port_ids::Vector{String} = String["parent_out", "member_out"],
    unpack_qty::Int = 0,
    destroy_empty_carrier::Bool = false,
    release_order::Symbol = :members_first,
    unpack_lifo::Bool = false,
    release_interval_sec::Real = 0.0,
    clone_count::Int = 2,
    copy_attributes::Bool = true,
    keep_parent::Bool = true,
    dismantle_table::Vector{DismantleEntry} = DismantleEntry[],
)
    _separator_mode_code(mode)
    release_order in (:members_first, :carrier_first) ||
        throw(ArgumentError("release_order must be :members_first or :carrier_first"))
    ntarg = max(length(out_targets), length(out_port_ids))
    targs = copy(out_targets)
    pids = copy(out_port_ids)
    while length(targs) < ntarg
        push!(targs, 0)
    end
    while length(pids) < ntarg
        push!(pids, length(pids) == 0 ? "parent_out" : (length(pids) == 1 ? "member_out" : "out_$(length(pids) + 1)"))
    end
    return SeparatorConfig(
        zone_id, mode, targs, pids, max(0, unpack_qty), destroy_empty_carrier,
        release_order, unpack_lifo, max(0.0, Float64(release_interval_sec)),
        max(0, clone_count), copy_attributes, keep_parent, dismantle_table,
    )
end

"""
    SeparatorZoneState

Mutable per-zone runtime state managing pending released parent/member entities per
output port, staggered dispatch timing, and transform counters.
"""
mutable struct SeparatorZoneState
    config               :: SeparatorConfig
    mode_code            :: UInt8
    pending_out          :: Vector{Vector{UInt64}}
    blocked_parent_id    :: UInt64
    blocked_parent_arr_t :: Float64
    next_release_time    :: Float64
    release_scheduled    :: Bool
    member_released_fn   :: Any
    separated_parents    :: Int
    members_released     :: Int
    consumed_by_transform :: Int
    created_by_transform  :: Int
end

function SeparatorZoneState(cfg::SeparatorConfig)
    mcode = _separator_mode_code(cfg.mode)
    nports = max(2, length(cfg.out_targets))
    return SeparatorZoneState(
        cfg, mcode, [UInt64[] for _ in 1:nports],
        UInt64(0), 0.0, -Inf, false, nothing,
        0, 0, 0, 0,
    )
end

"""
    SeparatorRuntime <: SimCore.AbstractWorldExtension

World extension tracking all `separator` zone runtimes.
"""
mutable struct SeparatorRuntime <: SimCore.AbstractWorldExtension
    zones :: Dict{Int, SeparatorZoneState}
end
SeparatorRuntime() = SeparatorRuntime(Dict{Int, SeparatorZoneState}())

@inline function _get_separator_runtime(world::SimWorld)::SeparatorRuntime
    return SimCore.get_extension!(world, SeparatorRuntime) do
        SeparatorRuntime()
    end
end

@inline function _get_separator_state(world::SimWorld, zid::Int)::Union{Nothing, SeparatorZoneState}
    srt = SimCore.get_extension(world, SeparatorRuntime)
    srt === nothing && return nothing
    return get(srt.zones, zid, nothing)
end

@inline _is_separator_zone(world::SimWorld, zid::Int)::Bool = _get_separator_state(world, zid) !== nothing

"""
    register_separator!(world::SimWorld, cfg::SeparatorConfig) -> SeparatorZoneState

Register a [`SeparatorConfig`](@ref) (`:unpack`, `:dismantle`, or `:clone`) on `world`
for `cfg.zone_id` and initialize its per-port discharge state.
"""
function register_separator!(world::SimWorld, cfg::SeparatorConfig)::SeparatorZoneState
    srt = _get_separator_runtime(world)
    sz = SeparatorZoneState(cfg)
    srt.zones[cfg.zone_id] = sz
    return sz
end

@inline function _separator_has_pending(sz::SeparatorZoneState)::Bool
    @inbounds for q in sz.pending_out
        !isempty(q) && return true
    end
    return false
end

@inline function _separator_pending_total(sz::SeparatorZoneState)::Int
    tot = 0
    @inbounds for q in sz.pending_out
        tot += length(q)
    end
    return tot
end

function _separator_routes_to(sz::SeparatorZoneState, dest_id::Int)::Bool
    dest_id <= 0 && return false
    for t in sz.config.out_targets
        t == dest_id && return true
    end
    return false
end

@inline function _separator_member_dest_port(sz::SeparatorZoneState)::Tuple{Int, Int}
    targs = sz.config.out_targets
    if length(targs) >= 2 && targs[2] >= 0
        return (2, targs[2])
    elseif length(targs) >= 1 && targs[1] >= 0 && sz.config.destroy_empty_carrier
        return (1, targs[1])
    elseif length(targs) >= 2
        return (2, max(0, targs[2]))
    end
    return (1, isempty(targs) ? 0 : max(0, targs[1]))
end

function _separator_outlet_wait(world::SimWorld, configs::Dict{Int, ZoneConfig}, sz::SeparatorZoneState, t::Float64)::Float64
    iv = sz.config.release_interval_sec
    if iv > 0.0 && t + 1e-12 < sz.next_release_time
        return sz.next_release_time - t
    end
    best = Inf
    for p in eachindex(sz.pending_out)
        isempty(sz.pending_out[p]) && continue
        dest = p <= length(sz.config.out_targets) ? sz.config.out_targets[p] : 0
        w = dest <= 0 ? 0.0 : _dest_wait(world, configs, dest, t)
        w < best && (best = w)
        best == 0.0 && break
    end
    return best
end

function _separator_copy_entity_attrs!(world::SimWorld, src_id::UInt64, dst_id::UInt64, parent_link_id::UInt64=UInt64(0))
    src = get(world.entity_attributes, src_id, nothing)
    if src !== nothing && !isempty(src)
        world.entity_attributes[dst_id] = copy(src)
    end
    if parent_link_id > UInt64(0)
        SimCore.set_entity_attribute!(world, dst_id, "parent_id", Int(parent_link_id))
    end
    return nothing
end

function _separator_emit_entity!(
    world::SimWorld,
    fel::FutureEventList,
    zid::Int,
    zone::ZoneState,
    sz::SeparatorZoneState,
    uid::UInt64,
    dest::Int,
    t::Float64,
)
    ag = get_des_agent(world, uid)
    prio = ag !== nothing ? ag.priority : 0
    arr_t = ag !== nothing ? ag.arrival_time : t
    if dest <= 0
        _record_system_exit!(world, uid, arr_t, t, 0.0)
    else
        _schedule_routed_arrival!(world, fel, uid, dest, prio, t, zid, zone)
    end
    return nothing
end

function _separator_drain_pending!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zid::Int,
    zone::ZoneState,
    cfg::ZoneConfig,
    sz::SeparatorZoneState,
    t::Float64;
    pipeline::Union{Nothing, StatsPipeline}=nothing,
)
    order = sz.config.release_order === :carrier_first ? (1:length(sz.pending_out)) : vcat(collect(2:length(sz.pending_out)), [1])
    iv = sz.config.release_interval_sec
    released_any = false

    for p in order
        p <= length(sz.pending_out) || continue
        q = sz.pending_out[p]
        isempty(q) && continue
        dest = p <= length(sz.config.out_targets) ? sz.config.out_targets[p] : 0
        while !isempty(q)
            if iv > 0.0 && t + 1e-12 < sz.next_release_time
                break
            end
            w = dest <= 0 ? 0.0 : _dest_wait(world, configs, dest, t)
            if w > 0.0
                _schedule_outlet_retry!(fel, zid, w, t)
                break
            end
            uid = popfirst!(q)
            _separator_emit_entity!(world, fel, zid, zone, sz, uid, dest, t)
            released_any = true
            if iv > 0.0
                sz.next_release_time = t + iv
                if _separator_has_pending(sz) && !sz.release_scheduled
                    sz.release_scheduled = true
                    schedule!(fel, SimCore.CustomUserEvent(zid, "", :_sep_release, sz.next_release_time), sz.next_release_time)
                end
                if t + 1e-12 < sz.next_release_time
                    break
                end
            end
        end
        if iv > 0.0 && _separator_has_pending(sz) && t + 1e-12 < sz.next_release_time
            break
        end
    end

    if !_separator_has_pending(sz) && sz.blocked_parent_id != UInt64(0)
        pid = sz.blocked_parent_id
        sz.blocked_parent_id = UInt64(0)
        idx_pk = findfirst(==(pid), zone.parked)
        if idx_pk !== nothing
            deleteat!(zone.parked, idx_pk)
            world.total_parked_count = max(0, world.total_parked_count - 1)
        end
        if isempty(zone.in_service)
            _failure_clock_exit_working!(world, fel, zid, zone, cfg, t)
        end
        zone.busy_servers = max(0, zone.busy_servers - 1)
        !zone.is_conveyor && _failure_clock_on_cycle!(world, fel, zid, zone, cfg, rng, t)
        _apply_deferred_failures_after_cycle!(world, fel, zid, zone, cfg, t)
        if zone.off_shift_pending && isempty(zone.in_service) && isempty(zone.in_setup)
            zone.off_shift_pending = false
            zone.num_servers = 0
            _failure_clock_on_shift_pause!(world, fel, zid, zone, cfg, t)
        end
        _wake_zone_capacity!(world, fel, configs, zid, zone, cfg, rng, t)
        if world.has_conveyor_zones || world.total_parked_count > 0 || !isempty(world.entity_kinematics)
            _release_upstream!(world, fel, configs, zid, t)
        end
    end

    if _separator_has_pending(sz) && iv > 0.0 && !sz.release_scheduled
        next_t = max(t + iv, sz.next_release_time)
        sz.release_scheduled = true
        schedule!(fel, SimCore.CustomUserEvent(zid, "", :_sep_release, next_t), next_t)
    end
    return released_any
end

function _separator_complete!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    e::ProcessComplete,
    zone::ZoneState,
    cfg::ZoneConfig,
    sz::SeparatorZoneState,
    t::Float64;
    pipeline::Union{Nothing, StatsPipeline}=nothing,
    sync_bufs::Union{Nothing, HybridSyncBuffers}=nothing,
)
    parent_id = e.entity_id
    if !isempty(zone.in_service)
        _remove_in_service!(zone, parent_id)
    end
    agent = get_des_agent(world, parent_id)
    wait_time = (agent === nothing || agent.service_start_time == Inf) ? 0.0 :
                agent.service_start_time - agent.arrival_time
    zone_sojourn = agent === nothing ? 0.0 : (t - agent.arrival_time)
    parent_prio = agent === nothing ? 0 : agent.priority

    record_departure!(world.stats, wait_time, zone_sojourn)
    _record_departure_optional!(pipeline, wait_time, zone_sojourn)
    _record_zone_departure!(world, e.station_id, wait_time, zone_sojourn)
    if !isempty(world.entity_attributes) && haskey(world.entity_attributes, parent_id)
        world.last_processed_attrs[e.station_id] = copy(world.entity_attributes[parent_id])
    end

    sz.separated_parents += 1
    parent_targ = isempty(sz.config.out_targets) ? 0 : sz.config.out_targets[1]

    if sz.mode_code == SEPARATOR_UNPACK
        ch_parent = SimCore.EntityHandle(Int32(parent_id), UInt8(2))
        cvec = get(world.containment_children, ch_parent, nothing)
        n_total = cvec === nothing ? 0 : length(cvec)
        k_take = sz.config.unpack_qty > 0 ? min(sz.config.unpack_qty, n_total) : n_total
        mem_port, _ = _separator_member_dest_port(sz)
        while length(sz.pending_out) < mem_port
            push!(sz.pending_out, UInt64[])
        end
        if cvec !== nothing && k_take > 0
            for _ in 1:k_take
                ch_item = sz.config.unpack_lifo ? pop!(cvec) : popfirst!(cvec)
                delete!(world.containment_parent, ch_item)
                cid = UInt64(ch_item.id)
                if get_des_agent(world, cid) === nothing
                    add_des_agent!(world, cid, DESAgent(t, e.station_id, parent_prio, t))
                end
                sz.members_released += 1
                sz.member_released_fn !== nothing && sz.member_released_fn(world, e.station_id, cid, t)
                push!(sz.pending_out[mem_port], cid)
            end
            isempty(cvec) && delete!(world.containment_children, ch_parent)
        end
        empty_after = (cvec === nothing || isempty(cvec))
        drop_carrier = empty_after && (sz.config.destroy_empty_carrier || (parent_targ < 0 && length(sz.config.out_targets) >= 2 && sz.config.out_targets[2] >= 0))
        if drop_carrier
            remove_des_agent!(world, parent_id)
            delete!(world.entry_times, parent_id)
            sz.consumed_by_transform += 1
        else
            push!(sz.pending_out[1], parent_id)
        end
    elseif sz.mode_code == SEPARATOR_DISMANTLE
        if sz.config.keep_parent
            push!(sz.pending_out[1], parent_id)
        end
        if isempty(sz.config.dismantle_table)
            mem_port, _ = _separator_member_dest_port(sz)
            while length(sz.pending_out) < mem_port
                push!(sz.pending_out, UInt64[])
            end
            cid = SimCore.new_entity_id!(world, e.station_id)
            record_first_entry_time!(world.entry_times, cid, t)
            sz.config.copy_attributes && _separator_copy_entity_attrs!(world, parent_id, cid, parent_id)
            add_des_agent!(world, cid, DESAgent(t, e.station_id, parent_prio, t))
            sz.created_by_transform += 1
            sz.members_released += 1
            sz.member_released_fn !== nothing && sz.member_released_fn(world, e.station_id, cid, t)
            push!(sz.pending_out[mem_port], cid)
        else
            for entry in sz.config.dismantle_table
                pidx = clamp(entry.port_idx, 1, max(entry.port_idx, length(sz.pending_out)))
                while length(sz.pending_out) < pidx
                    push!(sz.pending_out, UInt64[])
                end
                for _ in 1:max(0, entry.qty)
                    cid = SimCore.new_entity_id!(world, e.station_id)
                    record_first_entry_time!(world.entry_times, cid, t)
                    entry.copy_attrs && _separator_copy_entity_attrs!(world, parent_id, cid, parent_id)
                    !isempty(entry.entity_type) && _apply_entity_type_template!(world, cid, entry.entity_type)
                    add_des_agent!(world, cid, DESAgent(t, e.station_id, parent_prio, t))
                    sz.created_by_transform += 1
                    sz.members_released += 1
                    sz.member_released_fn !== nothing && sz.member_released_fn(world, e.station_id, cid, t)
                    push!(sz.pending_out[pidx], cid)
                end
            end
        end
        if !sz.config.keep_parent
            remove_des_agent!(world, parent_id)
            delete!(world.entry_times, parent_id)
            sz.consumed_by_transform += 1
        end
    else
        # SEPARATOR_CLONE: original goes out parent_out; clone_count copies go out member_out (or parent_out if single output)
        if sz.config.keep_parent
            push!(sz.pending_out[1], parent_id)
        end
        mem_port = length(sz.config.out_targets) >= 2 && sz.config.out_targets[2] > 0 ? 2 : 1
        while length(sz.pending_out) < mem_port
            push!(sz.pending_out, UInt64[])
        end
        for _ in 1:sz.config.clone_count
            cid = SimCore.new_entity_id!(world, e.station_id)
            record_first_entry_time!(world.entry_times, cid, t)
            sz.config.copy_attributes && _separator_copy_entity_attrs!(world, parent_id, cid, parent_id)
            add_des_agent!(world, cid, DESAgent(t, e.station_id, parent_prio, t))
            sz.created_by_transform += 1
            sz.members_released += 1
            sz.member_released_fn !== nothing && sz.member_released_fn(world, e.station_id, cid, t)
            push!(sz.pending_out[mem_port], cid)
        end
        if !sz.config.keep_parent
            remove_des_agent!(world, parent_id)
            delete!(world.entry_times, parent_id)
            sz.consumed_by_transform += 1
        end
    end

    # Track parent sentinel in `parked` so `zone.busy_servers` stays occupied and
    # `_update_time_averages!` logs exact `STATE_BLOCKED` whenever pending_out waits.
    sz.blocked_parent_id = parent_id
    push!(zone.parked, parent_id)
    world.total_parked_count += 1

    _separator_drain_pending!(world, fel, configs, rng, e.station_id, zone, cfg, sz, t; pipeline=pipeline)
    _mark_departure_optional!(sync_bufs, parent_id)
    return nothing
end
