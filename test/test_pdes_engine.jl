using Test
using Random
using Distributions: Exponential
using SimCore
using SimDES

@testset "Phase 2: Conservative PDES Core (SubModel, Promise, SyncEvent, Engine Equivalence)" begin

    @testset "SubModelDependencyGraph & Promise Horizon Invariants" begin
        g = SubModelDependencyGraph(3; strict_check = true)
        e12 = add_submodel_dependency!(g, 1, 2, 0.25)
        e23 = add_submodel_dependency!(g, 2, 3, 0.50)

        @test e12.min_delay_ps == to_picoseconds(0.25)
        @test e23.min_delay_ps == to_picoseconds(0.50)

        # SubModel 1 has no incoming dependencies -> safe horizon equals ceiling_ps
        ceiling_ps = to_picoseconds(10.0)
        @test safe_horizon_ps(g, 1, ceiling_ps) == ceiling_ps

        # Advance SubModel 1 local next event to t = 1.0s
        update_outgoing_promises!(g, 1, to_picoseconds(1.0))
        @test e12.promised_ps[] == to_picoseconds(1.25)

        # Safe horizon for SubModel 2 is strictly earlier than 1.25s -> 1.25s - 1ps
        @test safe_horizon_ps(g, 2, ceiling_ps) == to_picoseconds(1.25) - 1

        # Promise regression check (strict_check = true)
        @test_throws AssertionError set_promise_ps!(g, e12, to_picoseconds(1.10))
    end

    @testset "LockFreeMPSCQueue & Two-Phase CrossSubModelSyncEvent" begin
        w_src = SimWorld(seed = 101, use_zone_rngs = true, use_partitioned_entity_ids = true)
        w_dst = SimWorld(seed = 101, use_zone_rngs = true, use_partitioned_entity_ids = true)

        uid = new_entity_id!(w_src, 1)
        w_src.des_agents[uid] = DESAgent(0.5, 1, 2, 1.5)
        w_src.entry_times[uid] = 0.5
        SimCore.set_entity_attribute!(w_src, uid, "batch_code", "B-42")

        ev = EntityArrival(uid, 2, 2.0, 0, false)
        key = EventKey(to_picoseconds(2.0), default_event_priority_eps(ev), Int32(1), UInt64(1))

        # Phase 1: on_sender_side! extracts entity state from sender shard
        sync_ev = on_sender_side!(w_src, 1, 2, key, ev, 2.0)
        @test !haskey(w_src.des_agents, uid)
        @test !haskey(w_src.entry_times, uid)
        @test sync_ev.des_agent !== nothing
        @test sync_ev.entry_time == 0.5
        @test sync_ev.attributes !== nothing && sync_ev.attributes["batch_code"] == "B-42"

        # Push through LockFreeMPSCQueue and drain on target side
        q = LockFreeMPSCQueue()
        push_sync_event!(q, sync_ev)
        fel_dst = FutureEventList(deterministic_mode = true)
        n_drained = drain_sync_events!(q, w_dst, fel_dst)

        @test n_drained == 1
        @test haskey(w_dst.des_agents, uid)
        @test w_dst.entry_times[uid] == 0.5
        @test SimCore.get_entity_attribute(w_dst, uid, "batch_code", "") == "B-42"
        @test peek_key(fel_dst) == key
    end

    @testset "Layer 2 Equivalence: SerialDESEngine vs ConservativePDESEngine(K=1)" begin
        function run_single_partition_comparison(use_pdes::Bool)
            world = SimWorld(seed = 2026, use_zone_rngs = true, use_partitioned_entity_ids = true)
            cfg1 = ZoneConfig(id=1, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(4.0), routing=FixedRoute(2), arrival_rate=3.0)
            cfg2 = ZoneConfig(id=2, num_servers=2, capacity=typemax(Int),
                              service_dist=erlang_service(3, 5.0), routing=ExitSystem(), arrival_rate=0.0)
            configs = Dict{Int, ZoneConfig}(1 => cfg1, 2 => cfg2)
            build_world!(world, cfg1, cfg2)
            world.stats.warmup_complete = true
            for z in 1:2
                world.zone_stats[z].warmup_complete = true
            end

            fel = FutureEventList(deterministic_mode = true)
            z1_rng = get_zone_rng(world, 1)
            t_first = rand(z1_rng, Exponential(1.0 / 3.0))
            schedule!(fel, EntityArrival(new_entity_id!(world, 1), 1, t_first), t_first)

            engine = if use_pdes
                ConservativePDESEngine(world, configs, [[1, 2]]; initial_fel = fel, n_workers = 1)
            else
                SerialDESEngine(fel; deterministic_mode = true)
            end
            for step in 1:100
                step_des_engine_until!(engine, world, configs, step * 0.5)
            end
            return world, engine.total_events
        end

        w_ser, ev_ser = run_single_partition_comparison(false)
        w_pdes, ev_pdes = run_single_partition_comparison(true)

        @test ev_ser == ev_pdes
        @test ev_ser > 100
        @test w_ser.stats.total_arrivals == w_pdes.stats.total_arrivals
        @test w_ser.stats.total_departures == w_pdes.stats.total_departures
        @test w_ser.stats.wait_time_sum == w_pdes.stats.wait_time_sum
        @test w_ser.stats.sojourn_time_sum == w_pdes.stats.sojourn_time_sum
        for z in 1:2
            @test w_ser.zone_stats[z].total_arrivals == w_pdes.zone_stats[z].total_arrivals
            @test w_ser.zone_stats[z].total_departures == w_pdes.zone_stats[z].total_departures
            @test w_ser.zone_stats[z].wait_time_sum == w_pdes.zone_stats[z].wait_time_sum
            @test w_ser.zone_stats[z].sojourn_time_sum == w_pdes.zone_stats[z].sojourn_time_sum
        end
    end

    @testset "Layer 3 Equivalence: 4-SubModel Tandem Network (Serial == PDES 1T == PDES 4T)" begin
        function run_tandem_4sm(mode::Symbol)
            world = SimWorld(seed = 77777, use_zone_rngs = true, use_partitioned_entity_ids = true)
            cfg1 = ZoneConfig(id=1, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(5.0), routing=FixedRoute(2), arrival_rate=3.5)
            cfg2 = ZoneConfig(id=2, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(5.0), routing=FixedRoute(3), arrival_rate=0.0)
            cfg3 = ZoneConfig(id=3, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(5.0), routing=FixedRoute(4), arrival_rate=0.0)
            cfg4 = ZoneConfig(id=4, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(5.0), routing=ExitSystem(), arrival_rate=0.0)
            configs = Dict{Int, ZoneConfig}(1 => cfg1, 2 => cfg2, 3 => cfg3, 4 => cfg4)
            build_world!(world, cfg1, cfg2, cfg3, cfg4)
            world.stats.warmup_complete = true
            for z in 1:4
                world.zone_stats[z].warmup_complete = true
            end

            # Configure physical transport wire delays (0.2s between consecutive stations)
            set_wire_delay!(world, 1, 2, 0.20)
            set_wire_delay!(world, 2, 3, 0.20)
            set_wire_delay!(world, 3, 4, 0.20)

            fel = FutureEventList(deterministic_mode = true)
            z1_rng = get_zone_rng(world, 1)
            t_first = rand(z1_rng, Exponential(1.0 / 3.5))
            schedule!(fel, EntityArrival(new_entity_id!(world, 1), 1, t_first), t_first)

            engine = if mode == :serial
                SerialDESEngine(fel; deterministic_mode = true)
            elseif mode == :pdes_1t
                ConservativePDESEngine(
                    world, configs, [[1], [2], [3], [4]];
                    initial_fel = fel, n_workers = 1, force_parallel = false,
                )
            else
                ConservativePDESEngine(
                    world, configs, [[1], [2], [3], [4]];
                    initial_fel = fel, n_workers = 4, force_parallel = true,
                )
            end

            for step in 1:60
                step_des_engine_until!(engine, world, configs, step * 1.0)
            end
            return world, engine.total_events
        end

        w_ser, ev_ser = run_tandem_4sm(:serial)
        w_p1, ev_p1   = run_tandem_4sm(:pdes_1t)
        w_p4, ev_p4   = run_tandem_4sm(:pdes_4t)

        @test ev_ser == ev_p1 == ev_p4
        @test ev_ser > 400
        @test w_ser.stats.total_arrivals == w_p1.stats.total_arrivals == w_p4.stats.total_arrivals
        @test w_ser.stats.total_departures == w_p1.stats.total_departures == w_p4.stats.total_departures

        for z in 1:4
            @test w_ser.zone_stats[z].total_arrivals == w_p1.zone_stats[z].total_arrivals == w_p4.zone_stats[z].total_arrivals
            @test w_ser.zone_stats[z].total_departures == w_p1.zone_stats[z].total_departures == w_p4.zone_stats[z].total_departures
            @test w_ser.zone_stats[z].wait_time_sum == w_p1.zone_stats[z].wait_time_sum == w_p4.zone_stats[z].wait_time_sum
            @test w_ser.zone_stats[z].sojourn_time_sum == w_p1.zone_stats[z].sojourn_time_sum == w_p4.zone_stats[z].sojourn_time_sum
        end
    end

    @testset "Layer 3 Equivalence: 4-SubModel Jackson Feedback Network (Serial == PDES 1T == PDES 4T)" begin
        function run_jackson_4sm(mode::Symbol)
            world = SimWorld(seed = 99991, use_zone_rngs = true, use_partitioned_entity_ids = true)
            cfg1 = ZoneConfig(id=1, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(6.0),
                              routing=ProbRoute([(2, 0.6), (3, 0.4)]), arrival_rate=4.0)
            cfg2 = ZoneConfig(id=2, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(5.0),
                              routing=ProbRoute([(4, 0.8), (1, 0.2)]), arrival_rate=0.0)
            cfg3 = ZoneConfig(id=3, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(5.0),
                              routing=FixedRoute(4), arrival_rate=0.0)
            cfg4 = ZoneConfig(id=4, num_servers=2, capacity=typemax(Int),
                              service_dist=exponential_service(7.0),
                              routing=ProbRoute([(nothing, 0.85), (2, 0.15)]), arrival_rate=0.0)
            configs = Dict{Int, ZoneConfig}(1 => cfg1, 2 => cfg2, 3 => cfg3, 4 => cfg4)
            build_world!(world, cfg1, cfg2, cfg3, cfg4)
            world.stats.warmup_complete = true
            for z in 1:4
                world.zone_stats[z].warmup_complete = true
            end

            # Every cross-zone link has positive physical transport delay >= 0.15s
            set_wire_delay!(world, 1, 2, 0.15)
            set_wire_delay!(world, 1, 3, 0.20)
            set_wire_delay!(world, 2, 4, 0.15)
            set_wire_delay!(world, 2, 1, 0.25)
            set_wire_delay!(world, 3, 4, 0.15)
            set_wire_delay!(world, 4, 2, 0.20)

            fel = FutureEventList(deterministic_mode = true)
            z1_rng = get_zone_rng(world, 1)
            t_first = rand(z1_rng, Exponential(1.0 / 4.0))
            schedule!(fel, EntityArrival(new_entity_id!(world, 1), 1, t_first), t_first)

            engine = if mode == :serial
                SerialDESEngine(fel; deterministic_mode = true)
            elseif mode == :pdes_1t
                ConservativePDESEngine(
                    world, configs, [[1], [2], [3], [4]];
                    initial_fel = fel, n_workers = 1, force_parallel = false,
                )
            else
                ConservativePDESEngine(
                    world, configs, [[1], [2], [3], [4]];
                    initial_fel = fel, n_workers = 4, force_parallel = true,
                )
            end

            for step in 1:50
                step_des_engine_until!(engine, world, configs, step * 1.0)
            end
            return world, engine.total_events
        end

        w_ser, ev_ser = run_jackson_4sm(:serial)
        w_p1, ev_p1   = run_jackson_4sm(:pdes_1t)
        w_p4, ev_p4   = run_jackson_4sm(:pdes_4t)

        @test ev_ser == ev_p1 == ev_p4
        @test ev_ser > 300
        @test w_ser.stats.total_arrivals == w_p1.stats.total_arrivals == w_p4.stats.total_arrivals
        @test w_ser.stats.total_departures == w_p1.stats.total_departures == w_p4.stats.total_departures

        for z in 1:4
            @test w_ser.zone_stats[z].total_arrivals == w_p1.zone_stats[z].total_arrivals == w_p4.zone_stats[z].total_arrivals
            @test w_ser.zone_stats[z].total_departures == w_p1.zone_stats[z].total_departures == w_p4.zone_stats[z].total_departures
            @test w_ser.zone_stats[z].wait_time_sum == w_p1.zone_stats[z].wait_time_sum == w_p4.zone_stats[z].wait_time_sum
            @test w_ser.zone_stats[z].sojourn_time_sum == w_p1.zone_stats[z].sojourn_time_sum == w_p4.zone_stats[z].sojourn_time_sum
        end
    end

    @testset "Phase 2D: PersistentPDESWorkerPool, ZoneSeqTable & Spin-Barrier Zero-Alloc" begin
        # 1. ZoneSeqTable AbstractDict & >64 zone resize compatibility
        fel_seq = FutureEventList(deterministic_mode = true)
        zt = fel_seq.zone_seqs
        @test isempty(zt)
        @test SimDES._next_zone_seq!(zt, Int32(1)) == UInt64(1)
        @test SimDES._next_zone_seq!(zt, Int32(1)) == UInt64(2)
        @test SimDES._next_zone_seq!(zt, Int32(150)) == UInt64(1)   # auto-grows past 64
        @test SimDES._next_zone_seq!(zt, Int32(0)) == UInt64(1)     # fallback dict for non-positive sentinel
        @test zt[Int32(1)] == UInt64(2)
        @test zt[Int32(150)] == UInt64(1)
        @test zt[Int32(0)] == UInt64(1)
        @test haskey(zt, Int32(150))
        @test !haskey(zt, Int32(99))
        @test length(zt) == 3
        pairs_collected = Dict(k => v for (k, v) in zt)
        @test pairs_collected == Dict(Int32(1) => UInt64(2), Int32(150) => UInt64(1), Int32(0) => UInt64(1))
        empty!(zt)
        @test length(zt) == 0

        # 2. Zero-alloc propagate_promises! reuse
        g_prop = SubModelDependencyGraph(4)
        add_submodel_dependency!(g_prop, 1, 2, 0.2)
        add_submodel_dependency!(g_prop, 2, 3, 0.2)
        add_submodel_dependency!(g_prop, 3, 4, 0.2)
        ln_vec = Int64[1_000_000_000, typemax(Int64), typemax(Int64), typemax(Int64)]
        run_prop(g, v) = (propagate_promises!(g, v); nothing)
        run_prop(g_prop, ln_vec)
        @test @allocated(run_prop(g_prop, ln_vec)) == 0

        # 3. PersistentPDESWorkerPool execution + 0-alloc compiled step + thread determinism
        function _build_2d_tandem(; nw::Int)
            w = SimWorld(seed = 20262, use_zone_rngs = true, use_partitioned_entity_ids = true)
            c1 = ZoneConfig(id=1, num_servers=2, service_dist=exponential_service(5.0), routing=FixedRoute(2), arrival_rate=3.5)
            c2 = ZoneConfig(id=2, num_servers=2, service_dist=exponential_service(5.0), routing=FixedRoute(3))
            c3 = ZoneConfig(id=3, num_servers=2, service_dist=exponential_service(5.0), routing=FixedRoute(4))
            c4 = ZoneConfig(id=4, num_servers=2, service_dist=exponential_service(5.0), routing=ExitSystem())
            cfgs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
            build_world!(w, c1, c2, c3, c4)
            w.stats.warmup_complete = true
            for z in 1:4; w.zone_stats[z].warmup_complete = true; end
            s0 = SimStats(); s0.warmup_complete = true; w.zone_stats[0] = s0
            for (u, v) in ((1,2),(2,3),(3,4)); set_wire_delay!(w, u, v, 0.2); end
            fel = FutureEventList(deterministic_mode = true)
            t1 = rand(get_zone_rng(w, 1), Exponential(1.0 / 3.5))
            schedule!(fel, EntityArrival(new_entity_id!(w, 1), 1, t1), t1)
            eng = ConservativePDESEngine(w, cfgs, [[1], [2], [3], [4]]; initial_fel = fel, n_workers = nw, force_parallel = nw > 1)
            return w, cfgs, eng
        end
        function _step_2d(eng, w, cfgs, t0, t1, dt)
            t = t0
            while t < t1
                t = min(t1, t + dt)
                step_des_engine_until!(eng, w, cfgs, t)
            end
        end

        w1, c1, e1 = _build_2d_tandem(nw = 1)
        _step_2d(e1, w1, c1, 0.0, 200.0, 20.0)

        w4, c4, e4 = _build_2d_tandem(nw = min(4, Threads.nthreads()))
        _step_2d(e4, w4, c4, 0.0, 100.0, 20.0)
        @test @allocated(_step_2d(e4, w4, c4, 100.0, 120.0, 20.0)) == 0
        _step_2d(e4, w4, c4, 120.0, 200.0, 20.0)

        @test w1.stats.total_arrivals == w4.stats.total_arrivals
        @test w1.stats.total_departures == w4.stats.total_departures
        @test e1.total_events == e4.total_events
        if Threads.nthreads() >= 2
            pool = get_pdes_worker_pool()
            @test length(pool.slots) >= 1
            @test sum(s.windows_run for s in pool.slots) > 0
            @test pool.step_state[] == 0
        end

        # 4. Worker exception propagation cleanly unlocks PersistentPDESWorkerPool
        if Threads.nthreads() >= 2
            w_err = SimWorld(seed = 99, use_zone_rngs = true, use_partitioned_entity_ids = true)
            ce1 = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(0.1), routing=FixedRoute(2), arrival_rate=2.0)
            ce2 = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(0.1),
                             routing=DynamicPolicyRoute([3], (args...) -> error("intentional worker test failure")))
            ce3 = ZoneConfig(id=3, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
            cfgs_err = Dict(1 => ce1, 2 => ce2, 3 => ce3)
            build_world!(w_err, ce1, ce2, ce3)
            set_wire_delay!(w_err, 1, 2, 0.5)
            set_wire_delay!(w_err, 2, 3, 0.5)
            fel_err = FutureEventList(deterministic_mode = true)
            schedule!(fel_err, EntityArrival(new_entity_id!(w_err, 1), 1, 0.1), 0.1)
            schedule!(fel_err, EntityArrival(new_entity_id!(w_err, 2), 2, 0.1), 0.1)
            eng_err = ConservativePDESEngine(w_err, cfgs_err, [[1], [2], [3]]; initial_fel = fel_err, n_workers = 2, force_parallel = true)
            @test_throws Exception step_des_engine_until!(eng_err, w_err, cfgs_err, 5.0)
            pool = get_pdes_worker_pool()
            @test pool.step_state[] == 0
            @test trylock(pool.lock)
            unlock(pool.lock)
        end
    end

    @testset "Serial vs Conservative PDES Pipeline & SyncBuffer Equivalence + Zero-Alloc Guard" begin
        function run_tandem_engine(use_pdes::Bool, K::Int)
            world = SimWorld(seed = 20263, use_zone_rngs = true, use_partitioned_entity_ids = true)
            c1 = ZoneConfig(id=1, num_servers=1, service_dist=exponential_service(3.0),
                            arrival_rate=1.5, routing=FixedRoute(2))
            c2 = ZoneConfig(id=2, num_servers=1, service_dist=exponential_service(3.0),
                            routing=FixedRoute(3))
            c3 = ZoneConfig(id=3, num_servers=1, service_dist=exponential_service(3.0),
                            routing=FixedRoute(4))
            c4 = ZoneConfig(id=4, num_servers=1, service_dist=exponential_service(3.0),
                            routing=ExitSystem())
            configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
            build_world!(world, c1, c2, c3, c4)
            world.stats.warmup_complete = true
            for z in 1:4; world.zone_stats[z].warmup_complete = true; end
            s0 = SimStats(); s0.warmup_complete = true; world.zone_stats[0] = s0
            for (u, v) in ((1,2), (2,3), (3,4))
                set_wire_delay!(world, u, v, 0.5)
            end
            fel = FutureEventList(deterministic_mode = true)
            t1 = rand(get_zone_rng(world, 1), Exponential(1.0 / 1.5))
            schedule!(fel, EntityArrival(new_entity_id!(world, 1), 1, t1), t1)

            pipe = StatsPipeline(warmup=WARMUP_NONE)
            sync = HybridSyncBuffers(16)
            engine = if use_pdes
                parts = K == 2 ? [[1, 2], [3, 4]] : [[1], [2], [3], [4]]
                ConservativePDESEngine(world, configs, parts; initial_fel = fel, n_workers = K, force_parallel = K > 1)
            else
                SerialDESEngine(fel; deterministic_mode = true)
            end
            step_des_engine_until!(engine, world, configs, 200.0; pipeline=pipe, sync_bufs=sync)
            sm = sim_summary(pipe)
            return (sm=sm, n_dep_buf=length(sync.pending_departures))
        end

        res_serial = run_tandem_engine(false, 1)
        res_k2     = run_tandem_engine(true, 2)
        res_k4     = run_tandem_engine(true, 4)

        for res in (res_k2, res_k4)
            @test res.sm.total_arrivals == res_serial.sm.total_arrivals
            @test res.sm.total_departures == res_serial.sm.total_departures
            @test isapprox(res.sm.W, res_serial.sm.W; rtol=1e-10)
            @test isapprox(res.sm.Wq, res_serial.sm.Wq; rtol=1e-10)
            @test isapprox(res.sm.L, res_serial.sm.L; rtol=1e-10)
            @test isapprox(res.sm.utilization, res_serial.sm.utilization; rtol=1e-10)
            @test isapprox(res.sm.availability, res_serial.sm.availability; rtol=1e-10)
            @test res.n_dep_buf == res_serial.n_dep_buf
        end

        # Zero-alloc steady-state M/M/1 SerialDESEngine check
        function _measure_serial_allocs()
            w_perf = SimWorld(seed = 99, use_zone_rngs = true, use_partitioned_entity_ids = true)
            cfg_perf = ZoneConfig(id=1, num_servers=1, service_dist=exponential_service(2.0), arrival_rate=1.0)
            cfgs_perf = Dict(1 => cfg_perf)
            build_world!(w_perf, cfg_perf)
            w_perf.stats.warmup_complete = true
            w_perf.zone_stats[1].warmup_complete = true
            s0 = SimStats(); s0.warmup_complete = true; w_perf.zone_stats[0] = s0
            f_perf = FutureEventList(deterministic_mode = true)
            t0 = rand(get_zone_rng(w_perf, 1), Exponential(1.0))
            schedule!(f_perf, EntityArrival(new_entity_id!(w_perf, 1), 1, t0), t0)
            eng_perf = SerialDESEngine(f_perf; deterministic_mode = true)
            step_des_engine_until!(eng_perf, w_perf, cfgs_perf, 100.0)
            return @allocated step_des_engine_until!(eng_perf, w_perf, cfgs_perf, 120.0)
        end
        @test _measure_serial_allocs() == 0
    end

end
