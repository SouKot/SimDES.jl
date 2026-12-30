# [Material Handling, Storage & Labor](@id Material-Handling)

`SimDES.jl` models spatial intralogistics natively inside discrete-event simulations via four tightly coupled subsystems: **Path Networks**, **Shared Labor / Tool Pools**, **3D Storage Racks**, and **Transporter Fleets (AGVs & Forklifts)**.

---

## Subsystems at a Glance

1. **`PathNetworkRuntime`**: Multiple independent spatial graphs (`PathNode`, `PathEdge`) per `SimWorld`. Uses precomputed all-pairs Dijkstra tables (`rebuild_shortest_paths!`) and falls back automatically to zero-allocation A* rerouting (`compute_path!`) whenever edges or nodes are blocked dynamically (`set_edge_blocked!`, `set_node_blocked!`). Enforces node/area mutual exclusion (`try_claim_node!`, `try_claim_area!`) and checks wait-for cycles (`detect_deadlock_cycle`).
2. **`ResourcePoolRuntime`**: Stationary tools and walking operators bound to a walkway `PathNetworkRuntime`. Supports `required_skill` filtering, dispatch policies (`:nearest_idle`, `:least_utilized`, `:fifo`, `:best_skill_match`), preemption modes, and exact 6-state residency (`resource_pool_state_percentages`).
3. **`StorageRackRuntime`**: Addressable `bay × level × depth` warehousing zones (`:single_deep`, `:lifo_deep`, `:fifo_flow`), 7 putaway policies (`:first_open`, `:closest_to_infeed`, `:lowest_level_first`, `:same_sku_bay`, `:by_sku_zone`, `:random_open`, `:custom_hook`), 6 retrieval policies (`:fifo`, `:lifo`, `:fefo`, `:oldest_dwell`, `:by_sku_match`, `:custom_hook`), vertical lift/reach timing, and `min_dwell_sec` holds.
4. **`TransporterRuntime`**: Autonomous `:automatic` fleets (`:agv`) with battery drain & charging detours, plus `:manual` driver-coupled vehicles (`:forklift`, `:tugger`) that seize licensed operators from a `ResourcePoolRuntime`. Zero-code routing between station docks uses `register_station_dock!` + `register_wire_transport!`.

---

## Live End-to-End Warehouse Example (With Rack & Guidepath Plots)

```@example mh_live
using SimCore, SimDES, CairoMakie, Random

world = SimWorld(; seed = 909)
fel   = FutureEventList()
rng   = MersenneTwister(909)

# 1. AGV Path Network with detour aisle & charging spur
agv_net = register_path_network!(world, PathNetworkRuntime(
    :net_agv;
    nodes = [
        PathNode(1, "agv_home",   (0.0,  0.0, 0.0); role = :home_park),
        PathNode(2, "recv_dock",  (6.0,  0.0, 0.0); role = :dock, dock_role = :pickup_outfeed),
        PathNode(3, "aisle_mid",  (14.0, 0.0, 0.0); role = :control_point),
        PathNode(4, "rack_in",    (22.0, 0.0, 0.0); role = :dock, dock_role = :dropoff_infeed, approach_yaw_rad = pi / 2),
        PathNode(5, "detour_n",   (14.0, 8.0, 0.0); role = :waypoint),
        PathNode(6, "charge_pad", (6.0,  8.0, 0.0); role = :charge_station),
    ],
    edges = [
        PathEdge(1, "e_hr",    1, 2; bidirectional = true),
        PathEdge(2, "e_main1", 2, 3; bidirectional = true),
        PathEdge(3, "e_main2", 3, 4; bidirectional = true),
        PathEdge(4, "e_det1",  2, 5; bidirectional = true),
        PathEdge(5, "e_det2",  5, 4; bidirectional = true),
        PathEdge(6, "e_chg",   2, 6; bidirectional = true),
    ],
))

# Demonstrate dynamic aisle blockage -> automatic A* detour
buf = Int[]
d_norm = compute_path!(buf, agv_net, 2, 4)
set_edge_blocked!(agv_net, "e_main2", true)
d_det  = compute_path!(buf, agv_net, 2, 4)
println("Shortest path: normal = $(round(d_norm; digits=1)) m | with e_main2 blocked = $(round(d_det; digits=1)) m via $buf")
set_edge_blocked!(agv_net, "e_main2", false)

# 2. Forklift aisle & operator walkway
register_path_network!(world, PathNetworkRuntime(
    :net_fl;
    nodes = [PathNode(1, "fl_home", (24.0, 0.0, 0.0); role = :home_park),
             PathNode(2, "rack_out", (26.0, 0.0, 0.0); role = :dock),
             PathNode(3, "ship_dock", (38.0, 0.0, 0.0); role = :dock)],
    edges = [PathEdge(1, "fe1", 1, 2; bidirectional = true),
             PathEdge(2, "fe2", 2, 3; bidirectional = true)],
))
register_path_network!(world, PathNetworkRuntime(
    :net_walk;
    nodes = [PathNode(1, "break", (24.0, 6.0, 0.0); role = :home_park),
             PathNode(2, "pad",   (24.0, 0.0, 0.0); role = :waypoint)],
    edges = [PathEdge(1, "we1", 1, 2; bidirectional = true)],
))

# 3. Zones, ABC-slotted Rack, AGV Fleet, Driver Pool & Manual Forklift
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 20, service_dist = deterministic_service(2.0), routing = FixedRoute(2))
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 24, service_dist = deterministic_service(1.0), routing = FixedRoute(3))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 20, service_dist = deterministic_service(1.5), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

rack = register_storage_rack!(world, StorageRackConfig(
    zone_id = 2, bays = 6, levels = 4, depth = 1,
    putaway_policy = :by_sku_zone, retrieval_policy = :fifo,
    sku_zone_map = Dict("FAST" => (1, 2), "MED" => (3, 4), "SLOW" => (5, 6)),
    min_dwell_sec = 95.0, base_lift_time_sec = 1.0, lift_time_per_level_sec = 0.5,
))
register_station_dock!(world, 1, :net_agv, 2; dock_role = :pickup_outfeed)
register_station_dock!(world, 2, :net_agv, 4; dock_role = :dropoff_infeed)
register_station_dock!(world, 2, :net_fl,  2; dock_role = :pickup_outfeed)
register_station_dock!(world, 3, :net_fl,  3; dock_role = :dropoff_infeed)

drivers = register_resource_pool!(world, ResourcePoolConfig(
    id = :drivers, capacity = 1, skills = [:forklift],
    path_network_id = :net_walk, home_node_id = "break", walk_speed_mps = 1.8,
))
agvs = register_transporter!(world, TransporterConfig(
    id = :agvs, operation_mode = :automatic, vehicle_archetype = :agv,
    fleet_size = 2, path_network_id = :net_agv, home_node_id = "agv_home",
    empty_speed_mps = 2.0, loaded_speed_mps = 1.5, load_time_sec = 1.0, unload_time_sec = 1.0,
))
forklifts = register_transporter!(world, TransporterConfig(
    id = :forklifts, operation_mode = :manual,
    driver_pool_id = :drivers, driver_required_skill = :forklift,
    driver_stay_grace_sec = 4.0, vehicle_archetype = :forklift,
    fleet_size = 1, path_network_id = :net_fl, home_node_id = "fl_home",
    empty_speed_mps = 2.5, loaded_speed_mps = 2.0, load_time_sec = 1.0, unload_time_sec = 1.0,
))
register_wire_transport!(world, WireTransportBinding(1, 2, :agvs))
register_wire_transport!(world, WireTransportBinding(2, 3, :forklifts))

skus = ("FAST", "MED", "SLOW", "FAST", "MED", "SLOW", "FAST", "MED")
for k in 1:8
    eid = new_entity_id!(world)
    set_entity_attribute!(world, eid, "sku", skus[k])
    schedule!(fel, EntityArrival(eid, 1, 3.0 * (k - 1)), 3.0 * (k - 1))
end

# Snapshot mid-run so FAST/MED/SLOW pallets are all visible in their ABC rack zones
sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 95.0)
save("mh_rack_sku.png", plot_rack_heatmap(rack; mode = :sku, title = "ABC Slotted Storage Rack (t = 95 s)"))
save("mh_agv_net.png",  plot_path_network(agv_net; fleet = agvs, title = "AGV Guidepath & Live Fleet State"))

# Finish draining to shipping
sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 450.0)
println("Shipped = ", world.zone_stats[3].total_departures,
        " | AGV jobs = ", agvs.completed_jobs,
        " | Forklift jobs = ", forklifts.completed_jobs,
        " | Driver walked = ", round(drivers.units[1].distance_walked_m; digits = 1), " m")
```

![ABC Slotted Storage Rack Heatmap](mh_rack_sku.png)

![AGV Guidepath Network](mh_agv_net.png)

See standalone script `examples/09_warehouse_racks_paths_agv_operators.jl` for battery charging detours and full 8-state transporter / 6-state driver residency breakdowns.
