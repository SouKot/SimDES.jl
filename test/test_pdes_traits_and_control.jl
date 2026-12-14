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

end
