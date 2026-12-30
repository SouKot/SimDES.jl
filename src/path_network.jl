# ─────────────────────────────────────────────────────────────────────────────
# path_network.jl — Multi-Network Spatial Graph, Dijkstra + A* Routing,
#                   Control Points, Control Areas & Deadlock Detection (V2.2c)
#
# Supports N disconnected networks in a single SimWorld (e.g. :net_agv_loop,
# :net_forklifts, :net_walkways), pure-DES piecewise-linear traversal, dynamic
# edge/node blocking with zero-alloc runtime A* rerouting, and wait-for cycle
# deadlock detection.
# ─────────────────────────────────────────────────────────────────────────────

"""
    PathNode

Single node (waypoint, station dock, park/home, charge pad, or control point) in a `PathNetworkRuntime`.
"""
mutable struct PathNode
    idx              :: Int
    id               :: String
    pos              :: NTuple{3, Float64}
    role             :: Symbol   # :waypoint | :dock | :home_park | :charge_station | :control_point
    station_id       :: String
    dock_role        :: Symbol   # :both | :pickup_outfeed | :dropoff_infeed
    capacity         :: Int
    occupants        :: Vector{UInt64}
    wait_queue       :: Vector{Tuple{UInt64, Int, Float64}} # (mover_uid, priority, enqueued_at)
    control_area_id  :: Symbol
    blocked          :: Bool
    dock_face        :: Symbol   # :auto | :front | :back | :left | :right | :custom
    approach_yaw_rad :: Float64  # NaN = preserve arrival heading; finite = orient vehicle/operator on dock
end

function PathNode(
    idx::Int,
    id::AbstractString,
    pos::NTuple{3, Float64};
    role::Symbol = :waypoint,
    station_id::AbstractString = "",
    dock_role::Symbol = :both,
    capacity::Int = 0,
    control_area_id::Union{Symbol, AbstractString} = Symbol(""),
    blocked::Bool = false,
    dock_face::Symbol = :auto,
    approach_yaw_rad::Real = NaN,
)
    cap = capacity > 0 ? capacity : (role === :control_point ? 1 : typemax(Int))
    ca = control_area_id isa Symbol ? control_area_id : Symbol(control_area_id)
    return PathNode(
        idx, String(id), pos, role, String(station_id), dock_role, cap,
        UInt64[], Tuple{UInt64, Int, Float64}[], ca, blocked,
        dock_face, Float64(approach_yaw_rad),
    )
end

@inline has_approach_yaw(n::PathNode)::Bool = isfinite(n.approach_yaw_rad)

"""
    PathEdge

Directed or bidirectional segment connecting two nodes in a `PathNetworkRuntime`.
"""
mutable struct PathEdge
    idx               :: Int
    id                :: String
    from_idx          :: Int
    to_idx            :: Int
    length_m          :: Float64
    speed_limit_mps   :: Float64
    bidirectional     :: Bool
    capacity          :: Int
    active_count      :: Int
    blocked           :: Bool
    control_area_id   :: Symbol
    total_wait_time_s :: Float64
    total_traversals  :: Int
end

function PathEdge(
    idx::Int,
    id::AbstractString,
    from_idx::Int,
    to_idx::Int;
    length_m::Float64 = 0.0,
    speed_limit_mps::Float64 = 0.0,
    bidirectional::Bool = true,
    capacity::Int = 0,
    blocked::Bool = false,
    control_area_id::Union{Symbol, AbstractString} = Symbol(""),
)
    cap = capacity > 0 ? capacity : typemax(Int)
    ca = control_area_id isa Symbol ? control_area_id : Symbol(control_area_id)
    return PathEdge(
        idx, String(id), from_idx, to_idx,
        Float64(length_m), Float64(speed_limit_mps), bidirectional, cap,
        0, blocked, ca, 0.0, 0,
    )
end

"""
    ControlAreaState

Mutual-exclusion zone spanning one or more path nodes/edges (single-lane aisle locking).
"""
mutable struct ControlAreaState
    id            :: Symbol
    max_occupants :: Int
    occupants     :: Vector{UInt64}
    wait_queue    :: Vector{Tuple{UInt64, Int, Float64}}
end

ControlAreaState(id::Union{Symbol, AbstractString}; max_occupants::Int = 1) =
    ControlAreaState(id isa Symbol ? id : Symbol(id), max(1, max_occupants), UInt64[], Tuple{UInt64, Int, Float64}[])

"""
    PathNetworkRuntime

Compiled path graph with multi-source Dijkstra table and zero-alloc runtime A* fallback.
"""
mutable struct PathNetworkRuntime
    idx                  :: Int
    id                   :: Symbol
    name                 :: String
    default_speed_mps    :: Float64
    deadlock_policy      :: Symbol   # :alert_only | :yield_lowest_priority
    nodes                :: Vector{PathNode}
    node_id_to_idx       :: Dict{String, Int}
    edges                :: Vector{PathEdge}
    edge_id_to_idx       :: Dict{String, Int}
    pair_to_edge         :: Dict{Tuple{Int, Int}, Int}
    adj                  :: Vector{Vector{Tuple{Int, Int}}} # node_idx => [(neighbor_idx, edge_idx)]
    control_areas        :: Dict{Symbol, ControlAreaState}
    dist_matrix          :: Matrix{Float64}
    time_matrix          :: Matrix{Float64}
    next_hop             :: Matrix{Int}
    has_dynamic_blocks   :: Bool
    deadlock_count       :: Int
    active_deadlock_uids :: Vector{UInt64}
    astar_g              :: Vector{Float64}
    astar_f              :: Vector{Float64}
    astar_parent         :: Vector{Int}
    astar_state          :: Vector{UInt8}
    astar_open           :: Vector{Int}
end

function PathNetworkRuntime(
    id::Union{Symbol, AbstractString};
    name::AbstractString = "",
    default_speed_mps::Real = 1.5,
    deadlock_policy::Symbol = :alert_only,
    nodes::Vector{PathNode} = PathNode[],
    edges::Vector{PathEdge} = PathEdge[],
    control_areas::Dict{Symbol, ControlAreaState} = Dict{Symbol, ControlAreaState}(),
)
    net_id = id isa Symbol ? id : Symbol(id)
    nm = isempty(name) ? String(net_id) : String(name)
    dsp = max(0.05, Float64(default_speed_mps))

    node_id_to_idx = Dict{String, Int}()
    for (i, n) in enumerate(nodes)
        n.idx = i
        node_id_to_idx[n.id] = i
        if n.control_area_id !== Symbol("") && !haskey(control_areas, n.control_area_id)
            control_areas[n.control_area_id] = ControlAreaState(n.control_area_id)
        end
    end

    edge_id_to_idx = Dict{String, Int}()
    pair_to_edge = Dict{Tuple{Int, Int}, Int}()
    for (i, e) in enumerate(edges)
        e.idx = i
        if e.length_m <= 0.0 && 1 <= e.from_idx <= length(nodes) && 1 <= e.to_idx <= length(nodes)
            p1 = nodes[e.from_idx].pos
            p2 = nodes[e.to_idx].pos
            e.length_m = max(0.05, sqrt((p2[1] - p1[1])^2 + (p2[2] - p1[2])^2 + (p2[3] - p1[3])^2))
        elseif e.length_m <= 0.0
            e.length_m = 1.0
        end
        if e.speed_limit_mps <= 0.0
            e.speed_limit_mps = dsp
        end
        edge_id_to_idx[e.id] = i
        pair_to_edge[(e.from_idx, e.to_idx)] = i
        if e.bidirectional
            pair_to_edge[(e.to_idx, e.from_idx)] = i
        end
        if e.control_area_id !== Symbol("") && !haskey(control_areas, e.control_area_id)
            control_areas[e.control_area_id] = ControlAreaState(e.control_area_id)
        end
    end

    n_cnt = length(nodes)
    net = PathNetworkRuntime(
        0, net_id, nm, dsp, deadlock_policy,
        nodes, node_id_to_idx, edges, edge_id_to_idx, pair_to_edge,
        [Tuple{Int, Int}[] for _ in 1:n_cnt],
        control_areas,
        fill(Inf, n_cnt, n_cnt),
        fill(Inf, n_cnt, n_cnt),
        zeros(Int, n_cnt, n_cnt),
        false, 0, UInt64[],
        fill(Inf, n_cnt), fill(Inf, n_cnt), zeros(Int, n_cnt), zeros(UInt8, n_cnt), Int[],
    )
    rebuild_shortest_paths!(net)
    return net
end

mutable struct PathNetworkExtension <: SimCore.AbstractWorldExtension
    networks_by_id :: Dict{Symbol, PathNetworkRuntime}
    networks_vec   :: Vector{PathNetworkRuntime}
end
PathNetworkExtension() = PathNetworkExtension(Dict{Symbol, PathNetworkRuntime}(), PathNetworkRuntime[])

@inline function _get_path_network_ext(world::SimWorld)::PathNetworkExtension
    return SimCore.get_extension!(world, PathNetworkExtension) do
        PathNetworkExtension()
    end
end

"""
    get_path_network(world::SimWorld, id) -> Union{Nothing, PathNetworkRuntime}

Retrieve the registered [`PathNetworkRuntime`](@ref) named `id` from `world`, or `nothing`.
"""
@inline function get_path_network(world::SimWorld, id::Union{Symbol, AbstractString})::Union{Nothing, PathNetworkRuntime}
    ext = SimCore.get_extension(world, PathNetworkExtension)
    ext === nothing && return nothing
    sym = id isa Symbol ? id : Symbol(id)
    return get(ext.networks_by_id, sym, nothing)
end

@inline function get_path_node_idx(net::PathNetworkRuntime, node_id::AbstractString)::Int
    return get(net.node_id_to_idx, String(node_id), 0)
end

@inline function edge_between(net::PathNetworkRuntime, u_idx::Int, v_idx::Int)::Union{Nothing, PathEdge}
    eidx = get(net.pair_to_edge, (u_idx, v_idx), 0)
    eidx == 0 && return nothing
    return @inbounds net.edges[eidx]
end

"""
    register_path_network!(world, net::PathNetworkRuntime) -> PathNetworkRuntime

Register a compiled `PathNetworkRuntime` into `world` and precompute its Dijkstra table.
"""
function register_path_network!(world::SimWorld, net::PathNetworkRuntime)::PathNetworkRuntime
    ext = _get_path_network_ext(world)
    if haskey(ext.networks_by_id, net.id)
        existing = ext.networks_by_id[net.id]
        net.idx = existing.idx
        ext.networks_by_id[net.id] = net
        ext.networks_vec[net.idx] = net
    else
        push!(ext.networks_vec, net)
        net.idx = length(ext.networks_vec)
        ext.networks_by_id[net.id] = net
    end
    rebuild_shortest_paths!(net)
    return net
end

"""
    rebuild_shortest_paths!(net::PathNetworkRuntime)

Rebuild adjacency lists and run multi-source Dijkstra (weighted by nominal travel time)
to populate `time_matrix`, `dist_matrix`, and O(1) `next_hop`.
"""
function rebuild_shortest_paths!(net::PathNetworkRuntime)
    N = length(net.nodes)
    net.adj = [Tuple{Int, Int}[] for _ in 1:N]
    empty!(net.pair_to_edge)
    for (ei, e) in enumerate(net.edges)
        (1 <= e.from_idx <= N && 1 <= e.to_idx <= N) || continue
        push!(net.adj[e.from_idx], (e.to_idx, ei))
        net.pair_to_edge[(e.from_idx, e.to_idx)] = ei
        if e.bidirectional
            push!(net.adj[e.to_idx], (e.from_idx, ei))
            net.pair_to_edge[(e.to_idx, e.from_idx)] = ei
        end
    end

    net.dist_matrix = fill(Inf, N, N)
    net.time_matrix = fill(Inf, N, N)
    net.next_hop    = zeros(Int, N, N)
    net.astar_g      = fill(Inf, N)
    net.astar_f      = fill(Inf, N)
    net.astar_parent = zeros(Int, N)
    net.astar_state  = zeros(UInt8, N)
    sizehint!(net.astar_open, max(16, N))
    net.has_dynamic_blocks = any(e -> e.blocked, net.edges) || any(n -> n.blocked, net.nodes)

    N == 0 && return net

    dist_m = Vector{Float64}(undef, N)
    best_t = Vector{Float64}(undef, N)
    first_h = Vector{Int}(undef, N)
    visited = Vector{Bool}(undef, N)

    for s in 1:N
        fill!(dist_m, Inf)
        fill!(best_t, Inf)
        fill!(first_h, 0)
        fill!(visited, false)
        best_t[s] = 0.0
        dist_m[s] = 0.0
        first_h[s] = s

        for _ in 1:N
            u = 0
            u_t = Inf
            @inbounds for i in 1:N
                if !visited[i] && best_t[i] < u_t
                    u_t = best_t[i]
                    u = i
                end
            end
            u == 0 && break
            visited[u] = true
            @inbounds for (v, ei) in net.adj[u]
                e = net.edges[ei]
                spd = e.speed_limit_mps > 0.0 ? e.speed_limit_mps : net.default_speed_mps
                dt = e.length_m / max(0.05, spd)
                alt_t = best_t[u] + dt
                if alt_t < best_t[v] - 1e-12 || (abs(alt_t - best_t[v]) <= 1e-12 && dist_m[u] + e.length_m < dist_m[v])
                    best_t[v] = alt_t
                    dist_m[v] = dist_m[u] + e.length_m
                    first_h[v] = (u == s) ? v : first_h[u]
                end
            end
        end

        @inbounds for t in 1:N
            net.time_matrix[s, t] = best_t[t]
            net.dist_matrix[s, t] = dist_m[t]
            net.next_hop[s, t]    = first_h[t]
        end
    end
    return net
end

@inline function _heuristic_time(net::PathNetworkRuntime, u_idx::Int, dst_idx::Int, max_spd::Float64)::Float64
    p1 = @inbounds net.nodes[u_idx].pos
    p2 = @inbounds net.nodes[dst_idx].pos
    d = sqrt((p2[1] - p1[1])^2 + (p2[2] - p1[2])^2 + (p2[3] - p1[3])^2)
    return d / max(0.05, max_spd)
end

"""
    compute_path!(out_nodes, net, src_idx, dst_idx; avoid_blocked=true, congestion_weight=0.0) -> Float64

Populate `out_nodes` with the node index path `[src_idx, ..., dst_idx]` and return total distance (m).
Uses O(1) Dijkstra lookup table when unblocked with zero congestion weighting, and falls back
to zero-alloc A* when dynamic blocks or congestion weights are active. Returns `Inf` if unreachable.
"""
function compute_path!(
    out_nodes::Vector{Int},
    net::PathNetworkRuntime,
    src_idx::Int,
    dst_idx::Int;
    avoid_blocked::Bool = true,
    congestion_weight::Float64 = 0.0,
)::Float64
    empty!(out_nodes)
    N = length(net.nodes)
    (1 <= src_idx <= N && 1 <= dst_idx <= N) || return Inf
    if avoid_blocked && (net.nodes[src_idx].blocked || net.nodes[dst_idx].blocked)
        return Inf
    end
    if src_idx == dst_idx
        push!(out_nodes, src_idx)
        return 0.0
    end

    if (!avoid_blocked || !net.has_dynamic_blocks) && congestion_weight <= 0.0
        cur = src_idx
        push!(out_nodes, cur)
        steps = 0
        @inbounds while cur != dst_idx
            nxt = net.next_hop[cur, dst_idx]
            nxt <= 0 && (empty!(out_nodes); return Inf)
            push!(out_nodes, nxt)
            cur = nxt
            steps += 1
            steps > N && (empty!(out_nodes); return Inf)
        end
        return @inbounds net.dist_matrix[src_idx, dst_idx]
    end

    # Zero-alloc A* fallback when edges/nodes are blocked or congestion penalty applies
    g = net.astar_g
    f = net.astar_f
    parent = net.astar_parent
    state = net.astar_state
    open_list = net.astar_open
    fill!(g, Inf)
    fill!(f, Inf)
    fill!(parent, 0)
    fill!(state, UInt8(0))
    empty!(open_list)

    max_spd = net.default_speed_mps
    for e in net.edges
        max_spd = max(max_spd, e.speed_limit_mps)
    end

    g[src_idx] = 0.0
    f[src_idx] = _heuristic_time(net, src_idx, dst_idx, max_spd)
    state[src_idx] = UInt8(1)
    push!(open_list, src_idx)

    found = false
    @inbounds while !isempty(open_list)
        best_pos = 1
        best_f = f[open_list[1]]
        for k in 2:length(open_list)
            cand = open_list[k]
            if f[cand] < best_f
                best_f = f[cand]
                best_pos = k
            end
        end
        u = open_list[best_pos]
        open_list[best_pos] = open_list[end]
        pop!(open_list)
        state[u] = UInt8(2)

        if u == dst_idx
            found = true
            break
        end

        for (v, ei) in net.adj[u]
            e = net.edges[ei]
            if avoid_blocked && (e.blocked || net.nodes[v].blocked)
                continue
            end
            state[v] == UInt8(2) && continue
            spd = e.speed_limit_mps > 0.0 ? e.speed_limit_mps : net.default_speed_mps
            step_cost = (e.length_m / max(0.05, spd)) + congestion_weight * Float64(e.active_count)
            tentative_g = g[u] + step_cost
            if tentative_g < g[v]
                parent[v] = u
                g[v] = tentative_g
                f[v] = tentative_g + _heuristic_time(net, v, dst_idx, max_spd)
                if state[v] == UInt8(0)
                    state[v] = UInt8(1)
                    push!(open_list, v)
                end
            end
        end
    end

    !found && return Inf

    cur = dst_idx
    total_dist = 0.0
    @inbounds while cur != 0
        push!(out_nodes, cur)
        p = parent[cur]
        if p != 0
            e = edge_between(net, p, cur)
            e !== nothing && (total_dist += e.length_m)
        end
        cur == src_idx && break
        cur = p
    end
    reverse!(out_nodes)
    if isempty(out_nodes) || out_nodes[1] != src_idx
        empty!(out_nodes)
        return Inf
    end
    return total_dist
end

"""
    set_edge_blocked!(net, edge_id, blocked) -> Bool

Dynamically block or unblock a path edge at runtime, forcing A* rerouting around closed aisles.
"""
function set_edge_blocked!(net::PathNetworkRuntime, edge_id::AbstractString, blocked::Bool)::Bool
    ei = get(net.edge_id_to_idx, String(edge_id), 0)
    ei == 0 && return false
    net.edges[ei].blocked = blocked
    net.has_dynamic_blocks = any(e -> e.blocked, net.edges) || any(n -> n.blocked, net.nodes)
    return true
end

"""
    set_node_blocked!(net, node_id, blocked) -> Bool

Dynamically block or unblock a path node at runtime.
"""
function set_node_blocked!(net::PathNetworkRuntime, node_id::AbstractString, blocked::Bool)::Bool
    ni = get(net.node_id_to_idx, String(node_id), 0)
    ni == 0 && return false
    net.nodes[ni].blocked = blocked
    net.has_dynamic_blocks = any(e -> e.blocked, net.edges) || any(n -> n.blocked, net.nodes)
    return true
end

# ── Node & Control Area Mutual Exclusion + Wait-For Deadlock Detection ─────────

function _remove_waiter!(wq::Vector{Tuple{UInt64, Int, Float64}}, mover_uid::UInt64)
    for i in eachindex(wq)
        if wq[i][1] == mover_uid
            deleteat!(wq, i)
            return true
        end
    end
    return false
end

function _enqueue_waiter!(wq::Vector{Tuple{UInt64, Int, Float64}}, mover_uid::UInt64, priority::Int, t::Float64)
    for i in eachindex(wq)
        if wq[i][1] == mover_uid
            return false
        end
    end
    push!(wq, (mover_uid, priority, t))
    sort!(wq; by = x -> (-x[2], x[3]))
    return true
end

"""
    try_claim_node!(net::PathNetworkRuntime, node_idx, mover_uid, priority, t) -> Bool

Attempt to reserve capacity on `net.nodes[node_idx]` (and its associated control area, if any)
for `mover_uid`. Enqueues `mover_uid` on the node's priority wait queue and returns `false` if full or blocked.
"""
function try_claim_node!(
    net::PathNetworkRuntime,
    node_idx::Int,
    mover_uid::UInt64,
    priority::Int,
    t::Float64,
)::Bool
    (1 <= node_idx <= length(net.nodes)) || return false
    node = @inbounds net.nodes[node_idx]
    (mover_uid in node.occupants) && return true
    if node.blocked || length(node.occupants) >= node.capacity
        _enqueue_waiter!(node.wait_queue, mover_uid, priority, t)
        return false
    end
    if node.control_area_id !== Symbol("")
        try_claim_area!(net, node.control_area_id, mover_uid, priority, t) || return false
    end
    push!(node.occupants, mover_uid)
    _remove_waiter!(node.wait_queue, mover_uid)
    return true
end

"""
    release_node!(net::PathNetworkRuntime, node_idx, mover_uid, t) -> Vector{UInt64}

Release `mover_uid`'s reservation on `net.nodes[node_idx]` (and its control area if no other
node in that area is held by `mover_uid`), returning the vector of woken waiter UIDs.
"""
function release_node!(
    net::PathNetworkRuntime,
    node_idx::Int,
    mover_uid::UInt64,
    t::Float64,
)::Vector{UInt64}
    (1 <= node_idx <= length(net.nodes)) || return UInt64[]
    node = @inbounds net.nodes[node_idx]
    idx = findfirst(==(mover_uid), node.occupants)
    idx !== nothing && deleteat!(node.occupants, idx)

    woken = UInt64[]
    if node.control_area_id !== Symbol("")
        # Release control area only if mover no longer occupies another node in the same area
        still_in_area = false
        for onode in net.nodes
            if onode.control_area_id === node.control_area_id && (mover_uid in onode.occupants)
                still_in_area = true
                break
            end
        end
        if !still_in_area
            append!(woken, release_area!(net, node.control_area_id, mover_uid, t))
        end
    end

    if !node.blocked && length(node.occupants) < node.capacity && !isempty(node.wait_queue)
        for (uid, _, _) in node.wait_queue
            !(uid in woken) && push!(woken, uid)
        end
        empty!(node.wait_queue)
    end
    return woken
end

"""
    try_claim_area!(net::PathNetworkRuntime, area_id, mover_uid, priority, t) -> Bool

Attempt to acquire mutual-exclusion access to control area `area_id` for `mover_uid`.
"""
function try_claim_area!(
    net::PathNetworkRuntime,
    area_id::Symbol,
    mover_uid::UInt64,
    priority::Int,
    t::Float64,
)::Bool
    area_id === Symbol("") && return true
    ca = get(net.control_areas, area_id, nothing)
    ca === nothing && return true
    (mover_uid in ca.occupants) && return true
    if length(ca.occupants) >= ca.max_occupants
        _enqueue_waiter!(ca.wait_queue, mover_uid, priority, t)
        return false
    end
    push!(ca.occupants, mover_uid)
    _remove_waiter!(ca.wait_queue, mover_uid)
    return true
end

"""
    release_area!(net::PathNetworkRuntime, area_id, mover_uid, t) -> Vector{UInt64}

Release `mover_uid` from control area `area_id` and return any woken waiting mover UIDs.
"""
function release_area!(
    net::PathNetworkRuntime,
    area_id::Symbol,
    mover_uid::UInt64,
    t::Float64,
)::Vector{UInt64}
    area_id === Symbol("") && return UInt64[]
    ca = get(net.control_areas, area_id, nothing)
    ca === nothing && return UInt64[]
    idx = findfirst(==(mover_uid), ca.occupants)
    idx !== nothing && deleteat!(ca.occupants, idx)
    woken = UInt64[]
    if length(ca.occupants) < ca.max_occupants && !isempty(ca.wait_queue)
        for (uid, _, _) in ca.wait_queue
            push!(woken, uid)
        end
        empty!(ca.wait_queue)
    end
    return woken
end

"""
    detect_deadlock_cycle(net::PathNetworkRuntime) -> Vector{UInt64}

Inspect active node and Control Area wait-for dependencies (`waiter -> current occupant`).
If a cycle exists, increments `net.deadlock_count`, records `net.active_deadlock_uids`,
and returns the cyclic mover UIDs; otherwise returns an empty vector.
"""
function detect_deadlock_cycle(net::PathNetworkRuntime)::Vector{UInt64}
    has_waiter = any(n -> !isempty(n.wait_queue), net.nodes) ||
                 any(ca -> !isempty(ca.wait_queue), values(net.control_areas))
    if !has_waiter
        empty!(net.active_deadlock_uids)
        return UInt64[]
    end

    wait_edges = Dict{UInt64, Vector{UInt64}}()
    for n in net.nodes
        isempty(n.wait_queue) && continue
        isempty(n.occupants) && continue
        for (wuid, _, _) in n.wait_queue
            targets = get!(wait_edges, wuid, UInt64[])
            for occ in n.occupants
                occ != wuid && !(occ in targets) && push!(targets, occ)
            end
        end
    end
    for ca in values(net.control_areas)
        isempty(ca.wait_queue) && continue
        isempty(ca.occupants) && continue
        for (wuid, _, _) in ca.wait_queue
            targets = get!(wait_edges, wuid, UInt64[])
            for occ in ca.occupants
                occ != wuid && !(occ in targets) && push!(targets, occ)
            end
        end
    end

    isempty(wait_edges) && (empty!(net.active_deadlock_uids); return UInt64[])

    state = Dict{UInt64, UInt8}() # 1 = visiting, 2 = visited
    stack = UInt64[]
    cycle = UInt64[]

    function _dfs(u::UInt64)::Bool
        state[u] = UInt8(1)
        push!(stack, u)
        for v in get(wait_edges, u, UInt64[])
            st = get(state, v, UInt8(0))
            if st == UInt8(1)
                idx = findfirst(==(v), stack)
                if idx !== nothing
                    append!(cycle, @view stack[idx:end])
                end
                return true
            elseif st == UInt8(0)
                _dfs(v) && return true
            end
        end
        pop!(stack)
        state[u] = UInt8(2)
        return false
    end

    for u in keys(wait_edges)
        get(state, u, UInt8(0)) == UInt8(0) || continue
        if _dfs(u)
            net.deadlock_count += 1
            empty!(net.active_deadlock_uids)
            append!(net.active_deadlock_uids, cycle)
            return copy(cycle)
        end
    end
    empty!(net.active_deadlock_uids)
    return UInt64[]
end

"""
    shortest_path_distance(net::PathNetworkRuntime, from_id, to_id) -> Float64

Query unblocked Dijkstra shortest-path distance (m) between two named nodes.
"""
function shortest_path_distance(net::PathNetworkRuntime, from_id::AbstractString, to_id::AbstractString)::Float64
    u = get_path_node_idx(net, from_id)
    v = get_path_node_idx(net, to_id)
    (u == 0 || v == 0) && return Inf
    return @inbounds net.dist_matrix[u, v]
end

@inline function interpolate_segment_pos(
    from_pos::NTuple{3, Float64},
    to_pos::NTuple{3, Float64},
    seg_start_t::Float64,
    seg_end_t::Float64,
    t::Float64,
)::NTuple{3, Float64}
    dt = seg_end_t - seg_start_t
    dt <= 1e-12 && return to_pos
    α = clamp((t - seg_start_t) / dt, 0.0, 1.0)
    return (
        from_pos[1] + α * (to_pos[1] - from_pos[1]),
        from_pos[2] + α * (to_pos[2] - from_pos[2]),
        from_pos[3] + α * (to_pos[3] - from_pos[3]),
    )
end

@inline function segment_heading(from_pos::NTuple{3, Float64}, to_pos::NTuple{3, Float64})::Float64
    dx = to_pos[1] - from_pos[1]
    dy = to_pos[2] - from_pos[2]
    (abs(dx) <= 1e-9 && abs(dy) <= 1e-9) && return 0.0
    return atan(dy, dx)
end
