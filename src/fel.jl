"""
    fel.jl — Future Event List (Contiguous Flat Binary Min-Heap with Total-Order EventKey)

The FEL is the central data structure of any DES engine.
Every pending event is stored here, ordered by a total-order `EventKey(t_ps, priority_eps, source_zone, seq)`:
- `t_ps::Int64`: simulated timestamp quantized to 1 picosecond (`10^-12 s`), eliminating 1-ULP IEEE-754 drift.
- `priority_eps::Int32`: micro-step phase priority tie-breaker.
- `source_zone::Int32`: originating zone / logical process ID.
- `seq::UInt64`: monotonic event sequence number (strict FIFO tie-breaking).

Implementation: `FlatBinaryMinHeap` (contiguous array-backed binary min-heap)
- Zero `Dict` hash-table overhead (3x–5x faster than `DataStructures.PriorityQueue`).
- Insert: O(log n) in contiguous memory.
- Dequeue-min: O(log n) in contiguous memory.
- Cancel: O(1) via lazy deletion (`cancelled::Set{UInt64}`).
"""

"""
    HeapNode

Single entry in `FlatBinaryMinHeap`.
"""
struct HeapNode
    key   :: EventKey
    event :: CancellableEvent
end

@inline HeapNode(key::EventKey, event::CancellableEvent, ::Float64) = HeapNode(key, event)

@inline function Base.getproperty(n::HeapNode, s::Symbol)
    s === :t && return getfield(n, :event).time
    return getfield(n, s)
end

Base.propertynames(::HeapNode) = (:key, :event, :t)

"""
    FlatBinaryMinHeap

Contiguous `Vector{HeapNode}` binary min-heap ordered by `EventKey`.
"""
mutable struct FlatBinaryMinHeap
    nodes :: Vector{HeapNode}
end

FlatBinaryMinHeap() = FlatBinaryMinHeap(HeapNode[])

@inline Base.isempty(h::FlatBinaryMinHeap)::Bool = Base.isempty(h.nodes)
@inline Base.length(h::FlatBinaryMinHeap)::Int   = Base.length(h.nodes)
@inline Base.empty!(h::FlatBinaryMinHeap)        = (Base.empty!(h.nodes); h)

@inline function Base.first(h::FlatBinaryMinHeap)::Tuple{CancellableEvent, Float64}
    n = @inbounds h.nodes[1]
    return (n.event, n.t)
end

@inline function peek_node(h::FlatBinaryMinHeap)::HeapNode
    return @inbounds h.nodes[1]
end

@inline function Base.iterate(h::FlatBinaryMinHeap, idx::Int = 1)
    idx > Base.length(h.nodes) && return nothing
    n = @inbounds h.nodes[idx]
    return ((n.event, n.t), idx + 1)
end

@inline function _sift_up!(nodes::Vector{HeapNode}, idx::Int)
    item = @inbounds nodes[idx]
    item_key = item.key
    while idx > 1
        parent_idx = idx >> 1
        parent = @inbounds nodes[parent_idx]
        if isless(item_key, parent.key)
            @inbounds nodes[idx] = parent
            idx = parent_idx
        else
            break
        end
    end
    @inbounds nodes[idx] = item
    return nothing
end

@inline function _sift_down!(nodes::Vector{HeapNode}, idx::Int, len::Int, item::HeapNode)
    item_key = item.key
    half = len >> 1
    while idx <= half
        left_idx = idx << 1
        right_idx = left_idx + 1
        smallest_idx = left_idx
        smallest = @inbounds nodes[left_idx]
        if right_idx <= len
            right = @inbounds nodes[right_idx]
            if isless(right.key, smallest.key)
                smallest_idx = right_idx
                smallest = right
            end
        end
        if isless(smallest.key, item_key)
            @inbounds nodes[idx] = smallest
            idx = smallest_idx
        else
            break
        end
    end
    @inbounds nodes[idx] = item
    return nothing
end

@inline function _sift_down!(nodes::Vector{HeapNode}, idx::Int, len::Int)
    return _sift_down!(nodes, idx, len, @inbounds nodes[idx])
end

@inline function push_node!(h::FlatBinaryMinHeap, key::EventKey, cev::CancellableEvent, t::Float64)
    nodes = h.nodes
    push!(nodes, HeapNode(key, cev))
    len = Base.length(nodes)
    len > 1 && _sift_up!(nodes, len)
    return h
end

@inline function pop_node!(h::FlatBinaryMinHeap)::HeapNode
    nodes = h.nodes
    len = Base.length(nodes)
    len == 0 && throw(ArgumentError("Cannot pop from an empty FlatBinaryMinHeap"))
    top = @inbounds nodes[1]
    last_item = pop!(nodes)
    new_len = len - 1
    if new_len > 1
        _sift_down!(nodes, 1, new_len, last_item)
    elseif new_len == 1
        @inbounds nodes[1] = last_item
    end
    return top
end

# Backward-compatibility methods for callers pushing/dequeuing directly on `fel.queue`
@inline function Base.push!(h::FlatBinaryMinHeap, pair::Pair{CancellableEvent, <:Real})
    cev = pair.first
    t = Float64(pair.second)
    key = EventKey(to_picoseconds(t), Int32(0), Int32(0), cev.id)
    return push_node!(h, key, cev, t)
end

@inline function enqueue!(h::FlatBinaryMinHeap, pair::Pair{CancellableEvent, <:Real})
    return push!(h, pair)
end

@inline function dequeue!(h::FlatBinaryMinHeap)::CancellableEvent
    return pop_node!(h).event
end

@inline function dequeue_pair!(h::FlatBinaryMinHeap)::Tuple{CancellableEvent, Float64}
    n = pop_node!(h)
    return (n.event, n.t)
end

"""
    ZoneSeqTable <: AbstractDict{Int32, UInt64}

O(1) vector-backed monotonic per-zone sequence table for positive zone IDs with
a secondary `Dict` fallback for non-positive sentinel zone IDs (e.g. `0`).
Preserves full `AbstractDict{Int32, UInt64}` API compatibility (`empty!`, `get`,
`setindex!`, `iterate`).
"""
mutable struct ZoneSeqTable <: AbstractDict{Int32, UInt64}
    vec   :: Vector{UInt64}
    extra :: Dict{Int32, UInt64}
end

ZoneSeqTable() = ZoneSeqTable(zeros(UInt64, 64), Dict{Int32, UInt64}())

function Base.empty!(t::ZoneSeqTable)
    fill!(t.vec, UInt64(0))
    empty!(t.extra)
    return t
end

@inline function Base.get(t::ZoneSeqTable, k::Integer, default)
    k32 = Int32(k)
    if k32 > Int32(0)
        idx = Int(k32)
        v = t.vec
        if idx <= length(v)
            val = @inbounds v[idx]
            val != UInt64(0) && return val
        end
        return default
    end
    return get(t.extra, k32, default)
end

@inline Base.get(t::ZoneSeqTable, k, default) = default

@inline function Base.getindex(t::ZoneSeqTable, k::Integer)::UInt64
    k32 = Int32(k)
    if k32 > Int32(0)
        idx = Int(k32)
        v = t.vec
        if idx <= length(v)
            val = @inbounds v[idx]
            val != UInt64(0) && return val
        end
        throw(KeyError(k))
    end
    return t.extra[k32]
end

@inline function Base.haskey(t::ZoneSeqTable, k::Integer)::Bool
    k32 = Int32(k)
    if k32 > Int32(0)
        idx = Int(k32)
        return idx <= length(t.vec) && (@inbounds t.vec[idx] != UInt64(0))
    end
    return haskey(t.extra, k32)
end

function Base.setindex!(t::ZoneSeqTable, v::Integer, k::Integer)
    k32 = Int32(k)
    v64 = UInt64(v)
    if k32 > Int32(0)
        idx = Int(k32)
        if idx > length(t.vec)
            old_len = length(t.vec)
            new_len = max(idx, old_len * 2)
            resize!(t.vec, new_len)
            @inbounds for i in (old_len + 1):new_len
                t.vec[i] = UInt64(0)
            end
        end
        @inbounds t.vec[idx] = v64
        return t
    end
    t.extra[k32] = v64
    return t
end

function Base.length(t::ZoneSeqTable)::Int
    c = length(t.extra)
    @inbounds for v in t.vec
        v != UInt64(0) && (c += 1)
    end
    return c
end

function Base.iterate(t::ZoneSeqTable, state = (1, 1, nothing))
    phase, idx, es = state
    if phase == 1
        v = t.vec
        n = length(v)
        @inbounds while idx <= n
            val = v[idx]
            if val != UInt64(0)
                return (Pair{Int32, UInt64}(Int32(idx), val), (1, idx + 1, nothing))
            end
            idx += 1
        end
        res = iterate(t.extra)
        res === nothing && return nothing
        return (res[1], (2, 0, res[2]))
    else
        res = iterate(t.extra, es)
        res === nothing && return nothing
        return (res[1], (2, 0, res[2]))
    end
end

@inline function _next_zone_seq!(t::ZoneSeqTable, orig_z::Int32)::UInt64
    if orig_z > Int32(0)
        idx = Int(orig_z)
        v = t.vec
        if idx <= length(v)
            seq = (@inbounds v[idx]) + UInt64(1)
            @inbounds v[idx] = seq
            return seq
        end
        old_len = length(v)
        new_len = max(idx, old_len * 2)
        resize!(v, new_len)
        @inbounds for i in (old_len + 1):new_len
            v[i] = UInt64(0)
        end
        @inbounds v[idx] = UInt64(1)
        return UInt64(1)
    end
    seq = get(t.extra, orig_z, UInt64(0)) + UInt64(1)
    t.extra[orig_z] = seq
    return seq
end

"""
    FutureEventList

Thread-local (serial) or per-SubModel (PDES) priority queue of simulation events.
Backed by `FlatBinaryMinHeap` ordered by `EventKey` and a local cancellation set `cancelled`.

When `deterministic_mode == true`, `schedule!` automatically populates the 4-tuple
`EventKey(to_picoseconds(t), default_event_priority_eps(ev), origin_zone, origin_zone_seq)`
so tie-breaking is 100% invariant to `SubModel` partitioning and worker thread count.
When `owned_zones !== nothing`, any scheduled event targeting a zone outside `owned_zones`
is appended to `staged_outbox` for two-phase cross-SubModel `SyncEvent` dispatch.
"""
mutable struct FutureEventList
    queue              :: FlatBinaryMinHeap
    cancelled          :: Set{UInt64}
    deterministic_mode :: Bool
    active_origin_zone :: Int32
    zone_seqs          :: ZoneSeqTable
    owned_zones        :: Union{Nothing, Set{Int}}
    owned_zones_mask   :: Vector{Bool}
    staged_outbox      :: Vector{HeapNode}
    next_local_id      :: UInt64
end

function _rebuild_owned_zones_mask!(fel::FutureEventList)
    oz = fel.owned_zones
    if oz === nothing || isempty(oz)
        empty!(fel.owned_zones_mask)
        return fel.owned_zones_mask
    end
    max_z = 0
    for z in oz
        z > max_z && (max_z = z)
    end
    resize!(fel.owned_zones_mask, max_z)
    fill!(fel.owned_zones_mask, false)
    for z in oz
        z > 0 && (@inbounds fel.owned_zones_mask[z] = true)
    end
    return fel.owned_zones_mask
end

function FutureEventList(; deterministic_mode::Bool = false, owned_zones::Union{Nothing, Set{Int}} = nothing)
    fel = FutureEventList(
        FlatBinaryMinHeap(),
        Set{UInt64}(),
        deterministic_mode,
        Int32(0),
        ZoneSeqTable(),
        owned_zones,
        Bool[],
        HeapNode[],
        UInt64(0),
    )
    _rebuild_owned_zones_mask!(fel)
    return fel
end

@inline function _fel_target_zone(ev::SimEvent)::Int
    ev isa TransferOut && return ev.dest_zone
    return Int(default_event_zone(ev))
end
@inline _fel_target_zone(pe::PackedEvent)::Int = Int(pe.zone_id)

"""
    cancel!(fel, id) -> nothing

Lazily cancel the event with ID `id`. The next time `safe_dequeue!` or `peek_time`
encounters it in the FEL, the event will be silently skipped.
"""
cancel!(fel::FutureEventList, id::UInt64) = (push!(fel.cancelled, id); nothing)

@inline function _schedule_packed_fast_ps!(
    fel::FutureEventList,
    pe::PackedEvent,
    tf::Float64,
    actual_ps::Int64,
)::UInt64
    local_id = (fel.next_local_id += UInt64(1))
    if fel.deterministic_mode
        p_eps = default_event_priority_eps(pe)
        orig_z = fel.active_origin_zone != Int32(0) ? fel.active_origin_zone : default_event_zone(pe)
        z_seq = _next_zone_seq!(fel.zone_seqs, orig_z)
        ev_id = ((UInt64(orig_z & Int32(0xFFFF))) << 44) | (z_seq & UInt64(0x00000FFFFFFFFFFF))
        cev = CancellableEvent(ev_id, pe, tf)
        key = EventKey(actual_ps, p_eps, orig_z, z_seq)
    else
        cev = CancellableEvent(local_id, pe, tf)
        key = EventKey(actual_ps, Int32(0), Int32(0), local_id)
    end

    if fel.owned_zones !== nothing
        tz = _fel_target_zone(pe)
        if tz > 0
            mask = fel.owned_zones_mask
            in_owned = tz <= length(mask) ? (@inbounds mask[tz]) : (tz in fel.owned_zones)
            if !in_owned
                push!(fel.staged_outbox, HeapNode(key, cev))
                return cev.id
            end
        end
    end

    push_node!(fel.queue, key, cev, tf)
    return cev.id
end

@inline function _schedule_packed_fast!(fel::FutureEventList, pe::PackedEvent, tf::Float64)::UInt64
    return _schedule_packed_fast_ps!(fel, pe, tf, to_picoseconds(tf))
end

"""
    schedule_packed!(fel, pe::PackedEvent, t; priority_eps=0, source_zone=0, seq=0) -> UInt64

Insert a `PackedEvent` directly into `fel` without boxing an abstract `SimEvent` reference,
populating total-order `EventKey(to_picoseconds(t), priority_eps, source_zone, seq)` and
returning the event ID.
"""
@inline function schedule_packed!(
    fel::FutureEventList,
    pe::PackedEvent,
    t::Real;
    priority_eps::Integer = Int32(0),
    source_zone::Integer  = Int32(0),
    seq::UInt64           = UInt64(0),
    t_ps::Int64           = typemin(Int64),
)::UInt64
    tf = Float64(t)
    actual_ps = t_ps == typemin(Int64) ? to_picoseconds(tf) : t_ps
    if priority_eps == 0 && source_zone == 0 && seq == UInt64(0)
        return _schedule_packed_fast_ps!(fel, pe, tf, actual_ps)
    end
    local_id = (fel.next_local_id += UInt64(1))
    ev_seq = seq == UInt64(0) ? local_id : seq
    cev = CancellableEvent(local_id, pe, tf)
    key = EventKey(actual_ps, Int32(priority_eps), Int32(source_zone), ev_seq)

    if fel.owned_zones !== nothing
        tz = _fel_target_zone(pe)
        if tz > 0
            mask = fel.owned_zones_mask
            in_owned = tz <= length(mask) ? (@inbounds mask[tz]) : (tz in fel.owned_zones)
            if !in_owned
                push!(fel.staged_outbox, HeapNode(key, cev))
                return cev.id
            end
        end
    end

    push_node!(fel.queue, key, cev, tf)
    return cev.id
end

"""
    schedule!(fel, event, t; priority_eps=0, source_zone=0, seq=0) -> UInt64

Pack `event` into an `isbits` `CancellableEvent` with auto-assigned ID, insert into the FEL
with total-order `EventKey(to_picoseconds(t), priority_eps, source_zone, seq)`,
and return the event ID.
"""
@inline function schedule!(
    fel::FutureEventList,
    event::SimEvent,
    t::Real;
    priority_eps::Integer = Int32(0),
    source_zone::Integer  = Int32(0),
    seq::UInt64           = UInt64(0),
)::UInt64
    return schedule_packed!(
        fel, pack_event(event), Float64(t);
        priority_eps = priority_eps,
        source_zone  = source_zone,
        seq          = seq,
    )
end

"""
    schedule_key!(fel, event, key, t = from_picoseconds(key.t_ps)) -> UInt64

Insert `event` (or `PackedEvent`) into `fel` using an explicit pre-constructed `EventKey`.
"""
@inline function schedule_key!(
    fel::FutureEventList,
    pe::PackedEvent,
    key::EventKey,
    t::Real = from_picoseconds(key.t_ps),
)::UInt64
    tf = Float64(t)
    ev_id = ((UInt64(key.source_zone & Int32(0xFFFF))) << 44) | (key.seq & UInt64(0x00000FFFFFFFFFFF))
    if ev_id == UInt64(0)
        ev_id = (fel.next_local_id += UInt64(1))
    end
    cev = CancellableEvent(ev_id, pe, tf)
    push_node!(fel.queue, key, cev, tf)
    return cev.id
end

@inline function schedule_key!(
    fel::FutureEventList,
    event::SimEvent,
    key::EventKey,
    t::Real = from_picoseconds(key.t_ps),
)::UInt64
    return schedule_key!(fel, pack_event(event), key, Float64(t))
end

"""
    safe_dequeue!(fel) -> Union{Tuple{CancellableEvent, Float64}, Nothing}

Dequeue the next non-cancelled event, returning `(event, time)` or `nothing` if empty.
"""
function safe_dequeue!(fel::FutureEventList)
    while !Base.isempty(fel.queue)
        n = pop_node!(fel.queue)
        if !Base.isempty(fel.cancelled) && (n.event.id in fel.cancelled)
            delete!(fel.cancelled, n.event.id)
            SimCore.release_packed_event!(n.event.packed)
            continue
        end
        return n.event, n.t
    end
    return nothing
end

"""
    safe_dequeue_node!(fel) -> Union{HeapNode, Nothing}

Dequeue the next non-cancelled `HeapNode(key, event, t)` or `nothing` if empty.
"""
function safe_dequeue_node!(fel::FutureEventList)::Union{HeapNode, Nothing}
    while !Base.isempty(fel.queue)
        n = pop_node!(fel.queue)
        if !Base.isempty(fel.cancelled) && (n.event.id in fel.cancelled)
            delete!(fel.cancelled, n.event.id)
            SimCore.release_packed_event!(n.event.packed)
            continue
        end
        return n
    end
    return nothing
end

"""
    peek_time(fel) -> Float64

Return the time of the next non-cancelled event without removing it, or `Inf` if empty.
"""
function peek_time(fel::FutureEventList)::Float64
    while !Base.isempty(fel.queue)
        n = peek_node(fel.queue)
        if !Base.isempty(fel.cancelled) && (n.event.id in fel.cancelled)
            delete!(fel.cancelled, n.event.id)
            pop_node!(fel.queue)
            SimCore.release_packed_event!(n.event.packed)
            continue
        end
        return n.t
    end
    return Inf
end

"""
    peek_key(fel) -> Union{EventKey, Nothing}

Return the `EventKey` of the next non-cancelled event without removing it, or `nothing` if empty.
"""
function peek_key(fel::FutureEventList)::Union{EventKey, Nothing}
    while !Base.isempty(fel.queue)
        n = peek_node(fel.queue)
        if !Base.isempty(fel.cancelled) && (n.event.id in fel.cancelled)
            delete!(fel.cancelled, n.event.id)
            pop_node!(fel.queue)
            SimCore.release_packed_event!(n.event.packed)
            continue
        end
        return n.key
    end
    return nothing
end

Base.isempty(fel::FutureEventList) = Base.isempty(fel.queue)
Base.length(fel::FutureEventList)  = Base.length(fel.queue)
function Base.empty!(fel::FutureEventList)
    for n in fel.queue.nodes
        SimCore.release_packed_event!(n.event.packed)
    end
    for n in fel.staged_outbox
        SimCore.release_packed_event!(n.event.packed)
    end
    Base.empty!(fel.queue)
    Base.empty!(fel.cancelled)
    Base.empty!(fel.zone_seqs)
    Base.empty!(fel.staged_outbox)
    fel.active_origin_zone = Int32(0)
    return fel
end
