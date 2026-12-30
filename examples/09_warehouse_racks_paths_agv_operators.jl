# 09_warehouse_racks_paths_agv_operators.jl — Full Intralogistics: Paths, Racks, AGVs & Forklifts
#
# Demonstrates:
#   - `PathNetworkRuntime` with dynamic aisle blocking (`set_edge_blocked!`) -> zero-alloc A* detour
#     and wait-for deadlock check (`detect_deadlock_cycle`)
#   - `StorageRackRuntime` (ABC `by_sku_zone` putaway + `fifo` retrieval + `min_dwell_sec`)
#   - `ResourcePoolRuntime` (skilled walking forklift operators bound to a walkway network)
#   - `TransporterRuntime` (autonomous battery-powered AGV + manual driver-seized Forklift via
#     `WireTransportBinding` & `register_station_dock!`)

using SimCore
using SimDES
using Random

println("=== SimDES Example 9: Warehouse Path Networks, Racks, AGVs & Operators ===")

world = SimWorld(; seed = 909)
fel   = FutureEventList()
rng   = MersenneTwister(909)

# 1. AGV Path Network (Receiving -> Main Aisle -> Rack Dock, with Charging Spur & Detour Aisle)
agv_net = register_path_network!(world, PathNetworkRuntime(
    :net_agv;
    nodes = [
        PathNode(1, "agv_home",  (0.0,  0.0, 0.0); role = :home_park),
        PathNode(2, "recv_dock", (6.0,  0.0, 0.0); role = :dock, dock_role = :pickup_outfeed, approach_yaw_rad = 0.0),
        PathNode(3, "aisle_mid", (14.0, 0.0, 0.0); role = :control_point),
        PathNode(4, "rack_in",   (22.0, 0.0, 0.0); role = :dock, dock_role = :dropoff_infeed, approach_yaw_rad = pi / 2),
        PathNode(5, "detour_n",  (14.0, 8.0, 0.0); role = :waypoint),
        PathNode(6, "charge_pad",(6.0,  8.0, 0.0); role = :charge_station),
    ],
    edges = [
        PathEdge(1, "e_hr",   1, 2; bidirectional = true),
        PathEdge(2, "e_main1",2, 3; bidirectional = true),
        PathEdge(3, "e_main2",3, 4; bidirectional = true),
        PathEdge(4, "e_det1", 2, 5; bidirectional = true),
        PathEdge(5, "e_det2", 5, 4; bidirectional = true),
        PathEdge(6, "e_chg",  2, 6; bidirectional = true),
    ],
))

# Verify dynamic aisle blocking triggers automatic A* detour
path_buf = Int[]
d_normal = compute_path!(path_buf, agv_net, 2, 4)
@assert path_buf == [2, 3, 4]
set_edge_blocked!(agv_net, "e_main2", true)
d_detour = compute_path!(path_buf, agv_net, 2, 4)
@assert path_buf == [2, 5, 4] && d_detour > d_normal
println("[1] PathNetwork A* detour verified: normal = ", round(d_normal; digits = 1),
        " m -> blocked aisle detour = ", round(d_detour; digits = 1), " m")
set_edge_blocked!(agv_net, "e_main2", false)

# 2. Separate Forklift Aisle + Operator Walkway Network
fl_net = register_path_network!(world, PathNetworkRuntime(
    :net_forklift;
    nodes = [
        PathNode(1, "fl_home",   (24.0, 0.0, 0.0); role = :home_park),
        PathNode(2, "rack_out",  (26.0, 0.0, 0.0); role = :dock, dock_role = :pickup_outfeed),
        PathNode(3, "ship_dock", (38.0, 0.0, 0.0); role = :dock, dock_role = :dropoff_infeed),
    ],
    edges = [
        PathEdge(1, "fe1", 1, 2; bidirectional = true),
        PathEdge(2, "fe2", 2, 3; bidirectional = true),
    ],
))
walk_net = register_path_network!(world, PathNetworkRuntime(
    :net_walk;
    nodes = [
        PathNode(1, "break_room", (24.0, 6.0, 0.0); role = :home_park),
        PathNode(2, "fl_pad",     (24.0, 0.0, 0.0); role = :waypoint),
    ],
    edges = [PathEdge(1, "we1", 1, 2; bidirectional = true)],
))

# 3. Zones: Receiving (1) --[AGV]--> Storage Rack (2) --[Manual Forklift]--> Shipping (3)
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 20, service_dist = deterministic_service(2.0), routing = FixedRoute(2))
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 24, service_dist = deterministic_service(1.0), routing = FixedRoute(3))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 20, service_dist = deterministic_service(1.5), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

# Register ABC-slotted 3D Storage Rack on Zone 2
rack = register_storage_rack!(world, StorageRackConfig(
    zone_id = 2, bays = 6, levels = 4, depth = 1,
    putaway_policy = :by_sku_zone, retrieval_policy = :fifo,
    sku_zone_map = Dict("FAST" => (1, 2), "MED" => (3, 4), "SLOW" => (5, 6)),
    min_dwell_sec = 8.0, base_lift_time_sec = 1.0, lift_time_per_level_sec = 0.5,
))

# Register station docks, operator pool, AGV fleet, manual forklift fleet, and wire bindings
register_station_dock!(world, 1, :net_agv,      2; dock_role = :pickup_outfeed)
register_station_dock!(world, 2, :net_agv,      4; dock_role = :dropoff_infeed)
register_station_dock!(world, 2, :net_forklift, 2; dock_role = :pickup_outfeed)
register_station_dock!(world, 3, :net_forklift, 3; dock_role = :dropoff_infeed)

drivers = register_resource_pool!(world, ResourcePoolConfig(
    id = :drivers, capacity = 1, skills = [:forklift],
    path_network_id = :net_walk, home_node_id = "break_room", walk_speed_mps = 1.8,
))
agvs = register_transporter!(world, TransporterConfig(
    id = :agvs, operation_mode = :automatic, vehicle_archetype = :agv,
    fleet_size = 2, path_network_id = :net_agv, home_node_id = "agv_home",
    empty_speed_mps = 2.0, loaded_speed_mps = 1.5, load_time_sec = 1.0, unload_time_sec = 1.0,
    battery_enabled = true, battery_capacity_wh = 150.0,
    drain_loaded_w = 24000.0, drain_empty_w = 12000.0, charge_rate_w = 30000.0,
    low_battery_pct = 40.0, resume_battery_pct = 90.0,
))
forklifts = register_transporter!(world, TransporterConfig(
    id = :forklifts, operation_mode = :manual,
    driver_pool_id = :drivers, driver_required_skill = :forklift,
    driver_stay_grace_sec = 4.0, vehicle_archetype = :forklift,
    fleet_size = 1, path_network_id = :net_forklift, home_node_id = "fl_home",
    empty_speed_mps = 2.5, loaded_speed_mps = 2.0, load_time_sec = 1.0, unload_time_sec = 1.0,
))

register_wire_transport!(world, WireTransportBinding(1, 2, :agvs))
register_wire_transport!(world, WireTransportBinding(2, 3, :forklifts))

# Seed 6 mixed-SKU pallets
skus = ("FAST", "MED", "SLOW", "FAST", "MED", "SLOW")
for k in 1:6
    eid = new_entity_id!(world)
    set_entity_attribute!(world, eid, "sku", skus[k])
    schedule!(fel, EntityArrival(eid, 1, 5.0 * (k - 1)), 5.0 * (k - 1))
end

sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 400.0)

agv_pcts = transporter_state_percentages(agvs, 400.0)
fl_pcts  = transporter_state_percentages(forklifts, 400.0)
drv_pcts = resource_pool_state_percentages(drivers, 400.0)

println("[2] Shipped pallets: ", world.zone_stats[3].total_departures, " / 6")
println("[3] Rack putaways / retrievals: ", rack.total_putaways, " / ", rack.total_retrievals)
println("[4] AGV fleet:      jobs = ", agvs.completed_jobs,
        ", loaded = ", round(agv_pcts.loaded_pct; digits = 1), "%",
        ", charging = ", round(agv_pcts.charging_pct; digits = 1), "%")
println("[5] Forklift fleet: jobs = ", forklifts.completed_jobs,
        ", loaded = ", round(fl_pcts.loaded_pct; digits = 1), "%",
        ", waiting_driver = ", round(fl_pcts.waiting_driver_pct; digits = 1), "%")
println("[6] Driver pool:    driving = ", round(drv_pcts.driving_pct; digits = 1), "%",
        ", walked = ", round(drivers.units[1].distance_walked_m; digits = 1), " m")

@assert world.zone_stats[3].total_departures == 6
@assert agvs.completed_jobs == 6 && forklifts.completed_jobs == 6
@assert drivers.units[1].distance_walked_m >= 6.0
@assert isempty(detect_deadlock_cycle(agv_net))
println("All warehouse intralogistics assertions passed.")
