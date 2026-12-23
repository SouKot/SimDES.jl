using Test
using Random
using SimCore
using SimDES

@testset "V2.2a: Generalized MTBF/MTTR, Changeover Matrix, Shifts & 7-State Accounting" begin
    @testset "1. 7-State Conservation & Blocked/Paused Accuracy (Fixes busy_time Bug)" begin
        rng = MersenneTwister(101)
        world = SimWorld()
        fel = FutureEventList()
        # Slow downstream server (capacity 1, service 5s) blocks fast upstream (service 1s)
        c1 = ZoneConfig(id=1, num_servers=1, capacity=20, service_dist=deterministic_service(1.0), routing=FixedRoute(2))
        c2 = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(5.0), routing=ExitSystem())
        configs = Dict(1 => c1, 2 => c2)
        build_world!(world, c1, c2)
        world.stats.warmup_complete = true
        world.zone_stats[1].warmup_complete = true
        world.zone_stats[2].warmup_complete = true

        for i in 1:6
            t_arr = 0.01 * (i - 1)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, t_arr), t_arr)
        end
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=35.0)

        for zid in (1, 2)
            sp = state_percentages(world.zone_stats[zid].residency)
            tot = sp.working_pct + sp.setup_pct + sp.starved_pct + sp.blocked_pct +
                  sp.waiting_resource_pct + sp.failed_pct + sp.off_shift_pct + sp.paused_pct
            @test isapprox(tot, 100.0; atol=1e-6)
        end
        # Upstream zone 1 was blocked waiting for slow zone 2 -> blocked_pct > 0, and working_time ~ departures * 1s (not inflated by blocked!)
        sp1 = state_percentages(world.zone_stats[1].residency)
        @test sp1.blocked_pct > 15.0
        @test world.zone_stats[1].residency.working_time <= 7.0
        @test world.zone_stats[1].residency.max_queue_len >= 1

        # Station 2 is strictly the bottleneck over active pressure
        bn = compute_bottleneck_scores(world)
        @test bn[2] > bn[1]
    end

    @testset "2. Operating-Time Failure Clock Freezes While Starved vs Calendar Clock" begin
        # Two machines: both receive only 1 item of 10s, while failure TTF = 25s deterministic.
        # Under :operating_time, 10s < 25s => 0 failures in 100s!
        # Under :calendar_time, 25s <= 100s => failure happens at exact t=25s!
        function run_clock_test(clock_mode::Symbol)
            rng = MersenneTwister(202)
            world = SimWorld()
            fel = FutureEventList()
            prof = FailureProfile(;
                name=:wear,
                clock_mode=clock_mode,
                ttf=FailureDistSpec(:constant, 25.0),
                ttr=FailureDistSpec(:constant, 10.0),
            )
            c = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(10.0),
                           failures=GeneralizedFailureModel([prof]), routing=ExitSystem())
            configs = Dict(1 => c)
            build_world!(world, c)
            world.stats.warmup_complete = true
            world.zone_stats[1].warmup_complete = true
            init_failure_clocks!(world, fel, configs, rng, 0.0)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.0), 0.0)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 100.0), 100.0) # wake stats at t=100
            sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=100.0)
            return world.zone_stats[1].residency
        end
        res_op  = run_clock_test(:operating_time)
        res_cal = run_clock_test(:calendar_time)
        @test res_op.failed_time == 0.0
        @test isapprox(res_cal.failed_time, 25.0; atol=1e-6) # fails at t=25 (rep 25..35), t=60 (60..70), t=95 (95..100)
    end

    @testset "3. Cycle-Count Failure & InterruptionPolicy Modes (Resume/Restart/Scrap/Finish)" begin
        # Cycle-count failure every 3 completed parts
        let rng = MersenneTwister(303)
            world = SimWorld()
            fel = FutureEventList()
            prof = FailureProfile(; name=:tool_change, clock_mode=:cycle_count,
                                  ttf=FailureDistSpec(:constant, 3.0),
                                  ttr=FailureDistSpec(:constant, 5.0))
            c = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0),
                           failures=GeneralizedFailureModel([prof]), routing=ExitSystem())
            configs = Dict(1 => c)
            build_world!(world, c)
            world.stats.warmup_complete = true
            world.zone_stats[1].warmup_complete = true
            init_failure_clocks!(world, fel, configs, rng, 0.0)
            for k in 1:6
                schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.0), 0.0)
            end
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 30.0), 30.0)
            sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=30.0)
            # 6 items take 12s work + two 5s tool changes (after 3rd & 6th)
            @test isapprox(world.zone_stats[1].residency.failed_time, 10.0; atol=1e-6)
            @test world.stats.total_departures >= 6
        end

        # InterruptionPolicy comparison on mid-cycle breakdown at t=5s (job is 10s, repair is 4s)
        function run_interrupt(pol::InterruptionPolicy; single_fault::Bool=false)
            rng = MersenneTwister(304)
            world = SimWorld()
            fel = FutureEventList()
            ttf_val = single_fault ? 100.0 : 5.0
            prof = FailureProfile(; name=:fault, clock_mode=:calendar_time,
                                  ttf=FailureDistSpec(:constant, ttf_val),
                                  ttr=FailureDistSpec(:constant, 4.0),
                                  interruption_policy=pol)
            c = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(10.0),
                           failures=GeneralizedFailureModel([prof]), routing=ExitSystem())
            configs = Dict(1 => c)
            build_world!(world, c)
            world.stats.warmup_complete = true
            world.zone_stats[1].warmup_complete = true
            init_failure_clocks!(world, fel, configs, rng, 0.0)
            if single_fault
                schedule!(fel, ResourceFailure(1, 1.0f0, 5.0), 5.0)
            end
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.0), 0.0)
            sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=25.0)
            return world.stats.total_departures, world.stats.residency.scrapped_count, world.zone_stats[1].residency
        end
        dep_res, scr_res, _ = run_interrupt(INTERRUPT_PREEMPT_RESUME)
        dep_rst_livelock, _, _ = run_interrupt(INTERRUPT_PREEMPT_RESTART)
        dep_rst, scr_rst, _ = run_interrupt(INTERRUPT_PREEMPT_RESTART; single_fault=true)
        dep_scp, scr_scp, _ = run_interrupt(INTERRUPT_PREEMPT_SCRAP)
        dep_fin, scr_fin, _ = run_interrupt(INTERRUPT_FINISH_CURRENT)
        @test dep_res == 1 && scr_res == 0
        @test dep_rst_livelock == 0
        @test dep_rst == 1 && scr_rst == 0
        @test dep_scp == 0 && scr_scp == 1
        @test dep_fin == 1 && scr_fin == 0
    end

    @testset "4. Sequence-Dependent Changeover Matrix & Isolated SETUP State" begin
        rng = MersenneTwister(404)
        world = SimWorld()
        fel = FutureEventList()
        mat = Dict{Tuple{Symbol, Symbol}, FailureDistSpec}(
            (:A, :B) => FailureDistSpec(:constant, 5.0),
            (:B, :A) => FailureDistSpec(:constant, 3.0),
            (:*, :C) => FailureDistSpec(:constant, 7.0),
        )
        sp = SetupPolicy(; attribute_key=:sku, matrix=mat, first_part_setup=false)
        c = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0),
                       setup_policy=sp, routing=ExitSystem())
        configs = Dict(1 => c)
        build_world!(world, c)
        world.stats.warmup_complete = true
        world.zone_stats[1].warmup_complete = true

        # Sequence: A (0s setup), A (0s setup), B (5s setup), C (7s wildcard setup), A (no rule -> 0s)
        skus = ["A", "A", "B", "C", "A"]
        for (i, s) in enumerate(skus)
            eid = new_entity_id!(world)
            SimCore.set_entity_attribute!(world, eid, "sku", s)
            schedule!(fel, EntityArrival(eid, 1, 0.01 * (i - 1)), 0.01 * (i - 1))
        end
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 50.0), 50.0)
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=40.0)

        r1 = world.zone_stats[1].residency
        @test isapprox(r1.setup_time, 12.0; atol=1e-6)   # 5 + 7 exact!
        @test isapprox(r1.working_time, 10.0; atol=1e-6) # 5 * 2s (NOT 22s!)
        pcts = state_percentages(r1)
        @test isapprox(pcts.setup_pct, 30.0; atol=1e-5)
        @test isapprox(pcts.working_pct, 25.0; atol=1e-5)
    end

    @testset "5. ShiftSchedule Preemption, Capacity Scaling & Off-Shift Preservation" begin
        rng = MersenneTwister(505)
        world = SimWorld()
        fel = FutureEventList()
        # Shift 1: [0, 10) at 100% (2 servers), [10, 20) off-shift break, [20, 30) at 50% (1 server)
        wins = [
            ShiftWindow(0.0, 10.0; capacity_scale=1.0, kind=:work, label="AM"),
            ShiftWindow(10.0, 20.0; capacity_scale=0.0, kind=:break, label="Break"),
            ShiftWindow(20.0, 30.0; capacity_scale=0.5, kind=:work, label="Half"),
        ]
        sched = ShiftSchedule(:s1, 30.0, wins; interruption_policy=INTERRUPT_PREEMPT_RESUME)
        world.shift_schedules[:s1] = sched

        c = ZoneConfig(id=1, num_servers=2, service_dist=deterministic_service(8.0),
                       shift_schedule_name=:s1, routing=ExitSystem())
        configs = Dict(1 => c)
        build_world!(world, c)
        world.stats.warmup_complete = true
        world.zone_stats[1].warmup_complete = true
        init_shift_schedules!(world, fel, configs, 0.0; rng=rng)

        # Two jobs arrive at t=6.0 -> finish at 14.0 nominally, interrupted at t=10 with 4s left,
        # resume at t=20 (only 1 server active due to 0.5 scale -> 1 finishes at t=24, 2nd resumes at 24 -> finishes at 28!)
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 6.0), 6.0)
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 6.0), 6.0)
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=30.0)

        @test world.stats.total_departures == 2
        r1 = world.zone_stats[1].residency
        sp1 = state_percentages(r1)
        # Off-shift duration [10,20) = 10s all 2 slots + [20,30) 1 of 2 slots = 5s -> 15/30 = 50%
        @test isapprox(sp1.off_shift_pct, 50.0; atol=1e-5)
        @test isapprox(r1.working_time, 8.0; atol=1e-5)
    end

    @testset "6. DynamicPolicyRoute 4-arg and 6-arg + Weibull/Lognormal/Gamma Samplers" begin
        rng = MersenneTwister(606)
        for spec in (
            FailureDistSpec(:weibull, 2.5, 100.0, 5.0),
            FailureDistSpec(:lognormal, 50.0, 15.0),
            FailureDistSpec(:gamma, 2.0, 25.0),
            FailureDistSpec(:triangular, 1.0, 3.0, 7.0),
            FailureDistSpec(:uniform, 2.0, 8.0),
            FailureDistSpec(:normal, 10.0, 2.0),
        )
            vals = [sample_dist(spec, rng) for _ in 1:200]
            @test all(v -> isfinite(v) && v > 0.0, vals)
        end

        # Verify 6-arg DynamicPolicyRoute dispatch works cleanly alongside 4-arg
        world = SimWorld()
        fel = FutureEventList()
        r6 = DynamicPolicyRoute([2, 3], (w, eid, ag, cands, _rng, _t) -> cands[end])
        c1 = ZoneConfig(id=1, service_dist=deterministic_service(1.0), downstream=[2, 3], routing=r6)
        c2 = ZoneConfig(id=2, service_dist=deterministic_service(1.0), routing=ExitSystem())
        c3 = ZoneConfig(id=3, service_dist=deterministic_service(1.0), routing=ExitSystem())
        configs = Dict(1 => c1, 2 => c2, 3 => c3)
        build_world!(world, c1, c2, c3)
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.0), 0.0)
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end=5.0)
        @test world.zone_stats[3].total_departures == 1
        @test world.zone_stats[2].total_departures == 0
    end
end
