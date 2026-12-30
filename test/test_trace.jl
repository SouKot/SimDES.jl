@testset "SimTrace Recorder & Time-Weighted Mean" begin

    @testset "time_weighted_mean exact Riemann step integral" begin
        @test isnan(time_weighted_mean(Float64[], Int[]))
        @test time_weighted_mean([0.0], [3]; t_end = 10.0) ≈ 3.0
        # 0 for [0,2], 5 for [2,10] -> 40 / 10 = 4.0
        @test time_weighted_mean([0.0, 2.0, 10.0], [0, 5, 1]; t_end = 10.0) ≈ 4.0
        # Sub-window [4.0, 10.0] -> constant 5.0
        @test time_weighted_mean([0.0, 2.0, 10.0], [0, 5, 1]; t_start = 4.0, t_end = 10.0) ≈ 5.0
        # Trailing segment [10, 15] held at value 1 -> (0*2 + 5*8 + 1*5) / 15 = 45/15 = 3.0
        @test time_weighted_mean([0.0, 2.0, 10.0], [0, 5, 1]; t_end = 15.0) ≈ 3.0
        @test_throws DimensionMismatch time_weighted_mean([0.0, 1.0], [0])
        @test_throws ArgumentError SimTrace(sample_interval = -1.0)
    end

    @testset "Exact parity: SimTrace vs SimStats & ZoneStateResidency (M/M/1)" begin
        function run_pair(use_trace::Bool)
            world = SimWorld()
            fel   = FutureEventList()
            cfg   = ZoneConfig(id = 1, service_dist = exponential_service(1.2),
                               arrival = PoissonArrival(0.9), routing = ExitSystem())
            configs = Dict(1 => cfg)
            build_world!(world, cfg)
            world.stats.warmup_complete = true
            world.zone_stats[1].warmup_complete = true
            rng = MersenneTwister(2026)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.5), 0.5)
            tr = use_trace ? SimTrace() : nothing
            sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 200.0, trace = tr)
            return world, tr
        end

        w_plain, _     = run_pair(false)
        w_traced, tr   = run_pair(true)

        # Zero behavioural divergence when trace is enabled
        @test w_traced.stats.total_departures == w_plain.stats.total_departures
        @test w_traced.stats.total_arrivals   == w_plain.stats.total_arrivals
        @test mean_queue_length(w_traced.zone_stats[1]) ≈ mean_queue_length(w_plain.zone_stats[1]) atol = 1e-12

        # Exact WIP time-weighted mean parity with SimStats
        @test tr.finalized
        @test tr.t_end == 200.0
        t_wip, wip = wip_series(tr, 1)
        @test time_weighted_mean(t_wip, wip; t_end = tr.t_end) ≈ mean_queue_length(w_traced.zone_stats[1]) atol = 1e-10

        # Exact 7-state Gantt duration sum parity with ZoneStateResidency (single server)
        recs = zone_gantt_records(tr; zone_ids = [1])
        @test !isempty(recs)
        dur_by_state = Dict{Symbol, Float64}()
        for r in recs
            @test r.t_end > r.t_start
            dur_by_state[r.state] = get(dur_by_state, r.state, 0.0) + (r.t_end - r.t_start)
        end
        res = w_traced.zone_stats[1].residency
        @test sum(values(dur_by_state)) ≈ 200.0 atol = 1e-9
        @test get(dur_by_state, :working, 0.0) ≈ res.working_time atol = 1e-9
        @test get(dur_by_state, :starved, 0.0) ≈ res.starved_time atol = 1e-9
    end

    @testset "Multi-state residency parity (Setup, Blocked, Failed, Off-Shift)" begin
        world = SimWorld()
        fel   = FutureEventList()

        # Station 1: single server with shift schedule, setup changeover, and failure profile
        # Station 2: slow finite-capacity bottleneck causing upstream blocking on Station 1
        wins = [
            ShiftWindow(0.0, 30.0; capacity_scale = 1.0, kind = :work, label = "Work"),
            ShiftWindow(30.0, 40.0; capacity_scale = 0.0, kind = :break, label = "Break"),
        ]
        sched = ShiftSchedule(:day_shift, 40.0, wins; interruption_policy = INTERRUPT_PREEMPT_RESUME)
        world.shift_schedules[:day_shift] = sched

        mat = Dict{Tuple{Symbol, Symbol}, FailureDistSpec}(
            (:A, :B) => FailureDistSpec(:constant, 2.0),
            (:B, :A) => FailureDistSpec(:constant, 2.0),
        )
        setup = SetupPolicy(; attribute_key = :sku, matrix = mat, first_part_setup = false)
        fprof = FailureProfile(;
            name = :wear,
            clock_mode = :operating_time,
            ttf = FailureDistSpec(:constant, 10.0),
            ttr = FailureDistSpec(:constant, 3.0),
            interruption_policy = INTERRUPT_PREEMPT_RESUME,
        )
        fmod  = GeneralizedFailureModel([fprof])

        cfg1 = ZoneConfig(id = 1, num_servers = 1, capacity = 20,
                          service_dist = deterministic_service(2.0),
                          arrival = NoArrival(),
                          routing = FixedRoute(2),
                          failures = fmod,
                          setup_policy = setup,
                          shift_schedule_name = :day_shift)
        cfg2 = ZoneConfig(id = 2, num_servers = 1, capacity = 1,
                          service_dist = deterministic_service(5.0),
                          arrival = NoArrival(),
                          routing = ExitSystem())
        configs = Dict(1 => cfg1, 2 => cfg2)
        build_world!(world, cfg1, cfg2)
        world.stats.warmup_complete = true
        world.zone_stats[1].warmup_complete = true
        world.zone_stats[2].warmup_complete = true

        rng = MersenneTwister(77)
        init_shift_schedules!(world, fel, configs, 0.0; rng = rng)
        init_failure_clocks!(world, fel, configs, rng, 0.0)

        # Seed alternating SKU arrivals
        for k in 1:14
            eid = new_entity_id!(world)
            set_entity_attribute!(world, eid, "sku", isodd(k) ? "A" : "B")
            schedule!(fel, EntityArrival(eid, 1, 0.5 * k), 0.5 * k)
        end

        tr = SimTrace(zone_ids = [1, 2], sample_interval = 5.0)
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 80.0, trace = tr)

        @test length(tr.snapshots) >= 16
        recs1 = zone_gantt_records(tr; zone_ids = [1])
        dur1 = Dict{Symbol, Float64}()
        for r in recs1
            dur1[r.state] = get(dur1, r.state, 0.0) + (r.t_end - r.t_start)
        end
        res1 = world.zone_stats[1].residency
        @test sum(values(dur1)) ≈ 80.0 atol = 1e-9
        @test get(dur1, :working,   0.0) ≈ res1.working_time   atol = 1e-9
        @test get(dur1, :setup,     0.0) ≈ res1.setup_time     atol = 1e-9
        @test get(dur1, :blocked,   0.0) ≈ res1.blocked_time   atol = 1e-9
        @test get(dur1, :failed,    0.0) ≈ res1.failed_time    atol = 1e-9
        @test get(dur1, :off_shift, 0.0) ≈ res1.off_shift_time atol = 1e-9
        @test get(dur1, :starved,   0.0) ≈ res1.starved_time   atol = 1e-9
        # Confirm we actually exercised setup, off-shift, failed, and blocked states
        @test res1.setup_time     > 0.0
        @test res1.off_shift_time > 0.0
        @test res1.failed_time    > 0.0
        @test res1.blocked_time   > 0.0
    end

    @testset "step_sim! incremental tracing & warmup_time tracking" begin
        world = SimWorld()
        world.stats.warmup_complete = false
        fel   = FutureEventList()
        cfg   = ZoneConfig(id = 1, service_dist = deterministic_service(1.0),
                           arrival = PoissonArrival(0.8), routing = ExitSystem())
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        rng = MersenneTwister(99)
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.5), 0.5)

        tr = SimTrace()
        for _ in 1:10
            info = step_sim!(world, fel, configs, rng; trace = tr)
            info === nothing && break
        end
        @test tr.initialized
        @test !tr.finalized
        # Unfinalized zone_gantt_records still returns open intervals up to t_end
        open_recs = zone_gantt_records(tr)
        @test !isempty(open_recs)

        # Finish via sim_loop! with warmup_n trigger
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 50.0, warmup_n = 10, trace = tr)
        @test tr.finalized
        @test isfinite(tr.warmup_time) && tr.warmup_time > 0.0
        ts, qs = queue_series(tr, 1)
        @test ts[end] == 50.0
        @test length(ts) == length(qs)
        @test_throws KeyError queue_series(tr, 999)
    end
end
