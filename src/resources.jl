# ─────────────────────────────────────────────────────────────────────────────
# resources.jl — Shared Labor / Tool ResourcePoolRuntime (V2.2c)
#
# Supports stationary & mobile operators (bound to a PathNetworkRuntime),
# skill-tag filtering, atomic multi-unit seize, selection policies, preemption
# (no_preempt | preempt_resume | preempt_cancel), shift calendars, and exact
# 6-state unit residency tracking while syncing SimWorld.resource_pools for
# 100% backward compatibility with Wave 3 HermesScripting helpers.
# ─────────────────────────────────────────────────────────────────────────────

const PHASE_SETUP       = UInt8(1)
const PHASE_PROCESS     = UInt8(2)
const PHASE_REPAIR      = UInt8(3)
const PHASE_DRIVER      = UInt8(4)
const PHASE_RACK_LIFT   = UInt8(5)
const PHASE_RETURN_HOME = UInt8(6)

"""
    ResourceRequirement

Declarative requirement binding a station phase (`setup`, `process`, `repair`) to a `ResourcePoolRuntime`.
"""
struct ResourceRequirement
    phase               :: UInt8
    pool_id             :: Symbol
    qty                 :: Int
    required_skill      :: Symbol
    priority            :: Int
    preempt             :: Bool
    release_on_complete :: Bool
end

function ResourceRequirement(;
    phase::Union{UInt8, Symbol} = PHASE_PROCESS,
    pool_id::Union{Symbol, AbstractString},
    qty::Int = 1,
    required_skill::Union{Symbol, AbstractString} = Symbol(""),
    priority::Int = 0,
    preempt::Bool = false,
    release_on_complete::Bool = true,
)
    pcode = phase isa UInt8 ? phase :
            phase === :setup   ? PHASE_SETUP :
            phase === :repair  ? PHASE_REPAIR :
            phase === :driver  ? PHASE_DRIVER :
            phase === :rack_lift ? PHASE_RACK_LIFT : PHASE_PROCESS
    psym = pool_id isa Symbol ? pool_id : Symbol(pool_id)
    ssym = required_skill isa Symbol ? required_skill : Symbol(required_skill)
    return ResourceRequirement(pcode, psym, max(1, qty), ssym, priority, preempt, release_on_complete)
end

mutable struct ResourceUnitResidency
    idle_s          :: Float64
    travel_to_job_s :: Float64
    working_s       :: Float64
    travel_home_s   :: Float64
    driving_s       :: Float64
    off_shift_s     :: Float64
    last_update_t   :: Float64
end
ResourceUnitResidency() = ResourceUnitResidency(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

"""
    ResourceUnitState

Mutable runtime state of an individual operator or tool unit inside a [`ResourcePoolRuntime`](@ref),
tracking skills, spatial location on a path network, active lease, distance walked, and 6-state residency.
"""
mutable struct ResourceUnitState
    unit_idx               :: Int
    unit_id                :: String
    skills                 :: Set{Symbol}
    state                  :: Symbol   # :idle | :traveling_to_job | :working | :traveling_home | :driving_transporter | :off_shift
    current_node_idx       :: Int
    pos                    :: NTuple{3, Float64}
    heading_rad            :: Float64
    path_nodes             :: Vector{Int}
    path_cursor            :: Int
    seg_start_t            :: Float64
    seg_end_t              :: Float64
    seg_from_pos           :: NTuple{3, Float64}
    seg_to_pos             :: NTuple{3, Float64}
    holder_zone_id         :: Int
    holder_entity_id       :: UInt64
    holder_transporter_uid :: UInt64
    lease_priority         :: Int
    lease_phase            :: UInt8
    active_request_id      :: UInt64
    distance_walked_m      :: Float64
    residency              :: ResourceUnitResidency
    pending_event_id       :: UInt64
end

mutable struct ResourceRequest
    request_id      :: UInt64
    zone_id         :: Int
    entity_id       :: UInt64
    transporter_uid :: UInt64
    fleet_idx       :: Int
    vehicle_idx     :: Int
    phase           :: UInt8
    qty             :: Int
    required_skill  :: Symbol
    priority        :: Int
    preempt         :: Bool
    target_node_idx :: Int
    enqueued_at     :: Float64
    granted_units   :: Vector{Int}
    arrived_units   :: Int
end

"""
    ResourcePoolConfig(; id, name="", capacity=1, skills=Symbol[], selection_rule=:nearest_idle,
                       preemption_policy=:no_preempt, home_behavior=:return_home,
                       shift_schedule_id=Symbol(""), path_network_id=Symbol(""),
                       home_node_id="", walk_speed_mps=1.4, base_pos=(0.0,0.0,0.0))

Immutable specification for a shared stationary or walking labor/tool pool registered via
[`register_resource_pool!`](@ref).
"""
struct ResourcePoolConfig
    id                :: Symbol
    name              :: String
    capacity          :: Int
    skills            :: Vector{Symbol}
    selection_rule    :: Symbol   # :nearest_idle | :least_utilized | :fifo | :best_skill_match
    preemption_policy :: Symbol   # :no_preempt | :preempt_resume | :preempt_cancel
    home_behavior     :: Symbol   # :return_home | :stay_at_last_station
    shift_schedule_id :: Symbol
    path_network_id   :: Symbol
    home_node_id      :: String
    walk_speed_mps    :: Float64
    base_pos          :: NTuple{3, Float64}
end

function ResourcePoolConfig(;
    id::Union{Symbol, AbstractString},
    name::AbstractString = "",
    capacity::Int = 1,
    skills::Vector{<:Union{Symbol, AbstractString}} = Symbol[],
    selection_rule::Symbol = :nearest_idle,
    preemption_policy::Symbol = :no_preempt,
    home_behavior::Symbol = :return_home,
    shift_schedule_id::Union{Symbol, AbstractString} = Symbol(""),
    path_network_id::Union{Symbol, AbstractString} = Symbol(""),
    home_node_id::AbstractString = "",
    walk_speed_mps::Real = 1.4,
    base_pos::NTuple{3, Float64} = (0.0, 0.0, 0.0),
)
    pid = id isa Symbol ? id : Symbol(id)
    nm = isempty(name) ? String(pid) : String(name)
    sk = Symbol[s isa Symbol ? s : Symbol(s) for s in skills]
    sh = shift_schedule_id isa Symbol ? shift_schedule_id : Symbol(shift_schedule_id)
    pn = path_network_id isa Symbol ? path_network_id : Symbol(path_network_id)
    return ResourcePoolConfig(
        pid, nm, max(1, capacity), sk, selection_rule, preemption_policy,
        home_behavior, sh, pn, String(home_node_id), max(0.05, Float64(walk_speed_mps)), base_pos,
    )
end

"""
    ResourcePoolRuntime

Live runtime manager for a shared operator/tool pool, holding unit states, pending/active
resource requests, dispatch rules, and optional shift and path-network bindings.
"""
mutable struct ResourcePoolRuntime
    pool_idx          :: Int
    id                :: Symbol
    name              :: String
    capacity          :: Int
    units             :: Vector{ResourceUnitState}
    pending_requests  :: Vector{ResourceRequest}
    active_requests   :: Dict{UInt64, ResourceRequest}
    selection_rule    :: Symbol
    preemption_policy :: Symbol
    home_behavior     :: Symbol
    shift_schedule_id :: Symbol
    path_network_id   :: Symbol
    home_node_id      :: String
    home_node_idx     :: Int
    walk_speed_mps    :: Float64
    next_request_id   :: UInt64
    off_shift         :: Bool
end

mutable struct WaitingStationJob
    zone_id      :: Int
    entity_id    :: UInt64
    phase        :: UInt8
    pending_reqs :: Int
    setup_dur    :: Float64
    target_fam   :: Symbol
    rem_t        :: Float64
    prof_idx     :: Int
    ttr          :: Float64
end

mutable struct ResourcePoolExtension <: SimCore.AbstractWorldExtension
    pools_by_id          :: Dict{Symbol, ResourcePoolRuntime}
    pools_vec            :: Vector{ResourcePoolRuntime}
    station_requirements :: Dict{Int, Vector{ResourceRequirement}}
    active_leases        :: Dict{Tuple{Int, UInt64, UInt8}, Vector{Tuple{Symbol, Vector{Int}}}}
    waiting_jobs         :: Dict{Tuple{Int, UInt64, UInt8}, WaitingStationJob}
    request_to_job       :: Dict{UInt64, Tuple{Int, UInt64, UInt8}}
    shift_bound_pools    :: Dict{Symbol, Vector{Symbol}}
end

ResourcePoolExtension() = ResourcePoolExtension(
    Dict{Symbol, ResourcePoolRuntime}(),
    ResourcePoolRuntime[],
    Dict{Int, Vector{ResourceRequirement}}(),
    Dict{Tuple{Int, UInt64, UInt8}, Vector{Tuple{Symbol, Vector{Int}}}}(),
    Dict{Tuple{Int, UInt64, UInt8}, WaitingStationJob}(),
    Dict{UInt64, Tuple{Int, UInt64, UInt8}}(),
    Dict{Symbol, Vector{Symbol}}(),
)

@inline function _get_resource_ext(world::SimWorld)::ResourcePoolExtension
    return SimCore.get_extension!(world, ResourcePoolExtension) do
        ResourcePoolExtension()
    end
end

"""
    get_resource_pool_runtime(world::SimWorld, pool_id) -> Union{Nothing, ResourcePoolRuntime}

Look up a registered [`ResourcePoolRuntime`](@ref) by `pool_id` on `world`, or `nothing`.
"""
@inline function get_resource_pool_runtime(world::SimWorld, pool_id::Union{Symbol, AbstractString})::Union{Nothing, ResourcePoolRuntime}
    ext = SimCore.get_extension(world, ResourcePoolExtension)
    ext === nothing && return nothing
    sym = pool_id isa Symbol ? pool_id : Symbol(pool_id)
    return get(ext.pools_by_id, sym, nothing)
end

function update_unit_residency!(u::ResourceUnitState, t::Float64)
    dt = t - u.residency.last_update_t
    if dt > 0.0
        st = u.state
        if st === :idle
            u.residency.idle_s += dt
        elseif st === :traveling_to_job
            u.residency.travel_to_job_s += dt
        elseif st === :working
            u.residency.working_s += dt
        elseif st === :traveling_home
            u.residency.travel_home_s += dt
        elseif st === :driving_transporter
            u.residency.driving_s += dt
        elseif st === :off_shift
            u.residency.off_shift_s += dt
        end
        u.residency.last_update_t = t
    end
    return u.residency
end

function _sync_world_resource_pool!(world::SimWorld, pool::ResourcePoolRuntime)
    rp = get(world.resource_pools, pool.id, nothing)
    busy = 0
    for u in pool.units
        if u.state === :working || u.state === :traveling_to_job || u.state === :driving_transporter
            busy += 1
        end
    end
    if rp === nothing
        rp = ResourcePool(pool.id, pool.capacity)
        rp.in_use = busy
        world.resource_pools[pool.id] = rp
    else
        rp.capacity = pool.capacity
        rp.in_use = busy
    end
    return rp
end

"""
    resource_pool_state_percentages(pool::ResourcePoolRuntime, t::Float64) -> NamedTuple

Flush unit residency accumulators to `t` and return fleet-average percentages across
`working_pct`, `traveling_pct`, `driving_pct`, `idle_pct`, and `off_shift_pct`.
"""
function resource_pool_state_percentages(pool::ResourcePoolRuntime, t::Float64)
    tot = 0.0
    idle = 0.0; tjob = 0.0; work = 0.0; thome = 0.0; drive = 0.0; off = 0.0
    for u in pool.units
        update_unit_residency!(u, t)
        r = u.residency
        idle  += r.idle_s
        tjob  += r.travel_to_job_s
        work  += r.working_s
        thome += r.travel_home_s
        drive += r.driving_s
        off   += r.off_shift_s
    end
    tot = idle + tjob + work + thome + drive + off
    tot <= 0.0 && return (working_pct=0.0, traveling_pct=0.0, driving_pct=0.0, idle_pct=0.0, off_shift_pct=0.0)
    scale = 100.0 / tot
    return (
        working_pct   = work * scale,
        traveling_pct = (tjob + thome) * scale,
        driving_pct   = drive * scale,
        idle_pct      = idle * scale,
        off_shift_pct = off * scale,
    )
end

"""
    register_resource_pool!(world::SimWorld, cfg::ResourcePoolConfig) -> ResourcePoolRuntime

Create and register a [`ResourcePoolRuntime`](@ref) on `world` from `cfg`, spawning
`cfg.capacity` units at `cfg.home_node_id` (or `cfg.base_pos`).
"""
function register_resource_pool!(world::SimWorld, cfg::ResourcePoolConfig)::ResourcePoolRuntime
    ext = _get_resource_ext(world)
    net = cfg.path_network_id !== Symbol("") ? get_path_network(world, cfg.path_network_id) : nothing
    home_idx = 0
    start_pos = cfg.base_pos
    start_yaw = 0.0
    if net !== nothing && !isempty(net.nodes)
        home_idx = isempty(cfg.home_node_id) ? 1 : get_path_node_idx(net, cfg.home_node_id)
        home_idx == 0 && (home_idx = 1)
        home_nd = net.nodes[home_idx]
        start_pos = home_nd.pos
        has_approach_yaw(home_nd) && (start_yaw = home_nd.approach_yaw_rad)
    end

    units = ResourceUnitState[]
    skill_set = Set{Symbol}(cfg.skills)
    for i in 1:cfg.capacity
        uid = "$(cfg.id)_$(i)"
        push!(units, ResourceUnitState(
            i, uid, copy(skill_set), :idle, home_idx, start_pos, start_yaw,
            Int[], 0, 0.0, 0.0, start_pos, start_pos,
            0, UInt64(0), UInt64(0), 0, UInt8(0), UInt64(0), 0.0,
            ResourceUnitResidency(), UInt64(0),
        ))
    end

    pool = ResourcePoolRuntime(
        0, cfg.id, cfg.name, cfg.capacity, units,
        ResourceRequest[], Dict{UInt64, ResourceRequest}(),
        cfg.selection_rule, cfg.preemption_policy, cfg.home_behavior,
        cfg.shift_schedule_id, cfg.path_network_id, cfg.home_node_id, home_idx,
        cfg.walk_speed_mps, UInt64(1), false,
    )

    if haskey(ext.pools_by_id, cfg.id)
        old = ext.pools_by_id[cfg.id]
        pool.pool_idx = old.pool_idx
        ext.pools_by_id[cfg.id] = pool
        ext.pools_vec[pool.pool_idx] = pool
    else
        push!(ext.pools_vec, pool)
        pool.pool_idx = length(ext.pools_vec)
        ext.pools_by_id[cfg.id] = pool
    end

    if cfg.shift_schedule_id !== Symbol("")
        plist = get!(ext.shift_bound_pools, cfg.shift_schedule_id, Symbol[])
        !(cfg.id in plist) && push!(plist, cfg.id)
    end
    _sync_world_resource_pool!(world, pool)
    return pool
end

"""
    register_station_resource_requirements!(world::SimWorld, zone_id::Int, reqs::Vector{ResourceRequirement})

Bind phase-scoped resource requirements (`PHASE_SETUP`, `PHASE_PROCESS`, `PHASE_REPAIR`, etc.)
to station `zone_id` so the engine seizes and releases units automatically.
"""
function register_station_resource_requirements!(world::SimWorld, zone_id::Int, reqs::Vector{ResourceRequirement})
    ext = _get_resource_ext(world)
    ext.station_requirements[zone_id] = copy(reqs)
    return nothing
end

function _unit_available_for_request(u::ResourceUnitState, required_skill::Symbol)::Bool
    (u.state === :idle || u.state === :traveling_home) || return false
    required_skill === Symbol("") && return true
    return required_skill in u.skills
end

function _unit_current_pos(net::Union{Nothing, PathNetworkRuntime}, u::ResourceUnitState, t::Float64)::NTuple{3, Float64}
    if (u.state === :traveling_to_job || u.state === :traveling_home) && u.seg_end_t > u.seg_start_t
        return interpolate_segment_pos(u.seg_from_pos, u.seg_to_pos, u.seg_start_t, u.seg_end_t, t)
    end
    if net !== nothing && 1 <= u.current_node_idx <= length(net.nodes)
        return net.nodes[u.current_node_idx].pos
    end
    return u.pos
end

function _select_units_from_pool(
    pool::ResourcePoolRuntime,
    net::Union{Nothing, PathNetworkRuntime},
    qty::Int,
    required_skill::Symbol,
    target_node_idx::Int,
    t::Float64,
)::Vector{Int}
    cands = Int[]
    for (i, u) in enumerate(pool.units)
        _unit_available_for_request(u, required_skill) && push!(cands, i)
    end
    length(cands) < qty && return Int[]

    if pool.selection_rule === :nearest_idle && net !== nothing && target_node_idx > 0
        sort!(cands; by = i -> begin
            u = pool.units[i]
            nidx = u.current_node_idx
            d = (1 <= nidx <= length(net.nodes)) ? net.dist_matrix[nidx, target_node_idx] : Inf
            update_unit_residency!(u, t)
            (d, u.residency.working_s + u.residency.driving_s, i)
        end)
    elseif pool.selection_rule === :least_utilized
        sort!(cands; by = i -> begin
            u = pool.units[i]
            update_unit_residency!(u, t)
            (u.residency.working_s + u.residency.driving_s + u.residency.travel_to_job_s, i)
        end)
    elseif pool.selection_rule === :best_skill_match
        sort!(cands; by = i -> (length(pool.units[i].skills), i))
    end
    return cands[1:qty]
end

function _cancel_unit_walk!(fel::FutureEventList, u::ResourceUnitState, t::Float64)
    if u.pending_event_id != UInt64(0)
        cancel!(fel, u.pending_event_id)
        u.pending_event_id = UInt64(0)
    end
    empty!(u.path_nodes)
    u.path_cursor = 0
    u.seg_start_t = t
    u.seg_end_t = t
    return nothing
end

function _start_unit_walk_step!(
    fel::FutureEventList,
    net::PathNetworkRuntime,
    pool::ResourcePoolRuntime,
    u::ResourceUnitState,
    req_id::UInt64,
    zone_id::Int,
    entity_id::UInt64,
    phase::UInt8,
    t::Float64,
)::Bool
    (u.path_cursor >= 1 && u.path_cursor < length(u.path_nodes)) || return false
    n_from = u.path_nodes[u.path_cursor]
    n_to = u.path_nodes[u.path_cursor + 1]
    e = edge_between(net, n_from, n_to)
    p1 = net.nodes[n_from].pos
    p2 = net.nodes[n_to].pos
    len_m = e !== nothing ? e.length_m : max(0.05, sqrt((p2[1]-p1[1])^2 + (p2[2]-p1[2])^2 + (p2[3]-p1[3])^2))
    spd = pool.walk_speed_mps
    if e !== nothing && e.speed_limit_mps > 0.0
        spd = min(spd, e.speed_limit_mps)
    end
    dt = len_m / max(0.05, spd)
    u.seg_from_pos = p1
    u.seg_to_pos = p2
    u.seg_start_t = t
    u.seg_end_t = t + dt
    u.heading_rad = segment_heading(p1, p2)
    t_arr = t + dt
    ev_id = schedule_packed!(
        fel,
        pack_event(ResourceGrantedEvent(pool.pool_idx, u.unit_idx, req_id, zone_id, entity_id, phase, t_arr)),
        t_arr,
    )
    u.pending_event_id = ev_id
    return true
end

function _try_preempt_for_request!(
    world::SimWorld,
    fel::FutureEventList,
    pool::ResourcePoolRuntime,
    req_priority::Int,
    required_skill::Symbol,
    qty::Int,
    t::Float64,
)::Vector{Int}
    pool.preemption_policy === :no_preempt && return Int[]
    avail = Int[]
    victims = Int[]
    for (i, u) in enumerate(pool.units)
        if _unit_available_for_request(u, required_skill)
            push!(avail, i)
        elseif (u.state === :working) && u.holder_zone_id > 0 && u.lease_priority < req_priority &&
               (required_skill === Symbol("") || (required_skill in u.skills))
            push!(victims, i)
        end
    end
    length(avail) + length(victims) < qty && return Int[]
    sort!(victims; by = i -> (pool.units[i].lease_priority, i))
    chosen = copy(avail)
    need = qty - length(chosen)
    ext = _get_resource_ext(world)

    for k in 1:need
        vidx = victims[k]
        vu = pool.units[vidx]
        vzid = vu.holder_zone_id
        veid = vu.holder_entity_id
        vphase = vu.lease_phase
        vprio = vu.lease_priority
        vzone = get_zone_or_nothing(world, vzid)

        update_unit_residency!(vu, t)
        if vzone !== nothing && veid > 0
            _update_time_averages!(world, vzone, vzid, t)
            # Interrupt victim zone active service or setup
            interrupted = false
            for idx in eachindex(vzone.in_service)
                if vzone.in_service[idx][1] == veid
                    _, finish_t, ev_id = vzone.in_service[idx]
                    cancel!(fel, ev_id)
                    deleteat!(vzone.in_service, idx)
                    rem_t = pool.preemption_policy === :preempt_resume ? max(0.0, finish_t - t) : -1.0
                    push!(vzone.preempted, (veid, rem_t))
                    if !(veid in vzone.waiting_resource)
                        push!(vzone.waiting_resource, veid)
                    end
                    interrupted = true
                    break
                end
            end
            if !interrupted
                for idx in eachindex(vzone.in_setup)
                    if vzone.in_setup[idx][1] == veid
                        _, finish_t, ev_id = vzone.in_setup[idx]
                        cancel!(fel, ev_id)
                        deleteat!(vzone.in_setup, idx)
                        srt = _get_setup_runtime(world)
                        fam = pop!(srt.pending_families, (vzid, veid), vzone.last_setup_family)
                        rem_t = pool.preemption_policy === :preempt_resume ? max(0.0, finish_t - t) : -1.0
                        push!(vzone.preempted_setup, (veid, rem_t, fam))
                        if !(veid in vzone.waiting_resource)
                            push!(vzone.waiting_resource, veid)
                        end
                        interrupted = true
                        break
                    end
                end
            end

            # Free victim lease records and re-enqueue victim's request cleanly
            lease_key = (vzid, veid, vphase)
            if haskey(ext.active_leases, lease_key)
                for (p_sym, uidxs) in ext.active_leases[lease_key]
                    if p_sym === pool.id
                        filter!(!=(vidx), uidxs)
                    end
                end
            end
            reqs = get(ext.station_requirements, vzid, ResourceRequirement[])
            vreq_skill = Symbol("")
            for r in reqs
                if r.pool_id === pool.id && r.phase == vphase
                    vreq_skill = r.required_skill
                    break
                end
            end
            # Enqueue re-acquire request for victim at original priority
            v_req_id = pool.next_request_id
            pool.next_request_id += UInt64(1)
            net_v = pool.path_network_id !== Symbol("") ? get_path_network(world, pool.path_network_id) : nothing
            v_node = _resolve_station_resource_node(world, vzid, net_v)
            v_req = ResourceRequest(
                v_req_id, vzid, veid, UInt64(0), 0, 0,
                vphase, 1, vreq_skill, vprio, false, v_node, t, Int[], 0,
            )
            pool.active_requests[v_req_id] = v_req
            push!(pool.pending_requests, v_req)
            sort!(pool.pending_requests; by = r -> (-r.priority, r.enqueued_at))
            ext.waiting_jobs[(vzid, veid, vphase)] = WaitingStationJob(vzid, veid, vphase, 1, 0.0, Symbol(""), NaN, 0, 0.0)
            ext.request_to_job[v_req_id] = (vzid, veid, vphase)
        end

        vu.state = :idle
        vu.holder_zone_id = 0
        vu.holder_entity_id = UInt64(0)
        vu.holder_transporter_uid = UInt64(0)
        vu.active_request_id = UInt64(0)
        push!(chosen, vidx)
    end
    return chosen
end

function _assign_units_to_request!(
    world::SimWorld,
    fel::FutureEventList,
    pool::ResourcePoolRuntime,
    net::Union{Nothing, PathNetworkRuntime},
    req::ResourceRequest,
    unit_indices::Vector{Int},
    t::Float64,
)::Symbol
    req.granted_units = copy(unit_indices)
    req.arrived_units = 0
    pool.active_requests[req.request_id] = req

    if req.zone_id > 0 && req.entity_id > 0
        ext = _get_resource_ext(world)
        leases = get!(ext.active_leases, (req.zone_id, req.entity_id, req.phase), Tuple{Symbol, Vector{Int}}[])
        push!(leases, (pool.id, copy(unit_indices)))
    end

    all_immediate = true
    walk_buf = Int[]
    for uidx in unit_indices
        u = pool.units[uidx]
        update_unit_residency!(u, t)
        if u.state === :traveling_home
            u.pos = _unit_current_pos(net, u, t)
            _cancel_unit_walk!(fel, u, t)
        end
        u.holder_zone_id = req.zone_id
        u.holder_entity_id = req.entity_id
        u.holder_transporter_uid = req.transporter_uid
        u.lease_priority = req.priority
        u.lease_phase = req.phase
        u.active_request_id = req.request_id

        need_walk = net !== nothing && req.target_node_idx > 0 &&
                    1 <= u.current_node_idx <= length(net.nodes) &&
                    u.current_node_idx != req.target_node_idx
        if need_walk
            d = compute_path!(walk_buf, net, u.current_node_idx, req.target_node_idx)
            if isfinite(d) && length(walk_buf) >= 2
                all_immediate = false
                u.state = :traveling_to_job
                empty!(u.path_nodes)
                append!(u.path_nodes, walk_buf)
                u.path_cursor = 1
                _start_unit_walk_step!(fel, net, pool, u, req.request_id, req.zone_id, req.entity_id, req.phase, t)
                continue
            end
        end

        u.state = req.phase == PHASE_DRIVER ? :driving_transporter : :working
        if net !== nothing && req.target_node_idx > 0 && 1 <= req.target_node_idx <= length(net.nodes)
            u.current_node_idx = req.target_node_idx
            nd_arr = @inbounds net.nodes[req.target_node_idx]
            u.pos = nd_arr.pos
            has_approach_yaw(nd_arr) && (u.heading_rad = nd_arr.approach_yaw_rad)
        end
        req.arrived_units += 1
    end

    _sync_world_resource_pool!(world, pool)
    return all_immediate ? :granted_immediate : :traveling
end

"""
    request_resource!(world, fel, configs, rng, pool_id; ...) -> Symbol

Request `qty` units from `pool_id`. Returns `:granted_immediate`, `:traveling`, or `:queued`.
When `:granted_immediate`, `out_units` (if supplied) is populated with granted unit indices.
"""
function request_resource!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pool_id::Symbol;
    zone_id::Int = 0,
    entity_id::UInt64 = UInt64(0),
    transporter_uid::UInt64 = UInt64(0),
    fleet_idx::Int = 0,
    vehicle_idx::Int = 0,
    phase::UInt8 = PHASE_PROCESS,
    qty::Int = 1,
    required_skill::Symbol = Symbol(""),
    priority::Int = 0,
    preempt::Bool = false,
    target_node_idx::Int = 0,
    t::Float64 = world.time,
    out_units::Union{Nothing, Vector{Int}} = nothing,
    out_request_id::Union{Nothing, Ref{UInt64}} = nothing,
)::Symbol
    pool = get_resource_pool_runtime(world, pool_id)
    pool === nothing && return :missing_pool
    net = pool.path_network_id !== Symbol("") ? get_path_network(world, pool.path_network_id) : nothing

    req_id = pool.next_request_id
    pool.next_request_id += UInt64(1)
    out_request_id !== nothing && (out_request_id[] = req_id)

    req = ResourceRequest(
        req_id, zone_id, entity_id, transporter_uid, fleet_idx, vehicle_idx,
        phase, qty, required_skill, priority, preempt, target_node_idx, t, Int[], 0,
    )

    if !pool.off_shift
        chosen = _select_units_from_pool(pool, net, qty, required_skill, target_node_idx, t)
        if isempty(chosen) && preempt
            chosen = _try_preempt_for_request!(world, fel, pool, priority, required_skill, qty, t)
        end
        if length(chosen) == qty
            out_units !== nothing && (empty!(out_units); append!(out_units, chosen))
            return _assign_units_to_request!(world, fel, pool, net, req, chosen, t)
        end
    end

    pool.active_requests[req_id] = req
    push!(pool.pending_requests, req)
    sort!(pool.pending_requests; by = r -> (-r.priority, r.enqueued_at))
    return :queued
end

function _send_unit_home!(
    fel::FutureEventList,
    pool::ResourcePoolRuntime,
    net::PathNetworkRuntime,
    u::ResourceUnitState,
    t::Float64,
)
    if pool.home_node_idx <= 0 || u.current_node_idx == pool.home_node_idx
        u.state = pool.off_shift ? :off_shift : :idle
        return
    end
    walk_buf = Int[]
    d = compute_path!(walk_buf, net, u.current_node_idx, pool.home_node_idx)
    if !isfinite(d) || length(walk_buf) < 2
        u.current_node_idx = pool.home_node_idx
        u.pos = net.nodes[pool.home_node_idx].pos
        u.state = pool.off_shift ? :off_shift : :idle
        return
    end
    u.state = :traveling_home
    empty!(u.path_nodes)
    append!(u.path_nodes, walk_buf)
    u.path_cursor = 1
    _start_unit_walk_step!(fel, net, pool, u, UInt64(0), 0, UInt64(0), PHASE_RETURN_HOME, t)
    return nothing
end

function _drain_pending_resource_requests!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pool::ResourcePoolRuntime,
    t::Float64,
)
    pool.off_shift && return nothing
    net = pool.path_network_id !== Symbol("") ? get_path_network(world, pool.path_network_id) : nothing
    i = 1
    while i <= length(pool.pending_requests)
        req = pool.pending_requests[i]
        chosen = _select_units_from_pool(pool, net, req.qty, req.required_skill, req.target_node_idx, t)
        if isempty(chosen) && req.preempt
            chosen = _try_preempt_for_request!(world, fel, pool, req.priority, req.required_skill, req.qty, t)
        end
        if length(chosen) == req.qty
            deleteat!(pool.pending_requests, i)
            st = _assign_units_to_request!(world, fel, pool, net, req, chosen, t)
            if st === :granted_immediate
                _complete_resource_request_grant!(world, fel, configs, rng, pool, req, t)
            end
        else
            i += 1
        end
    end
    return nothing
end

"""
    release_resource_units!(world, fel, configs, rng, pool_id, unit_indices, t; current_node_idx=0)

Release specific units back to `pool_id`, serve any highest-priority queued requests,
or dispatch idle units home according to `pool.home_behavior`.
"""
function release_resource_units!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pool_id::Symbol,
    unit_indices::Vector{Int},
    t::Float64;
    current_node_idx::Int = 0,
)
    pool = get_resource_pool_runtime(world, pool_id)
    pool === nothing && return nothing
    net = pool.path_network_id !== Symbol("") ? get_path_network(world, pool.path_network_id) : nothing

    for uidx in unit_indices
        (1 <= uidx <= length(pool.units)) || continue
        u = pool.units[uidx]
        update_unit_residency!(u, t)
        _cancel_unit_walk!(fel, u, t)
        if current_node_idx > 0 && net !== nothing && 1 <= current_node_idx <= length(net.nodes)
            u.current_node_idx = current_node_idx
            u.pos = net.nodes[current_node_idx].pos
        end
        u.holder_zone_id = 0
        u.holder_entity_id = UInt64(0)
        u.holder_transporter_uid = UInt64(0)
        u.lease_priority = 0
        u.lease_phase = UInt8(0)
        u.active_request_id = UInt64(0)
        u.state = pool.off_shift ? :off_shift : :idle
    end

    _drain_pending_resource_requests!(world, fel, configs, rng, pool, t)

    if !pool.off_shift && pool.home_behavior === :return_home && net !== nothing
        for uidx in unit_indices
            (1 <= uidx <= length(pool.units)) || continue
            u = pool.units[uidx]
            if u.state === :idle && pool.home_node_idx > 0 && u.current_node_idx != pool.home_node_idx
                _send_unit_home!(fel, pool, net, u, t)
            end
        end
    end

    _sync_world_resource_pool!(world, pool)
    return nothing
end

@inline function release_station_phase_resources!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    zone_id::Int,
    entity_id::UInt64,
    phase::UInt8,
    t::Float64,
)
    isempty(world.extensions) && return nothing
    ext = SimCore.get_extension(world, ResourcePoolExtension)
    ext === nothing && return nothing
    isempty(ext.active_leases) && return nothing
    key = (zone_id, entity_id, phase)
    leases = pop!(ext.active_leases, key, nothing)
    leases === nothing && return nothing
    reqs = get(ext.station_requirements, zone_id, ResourceRequirement[])
    for (pool_sym, unit_indices) in leases
        isempty(unit_indices) && continue
        rel = true
        for r in reqs
            if r.pool_id === pool_sym && r.phase == phase
                rel = r.release_on_complete
                break
            end
        end
        rel && release_resource_units!(world, fel, configs, rng, pool_sym, unit_indices, t)
    end
    return nothing
end

@inline function _resolve_station_resource_node(world::SimWorld, zone_id::Int, net::Union{Nothing, PathNetworkRuntime})::Int
    net === nothing && return 0
    # Check registered station dock bindings in World attributes/extension or node.station_id
    pd = world.port_directory
    sname = let h = get(pd.zone_to_handle, zone_id, SimCore.INVALID_HANDLE)
        isvalid(h) ? get(pd.handle_to_name, h, "") : ""
    end
    for n in net.nodes
        if !isempty(sname) && n.station_id == sname
            return n.idx
        end
    end
    # Also check MaterialHandling dock attr if set
    dock_idx = Int(SimCore.get_zone_attribute(world, zone_id, "_dock_node_$(net.id)", 0))
    return dock_idx
end

function _complete_resource_request_grant!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pool::ResourcePoolRuntime,
    req::ResourceRequest,
    t::Float64,
)
    delete!(pool.active_requests, req.request_id)
    if req.phase == PHASE_DRIVER && req.fleet_idx > 0 && req.vehicle_idx > 0
        _transporter_on_driver_boarded!(world, fel, configs, rng, req.fleet_idx, req.vehicle_idx, pool.id, req.granted_units[1], t)
        return nothing
    end
    ext = _get_resource_ext(world)
    jkey = pop!(ext.request_to_job, req.request_id, nothing)
    jkey === nothing && return nothing
    job = get(ext.waiting_jobs, jkey, nothing)
    job === nothing && return nothing
    job.pending_reqs -= 1
    job.pending_reqs > 0 && return nothing
    delete!(ext.waiting_jobs, jkey)

    _on_station_resources_ready!(world, fel, configs, rng, job, t)
    return nothing
end

function _handle_resource_granted_event!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    ev::ResourceGrantedEvent,
    t::Float64,
)
    ext = SimCore.get_extension(world, ResourcePoolExtension)
    ext === nothing && return nothing
    (1 <= ev.pool_idx <= length(ext.pools_vec)) || return nothing
    pool = ext.pools_vec[ev.pool_idx]
    (1 <= ev.unit_idx <= length(pool.units)) || return nothing
    u = pool.units[ev.unit_idx]
    net = pool.path_network_id !== Symbol("") ? get_path_network(world, pool.path_network_id) : nothing

    update_unit_residency!(u, t)
    u.pending_event_id = UInt64(0)

    if net !== nothing && u.path_cursor >= 1 && u.path_cursor < length(u.path_nodes)
        n_from = u.path_nodes[u.path_cursor]
        n_to = u.path_nodes[u.path_cursor + 1]
        e = edge_between(net, n_from, n_to)
        p1 = net.nodes[n_from].pos
        p2 = net.nodes[n_to].pos
        len_m = e !== nothing ? e.length_m : max(0.05, sqrt((p2[1]-p1[1])^2 + (p2[2]-p1[2])^2 + (p2[3]-p1[3])^2))
        u.distance_walked_m += len_m
        u.current_node_idx = n_to
        u.pos = p2
        u.path_cursor += 1
        if u.path_cursor < length(u.path_nodes)
            _start_unit_walk_step!(fel, net, pool, u, ev.request_id, ev.zone_id, ev.entity_id, ev.phase, t)
            return nothing
        end
    end

    empty!(u.path_nodes)
    u.path_cursor = 0
    if net !== nothing && 1 <= u.current_node_idx <= length(net.nodes)
        nd_arr = @inbounds net.nodes[u.current_node_idx]
        if has_approach_yaw(nd_arr)
            u.heading_rad = nd_arr.approach_yaw_rad
        end
    end
    if ev.phase == PHASE_RETURN_HOME
        u.state = pool.off_shift ? :off_shift : :idle
        _drain_pending_resource_requests!(world, fel, configs, rng, pool, t)
        _sync_world_resource_pool!(world, pool)
        return nothing
    end

    u.state = ev.phase == PHASE_DRIVER ? :driving_transporter : :working
    _sync_world_resource_pool!(world, pool)

    req = get(pool.active_requests, ev.request_id, nothing)
    req === nothing && return nothing
    req.arrived_units += 1
    if req.arrived_units >= req.qty
        _complete_resource_request_grant!(world, fel, configs, rng, pool, req, t)
    end
    return nothing
end

function apply_resource_pool_shift!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    pool::ResourcePoolRuntime,
    active::Bool,
    scale::Float64,
    t::Float64,
)
    target_cap = active ? clamp(round(Int, pool.capacity * scale), 0, pool.capacity) : 0
    pool.off_shift = (!active || target_cap <= 0)
    active_count = 0
    for u in pool.units
        update_unit_residency!(u, t)
        if u.state !== :off_shift
            active_count += 1
        end
    end

    if active_count > target_cap
        excess = active_count - target_cap
        for u in pool.units
            excess <= 0 && break
            if u.state === :idle || u.state === :traveling_home
                _cancel_unit_walk!(fel, u, t)
                u.state = :off_shift
                excess -= 1
            end
        end
    elseif active_count < target_cap
        need = target_cap - active_count
        for u in pool.units
            need <= 0 && break
            if u.state === :off_shift
                u.state = :idle
                need -= 1
            end
        end
        _drain_pending_resource_requests!(world, fel, configs, rng, pool, t)
    end
    _sync_world_resource_pool!(world, pool)
    return nothing
end
