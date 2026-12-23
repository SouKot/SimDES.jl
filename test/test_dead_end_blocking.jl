using SimDES
using SimCore
using Test
using Random

@testset "Dead-End BlockAtOutlet Physical Blocking (No Silent Exits)" begin
    @testset "Conveyor modes (:free_flow, :accumulating, :indexing) hold items at outlet" begin
        for cmode in (:free_flow, :accumulating, :indexing)
            rng = MersenneTwister(401)
            world = SimWorld()
            fel = FutureEventList()
            cfg = ZoneConfig(
                id = 1,
                num_servers = 4,
                capacity = 4,
                service_dist = deterministic_service(2.0),
                routing = BlockAtOutlet(),
                conveyor_mode = cmode,
                conveyor_pitch = 0.5,
                conveyor_gap = 0.25,
                conveyor_index_interval = 0.5,
                path_length = 4.0,
                nominal_speed = 1.0,
                is_conveyor = true,
            )
            configs = Dict(1 => cfg)
            build_world!(world, cfg)
            schedule!(fel, EntityArrival(UInt64(1), 1, 0.0), 0.0)
            schedule!(fel, EntityArrival(UInt64(2), 1, 1.0), 1.0)
            eng = SerialDESEngine(fel)
            step_des_engine_until!(eng, world, configs, 12.0; rng=rng)

            @test world.stats.total_departures == 0
            @test haskey(world.entity_kinematics, UInt64(1))
            k1 = world.entity_kinematics[UInt64(1)]
            @test isapprox(SimCore.kinematics_distance(k1, 12.0), 4.0; atol=1e-6)
            @test k1.current_speed == 0.0
            @test world.zone_states[1].busy_servers >= 1
        end
    end

    @testset "Standalone Server & Queue park items at outlet rather than vanishing" begin
        rng = MersenneTwister(402)
        world = SimWorld()
        fel = FutureEventList()
        cfg_srv = ZoneConfig(
            id = 1,
            num_servers = 1,
            capacity = 5,
            service_dist = deterministic_service(0.5),
            routing = BlockAtOutlet(),
        )
        configs = Dict(1 => cfg_srv)
        build_world!(world, cfg_srv)
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0), 0.0)
        schedule!(fel, EntityArrival(UInt64(2), 1, 0.2), 0.2)
        schedule!(fel, EntityArrival(UInt64(3), 1, 0.4), 0.4)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 5.0; rng=rng)

        @test world.stats.total_departures == 0
        @test UInt64(1) in world.zone_states[1].parked
        @test world.zone_states[1].queue_length == 2
        @test world.total_parked_count == 1
    end
end
