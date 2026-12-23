using Test
using Random
using SimCore
using SimDES

@testset "V2.2c Material Handling: PathNetwork, ResourcePool, StorageRack & Transporter" begin

    function _enable_stats!(w::SimWorld)
        w.stats.warmup_complete = true
        for zs in values(w.zone_stats)
            zs.warmup_complete = true
        end
        return w
    end

    # ── 1. PathNetwork: Dijkstra, Dynamic A*, Control Areas & Deadlock Cycle ──
    @testset "PathNetwork: Routing, Blocking, Control Areas & Deadlock" begin
        nodes = [
            PathNode(1, "n1", (0.0, 0.0, 0.0); role=:dock, station_id="src"),
            PathNode(2, "n2", (5.0, 0.0, 0.0); role=:control_point, control_area_id=:single_lane),
            PathNode(3, "n3", (10.0, 0.0, 0.0); role=:control_point, control_area_id=:single_lane),
            PathNode(4, "n4", (15.0, 0.0, 0.0); role=:dock, station_id="dst"),
            PathNode(5, "n5", (7.5, 6.0, 0.0); role=:waypoint),
        ]
        edges = [
            PathEdge(1, "e12", 1, 2; length_m=5.0, speed_limit_mps=2.0, bidirectional=true),
            PathEdge(2, "e23", 2, 3; length_m=5.0, speed_limit_mps=2.0, bidirectional=true, control_area_id=:single_lane),
            PathEdge(3, "e34", 3, 4; length_m=5.0, speed_limit_mps=2.0, bidirectional=true),
            PathEdge(4, "e15", 1, 5; length_m=9.6, speed_limit_mps=2.0, bidirectional=true),
            PathEdge(5, "e54", 5, 4; length_m=9.6, speed_limit_mps=2.0, bidirectional=true),
        ]
        world = SimWorld(; seed=101)
        net = register_path_network!(world, PathNetworkRuntime(:net_test; nodes=nodes, edges=edges))

        buf = Int[]
        d_short = compute_path!(buf, net, 1, 4)
        @test isapprox(d_short, 15.0; atol=1e-6)
        @test buf == [1, 2, 3, 4]
        @test isapprox(shortest_path_distance(net, "n1", "n4"), 15.0; atol=1e-6)

        # Dynamic edge block triggers zero-alloc A* detour
        @test set_edge_blocked!(net, "e23", true)
        @test net.has_dynamic_blocks
        d_detour = compute_path!(buf, net, 1, 4)
        @test isapprox(d_detour, 19.2; atol=1e-6)
        @test buf == [1, 5, 4]

        # Unblocking restores shortest path
        @test set_edge_blocked!(net, "e23", false)
        @test !net.has_dynamic_blocks
        d_restored = compute_path!(buf, net, 1, 4)
        @test isapprox(d_restored, 15.0; atol=1e-6)
        @test buf == [1, 2, 3, 4]

        # Control Area mutual exclusion & wait-for cycle deadlock detection
        m1 = UInt64(101)
        m2 = UInt64(102)
        @test try_claim_node!(net, 2, m1, 0, 1.0)
        @test !try_claim_node!(net, 3, m2, 0, 1.1) # blocked by :single_lane ControlArea held by m1
        woken = release_node!(net, 2, m1, 2.0)
        @test m2 in woken

        # Intentional 2-node wait-for cycle (outside Control Area using plain control_point capacity=1)
        nodes2 = [
            PathNode(1, "a", (0.0, 0.0, 0.0); role=:control_point, capacity=1),
            PathNode(2, "b", (4.0, 0.0, 0.0); role=:control_point, capacity=1),
        ]
        net2 = PathNetworkRuntime(:net_cycle; nodes=nodes2, edges=[PathEdge(1, "eab", 1, 2; bidirectional=true)])
        @test try_claim_node!(net2, 1, m1, 0, 0.0)
        @test try_claim_node!(net2, 2, m2, 0, 0.0)
        @test !try_claim_node!(net2, 2, m1, 0, 1.0) # m1 waits for m2
        @test !try_claim_node!(net2, 1, m2, 0, 1.0) # m2 waits for m1
        cyc = detect_deadlock_cycle(net2)
        @test net2.deadlock_count == 1
        @test length(cyc) == 2
        @test sort(cyc) == [m1, m2]
    end

    # ── 2. ResourcePool: Contention, Skills, Preempt-Resume & Mobile Walking ──
    @testset "ResourcePool: Contention, Preempt-Resume & Walking Operators" begin
        # 2A: Contention + STATE_WAITING_RESOURCE + SimWorld.resource_pools sync
        world = SimWorld(; seed=202)
        fel = FutureEventList()
        rng = MersenneTwister(202)
        c1 = ZoneConfig(id=1, num_servers=1, capacity=10, service_dist=deterministic_service(5.0), routing=ExitSystem())
        c2 = ZoneConfig(id=2, num_servers=1, capacity=10, service_dist=deterministic_service(5.0), routing=ExitSystem())
        configs = Dict(1 => c1, 2 => c2)
        build_world!(world, c1, c2)
        _enable_stats!(world)

        register_resource_pool!(world, ResourcePoolConfig(id=:ops_shared, capacity=1, skills=[:cnc]))
        register_station_resource_requirements!(world, 1, [ResourceRequirement(phase=:process, pool_id=:ops_shared, qty=1, required_skill=:cnc)])
        register_station_resource_requirements!(world, 2, [ResourceRequirement(phase=:process, pool_id=:ops_shared, qty=1, required_skill=:cnc)])

        @test haskey(world.resource_pools, :ops_shared)
        @test world.resource_pools[:ops_shared].capacity == 1

        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0, 0, false), 0.0)
        schedule!(fel, EntityArrival(UInt64(2), 2, 0.0, 0, false), 0.0)
        sim_loop!(world, fel, configs, SimClock(), rng; t_end=20.0)

        @test world.stats.total_departures == 2
        @test isapprox(world.time, 10.0; atol=1e-6) # 0..5 at Z1, then 5..10 at Z2
        @test world.resource_pools[:ops_shared].in_use == 0
        @test isapprox(world.zone_stats[2].residency.waiting_resource_time, 5.0; atol=1e-6)

        # 2B: Atomic multi-unit seize (qty=2) — no partial-hold deadlock
        world_m = SimWorld(; seed=203)
        fel_m = FutureEventList()
        rng_m = MersenneTwister(203)
        cm1 = ZoneConfig(id=1, num_servers=1, capacity=5, service_dist=deterministic_service(4.0), routing=ExitSystem())
        cm2 = ZoneConfig(id=2, num_servers=1, capacity=5, service_dist=deterministic_service(4.0), routing=ExitSystem())
        cfgs_m = Dict(1 => cm1, 2 => cm2)
        build_world!(world_m, cm1, cm2)
        _enable_stats!(world_m)
        register_resource_pool!(world_m, ResourcePoolConfig(id=:crew, capacity=2))
        register_station_resource_requirements!(world_m, 1, [ResourceRequirement(phase=:process, pool_id=:crew, qty=2)])
        register_station_resource_requirements!(world_m, 2, [ResourceRequirement(phase=:process, pool_id=:crew, qty=2)])
        schedule!(fel_m, EntityArrival(UInt64(1), 1, 0.0, 0, false), 0.0)
        schedule!(fel_m, EntityArrival(UInt64(2), 2, 0.0, 0, false), 0.0)
        sim_loop!(world_m, fel_m, cfgs_m, SimClock(), rng_m; t_end=20.0)
        @test world_m.stats.total_departures == 2
        @test isapprox(world_m.time, 8.0; atol=1e-6)

        # 2C: Preempt-Resume (high-priority Zone 2 interrupts Zone 1 at t=4, runs 3s, Zone 1 resumes 6s -> finishes at t=13)
        world_p = SimWorld(; seed=204)
        fel_p = FutureEventList()
        rng_p = MersenneTwister(204)
        cp1 = ZoneConfig(id=1, num_servers=1, capacity=5, service_dist=deterministic_service(10.0), routing=ExitSystem())
        cp2 = ZoneConfig(id=2, num_servers=1, capacity=5, service_dist=deterministic_service(3.0), routing=ExitSystem())
        cfgs_p = Dict(1 => cp1, 2 => cp2)
        build_world!(world_p, cp1, cp2)
        _enable_stats!(world_p)
        register_resource_pool!(world_p, ResourcePoolConfig(id=:tech, capacity=1, preemption_policy=:preempt_resume))
        register_station_resource_requirements!(world_p, 1, [ResourceRequirement(phase=:process, pool_id=:tech, priority=1, preempt=false)])
        register_station_resource_requirements!(world_p, 2, [ResourceRequirement(phase=:process, pool_id=:tech, priority=10, preempt=true)])
        schedule!(fel_p, EntityArrival(UInt64(11), 1, 0.0, 0, false), 0.0)
        schedule!(fel_p, EntityArrival(UInt64(12), 2, 4.0, 0, false), 4.0)
        sim_loop!(world_p, fel_p, cfgs_p, SimClock(), rng_p; t_end=20.0)
        @test world_p.stats.total_departures == 2
        @test isapprox(world_p.time, 13.0; atol=1e-6)
        @test isapprox(world_p.zone_stats[1].residency.waiting_resource_time, 3.0; atol=1e-6)

        # 2D: Mobile operator walking along path network before serving, then returning home
        world_w = SimWorld(; seed=205)
        fel_w = FutureEventList()
        rng_w = MersenneTwister(205)
        register_path_network!(world_w, PathNetworkRuntime(
            :net_walk;
            nodes=[
                PathNode(1, "home", (0.0, 0.0, 0.0); role=:home_park),
                PathNode(2, "st1_dock", (10.0, 0.0, 0.0); role=:dock, station_id="station_1"),
            ],
            edges=[PathEdge(1, "ew", 1, 2; length_m=10.0, speed_limit_mps=5.0, bidirectional=true)],
        ))
        cw1 = ZoneConfig(id=1, num_servers=1, capacity=5, service_dist=deterministic_service(4.0), routing=ExitSystem())
        cfgs_w = Dict(1 => cw1)
        build_world!(world_w, cw1)
        _enable_stats!(world_w)
        SimCore.set_zone_attribute!(world_w, 1, "_dock_node_net_walk", 2)
        pool_w = register_resource_pool!(world_w, ResourcePoolConfig(
            id=:walker, capacity=1, path_network_id=:net_walk, home_node_id="home",
            walk_speed_mps=2.0, home_behavior=:return_home,
        ))
        register_station_resource_requirements!(world_w, 1, [ResourceRequirement(phase=:process, pool_id=:walker)])
        schedule!(fel_w, EntityArrival(UInt64(21), 1, 0.0, 0, false), 0.0)
        sim_loop!(world_w, fel_w, cfgs_w, SimClock(), rng_w; t_end=30.0)
        @test world_w.stats.total_departures == 1
        # 5.0s walk to dock + 4.0s service = 9.0s departure; then 5.0s walk home = 14.0s
        @test isapprox(world_w.zone_stats[1].sojourn_time_sum, 9.0; atol=1e-6)
        @test isapprox(pool_w.units[1].distance_walked_m, 20.0; atol=1e-6)
        @test pool_w.units[1].state === :idle
        @test pool_w.units[1].current_node_idx == 1
    end

    # ── 3. StorageRack: Putaway, Retrieval, Depth Modes, Dwell & Backpressure ─
    @testset "StorageRack: Policies, Depth Modes, Dwell & Backpressure" begin
        # 3A: by_sku_zone + FIFO + min_dwell_sec
        world = SimWorld(; seed=301)
        fel = FutureEventList()
        rng = MersenneTwister(301)
        c_rack = ZoneConfig(id=1, num_servers=1, capacity=12, service_dist=deterministic_service(0.0), routing=ExitSystem())
        configs = Dict(1 => c_rack)
        build_world!(world, c_rack)
        _enable_stats!(world)
        sr = register_storage_rack!(world, StorageRackConfig(
            zone_id=1, bays=4, levels=3, depth=1,
            putaway_policy=:by_sku_zone,
            retrieval_policy=:fifo,
            sku_zone_map=Dict("A" => (1, 2), "B" => (3, 4)),
            min_dwell_sec=5.0,
            base_lift_time_sec=1.0,
            lift_time_per_level_sec=0.5,
            base_pos=(10.0, 20.0, 0.0),
        ))

        SimCore.set_entity_attribute!(world, UInt64(1), "sku", "B")
        SimCore.set_entity_attribute!(world, UInt64(2), "sku", "A")
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0, 0, false), 0.0)
        schedule!(fel, EntityArrival(UInt64(2), 1, 1.0, 0, false), 1.0)
        sim_loop!(world, fel, configs, SimClock(), rng; t_end=3.0)

        @test rack_occupancy(sr) == 2
        @test SimCore.get_entity_attribute(world, UInt64(1), "_rack_bay", 0) == 3  # SKU B -> bay 3..4
        @test SimCore.get_entity_attribute(world, UInt64(2), "_rack_bay", 0) == 1  # SKU A -> bay 1..2
        pos1 = rack_slot_world_pos(sr, sr.slots[sr.item_to_slot[UInt64(1)]])
        @test pos1[1] > 12.0 && pos1[3] > 0.0

        # Advance past dwell window (5s) -> items automatically retrieve & exit in FIFO order
        sim_loop!(world, fel, configs, SimClock(), rng; t_end=10.0)
        @test rack_occupancy(sr) == 0
        @test sr.total_retrievals == 2
        @test world.stats.total_departures == 2

        # 3B: Gravity flow (:fifo_flow) + FEFO retrieval + full-rack backpressure
        world_d = SimWorld(; seed=302)
        fel_d = FutureEventList()
        rng_d = MersenneTwister(302)
        c_up = ZoneConfig(id=1, num_servers=1, capacity=5, service_dist=deterministic_service(1.0), routing=FixedRoute(2))
        c_rk = ZoneConfig(id=2, num_servers=1, capacity=2, service_dist=deterministic_service(0.0), routing=ExitSystem())
        cfgs_d = Dict(1 => c_up, 2 => c_rk)
        build_world!(world_d, c_up, c_rk)
        _enable_stats!(world_d)
        sr_flow = register_storage_rack!(world_d, StorageRackConfig(
            zone_id=2, bays=1, levels=1, depth=2,
            depth_mode=:fifo_flow, putaway_policy=:first_open,
            retrieval_policy=:fifo, min_dwell_sec=10.0,
        ))

        schedule!(fel_d, EntityArrival(UInt64(1), 1, 0.0, 0, false), 0.0)
        schedule!(fel_d, EntityArrival(UInt64(2), 1, 1.0, 0, false), 1.0)
        schedule!(fel_d, EntityArrival(UInt64(3), 1, 2.0, 0, false), 2.0)
        sim_loop!(world_d, fel_d, cfgs_d, SimClock(), rng_d; t_end=6.0)

        # Item 1 & 2 fill depth=2 rack (capacity 2), Item 3 is held parked at Zone 1 outlet due to rack backpressure!
        @test rack_occupancy(sr_flow) == 2
        @test rack_slot_at(sr_flow, 1, 1, 1).entity_id == UInt64(1)
        @test rack_slot_at(sr_flow, 1, 1, 2).entity_id == UInt64(2)
        @test UInt64(3) in world_d.zone_states[1].parked

        # Advance to t=20s -> items dwell out, gravity flow shifts d=2->d=1, and Item 3 wakes & clears!
        sim_loop!(world_d, fel_d, cfgs_d, SimClock(), rng_d; t_end=25.0)
        @test rack_occupancy(sr_flow) == 0
        @test isempty(world_d.zone_states[1].parked)
        @test world_d.zone_stats[2].total_departures == 3
    end

    # ── 4. Transporter: Automatic AGV, Manual Forklift + Driver, Charging & Replay ──
    @testset "Transporter: AGV, Manual Forklift+Driver, Charging, Backpressure & Replay" begin
        function _run_warehouse_scenario(seed::Int)
            world = SimWorld(; seed=seed)
            fel = FutureEventList()
            rng = MersenneTwister(seed)

            # Disconnected Network 1: AGV loop with charging pad spur
            register_path_network!(world, PathNetworkRuntime(
                :net_agv;
                nodes=[
                    PathNode(1, "agv_home", (0.0, 0.0, 0.0); role=:home_park),
                    PathNode(2, "z1_dock", (10.0, 0.0, 0.0); role=:dock, dock_role=:pickup_outfeed),
                    PathNode(3, "z2_dock", (20.0, 0.0, 0.0); role=:dock, dock_role=:dropoff_infeed),
                    PathNode(4, "agv_charge", (10.0, 10.0, 0.0); role=:charge_station),
                ],
                edges=[
                    PathEdge(1, "e_h1", 1, 2; length_m=10.0, speed_limit_mps=2.0, bidirectional=true),
                    PathEdge(2, "e_12", 2, 3; length_m=10.0, speed_limit_mps=2.0, bidirectional=true),
                    PathEdge(3, "e_24", 3, 4; length_m=14.0, speed_limit_mps=2.0, bidirectional=true),
                    PathEdge(4, "e_42", 4, 2; length_m=14.0, speed_limit_mps=2.0, bidirectional=true),
                ],
            ))

            # Disconnected Network 2: Manual Forklift aisle
            register_path_network!(world, PathNetworkRuntime(
                :net_forklift;
                nodes=[
                    PathNode(1, "fl_home", (30.0, 0.0, 0.0); role=:home_park),
                    PathNode(2, "z2_out", (35.0, 0.0, 0.0); role=:dock, dock_role=:pickup_outfeed),
                    PathNode(3, "z3_in", (45.0, 0.0, 0.0); role=:dock, dock_role=:dropoff_infeed),
                ],
                edges=[
                    PathEdge(1, "fe1", 1, 2; length_m=5.0, speed_limit_mps=2.5, bidirectional=true),
                    PathEdge(2, "fe2", 2, 3; length_m=10.0, speed_limit_mps=2.5, bidirectional=true),
                ],
            ))

            # Disconnected Network 3: Walking Operator path for manual forklift drivers
            register_path_network!(world, PathNetworkRuntime(
                :net_walk;
                nodes=[
                    PathNode(1, "break_room", (28.0, 6.0, 0.0); role=:home_park),
                    PathNode(2, "fl_pad", (30.0, 0.0, 0.0); role=:waypoint),
                ],
                edges=[PathEdge(1, "we1", 1, 2; length_m=6.0, speed_limit_mps=1.5, bidirectional=true)],
            ))

            c1 = ZoneConfig(id=1, num_servers=1, capacity=20, service_dist=deterministic_service(2.0), routing=FixedRoute(2))
            c2 = ZoneConfig(id=2, num_servers=1, capacity=1,  service_dist=deterministic_service(6.0), routing=FixedRoute(3))
            c3 = ZoneConfig(id=3, num_servers=1, capacity=20, service_dist=deterministic_service(1.0), routing=ExitSystem())
            configs = Dict(1 => c1, 2 => c2, 3 => c3)
            build_world!(world, c1, c2, c3)
            _enable_stats!(world)

            register_station_dock!(world, 1, :net_agv, 2; dock_role=:pickup_outfeed)
            register_station_dock!(world, 2, :net_agv, 3; dock_role=:dropoff_infeed)
            register_station_dock!(world, 2, :net_forklift, 2; dock_role=:pickup_outfeed)
            register_station_dock!(world, 3, :net_forklift, 3; dock_role=:dropoff_infeed)

            drv_pool = register_resource_pool!(world, ResourcePoolConfig(
                id=:forklift_drivers, capacity=1, skills=[:forklift_lic],
                path_network_id=:net_walk, home_node_id="break_room", walk_speed_mps=2.0,
                home_behavior=:return_home,
            ))

            agv_fleet = register_transporter!(world, TransporterConfig(
                id=:agv_fleet, operation_mode=:automatic, vehicle_archetype=:agv,
                fleet_size=1, path_network_id=:net_agv, home_node_id="agv_home",
                empty_speed_mps=2.0, loaded_speed_mps=1.0, load_time_sec=1.0, unload_time_sec=1.0,
                battery_enabled=true, battery_capacity_wh=100.0,
                drain_loaded_w=36000.0, drain_empty_w=18000.0, charge_rate_w=36000.0,
                low_battery_pct=50.0, resume_battery_pct=95.0,
            ))

            fl_fleet = register_transporter!(world, TransporterConfig(
                id=:forklift_fleet, operation_mode=:manual,
                driver_pool_id=:forklift_drivers, driver_required_skill=:forklift_lic,
                driver_stay_grace_sec=3.0, vehicle_archetype=:forklift,
                fleet_size=1, path_network_id=:net_forklift, home_node_id="fl_home",
                empty_speed_mps=2.0, loaded_speed_mps=2.0, load_time_sec=0.5, unload_time_sec=0.5,
            ))

            register_wire_transport!(world, WireTransportBinding(1, 2, :agv_fleet))
            register_wire_transport!(world, WireTransportBinding(2, 3, :forklift_fleet))

            # Inject 3 items closely to exercise Zone 2 backpressure + AGV recharge + driver walking
            for k in 1:3
                schedule!(fel, EntityArrival(UInt64(k), 1, Float64(k - 1), 0, false), Float64(k - 1))
            end
            sim_loop!(world, fel, configs, SimClock(), rng; t_end=200.0)
            return (
                zone_departures = world.stats.total_departures,
                z3_departures = world.zone_stats[3].total_departures,
                mean_w = mean_sojourn_time(world.stats),
                agv_jobs = agv_fleet.completed_jobs,
                agv_charges = agv_fleet.vehicles[1].charge_cycles,
                fl_jobs = fl_fleet.completed_jobs,
                drv_walk = drv_pool.units[1].distance_walked_m,
            )
        end

        r1 = _run_warehouse_scenario(777)
        r2 = _run_warehouse_scenario(777)

        @test r1.z3_departures == 3
        @test r1.zone_departures == 9
        @test r1.agv_jobs == 3
        @test r1.fl_jobs == 3
        @test r1.agv_charges >= 1       # AGV dropped below 50% and recharged cleanly
        @test r1.drv_walk >= 6.0         # Driver walked from break_room to forklift
        @test r1 == r2                   # Bit-identical deterministic replay
    end

    @testset "6. Dock Approach Orientation (approach_yaw_rad & dock_face)" begin
        world = SimWorld()
        fel = FutureEventList()
        rng = MersenneTwister(2226)
        net = register_path_network!(world, PathNetworkRuntime(
            :net_dock_orient;
            default_speed_mps = 2.0,
            nodes = [
                PathNode(1, "home", (0.0, 0.0, 0.0); role = :home_park, dock_face = :auto, approach_yaw_rad = 0.0),
                PathNode(2, "rack_front", (6.0, 0.0, 0.0); role = :dock, station_id = "rack_1", dock_role = :pickup_outfeed, dock_face = :front, approach_yaw_rad = -pi / 2),
                PathNode(3, "ship_left", (12.0, 4.0, 0.0); role = :dock, station_id = "srv_ship", dock_role = :dropoff_infeed, dock_face = :left, approach_yaw_rad = 0.0),
            ],
            edges = [
                PathEdge(1, "e12", 1, 2; bidirectional = true),
                PathEdge(2, "e23", 2, 3; bidirectional = true),
            ],
        ))
        @test !SimDES.has_approach_yaw(PathNode(99, "raw", (0.0, 0.0, 0.0)))
        @test SimDES.has_approach_yaw(net.nodes[2])
        @test net.nodes[2].dock_face === :front

        c1 = ZoneConfig(id=1, num_servers=1, capacity=10, service_dist=deterministic_service(0.1), routing=FixedRoute(2))
        c2 = ZoneConfig(id=2, num_servers=1, capacity=10, service_dist=deterministic_service(2.0), routing=FixedRoute(3))
        c3 = ZoneConfig(id=3, num_servers=1, capacity=10, service_dist=deterministic_service(0.1), routing=ExitSystem())
        configs = Dict{Int, ZoneConfig}(1 => c1, 2 => c2, 3 => c3)
        build_world!(world, c1, c2, c3)
        _enable_stats!(world)

        register_station_dock!(world, 1, :net_dock_orient, 2; dock_role = :pickup_outfeed)
        register_station_dock!(world, 2, :net_dock_orient, 3; dock_role = :dropoff_infeed)
        op_pool = register_resource_pool!(world, ResourcePoolConfig(
            id = :ops, capacity = 1, skills = [:inspect],
            path_network_id = :net_dock_orient, home_node_id = "home", walk_speed_mps = 2.0,
        ))
        register_station_resource_requirements!(world, 2, [
            ResourceRequirement(phase = :process, pool_id = :ops, qty = 1, required_skill = :inspect)
        ])
        tr = register_transporter!(world, TransporterConfig(
            id = :fl_1, operation_mode = :automatic, vehicle_archetype = :forklift,
            fleet_size = 1, path_network_id = :net_dock_orient, home_node_id = "home",
            empty_speed_mps = 2.0, loaded_speed_mps = 2.0, load_time_sec = 5.0, unload_time_sec = 1.0,
        ))
        register_wire_transport!(world, WireTransportBinding(1, 2, :fl_1))

        clk = SimClock()
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0, 0, false), 0.0)
        # Step with peek_time so future events across checkpoints are not discarded
        while SimDES.peek_time(fel) <= 4.5
            step_sim!(world, fel, configs, rng; clock = clk)
        end
        @test tr.vehicles[1].state === :loading
        @test isapprox(tr.vehicles[1].heading_rad, -pi / 2; atol = 1e-9)

        # At t = 20.0s forklift unloaded (12.71s) and operator walked 1->2->3 (arrived ~19.31s) -> working with heading == 0.0
        while SimDES.peek_time(fel) <= 20.0
            step_sim!(world, fel, configs, rng; clock = clk)
        end
        @test op_pool.units[1].state === :working
        @test isapprox(op_pool.units[1].heading_rad, 0.0; atol = 1e-9)

        sim_loop!(world, fel, configs, clk, rng; t_end = 30.0)
        @test world.zone_stats[3].total_departures == 1
    end

end
