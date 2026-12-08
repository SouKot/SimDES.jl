using Test
using SimCore
using SimDES

@testset "Phase 3B: SimDES Capability Traits, HybridSync Validation & Control Bindings" begin

    @testset "1. Detector Hazard Trait Defaults (Serial & PDES)" begin
        fel = FutureEventList(deterministic_mode = true)
        ser = SerialDESEngine(fel; deterministic_mode = true)
        @test wants_detector_hazard_zones(ser) == false

        world = SimWorld(seed = 1, use_zone_rngs = true, use_partitioned_entity_ids = true)
        c1 = ZoneConfig(id = 1, arrival = PoissonArrival(1.0), service_dist = exponential_service(2.0), routing = FixedRoute(2), downstream = [2])
        c2 = ZoneConfig(id = 2, service_dist = exponential_service(2.0), routing = ExitSystem())
        configs = Dict{Int, ZoneConfig}(1 => c1, 2 => c2)
        build_world!(world, c1, c2)

        # Default no-op on_detector_trip! returns empty overrides dict
        @test isempty(on_detector_trip!(ser, world, Set([1]), 5.0))

        if Threads.nthreads() >= 1
            pdes = ConservativePDESEngine(world, configs, [[1], [2]]; initial_fel = fel, n_workers = 1, seed = 1)
            @test wants_detector_hazard_zones(pdes) == false
            @test isempty(on_detector_trip!(pdes, world, Set([1]), 5.0))
        end
    end

    @testset "2. Unified enqueue_control_bindings! Dispatch Helper" begin
        world = SimWorld(seed = 42, use_zone_rngs = true, use_partitioned_entity_ids = true)
        c1 = ZoneConfig(id = 1, arrival = PoissonArrival(1.0), service_dist = exponential_service(2.0), routing = ExitSystem())
        build_world!(world, c1)

        bindings = ActuatorBinding[
            ActuatorBinding(:ctrl_bms, :SmokeVent_FanExhaust, :start_fan; float_arg = 10.5),
            ActuatorBinding(:ctrl_bms, :Exit_Door_1, :open_door; float_arg = 1.0),
        ]
        enqueue_control_bindings!(world, bindings, 15.30; zone_id = 1)

        @test length(world.fluid_commands) == 2
        cmd_fan = world.fluid_commands[1]
        @test cmd_fan.op == SimCore.OP_SET_VENT_FLOW
        @test cmd_fan.target_sym == :SmokeVent_FanExhaust
        @test cmd_fan.float_arg ≈ 10.5
        @test cmd_fan.time ≈ 15.30

        cmd_door = world.fluid_commands[2]
        @test cmd_door.op == SimCore.OP_OPEN_VENT
        @test cmd_door.target_sym == :Exit_Door_1
        @test cmd_door.time ≈ 15.30
    end

    @testset "3. ERS HybridSyncBuffers Check & Detector Hazard Trait" begin
        if !SimDES.ERS.ers_available() || get(ENV, "HERMES_SKIP_ERS", "") == "1"
            @info "Skipping ERS-specific Phase 3B SimDES tests (libers-engine.so unavailable or HERMES_SKIP_ERS=1)"
        else
            SimDES.ERS.initialize!()
            world = SimWorld(seed = 7, use_zone_rngs = true, use_partitioned_entity_ids = true)
            c1 = ZoneConfig(id = 1, arrival = PoissonArrival(2.0), service_dist = exponential_service(4.0), routing = FixedRoute(2), downstream = [2, 3])
            c2 = ZoneConfig(id = 2, service_dist = exponential_service(4.0), routing = ExitSystem())
            c3 = ZoneConfig(id = 3, service_dist = exponential_service(4.0), routing = ExitSystem())
            configs = Dict{Int, ZoneConfig}(1 => c1, 2 => c2, 3 => c3)
            build_world!(world, c1, c2, c3)
            set_wire_delay!(world, 1, 2, 0.25)
            set_wire_delay!(world, 1, 3, 0.25)

            eng = ErsDESEngine(world, configs, [[1], [2, 3]]; seed = 7, max_workers = 1)
            try
                @test wants_detector_hazard_zones(eng) == true

                # Empty HybridSyncBuffers must NOT error (previously threw on missing field des_to_abm)
                empty_sync = HybridSyncBuffers(4)
                step_des_engine_until!(eng, world, configs, 0.25; sync_bufs = empty_sync)

                # Non-empty pending_departures must raise clear ERS unsupported validation error
                bad_dep = HybridSyncBuffers(4)
                push!(bad_dep.pending_departures, Int32(1))
                @test_throws ArgumentError step_des_engine_until!(eng, world, configs, 0.5; sync_bufs = bad_dep)

                # Non-empty d_zone_entry_flag must raise clear ERS unsupported validation error
                bad_entry = HybridSyncBuffers(4)
                bad_entry.d_zone_entry_flag[1] = true
                @test_throws ArgumentError step_des_engine_until!(eng, world, configs, 0.5; sync_bufs = bad_entry)

                # Detector trip trait triggers bypass attributes cleanly
                on_detector_trip!(eng, world, Set([2]), 3.5)
                @test get_zone_attribute(world, 0, "_ers_detector_tripped", false) == true
                @test Float64(get_zone_attribute(world, 0, "_ers_trip_time", 0.0)) ≈ 3.5
            finally
                close(eng)
            end
        end
    end

end
