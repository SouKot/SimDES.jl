# ─────────────────────────────────────────────────────────────────────────────
# transporter.jl — Autonomous AGVs/AMRs & Manual Forklifts/Tuggers (V2.2c)
#
# Strictly decoupled from ResourcePoolRuntime so manual fleets can optionally
# seize a licensed operator from a ResourcePoolRuntime (`driver_pool_id`),
# while automatic fleets operate driverless. Includes wire-level zero-code
# binding, segment-by-segment Control Point / Control Area traversal,
# battery drain & charging detours, destination backpressure, shift schedules,
# and 8-state unit residency tracking.
# ─────────────────────────────────────────────────────────────────────────────

const TR_EV_NODE_STEP       = UInt8(1)
const TR_EV_LOAD_DONE       = UInt8(2)
const TR_EV_UNLOAD_DONE     = UInt8(3)
const TR_EV_CHARGE_DONE     = UInt8(4)
const TR_EV_DRIVER_BOARDED  = UInt8(5)
const TR_EV_DRIVER_DISMOUNT = UInt8(6)

"""
    WireTransportBinding

Declares that entities flowing along `src_zone_id -> dst_zone_id` must be picked up and
delivered by transporter fleet `fleet_id`.
"""
struct WireTransportBinding
    src_zone_id      :: Int
    dst_zone_id      :: Int
    fleet_id         :: Symbol
    pickup_node_idx  :: Int    # 0 = auto-resolve via station dock binding
    dropoff_node_idx :: Int    # 0 = auto-resolve via station dock binding
    priority         :: Int
end

WireTransportBinding(src_zone_id::Int, dst_zone_id::Int, fleet_id::Union{Symbol, AbstractString};
                     pickup_node_idx::Int = 0, dropoff_node_idx::Int = 0, priority::Int = 0) =
    WireTransportBinding(src_zone_id, dst_zone_id, fleet_id isa Symbol ? fleet_id : Symbol(fleet_id),
                         pickup_node_idx, dropoff_node_idx, priority)

mutable struct TransporterResidency
    idle_parked_s      :: Float64
    waiting_driver_s   :: Float64
    traveling_empty_s  :: Float64
    loading_s          :: Float64
    traveling_loaded_s :: Float64
    unloading_s        :: Float64
    charging_s         :: Float64
    off_shift_failed_s :: Float64
    last_update_t      :: Float64
end
TransporterResidency() = TransporterResidency(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

"""
    TransporterVehicle

Mutable runtime state of one AGV, forklift, or tugger inside a [`TransporterRuntime`](@ref),
tracking spatial position, cargo, battery state-of-charge, driver lease, distance, and 8-state residency.
"""
mutable struct TransporterVehicle
    vehicle_idx       :: Int
    vehicle_uid       :: UInt64
    vehicle_id        :: String
    state             :: Symbol   # :idle_parked | :waiting_driver | :traveling_empty | :loading | :traveling_loaded | :unloading | :blocked_at_dropoff | :charging | :failed | :off_shift
    leg_purpose       :: Symbol   # :to_pickup | :to_dropoff | :to_charge | :to_home | :none
    current_node_idx  :: Int
    target_node_idx   :: Int
    pos               :: NTuple{3, Float64}
    heading_rad       :: Float64
    path_nodes        :: Vector{Int}
    path_cursor       :: Int
    seg_start_t       :: Float64
    seg_end_t         :: Float64
    seg_from_pos      :: NTuple{3, Float64}
    seg_to_pos        :: NTuple{3, Float64}
    cargo             :: Vector{UInt64}
    active_job_id     :: UInt64
    driver_pool       :: Symbol
    driver_unit_idx   :: Int
    dismount_event_id :: UInt64
    pending_event_id  :: UInt64
    battery_wh        :: Float64
    battery_pct       :: Float64
    distance_empty_m  :: Float64
    distance_loaded_m :: Float64
    completed_jobs    :: Int
    charge_cycles     :: Int
    residency         :: TransporterResidency
end

"""
    TransportJob

Active or queued pickup-and-delivery mission assigned to a [`TransporterVehicle`](@ref).
"""
mutable struct TransportJob
    job_id               :: UInt64
    entity_id            :: UInt64
    src_zone_id          :: Int
    dst_zone_id          :: Int
    pickup_node_idx      :: Int
    dropoff_node_idx     :: Int
    priority             :: Int
    created_at           :: Float64
    assigned_vehicle_idx :: Int
    stage                :: Symbol   # :queued | :awaiting_driver | :to_pickup | :loading | :to_dropoff | :unloading | :blocked_at_dropoff | :done
end

"""
    TransporterConfig(; id, path_network_id, operation_mode=:automatic, vehicle_archetype=:agv,
                      fleet_size=1, capacity=1, empty_speed_mps=1.8, loaded_speed_mps=1.4,
                      battery_enabled=false, ...)

Immutable configuration for an autonomous (`:automatic`) or operator-driven (`:manual`)
material-handling fleet registered via [`register_transporter!`](@ref).
"""
struct TransporterConfig
    id                           :: Symbol
    name                         :: String
    operation_mode               :: Symbol   # :automatic | :manual
    driver_pool_id               :: Symbol
    driver_required_skill        :: Symbol
    driver_stay_grace_sec        :: Float64
    vehicle_archetype            :: Symbol   # :agv | :forklift | :tugger
    fleet_size                   :: Int
    capacity                     :: Int
    path_network_id              :: Symbol
    home_node_id                 :: String
    empty_speed_mps              :: Float64
    loaded_speed_mps             :: Float64
    load_time_sec                :: Float64
    unload_time_sec              :: Float64
    dispatch_policy              :: Symbol   # :nearest_idle | :least_utilized | :fifo | :highest_battery
    idle_behavior                :: Symbol   # :stay_at_dropoff | :return_home | :nearest_park | :opportunity_charge
    battery_enabled              :: Bool
    battery_capacity_wh          :: Float64
    drain_loaded_w               :: Float64
    drain_empty_w                :: Float64
    drain_idle_w                 :: Float64
    charge_rate_w                :: Float64
    low_battery_pct              :: Float64
    resume_battery_pct           :: Float64
    opportunity_charge_when_idle :: Bool
    shift_schedule_id            :: Symbol
    base_pos                     :: NTuple{3, Float64}
end

function TransporterConfig(;
    id::Union{Symbol, AbstractString},
    name::AbstractString = "",
    operation_mode::Symbol = :automatic,
    driver_pool_id::Union{Symbol, AbstractString} = Symbol(""),
    driver_required_skill::Union{Symbol, AbstractString} = Symbol(""),
    driver_stay_grace_sec::Real = 2.0,
    vehicle_archetype::Symbol = :agv,
    fleet_size::Int = 1,
    capacity::Int = 1,
    path_network_id::Union{Symbol, AbstractString},
    home_node_id::AbstractString = "",
    empty_speed_mps::Real = 1.8,
    loaded_speed_mps::Real = 1.4,
    load_time_sec::Real = 1.5,
    unload_time_sec::Real = 1.5,
    dispatch_policy::Symbol = :nearest_idle,
    idle_behavior::Symbol = :stay_at_dropoff,
    battery_enabled::Bool = false,
    battery_capacity_wh::Real = 1000.0,
    drain_loaded_w::Real = 600.0,
    drain_empty_w::Real = 350.0,
    drain_idle_w::Real = 20.0,
    charge_rate_w::Real = 2500.0,
    low_battery_pct::Real = 20.0,
    resume_battery_pct::Real = 90.0,
    opportunity_charge_when_idle::Bool = false,
    shift_schedule_id::Union{Symbol, AbstractString} = Symbol(""),
    base_pos::NTuple{3, Float64} = (0.0, 0.0, 0.0),
)
    tid = id isa Symbol ? id : Symbol(id)
    nm = isempty(name) ? String(tid) : String(name)
    dp = driver_pool_id isa Symbol ? driver_pool_id : Symbol(driver_pool_id)
    ds = driver_required_skill isa Symbol ? driver_required_skill : Symbol(driver_required_skill)
    pn = path_network_id isa Symbol ? path_network_id : Symbol(path_network_id)
    sh = shift_schedule_id isa Symbol ? shift_schedule_id : Symbol(shift_schedule_id)
    return TransporterConfig(
        tid, nm, operation_mode, dp, ds, max(0.0, Float64(driver_stay_grace_sec)),
        vehicle_archetype, max(1, fleet_size), max(1, capacity), pn, String(home_node_id),
        max(0.05, Float64(empty_speed_mps)), max(0.05, Float64(loaded_speed_mps)),
        max(0.0, Float64(load_time_sec)), max(0.0, Float64(unload_time_sec)),
        dispatch_policy, idle_behavior,
        battery_enabled, max(1.0, Float64(battery_capacity_wh)),
        max(0.0, Float64(drain_loaded_w)), max(0.0, Float64(drain_empty_w)),
        max(0.0, Float64(drain_idle_w)), max(1.0, Float64(charge_rate_w)),
        clamp(Float64(low_battery_pct), 0.0, 95.0), clamp(Float64(resume_battery_pct), 5.0, 100.0),
        opportunity_charge_when_idle, sh, base_pos,
    )
end

"""
    TransporterRuntime

Live runtime manager for a material-handling fleet (`:agv`, `:forklift`, `:tugger`) bound
to a [`PathNetworkRuntime`](@ref) and optional driver [`ResourcePoolRuntime`](@ref).
"""
mutable struct TransporterRuntime
    fleet_idx                    :: Int
    id                           :: Symbol
    name                         :: String
    operation_mode               :: Symbol
    driver_pool_id               :: Symbol
    driver_required_skill        :: Symbol
    driver_stay_grace_sec        :: Float64
    vehicle_archetype            :: Symbol
    fleet_size                   :: Int
    capacity                     :: Int
    path_network_id              :: Symbol
    home_node_id                 :: String
    home_node_idx                :: Int
    empty_speed_mps              :: Float64
    loaded_speed_mps             :: Float64
    load_time_sec                :: Float64
    unload_time_sec              :: Float64
    dispatch_policy              :: Symbol
    idle_behavior                :: Symbol
    battery_enabled              :: Bool
    battery_capacity_wh          :: Float64
    drain_loaded_w               :: Float64
    drain_empty_w                :: Float64
    drain_idle_w                 :: Float64
    charge_rate_w                :: Float64
    low_battery_pct              :: Float64
    resume_battery_pct           :: Float64
    opportunity_charge_when_idle :: Bool
    shift_schedule_id            :: Symbol
    vehicles                     :: Vector{TransporterVehicle}
    job_queue                    :: Vector{TransportJob}
    active_jobs                  :: Dict{UInt64, TransportJob}
    next_job_id                  :: UInt64
    completed_jobs               :: Int
    off_shift                    :: Bool
end

mutable struct TransporterExtension <: SimCore.AbstractWorldExtension
    fleets_by_id    :: Dict{Symbol, TransporterRuntime}
    fleets_vec      :: Vector{TransporterRuntime}
    wire_transports :: Dict{Tuple{Int, Int}, WireTransportBinding}
    station_docks   :: Dict{Tuple{Int, Symbol}, Vector{Tuple{Symbol, Int}}} # (zone_id, net_id) => [(dock_role, node_idx)]
    waiting_movers  :: Dict{UInt64, Tuple{Int, Int}}                        # vehicle_uid => (fleet_idx, vehicle_idx)
    dropoff_waiters :: Dict{Int, Vector{Tuple{Int, Int}}}                   # dst_zone_id => [(fleet_idx, vehicle_idx)]
    shift_bound     :: Dict{Symbol, Vector{Symbol}}
end

TransporterExtension() = TransporterExtension(
    Dict{Symbol, TransporterRuntime}(),
    TransporterRuntime[],
    Dict{Tuple{Int, Int}, WireTransportBinding}(),
    Dict{Tuple{Int, Symbol}, Vector{Tuple{Symbol, Int}}}(),
    Dict{UInt64, Tuple{Int, Int}}(),
    Dict{Int, Vector{Tuple{Int, Int}}}(),
    Dict{Symbol, Vector{Symbol}}(),
)

@inline function _get_transporter_ext(world::SimWorld)::TransporterExtension
    return SimCore.get_extension!(world, TransporterExtension) do
        TransporterExtension()
    end
end

"""
    get_transporter_runtime(world::SimWorld, fleet_id) -> Union{Nothing, TransporterRuntime}

Retrieve a registered [`TransporterRuntime`](@ref) fleet by `fleet_id`, or `nothing`.
"""
@inline function get_transporter_runtime(world::SimWorld, fleet_id::Union{Symbol, AbstractString})::Union{Nothing, TransporterRuntime}
    ext = SimCore.get_extension(world, TransporterExtension)
    ext === nothing && return nothing
    sym = fleet_id isa Symbol ? fleet_id : Symbol(fleet_id)
    return get(ext.fleets_by_id, sym, nothing)
end

@inline function _get_wire_transport(world::SimWorld, src_zone::Int, dst_zone::Int)::Union{Nothing, WireTransportBinding}
    isempty(world.extensions) && return nothing
    ext = SimCore.get_extension(world, TransporterExtension)
    ext === nothing && return nothing
    return get(ext.wire_transports, (src_zone, dst_zone), nothing)
end

function update_vehicle_residency!(v::TransporterVehicle, t::Float64)
    dt = t - v.residency.last_update_t
    if dt > 0.0
        st = v.state
        if st === :idle_parked
            v.residency.idle_parked_s += dt
        elseif st === :waiting_driver
            v.residency.waiting_driver_s += dt
        elseif st === :traveling_empty
            v.residency.traveling_empty_s += dt
        elseif st === :loading
            v.residency.loading_s += dt
        elseif st === :traveling_loaded
            v.residency.traveling_loaded_s += dt
        elseif st === :unloading || st === :blocked_at_dropoff
            v.residency.unloading_s += dt
        elseif st === :charging
            v.residency.charging_s += dt
        elseif st === :failed || st === :off_shift
            v.residency.off_shift_failed_s += dt
        end
        v.residency.last_update_t = t
    end
    return v.residency
end

"""
    transporter_state_percentages(fleet::TransporterRuntime, t::Float64) -> NamedTuple

Flush vehicle residency accumulators to `t` and return fleet-average percentages across
`loaded_pct`, `empty_pct`, `loading_pct`, `charging_pct`, `waiting_driver_pct`,
`idle_pct`, and `off_shift_pct`.
"""
function transporter_state_percentages(fleet::TransporterRuntime, t::Float64)
    idle = 0.0; wdrv = 0.0; emp = 0.0; ld = 0.0; trl = 0.0; unl = 0.0; chg = 0.0; off = 0.0
    for v in fleet.vehicles
        update_vehicle_residency!(v, t)
        r = v.residency
        idle += r.idle_parked_s
        wdrv += r.waiting_driver_s
        emp  += r.traveling_empty_s
        ld   += r.loading_s
        trl  += r.traveling_loaded_s
        unl  += r.unloading_s
        chg  += r.charging_s
        off  += r.off_shift_failed_s
    end
    tot = idle + wdrv + emp + ld + trl + unl + chg + off
    tot <= 0.0 && return (loaded_pct=0.0, empty_pct=0.0, loading_pct=0.0, charging_pct=0.0, waiting_driver_pct=0.0, idle_pct=0.0, off_shift_pct=0.0)
    sc = 100.0 / tot
    return (
        loaded_pct         = trl * sc,
        empty_pct          = emp * sc,
        loading_pct        = (ld + unl) * sc,
        charging_pct       = chg * sc,
        waiting_driver_pct = wdrv * sc,
        idle_pct           = idle * sc,
        off_shift_pct      = off * sc,
    )
end

"""
    register_station_dock!(world::SimWorld, zone_id::Int, net_id, node_idx::Int; dock_role=:both)

Bind station `zone_id` to path node index `node_idx` on path network `net_id` for pickup
(`:pickup`), dropoff (`:dropoff`), or bidirectional (`:both`) vehicle/operator access.
"""
function register_station_dock!(
    world::SimWorld,
    zone_id::Int,
    net_id::Union{Symbol, AbstractString},
    node_idx::Int;
    dock_role::Symbol = :both,
)
    ext = _get_transporter_ext(world)
    nsym = net_id isa Symbol ? net_id : Symbol(net_id)
    dlist = get!(ext.station_docks, (zone_id, nsym), Tuple{Symbol, Int}[])
    !((dock_role, node_idx) in dlist) && push!(dlist, (dock_role, node_idx))
    SimCore.set_zone_attribute!(world, zone_id, "_dock_node_$(nsym)", node_idx)
    return nothing
end

"""
    register_wire_transport!(world::SimWorld, binding::WireTransportBinding) -> WireTransportBinding

Bind a [`WireTransportBinding`](@ref) so items flowing from `binding.src_zone_id` to
`binding.dst_zone_id` automatically dispatch pickup/delivery jobs to `binding.fleet_id`.
"""
function register_wire_transport!(world::SimWorld, binding::WireTransportBinding)
    ext = _get_transporter_ext(world)
    ext.wire_transports[(binding.src_zone_id, binding.dst_zone_id)] = binding
    return binding
end

"""
    register_transporter!(world::SimWorld, cfg::TransporterConfig) -> TransporterRuntime

Create and register a [`TransporterRuntime`](@ref) fleet on `world`, spawning
`cfg.fleet_size` vehicles at `cfg.home_node_id` on `cfg.path_network_id`.
"""
function register_transporter!(world::SimWorld, cfg::TransporterConfig)::TransporterRuntime
    ext = _get_transporter_ext(world)
    net = get_path_network(world, cfg.path_network_id)
    home_idx = 1
    start_pos = cfg.base_pos
    start_yaw = 0.0
    if net !== nothing && !isempty(net.nodes)
        home_idx = isempty(cfg.home_node_id) ? 1 : get_path_node_idx(net, cfg.home_node_id)
        home_idx == 0 && (home_idx = 1)
        home_nd = net.nodes[home_idx]
        start_pos = home_nd.pos
        has_approach_yaw(home_nd) && (start_yaw = home_nd.approach_yaw_rad)
    end

    vehicles = TransporterVehicle[]
    for i in 1:cfg.fleet_size
        vuid = UInt64(10_000_000) + UInt64(length(ext.fleets_vec) * 1000 + i)
        vid = "$(cfg.id)_$(i)"
        push!(vehicles, TransporterVehicle(
            i, vuid, vid, :idle_parked, :none, home_idx, home_idx,
            start_pos, start_yaw, Int[], 0, 0.0, 0.0, start_pos, start_pos,
            UInt64[], UInt64(0), Symbol(""), 0, UInt64(0), UInt64(0),
            cfg.battery_capacity_wh, 100.0, 0.0, 0.0, 0, 0,
            TransporterResidency(),
        ))
    end

    fleet = TransporterRuntime(
        0, cfg.id, cfg.name, cfg.operation_mode, cfg.driver_pool_id,
        cfg.driver_required_skill, cfg.driver_stay_grace_sec,
        cfg.vehicle_archetype, cfg.fleet_size, cfg.capacity,
        cfg.path_network_id, cfg.home_node_id, home_idx,
        cfg.empty_speed_mps, cfg.loaded_speed_mps,
        cfg.load_time_sec, cfg.unload_time_sec,
        cfg.dispatch_policy, cfg.idle_behavior,
        cfg.battery_enabled, cfg.battery_capacity_wh,
        cfg.drain_loaded_w, cfg.drain_empty_w, cfg.drain_idle_w,
        cfg.charge_rate_w, cfg.low_battery_pct, cfg.resume_battery_pct,
        cfg.opportunity_charge_when_idle, cfg.shift_schedule_id,
        vehicles, TransportJob[], Dict{UInt64, TransportJob}(), UInt64(1), 0, false,
    )

    if haskey(ext.fleets_by_id, cfg.id)
        old = ext.fleets_by_id[cfg.id]
        fleet.fleet_idx = old.fleet_idx
        ext.fleets_by_id[cfg.id] = fleet
        ext.fleets_vec[fleet.fleet_idx] = fleet
    else
        push!(ext.fleets_vec, fleet)
        fleet.fleet_idx = length(ext.fleets_vec)
        ext.fleets_by_id[cfg.id] = fleet
    end
    for v in fleet.vehicles
        v.vehicle_uid = UInt64(10_000_000) + UInt64(fleet.fleet_idx * 1000 + v.vehicle_idx)
    end
    if cfg.shift_schedule_id !== Symbol("")
        flist = get!(ext.shift_bound, cfg.shift_schedule_id, Symbol[])
        !(cfg.id in flist) && push!(flist, cfg.id)
    end
    return fleet
end

function _resolve_dock_node(world::SimWorld, zone_id::Int, net::PathNetworkRuntime, preferred_role::Symbol)::Int
    ext = _get_transporter_ext(world)
    dlist = get(ext.station_docks, (zone_id, net.id), nothing)
    if dlist !== nothing && !isempty(dlist)
        for (r, nidx) in dlist
            r === preferred_role && return nidx
        end
        for (r, nidx) in dlist
            r === :both && return nidx
        end
        return dlist[1][2]
    end
    pd = world.port_directory
    h = get(pd.zone_to_handle, zone_id, SimCore.INVALID_HANDLE)
    sname = isvalid(h) ? get(pd.handle_to_name, h, "") : ""
    if !isempty(sname)
        for n in net.nodes
            if n.station_id == sname && (n.dock_role === preferred_role || n.dock_role === :both)
                return n.idx
            end
        end
        for n in net.nodes
            if n.station_id == sname
                return n.idx
            end
        end
    end
    return 1
end

function _find_nearest_role_node(net::PathNetworkRuntime, from_idx::Int, role::Symbol)::Int
    best_idx = 0
    best_d = Inf
    for n in net.nodes
        n.role === role || continue
        n.blocked && continue
        d = (1 <= from_idx <= length(net.nodes)) ? net.dist_matrix[from_idx, n.idx] : 0.0
        if d < best_d
            best_d = d
            best_idx = n.idx
        end
    end
    return best_idx
end

@inline function _drain_vehicle_battery!(fleet::TransporterRuntime, v::TransporterVehicle, power_w::Float64, dt::Float64)
    fleet.battery_enabled || return nothing
    wh = power_w * dt / 3600.0
    v.battery_wh = max(0.0, v.battery_wh - wh)
    v.battery_pct = clamp(100.0 * v.battery_wh / max(1.0, fleet.battery_capacity_wh), 0.0, 100.0)
    return nothing
end

@inline function _cancel_vehicle_events!(fel::FutureEventList, v::TransporterVehicle)
    if v.dismount_event_id != UInt64(0)
        cancel!(fel, v.dismount_event_id)
        v.dismount_event_id = UInt64(0)
    end
    return nothing
end

function _release_vehicle_driver!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    v::TransporterVehicle,
    t::Float64,
)
    v.driver_unit_idx <= 0 && return nothing
    uidx = v.driver_unit_idx
    p_sym = v.driver_pool
    v.driver_unit_idx = 0
    v.driver_pool = Symbol("")
    net = get_path_network(world, fleet.path_network_id)
    drv_pool = get_resource_pool_runtime(world, p_sym)
    rel_node = 0
    if drv_pool !== nothing && drv_pool.path_network_id !== Symbol("")
        if drv_pool.path_network_id === fleet.path_network_id
            rel_node = v.current_node_idx
        elseif net !== nothing && 1 <= v.current_node_idx <= length(net.nodes)
            dnet = get_path_network(world, drv_pool.path_network_id)
            if dnet !== nothing && !isempty(dnet.nodes)
                vp = net.nodes[v.current_node_idx].pos
                best_i = 1; best_d = Inf
                for dn in dnet.nodes
                    d = (dn.pos[1]-vp[1])^2 + (dn.pos[2]-vp[2])^2
                    d < best_d && (best_d = d; best_i = dn.idx)
                end
                rel_node = best_i
            end
        end
    end
    release_resource_units!(world, fel, configs, rng, p_sym, [uidx], t; current_node_idx = rel_node)
    return nothing
end

function _schedule_driver_dismount!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    v::TransporterVehicle,
    t::Float64,
)
    v.driver_unit_idx <= 0 && return nothing
    if fleet.driver_stay_grace_sec <= 0.0
        _release_vehicle_driver!(world, fel, configs, rng, fleet, v, t)
        return nothing
    end
    _cancel_vehicle_events!(fel, v)
    t_dis = t + fleet.driver_stay_grace_sec
    v.dismount_event_id = schedule_packed!(
        fel,
        pack_event(TransporterArriveEvent(fleet.fleet_idx, v.vehicle_idx, TR_EV_DRIVER_DISMOUNT, v.current_node_idx, UInt64(0), UInt64(0), t_dis)),
        t_dis,
    )
    return nothing
end

function _wake_blocked_movers!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    net::PathNetworkRuntime,
    woken_uids::Vector{UInt64},
    t::Float64,
)
    isempty(woken_uids) && return nothing
    ext = _get_transporter_ext(world)
    for uid in woken_uids
        entry = pop!(ext.waiting_movers, uid, nothing)
        entry === nothing && continue
        fidx, vidx = entry
        (1 <= fidx <= length(ext.fleets_vec)) || continue
        fl = ext.fleets_vec[fidx]
        (1 <= vidx <= length(fl.vehicles)) || continue
        v = fl.vehicles[vidx]
        _transporter_try_advance_hop!(world, fel, configs, rng, fl, net, v, t)
    end
    return nothing
end

function _transporter_try_advance_hop!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    net::PathNetworkRuntime,
    v::TransporterVehicle,
    t::Float64,
)
    update_vehicle_residency!(v, t)
    if v.path_cursor >= length(v.path_nodes)
        _transporter_on_leg_arrived!(world, fel, configs, rng, fleet, net, v, t)
        return nothing
    end

    u_idx = v.path_nodes[v.path_cursor]
    nxt_idx = v.path_nodes[v.path_cursor + 1]
    e = edge_between(net, u_idx, nxt_idx)
    if net.nodes[nxt_idx].blocked || (e !== nothing && e.blocked)
        # Recompute dynamic A* detour around blocked node/edge
        detour = Int[]
        d = compute_path!(detour, net, v.current_node_idx, v.target_node_idx)
        if isfinite(d) && length(detour) >= 2
            empty!(v.path_nodes)
            append!(v.path_nodes, detour)
            v.path_cursor = 1
            u_idx = v.path_nodes[1]
            nxt_idx = v.path_nodes[2]
            e = edge_between(net, u_idx, nxt_idx)
        else
            # No detour available right now; park wait cleanly on blocked edge's target
            ext = _get_transporter_ext(world)
            ext.waiting_movers[v.vehicle_uid] = (fleet.fleet_idx, v.vehicle_idx)
            return nothing
        end
    end

    job_prio = let j = get(fleet.active_jobs, v.active_job_id, nothing)
        j !== nothing ? j.priority : 0
    end

    if !try_claim_node!(net, nxt_idx, v.vehicle_uid, job_prio, t)
        ext = _get_transporter_ext(world)
        ext.waiting_movers[v.vehicle_uid] = (fleet.fleet_idx, v.vehicle_idx)
        detect_deadlock_cycle(net)
        return nothing
    end

    p1 = net.nodes[u_idx].pos
    p2 = net.nodes[nxt_idx].pos
    len_m = e !== nothing ? e.length_m : max(0.05, sqrt((p2[1]-p1[1])^2 + (p2[2]-p1[2])^2 + (p2[3]-p1[3])^2))
    is_loaded = !isempty(v.cargo)
    base_spd = is_loaded ? fleet.loaded_speed_mps : fleet.empty_speed_mps
    spd = e !== nothing && e.speed_limit_mps > 0.0 ? min(base_spd, e.speed_limit_mps) : base_spd
    dt = len_m / max(0.05, spd)

    if e !== nothing
        e.active_count += 1
        e.total_traversals += 1
    end
    power_w = is_loaded ? fleet.drain_loaded_w : fleet.drain_empty_w
    _drain_vehicle_battery!(fleet, v, power_w, dt)
    if is_loaded
        v.distance_loaded_m += len_m
    else
        v.distance_empty_m += len_m
    end

    v.seg_from_pos = p1
    v.seg_to_pos = p2
    v.seg_start_t = t
    v.seg_end_t = t + dt
    v.heading_rad = segment_heading(p1, p2)

    eid = isempty(v.cargo) ? UInt64(0) : v.cargo[1]
    t_arr = t + dt
    v.pending_event_id = schedule_packed!(
        fel,
        pack_event(TransporterArriveEvent(fleet.fleet_idx, v.vehicle_idx, TR_EV_NODE_STEP, nxt_idx, v.active_job_id, eid, t_arr)),
        t_arr,
    )
    return nothing
end

function _transporter_start_leg!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    net::PathNetworkRuntime,
    v::TransporterVehicle,
    target_node_idx::Int,
    travel_state::Symbol,
    leg_purpose::Symbol,
    t::Float64,
)
    update_vehicle_residency!(v, t)
    v.state = travel_state
    v.leg_purpose = leg_purpose
    v.target_node_idx = target_node_idx

    if v.current_node_idx == target_node_idx
        empty!(v.path_nodes)
        v.path_cursor = 0
        _transporter_on_leg_arrived!(world, fel, configs, rng, fleet, net, v, t)
        return nothing
    end

    d = compute_path!(v.path_nodes, net, v.current_node_idx, target_node_idx)
    if !isfinite(d) || length(v.path_nodes) < 2
        # Unreachable fallback: stay parked safely
        v.state = :idle_parked
        v.leg_purpose = :none
        return nothing
    end
    v.path_cursor = 1
    _transporter_try_advance_hop!(world, fel, configs, rng, fleet, net, v, t)
    return nothing
end

function _transporter_on_leg_arrived!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    net::PathNetworkRuntime,
    v::TransporterVehicle,
    t::Float64,
)
    update_vehicle_residency!(v, t)
    if 1 <= v.current_node_idx <= length(net.nodes)
        nd_arr = @inbounds net.nodes[v.current_node_idx]
        if has_approach_yaw(nd_arr)
            v.heading_rad = nd_arr.approach_yaw_rad
        end
    end
    if v.leg_purpose === :to_pickup
        job = get(fleet.active_jobs, v.active_job_id, nothing)
        job === nothing && return nothing
        job.stage = :loading
        v.state = :loading
        v.leg_purpose = :none
        t_ld = t + fleet.load_time_sec
        v.pending_event_id = schedule_packed!(
            fel,
            pack_event(TransporterArriveEvent(fleet.fleet_idx, v.vehicle_idx, TR_EV_LOAD_DONE, v.current_node_idx, job.job_id, job.entity_id, t_ld)),
            t_ld,
        )
    elseif v.leg_purpose === :to_dropoff
        job = get(fleet.active_jobs, v.active_job_id, nothing)
        job === nothing && return nothing
        _transporter_attempt_unload!(world, fel, configs, rng, fleet, net, v, job, t)
    elseif v.leg_purpose === :to_charge
        v.state = :charging
        v.leg_purpose = :none
        v.charge_cycles += 1
        need_wh = max(0.0, fleet.battery_capacity_wh * (fleet.resume_battery_pct / 100.0) - v.battery_wh)
        dt_chg = max(0.5, (need_wh / max(1.0, fleet.charge_rate_w)) * 3600.0)
        t_chg = t + dt_chg
        v.pending_event_id = schedule_packed!(
            fel,
            pack_event(TransporterArriveEvent(fleet.fleet_idx, v.vehicle_idx, TR_EV_CHARGE_DONE, v.current_node_idx, UInt64(0), UInt64(0), t_chg)),
            t_chg,
        )
    elseif v.leg_purpose === :to_home
        v.state = fleet.off_shift ? :off_shift : :idle_parked
        v.leg_purpose = :none
        _schedule_driver_dismount!(world, fel, configs, rng, fleet, v, t)
        _transporter_try_assign!(world, fel, configs, rng, fleet, t)
    end
    return nothing
end

function _transporter_attempt_unload!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    net::PathNetworkRuntime,
    v::TransporterVehicle,
    job::TransportJob,
    t::Float64,
)
    w = _dest_wait(world, configs, job.dst_zone_id, t; from_zone_id = job.src_zone_id)
    if w > 0.0
        v.state = :blocked_at_dropoff
        v.leg_purpose = :none
        job.stage = :blocked_at_dropoff
        ext = _get_transporter_ext(world)
        waiters = get!(ext.dropoff_waiters, job.dst_zone_id, Tuple{Int, Int}[])
        !((fleet.fleet_idx, v.vehicle_idx) in waiters) && push!(waiters, (fleet.fleet_idx, v.vehicle_idx))
        return nothing
    end
    job.stage = :unloading
    v.state = :unloading
    v.leg_purpose = :none
    t_un = t + fleet.unload_time_sec
    v.pending_event_id = schedule_packed!(
        fel,
        pack_event(TransporterArriveEvent(fleet.fleet_idx, v.vehicle_idx, TR_EV_UNLOAD_DONE, v.current_node_idx, job.job_id, job.entity_id, t_un)),
        t_un,
    )
    return nothing
end

@inline function _wake_dropoff_transporters!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    freed_zone_id::Int,
    t::Float64,
)
    isempty(world.extensions) && return nothing
    ext = SimCore.get_extension(world, TransporterExtension)
    ext === nothing && return nothing
    waiters = get(ext.dropoff_waiters, freed_zone_id, nothing)
    (waiters === nothing || isempty(waiters)) && return nothing

    # Pop and re-attempt blocked unloaders in FIFO order
    batch = copy(waiters)
    empty!(waiters)
    for (fidx, vidx) in batch
        (1 <= fidx <= length(ext.fleets_vec)) || continue
        fl = ext.fleets_vec[fidx]
        (1 <= vidx <= length(fl.vehicles)) || continue
        v = fl.vehicles[vidx]
        v.state === :blocked_at_dropoff || continue
        job = get(fl.active_jobs, v.active_job_id, nothing)
        job === nothing && continue
        net = get_path_network(world, fl.path_network_id)
        net === nothing && continue
        _transporter_attempt_unload!(world, fel, configs, rng, fl, net, v, job, t)
    end
    return nothing
end

function _transporter_on_driver_boarded!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet_idx::Int,
    vehicle_idx::Int,
    pool_id::Symbol,
    unit_idx::Int,
    t::Float64,
)
    ext = _get_transporter_ext(world)
    (1 <= fleet_idx <= length(ext.fleets_vec)) || return nothing
    fleet = ext.fleets_vec[fleet_idx]
    (1 <= vehicle_idx <= length(fleet.vehicles)) || return nothing
    v = fleet.vehicles[vehicle_idx]
    v.driver_pool = pool_id
    v.driver_unit_idx = unit_idx
    job = get(fleet.active_jobs, v.active_job_id, nothing)
    job === nothing && return nothing
    net = get_path_network(world, fleet.path_network_id)
    net === nothing && return nothing
    job.stage = :to_pickup
    _transporter_start_leg!(world, fel, configs, rng, fleet, net, v, job.pickup_node_idx, :traveling_empty, :to_pickup, t)
    return nothing
end

function _select_idle_vehicle(
    fleet::TransporterRuntime,
    net::PathNetworkRuntime,
    pickup_node_idx::Int,
    t::Float64,
)::Int
    cands = Int[]
    for (i, v) in enumerate(fleet.vehicles)
        v.state === :idle_parked && push!(cands, i)
    end
    isempty(cands) && return 0
    pol = fleet.dispatch_policy
    if pol === :nearest_idle && 1 <= pickup_node_idx <= length(net.nodes)
        sort!(cands; by = i -> (net.dist_matrix[fleet.vehicles[i].current_node_idx, pickup_node_idx], fleet.vehicles[i].completed_jobs, i))
    elseif pol === :least_utilized
        sort!(cands; by = i -> begin
            update_vehicle_residency!(fleet.vehicles[i], t)
            r = fleet.vehicles[i].residency
            (r.traveling_loaded_s + r.traveling_empty_s + r.loading_s + r.unloading_s, i)
        end)
    elseif pol === :highest_battery
        sort!(cands; by = i -> (-fleet.vehicles[i].battery_pct, i))
    end
    return cands[1]
end

function _dispatch_vehicle_to_charge!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    net::PathNetworkRuntime,
    v::TransporterVehicle,
    t::Float64,
)::Bool
    cnode = _find_nearest_role_node(net, v.current_node_idx, :charge_station)
    cnode == 0 && return false
    _cancel_vehicle_events!(fel, v)
    _release_vehicle_driver!(world, fel, configs, rng, fleet, v, t)
    _transporter_start_leg!(world, fel, configs, rng, fleet, net, v, cnode, :traveling_empty, :to_charge, t)
    return true
end

function _transporter_try_assign!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    t::Float64,
)
    fleet.off_shift && return nothing
    net = get_path_network(world, fleet.path_network_id)
    net === nothing && return nothing

    # First check if any idle vehicle requires mandatory low-battery charge
    if fleet.battery_enabled
        for v in fleet.vehicles
            if v.state === :idle_parked && v.battery_pct <= fleet.low_battery_pct
                _dispatch_vehicle_to_charge!(world, fel, configs, rng, fleet, net, v, t)
            end
        end
    end

    while !isempty(fleet.job_queue)
        job = fleet.job_queue[1]
        vidx = _select_idle_vehicle(fleet, net, job.pickup_node_idx, t)
        vidx == 0 && break

        v = fleet.vehicles[vidx]
        if fleet.battery_enabled && v.battery_pct <= fleet.low_battery_pct
            if _dispatch_vehicle_to_charge!(world, fel, configs, rng, fleet, net, v, t)
                continue
            end
        end

        popfirst!(fleet.job_queue)
        _cancel_vehicle_events!(fel, v)
        job.assigned_vehicle_idx = vidx
        fleet.active_jobs[job.job_id] = job
        v.active_job_id = job.job_id

        if fleet.operation_mode === :manual && fleet.driver_pool_id !== Symbol("") && v.driver_unit_idx == 0
            update_vehicle_residency!(v, t)
            v.state = :waiting_driver
            job.stage = :awaiting_driver
            u_buf = Int[]
            st = request_resource!(
                world, fel, configs, rng, fleet.driver_pool_id;
                fleet_idx = fleet.fleet_idx,
                vehicle_idx = v.vehicle_idx,
                phase = PHASE_DRIVER,
                qty = 1,
                required_skill = fleet.driver_required_skill,
                priority = job.priority,
                target_node_idx = v.current_node_idx,
                t = t,
                out_units = u_buf,
            )
            if st === :granted_immediate && !isempty(u_buf)
                _transporter_on_driver_boarded!(world, fel, configs, rng, fleet.fleet_idx, v.vehicle_idx, fleet.driver_pool_id, u_buf[1], t)
            end
        else
            job.stage = :to_pickup
            _transporter_start_leg!(world, fel, configs, rng, fleet, net, v, job.pickup_node_idx, :traveling_empty, :to_pickup, t)
        end
    end
    return nothing
end

"""
    submit_wire_transport!(world, fel, configs, rng, binding, entity_id, priority, t) -> UInt64

Enqueue an item transport job from `binding.src_zone_id` to `binding.dst_zone_id` onto `binding.fleet_id`.
"""
function submit_wire_transport!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    binding::WireTransportBinding,
    entity_id::UInt64,
    priority::Int,
    t::Float64,
)::UInt64
    fleet = get_transporter_runtime(world, binding.fleet_id)
    if fleet === nothing
        _schedule_routed_arrival!(world, fel, entity_id, binding.dst_zone_id, priority, t, binding.src_zone_id, nothing; bypass_transport=true)
        return UInt64(0)
    end
    net = get_path_network(world, fleet.path_network_id)
    if net === nothing || isempty(net.nodes)
        _schedule_routed_arrival!(world, fel, entity_id, binding.dst_zone_id, priority, t, binding.src_zone_id, nothing; bypass_transport=true)
        return UInt64(0)
    end

    p_node = binding.pickup_node_idx > 0 ? binding.pickup_node_idx : _resolve_dock_node(world, binding.src_zone_id, net, :pickup_outfeed)
    d_node = binding.dropoff_node_idx > 0 ? binding.dropoff_node_idx : _resolve_dock_node(world, binding.dst_zone_id, net, :dropoff_infeed)

    jid = fleet.next_job_id
    fleet.next_job_id += UInt64(1)
    prio = max(priority, binding.priority)
    job = TransportJob(jid, entity_id, binding.src_zone_id, binding.dst_zone_id, p_node, d_node, prio, t, 0, :queued)
    push!(fleet.job_queue, job)
    sort!(fleet.job_queue; by = j -> (-j.priority, j.created_at))

    # Position item at source station dock while waiting pickup
    SimCore.set_entity_attribute!(world, entity_id, "_in_transport_job", Int(jid))
    SimCore.set_entity_attribute!(world, entity_id, "_transport_fleet", String(fleet.id))

    _transporter_try_assign!(world, fel, configs, rng, fleet, t)
    return jid
end

function _handle_transporter_arrive_event!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    ev::TransporterArriveEvent,
    t::Float64,
)
    ext = SimCore.get_extension(world, TransporterExtension)
    ext === nothing && return nothing
    (1 <= ev.fleet_idx <= length(ext.fleets_vec)) || return nothing
    fleet = ext.fleets_vec[ev.fleet_idx]
    (1 <= ev.vehicle_idx <= length(fleet.vehicles)) || return nothing
    v = fleet.vehicles[ev.vehicle_idx]
    net = get_path_network(world, fleet.path_network_id)
    net === nothing && return nothing

    sub = ev.event_subkind
    update_vehicle_residency!(v, t)

    if sub == TR_EV_DRIVER_DISMOUNT
        v.dismount_event_id = UInt64(0)
        if v.state === :idle_parked
            _release_vehicle_driver!(world, fel, configs, rng, fleet, v, t)
        end
        return nothing
    elseif sub == TR_EV_NODE_STEP
        v.pending_event_id = UInt64(0)
        prev_node = v.current_node_idx
        nxt_node = ev.node_idx
        e = edge_between(net, prev_node, nxt_node)
        if e !== nothing && e.active_count > 0
            e.active_count -= 1
        end
        v.current_node_idx = nxt_node
        if 1 <= nxt_node <= length(net.nodes)
            v.pos = net.nodes[nxt_node].pos
        end
        if prev_node != nxt_node && 1 <= prev_node <= length(net.nodes)
            woken = release_node!(net, prev_node, v.vehicle_uid, t)
            _wake_blocked_movers!(world, fel, configs, rng, net, woken, t)
        end
        v.path_cursor += 1
        _transporter_try_advance_hop!(world, fel, configs, rng, fleet, net, v, t)
        return nothing
    elseif sub == TR_EV_LOAD_DONE
        v.pending_event_id = UInt64(0)
        job = get(fleet.active_jobs, ev.job_id, nothing)
        job === nothing && return nothing
        push!(v.cargo, job.entity_id)
        job.stage = :to_dropoff
        _transporter_start_leg!(world, fel, configs, rng, fleet, net, v, job.dropoff_node_idx, :traveling_loaded, :to_dropoff, t)
        return nothing
    elseif sub == TR_EV_UNLOAD_DONE
        v.pending_event_id = UInt64(0)
        job = pop!(fleet.active_jobs, ev.job_id, nothing)
        if job !== nothing
            cidx = findfirst(==(job.entity_id), v.cargo)
            cidx !== nothing && deleteat!(v.cargo, cidx)
            v.completed_jobs += 1
            fleet.completed_jobs += 1
            sz = get_zone_or_nothing(world, job.src_zone_id)
            _schedule_routed_arrival!(world, fel, job.entity_id, job.dst_zone_id, job.priority, t, job.src_zone_id, sz; bypass_transport = true)
        end
        v.active_job_id = UInt64(0)

        if fleet.battery_enabled && v.battery_pct <= fleet.low_battery_pct
            if _dispatch_vehicle_to_charge!(world, fel, configs, rng, fleet, net, v, t)
                return nothing
            end
        end

        v.state = fleet.off_shift ? :off_shift : :idle_parked
        _transporter_try_assign!(world, fel, configs, rng, fleet, t)

        if v.state === :idle_parked && isempty(fleet.job_queue)
            if fleet.idle_behavior === :return_home && fleet.home_node_idx > 0 && v.current_node_idx != fleet.home_node_idx
                _transporter_start_leg!(world, fel, configs, rng, fleet, net, v, fleet.home_node_idx, :traveling_empty, :to_home, t)
            elseif fleet.idle_behavior === :nearest_park
                pnode = _find_nearest_role_node(net, v.current_node_idx, :home_park)
                if pnode > 0 && pnode != v.current_node_idx
                    _transporter_start_leg!(world, fel, configs, rng, fleet, net, v, pnode, :traveling_empty, :to_home, t)
                else
                    _schedule_driver_dismount!(world, fel, configs, rng, fleet, v, t)
                end
            elseif (fleet.idle_behavior === :opportunity_charge || fleet.opportunity_charge_when_idle) && fleet.battery_enabled && v.battery_pct < fleet.resume_battery_pct
                _dispatch_vehicle_to_charge!(world, fel, configs, rng, fleet, net, v, t)
            else
                _schedule_driver_dismount!(world, fel, configs, rng, fleet, v, t)
            end
        end
        return nothing
    elseif sub == TR_EV_CHARGE_DONE
        v.pending_event_id = UInt64(0)
        v.battery_wh = fleet.battery_capacity_wh * (fleet.resume_battery_pct / 100.0)
        v.battery_pct = clamp(fleet.resume_battery_pct, 0.0, 100.0)
        v.state = fleet.off_shift ? :off_shift : :idle_parked
        _transporter_try_assign!(world, fel, configs, rng, fleet, t)
        return nothing
    end
    return nothing
end

function apply_transporter_shift!(
    world::SimWorld,
    fel::FutureEventList,
    configs::Dict{Int, ZoneConfig},
    rng::AbstractRNG,
    fleet::TransporterRuntime,
    active::Bool,
    scale::Float64,
    t::Float64,
)
    target_cap = active ? clamp(round(Int, fleet.fleet_size * scale), 0, fleet.fleet_size) : 0
    fleet.off_shift = (!active || target_cap <= 0)
    up_cnt = 0
    for v in fleet.vehicles
        update_vehicle_residency!(v, t)
        v.state !== :off_shift && (up_cnt += 1)
    end
    if up_cnt > target_cap
        excess = up_cnt - target_cap
        for v in fleet.vehicles
            excess <= 0 && break
            if v.state === :idle_parked
                _cancel_vehicle_events!(fel, v)
                _release_vehicle_driver!(world, fel, configs, rng, fleet, v, t)
                v.state = :off_shift
                excess -= 1
            end
        end
    elseif up_cnt < target_cap
        need = target_cap - up_cnt
        for v in fleet.vehicles
            need <= 0 && break
            if v.state === :off_shift
                v.state = :idle_parked
                need -= 1
            end
        end
        _transporter_try_assign!(world, fel, configs, rng, fleet, t)
    end
    return nothing
end
