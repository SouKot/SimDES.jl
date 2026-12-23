# Engine-internal multi-port intake strategies for SimDES stations.
# Operates directly on `world.port_directory` and `world.zone_states` without
# depending on any external scripting/helper package.

@inline function _des_in_port_wires(world::SimWorld, h::SimCore.EntityHandle, psym::Symbol)::Vector{SimCore.PortWireLink}
    wires = get(world.port_directory.wires, (h, psym), nothing)
    wires !== nothing && return wires
    if psym in (:in_flow, :flow_in, :in)
        for alt in (:in_flow, :flow_in, :in)
            w = get(world.port_directory.wires, (h, alt), nothing)
            w !== nothing && return w
        end
    end
    return SimCore.PortWireLink[]
end

@inline function _des_peer_zone_id(world::SimWorld, peer_h::SimCore.EntityHandle)::Int
    zid = get(world.port_directory.handle_to_zone, peer_h, 0)
    zid > 0 && return zid
    haskey(world.zone_states, Int(peer_h.id)) && return Int(peer_h.id)
    return 0
end

@inline function _des_dequeue_zone_head!(zs::ZoneState, uid::UInt64)::SimCore.EntityHandle
    idx = findfirst(==(uid), zs.queue)
    idx === nothing && return SimCore.INVALID_HANDLE
    deleteat!(zs.queue, idx)
    zs.queue_length = length(zs.queue)
    return SimCore.EntityHandle(Int32(uid), UInt8(2))
end

@inline function _des_can_pull_from_zone(zs::ZoneState)::Bool
    isempty(zs.queue) && return false
    zs.is_conveyor && return false
    # Passive custom-process queues are pullable; active push stations
    # (standard processing with downstream push routing or active service slots)
    # hold items for their own server and must never be bypassed by downstream pulls.
    if zs.process_mode !== :custom
        (!isempty(zs.in_service) || zs.routing_kind != 0x00) && return false
    end
    return true
end

function _des_pull_slot_order!(world::SimWorld, h::SimCore.EntityHandle, psym::Symbol)::SimCore.EntityHandle
    for w in _des_in_port_wires(world, h, psym)
        qzid = _des_peer_zone_id(world, w.peer_handle)
        qzid <= 0 && continue
        zs = get(world.zone_states, qzid, nothing)
        (zs === nothing || !_des_can_pull_from_zone(zs)) && continue
        return _des_dequeue_zone_head!(zs, first(zs.queue))
    end
    return SimCore.INVALID_HANDLE
end

function _des_pull_round_robin!(world::SimWorld, h::SimCore.EntityHandle, psym::Symbol)::SimCore.EntityHandle
    links = _des_in_port_wires(world, h, psym)
    n = length(links)
    n == 0 && return SimCore.INVALID_HANDLE
    cursor = get(world.port_directory.round_robin_cursors, (h, psym), 0)
    for offset in 1:n
        slot_idx = mod1(cursor + offset, n)
        for w in links
            w.slot == slot_idx || continue
            qzid = _des_peer_zone_id(world, w.peer_handle)
            qzid <= 0 && continue
            zs = get(world.zone_states, qzid, nothing)
            (zs === nothing || !_des_can_pull_from_zone(zs)) && continue
            pulled = _des_dequeue_zone_head!(zs, first(zs.queue))
            if isvalid(pulled)
                world.port_directory.round_robin_cursors[(h, psym)] = slot_idx
                return pulled
            end
        end
    end
    return SimCore.INVALID_HANDLE
end

function _des_pull_longest!(world::SimWorld, h::SimCore.EntityHandle, psym::Symbol)::SimCore.EntityHandle
    best_zs = nothing
    best_uid = UInt64(0)
    best_len = -1
    for w in _des_in_port_wires(world, h, psym)
        qzid = _des_peer_zone_id(world, w.peer_handle)
        qzid <= 0 && continue
        zs = get(world.zone_states, qzid, nothing)
        (zs === nothing || !_des_can_pull_from_zone(zs)) && continue
        qlen = zs.queue_length
        if qlen > best_len
            best_len = qlen
            best_zs = zs
            best_uid = first(zs.queue)
        end
    end
    best_zs === nothing && return SimCore.INVALID_HANDLE
    return _des_dequeue_zone_head!(best_zs, best_uid)
end

function _des_pull_highest_fill!(world::SimWorld, h::SimCore.EntityHandle, psym::Symbol)::SimCore.EntityHandle
    best_zs = nothing
    best_uid = UInt64(0)
    best_fill = -1.0
    for w in _des_in_port_wires(world, h, psym)
        qzid = _des_peer_zone_id(world, w.peer_handle)
        qzid <= 0 && continue
        zs = get(world.zone_states, qzid, nothing)
        (zs === nothing || !_des_can_pull_from_zone(zs)) && continue
        fr = zs.capacity <= 0 ? 1.0 : clamp(Float64(zs.queue_length + zs.busy_servers) / Float64(zs.capacity), 0.0, 1.0)
        if fr > best_fill
            best_fill = fr
            best_zs = zs
            best_uid = first(zs.queue)
        end
    end
    best_zs === nothing && return SimCore.INVALID_HANDLE
    return _des_dequeue_zone_head!(best_zs, best_uid)
end
