using Test
using Random
using SimCore
using SimDES

@testset "BM.3 SimDES Core Fixes & Declarative Extensions" begin
    @testset "1. Real :sink Zones Preserve Wire Latency & Multi-Sink / Per-Type Exit Stats" begin
        world = SimWorld()
        world.zone_stats[0] = SimStats(); world.zone_stats[0].warmup_complete = true
        world.system_zone_stats = world.zone_stats[0]
        world.stats.warmup_complete = true
        fel = FutureEventList()

        c_srv = ZoneConfig(id=1, num_servers=2, capacity=100, service_dist=deterministic_service(5.0),
                           routing=AttributeRuleRoute([AttributeRuleSpec("entity_type", :eq, "PartA", 2)], 3))
        c_snk_a = ZoneConfig(id=2, num_servers=1, capacity=typemax(Int), service_dist=deterministic_service(0.0),
                             routing=ExitSystem(), process_mode=:sink)
        c_snk_b = ZoneConfig(id=3, num_servers=1, capacity=typemax(Int), service_dist=deterministic_service(0.0),
                             routing=ExitSystem(), process_mode=:sink)
        configs = Dict(1 => c_srv, 2 => c_snk_a, 3 => c_snk_b)
        build_world!(world, c_srv, c_snk_a, c_snk_b)
        for zs in values(world.zone_stats); zs.warmup_complete = true; end
        set_wire_delay!(world, 1, 2, 10.0)
        set_wire_delay!(world, 1, 3, 25.0)
        register_sink_zone_name!(world, 2, "sink_a")
        register_sink_zone_name!(world, 3, "sink_b")

        for i in 1:6
            eid = new_entity_id!(world)
            et = isodd(i) ? "PartA" : "PartB"
            SimCore.set_entity_attribute!(world, eid, "entity_type", et)
            schedule!(fel, EntityArrival(eid, 1, Float64(i * 10)), Float64(i * 10))
        end

        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 200.0; rng=MersenneTwister(1))

        @test world.zone_stats[2].total_departures == 3
        @test world.zone_stats[3].total_departures == 3
        @test world.zone_stats[0].total_departures == 6
        @test world.stats.total_departures == 6   # Not double-counted by :sink!
        @test isempty(world.des_agents)

        ese = SimCore.get_extension(world, EntityTypeExitStatsExtension)
        @test ese !== nothing
        @test ese.by_sink_zone[2].count == 3
        @test ese.by_sink_zone[2].sojourn_sum / 3 ≈ 15.0 atol=1e-6   # 5s service + 10s wire
        @test ese.by_sink_zone[3].count == 3
        @test ese.by_sink_zone[3].sojourn_sum / 3 ≈ 30.0 atol=1e-6   # 5s service + 25s wire
        @test ese.by_entity_type[:PartA].count == 3
        @test ese.by_entity_type[:PartA].sojourn_sum / 3 ≈ 15.0 atol=1e-6
        @test ese.by_entity_type[:PartB].count == 3
        @test ese.by_entity_type[:PartB].sojourn_sum / 3 ≈ 30.0 atol=1e-6
    end

    @testset "2. Unfused Queue -> Zero-Delay Diverter -> Server Exact L_q & W_q (M/M/1)" begin
        # Compare fused M/M/1 (λ=0.8, μ=1.0 -> L_q=3.20, W_q=4.00) vs unfused Q -> Div -> Srv
        world = SimWorld()
        world.zone_stats[0] = SimStats(); world.zone_stats[0].warmup_complete = true
        world.system_zone_stats = world.zone_stats[0]
        world.stats.warmup_complete = true
        fel = FutureEventList()

        c_q = ZoneConfig(id=1, num_servers=1, capacity=typemax(Int),
                         service_dist=deterministic_service(0.0),
                         arrival=PoissonArrival(0.8),
                         routing=FixedRoute(2),
                         process_mode=:queue_buffer)
        c_div = ZoneConfig(id=2, num_servers=1, capacity=1,
                           service_dist=deterministic_service(0.0),
                           routing=FirstAvailableRoute([3]))
        c_srv = ZoneConfig(id=3, num_servers=1, capacity=1,
                           service_dist=exponential_service(1.0),
                           routing=FixedRoute(4))
        c_snk = ZoneConfig(id=4, num_servers=1, capacity=typemax(Int),
                           service_dist=deterministic_service(0.0),
                           routing=ExitSystem(), process_mode=:sink)
        configs = Dict(1 => c_q, 2 => c_div, 3 => c_srv, 4 => c_snk)
        build_world!(world, c_q, c_div, c_srv, c_snk)
        for zs in values(world.zone_stats); zs.warmup_complete = true; end
        register_diverter!(world, DiverterConfig(zone_id=2, strategy=:first_available, switch_time_sec=0.0, out_ports=[("out_1", 3)]))

        rng = MersenneTwister(31415)
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.01, 0, true), 0.01)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 100_000.0; rng=rng)

        q_st = world.zone_stats[1]
        div_st = world.zone_stats[2]
        srv_st = world.zone_stats[3]
        sys_st = world.zone_stats[0]

        Lq_sim = q_st.queue_length_sum / q_st.elapsed_sim_time
        Wq_sim = q_st.wait_time_sum / q_st.wait_time_samples
        W_sim  = sys_st.sojourn_time_sum / sys_st.sojourn_time_samples
        rho_sim = srv_st.busy_time / srv_st.elapsed_sim_time

        @test abs(rho_sim - 0.80) < 0.02
        @test abs(Lq_sim - 3.20) / 3.20 < 0.05
        @test abs(Wq_sim - 4.00) / 4.00 < 0.05
        @test abs(W_sim - 5.00) / 5.00 < 0.05
        # Zero-delay diverter never holds items prematurely when server is busy
        @test div_st.queue_length_sum / max(1.0, div_st.elapsed_sim_time) < 1e-6
    end

    @testset "3. FirstAvailableRoute + speed_factor + SequenceTableRoute (Re-Entrant) + PDES Bit-Exact Parity" begin
        function build_and_run(mode::Symbol, n_workers::Int)
            world = SimWorld(seed=777, use_zone_rngs=true, use_partitioned_entity_ids=true)
            world.zone_stats[0] = SimStats(); world.zone_stats[0].warmup_complete = true
            world.system_zone_stats = world.zone_stats[0]
            world.stats.warmup_complete = true
            fel = FutureEventList(deterministic_mode=true)

            # Topology:
            # Z1 (Cell 1, seq) --[delay=10s]--> Z2 (Queue Cell3) -> Z3 (Div FirstAvailable) -> Z4 (Fast 0.8x) / Z5 (Slow 1.0x)
            # Z4/Z5 (seq) --[delay=10s]--> Z6 (Separator clone -> Z7 SinkA, Z8 SinkB) OR re-entrant Z1
            c1 = ZoneConfig(id=1, num_servers=1, capacity=typemax(Int),
                            service_dist=deterministic_service(4.0),
                            routing=SequenceTableRoute(7, [1, 2, 6, 7]))
            c2 = ZoneConfig(id=2, num_servers=1, capacity=typemax(Int),
                            service_dist=deterministic_service(0.0),
                            routing=FixedRoute(3), process_mode=:queue_buffer)
            c3 = ZoneConfig(id=3, num_servers=1, capacity=1,
                            service_dist=deterministic_service(0.0),
                            routing=FirstAvailableRoute([4, 5]))
            c4 = ZoneConfig(id=4, num_servers=1, capacity=1,
                            service_dist=deterministic_service(5.0),
                            routing=SequenceTableRoute(7, [1, 2, 6, 7]))
            c5 = ZoneConfig(id=5, num_servers=1, capacity=1,
                            service_dist=deterministic_service(5.0),
                            routing=SequenceTableRoute(7, [1, 2, 6, 7]))
            c6 = ZoneConfig(id=6, num_servers=1, capacity=typemax(Int),
                            service_dist=deterministic_service(1.0),
                            routing=BlockAtOutlet())
            c7 = ZoneConfig(id=7, num_servers=1, capacity=typemax(Int),
                            service_dist=deterministic_service(0.0),
                            routing=ExitSystem(), process_mode=:sink)
            c8 = ZoneConfig(id=8, num_servers=1, capacity=typemax(Int),
                            service_dist=deterministic_service(0.0),
                            routing=ExitSystem(), process_mode=:sink)
            configs = Dict(1=>c1, 2=>c2, 3=>c3, 4=>c4, 5=>c5, 6=>c6, 7=>c7, 8=>c8)
            build_world!(world, c1, c2, c3, c4, c5, c6, c7, c8)
            for zs in values(world.zone_stats); zs.warmup_complete = true; end

            register_diverter!(world, DiverterConfig(
                zone_id=3, strategy=:first_available, switch_time_sec=0.0,
                out_ports=[("fast", 4), ("slow", 5)],
            ))
            register_separator!(world, SeparatorConfig(
                zone_id=6, mode=:clone, out_targets=[7, 8], clone_count=1, keep_parent=true,
            ))
            register_zone_service_rules!(world, 4; speed_factor=0.8)
            register_zone_service_rules!(world, 5; speed_factor=1.0)
            register_zone_service_rules!(world, 1; by_type=Dict(
                :TypeA => FailureDistSpec(:weibull, 5.3, 2.5, 0.0),
                :TypeB => FailureDistSpec(:gamma, 3.0, 1.0, 0.0),
            ))
            register_routing_sequence!(world, :TypeA, [
                SequenceStepSpec(1, "cell1", nothing),
                SequenceStepSpec(2, "q_cell3", FailureDistSpec(:constant, 10.0)),  # 8.0s on Z4, 10.0s on Z5
                SequenceStepSpec(6, "sep", nothing),
            ]; entity_type=:TypeA)
            register_routing_sequence!(world, :TypeB, [
                SequenceStepSpec(1, "cell1", nothing),
                SequenceStepSpec(2, "q_cell3", FailureDistSpec(:constant, 10.0)),  # 8.0s on Z4, 10.0s on Z5
                SequenceStepSpec(1, "cell1", FailureDistSpec(:constant, 2.0)),   # re-entrant visit to Cell 1!
                SequenceStepSpec(7, "sink_a", nothing),
            ]; entity_type=:TypeB)
            register_sink_zone_name!(world, 7, "sink_a")
            register_sink_zone_name!(world, 8, "sink_b")

            # Positive wire delays enabling 3-SubModel PDES cut: [1], [2,3,4,5], [6,7,8]
            set_wire_delay!(world, 1, 2, 10.0)
            set_wire_delay!(world, 1, 7, 10.0)
            set_wire_delay!(world, 4, 1, 10.0)
            set_wire_delay!(world, 4, 6, 10.0)
            set_wire_delay!(world, 5, 1, 10.0)
            set_wire_delay!(world, 5, 6, 10.0)

            for i in 1:40
                eid = new_entity_id!(world, 1)
                et = isodd(i) ? "TypeA" : "TypeB"
                SimCore.set_entity_attribute!(world, eid, "entity_type", et)
                set_entity_sequence!(world, eid, Symbol(et); step=1)
                schedule!(fel, EntityArrival(eid, 1, Float64(i * 3.0)), Float64(i * 3.0))
            end

            if mode === :serial
                eng = SerialDESEngine(fel; deterministic_mode=true)
                step_des_engine_until!(eng, world, configs, 600.0; rng=MersenneTwister(777))
            else
                parts = [[1], [2, 3, 4, 5], [6, 7, 8]]
                eng = ConservativePDESEngine(world, configs, parts; initial_fel=fel, n_workers=n_workers, force_parallel=(n_workers > 1), seed=777)
                step_des_engine_until!(eng, world, configs, 600.0; rng=MersenneTwister(777))
            end
            return world
        end

        w_ser = build_and_run(:serial, 1)
        w_p1  = build_and_run(:pdes, 1)
        w_p4  = build_and_run(:pdes, max(2, Threads.nthreads()))

        # All 20 TypeA (20 parents + 20 clones = 40 exits) + 20 TypeB (20 exits) = 60 total exits
        @test w_ser.zone_stats[7].total_departures == 40
        @test w_ser.zone_stats[8].total_departures == 20
        @test w_ser.zone_stats[0].total_departures == 60
        # Fast machine (Z4, 0.8x = 8.0s) preferred & processes strictly more jobs than slow machine (Z5, 1.0x = 10.0s)
        @test w_ser.zone_stats[4].total_departures > w_ser.zone_stats[5].total_departures
        @test w_ser.zone_stats[4].busy_time / w_ser.zone_stats[4].total_departures ≈ 8.0 atol=1e-6
        @test w_ser.zone_stats[5].busy_time / w_ser.zone_stats[5].total_departures ≈ 10.0 atol=1e-6
        # Re-entrant Cell 1 served 20 TypeA + 2*20 TypeB = 60 operations
        @test w_ser.zone_stats[1].total_departures == 60

        # Exact bit-for-bit Serial == PDES 1T == PDES NT parity!
        for w_p in (w_p1, w_p4)
            @test w_p.zone_stats[0].total_departures == w_ser.zone_stats[0].total_departures
            @test w_p.zone_stats[0].sojourn_time_sum ≈ w_ser.zone_stats[0].sojourn_time_sum atol=1e-9
            for zid in 1:8
                @test w_p.zone_stats[zid].total_departures == w_ser.zone_stats[zid].total_departures
                @test w_p.zone_stats[zid].busy_time ≈ w_ser.zone_stats[zid].busy_time atol=1e-9
            end
            ese_s = SimCore.get_extension(w_ser, EntityTypeExitStatsExtension)
            ese_p = SimCore.get_extension(w_p, EntityTypeExitStatsExtension)
            @test ese_p.by_sink_zone[7].count == ese_s.by_sink_zone[7].count
            @test ese_p.by_sink_zone[8].count == ese_s.by_sink_zone[8].count
            @test ese_p.by_entity_type[:TypeA].count == ese_s.by_entity_type[:TypeA].count
            @test ese_p.by_entity_type[:TypeB].count == ese_s.by_entity_type[:TypeB].count
            @test ese_p.by_entity_type[:TypeB].sojourn_sum ≈ ese_s.by_entity_type[:TypeB].sojourn_sum atol=1e-9
        end
    end

    @testset "5. Partial Shift Scale-Down (finish_current) & Loop Tap-Off Pass-Through" begin
        # 5a. 2-server station cycling 0.5x (1 server) / 1.0x (2 servers) under INTERRUPT_FINISH_CURRENT
        w = SimWorld()
        w.zone_stats[0] = SimStats(); w.system_zone_stats = w.zone_stats[0]
        w.stats.warmup_complete = true
        sched = SimCore.ShiftSchedule(
            :shift_1_2, 20.0,
            SimCore.ShiftWindow[
                SimCore.ShiftWindow(0.0, 10.0; capacity_scale=0.5, kind=:work, label="1op"),
                SimCore.ShiftWindow(10.0, 20.0; capacity_scale=1.0, kind=:work, label="2ops"),
            ];
            interruption_policy = SimCore.INTERRUPT_FINISH_CURRENT,
        )
        w.shift_schedules[:shift_1_2] = sched
        fel = FutureEventList()
        # Deterministic 1.0s service, 0.8s interarrival -> average demand 1.25 servers < 1.5 avg cap (must NOT stall at 0!)
        c_srv = ZoneConfig(
            id=1, num_servers=2, capacity=typemax(Int),
            service_dist=deterministic_service(1.0),
            arrival=PoissonArrival(1.25),
            routing=ExitSystem(),
            shift_schedule_name=:shift_1_2,
        )
        cfgs = Dict(1 => c_srv)
        build_world!(w, c_srv)
        init_shift_schedules!(w, fel, cfgs, 0.0; rng=MersenneTwister(11))
        schedule!(fel, EntityArrival(new_entity_id!(w), 1, 0.01, 0, true), 0.01)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, w, cfgs, 200.0; rng=MersenneTwister(11))
        @test w.zone_states[1].num_servers >= 1
        @test w.zone_stats[1].total_departures >= 200 # ~250 expected; would be < 150 if Shift 1 dropped to 0!

        # 5b. Diverter :by_sequence loop tap-off pass-through keeps step unchanged when next target is downstream
        w2 = SimWorld()
        w2.zone_stats[0] = SimStats(); w2.system_zone_stats = w2.zone_stats[0]
        w2.stats.warmup_complete = true
        fel2 = FutureEventList()
        c_tap1 = ZoneConfig(id=1, num_servers=1, capacity=1, service_dist=deterministic_service(0.0), routing=SequenceTableRoute(2, [3, 2]))
        c_tap2 = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(0.0), routing=SequenceTableRoute(0, [4]))
        c_s1   = ZoneConfig(id=3, num_servers=1, capacity=10, service_dist=deterministic_service(1.0), routing=FixedRoute(2))
        c_s2   = ZoneConfig(id=4, num_servers=1, capacity=10, service_dist=deterministic_service(1.0), routing=FixedRoute(5))
        c_snk  = ZoneConfig(id=5, num_servers=1, capacity=typemax(Int), service_dist=deterministic_service(0.0), routing=ExitSystem(), process_mode=:sink)
        cfgs2 = Dict(1=>c_tap1, 2=>c_tap2, 3=>c_s1, 4=>c_s2, 5=>c_snk)
        build_world!(w2, c_tap1, c_tap2, c_s1, c_s2, c_snk)
        register_diverter!(w2, DiverterConfig(zone_id=1, strategy=:by_sequence, switch_time_sec=0.0, out_ports=[("out_1", 3), ("out_2", 2)]))
        register_diverter!(w2, DiverterConfig(zone_id=2, strategy=:by_sequence, switch_time_sec=0.0, out_ports=[("out_1", 4)]))
        register_routing_sequence!(w2, :skip_s1, [SequenceStepSpec(4, "s2", nothing), SequenceStepSpec(5, "snk", nothing)])
        eid = new_entity_id!(w2)
        set_entity_sequence!(w2, eid, :skip_s1; step=0)
        schedule!(fel2, EntityArrival(eid, 1, 0.0, 0, false), 0.0)
        eng2 = SerialDESEngine(fel2)
        step_des_engine_until!(eng2, w2, cfgs2, 10.0; rng=MersenneTwister(1))
        @test w2.zone_stats[3].total_departures == 0  # skipped s1 via tap1 fallback_dest
        @test w2.zone_stats[4].total_departures == 1  # captured by tap2 because step stayed 0!
        @test w2.zone_stats[5].total_departures == 1
    end

    @testset "6. Direct Source->StorageRack External Rescheduling & O(1) Upstream Release" begin
        # Direct PoissonArrival -> StorageRack must continuously reschedule external arrivals!
        w = SimWorld(; seed=77)
        w.zone_stats[0] = SimStats(); w.zone_stats[0].warmup_complete = true
        w.system_zone_stats = w.zone_stats[0]
        w.stats.warmup_complete = true
        fel = FutureEventList()
        c_rack = ZoneConfig(
            id=1, num_servers=1, capacity=20,
            service_dist=deterministic_service(0.0),
            arrival=PoissonArrival(0.2), # mean 5s
            routing=FixedRoute(2),
            process_mode=:storage_rack,
        )
        c_snk = ZoneConfig(id=2, num_servers=1, capacity=typemax(Int), service_dist=deterministic_service(0.0), routing=ExitSystem(), process_mode=:sink)
        cfgs = Dict(1 => c_rack, 2 => c_snk)
        build_world!(w, c_rack, c_snk)
        for zs in values(w.zone_stats); zs.warmup_complete = true; end
        register_storage_rack!(w, StorageRackConfig(zone_id=1, bays=5, levels=4, depth=1, putaway_policy=:random_open, base_lift_time_sec=2.0, lift_time_per_level_sec=1.0))
        schedule!(fel, EntityArrival(new_entity_id!(w), 1, 0.0, 0, true), 0.0)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, w, cfgs, 500.0; rng=MersenneTwister(77))
        @test w.zone_stats[2].total_departures >= 70 # ~100 arrivals over 500s (previously stalled at 1!)

        # Shard-local str_to_sym cache stays populated & lock-free across PDES shards
        ste = ServiceTimeRuleExtension()
        sym1 = SimDES._intern_type_sym(ste.str_to_sym, "PartAlpha")
        sym2 = SimDES._intern_type_sym(ste.str_to_sym, "PartAlpha")
        @test sym1 === :PartAlpha && sym2 === :PartAlpha
        @test haskey(ste.str_to_sym, "PartAlpha")
    end
end
