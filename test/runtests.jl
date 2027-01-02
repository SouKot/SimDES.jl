using SimDES
using SimCore
using Test
using Random
using Distributions: mean

# ─────────────────────────────────────────────────────────────────────────────
# SimDES test suite
# Sprint 2A: DES engine unit tests (fast, qualitative)
# Sprint 2B: Queueing theory validation (DES-S-01..09)
#
# Performance design:
#   - n_arrivals sizes chosen so the full suite runs in < 60 seconds
#   - O(1) FIFO queue (zone.queue) + 1.1× t_end multiplier in runners
#   - Full ±2% accuracy belongs in experiments/scripts/des/des_validation.jl
# ─────────────────────────────────────────────────────────────────────────────

# ── Shared theory helpers ─────────────────────────────────────────────────────

# M/M/1 exact formulas
mm1_L(ρ)        = ρ / (1 - ρ)
mm1_W(μ, ρ)     = 1.0 / (μ * (1 - ρ))
mm1_Wq(μ, ρ)    = ρ / (μ * (1 - ρ))
mm1_util(ρ)     = ρ

# M/M/1/K exact blocking probability (ρ ≠ 1)
function mm1k_pb(ρ, K)
    ρ ≈ 1.0 && return 1.0 / (K + 1)
    (1 - ρ) * ρ^K / (1 - ρ^(K+1))
end

# M/D/1 P-K formulas (deterministic service, d = 1/μ)
md1_Wq(λ, d)    = λ * d^2 / (2 * (1 - λ*d))
md1_W(λ, d)     = md1_Wq(λ, d) + d

# M/G/1 P-K formula  (Erlang-k service: E[S²] = (k+1)/(k·μ²))
function mg1_Wq_erlang(λ, μ, k)
    ρ   = λ / μ
    ES2 = (k + 1) / (k * μ^2)
    λ * ES2 / (2 * (1 - ρ))
end

# ── Task 20/21 diagnostics helper (debugging protocol: diagnose before guessing)
"""
    _debug_stats(sm::NamedTuple; λ_expected=NaN, μ_expected=NaN, label="")

Structured diagnostics for integration-test failures.
Prints Little's Law consistency and key queue metrics without mutating test flow.
"""
function _debug_stats(sm::NamedTuple; λ_expected::Float64 = NaN,
                                      μ_expected::Float64 = NaN,
                                      label::String = "")
    L_meas = get(sm, :L, NaN)
    W_meas = get(sm, :W, NaN)
    λ_eff  = get(sm, :throughput, NaN)
    L_pred = λ_eff * W_meas
    L_err  = (isnan(L_meas) || abs(L_meas) < 1e-12 || isnan(L_pred)) ? NaN : abs(L_pred - L_meas) / abs(L_meas)

    ρ_expected = (isnan(λ_expected) || isnan(μ_expected) || μ_expected <= 0.0) ? NaN : (λ_expected / μ_expected)

    @info "[TASK20_21_DIAG]"
        label
        L_meas
        W_meas
        Wq_meas = get(sm, :Wq, NaN)
        Lq_meas = get(sm, :Lq, NaN)
        utilization = get(sm, :utilization, NaN)
        throughput = λ_eff
        warmup_complete = get(sm, :warmup_complete, missing)
        total_arrivals = get(sm, :total_arrivals, missing)
        total_departures = get(sm, :total_departures, missing)
        λ_expected
        μ_expected
        ρ_expected
        L_pred
        L_err
    return nothing
end

@testset "SimDES" begin

# ═══════════════════════════════════════════════════════════════════════════════
# SPRINT 2A — Core DES Engine (unit tests, qualitative)
# ═══════════════════════════════════════════════════════════════════════════════

    # ── Aqua quality ─────────────────────────────────────────────────────────
    @testset "Aqua quality checks" begin
        using Aqua
        Aqua.test_all(SimDES;
            ambiguities       = false,
            stale_deps        = false,   # Random is stdlib — flagged as stale
            deps_compat       = false,   # SimCore is a local dev dep
            undefined_exports = true,
            project_extras    = true,
        )
    end

    # ── FutureEventList ───────────────────────────────────────────────────────
    @testset "FutureEventList" begin

        @testset "Empty FEL returns nothing" begin
            fel = FutureEventList()
            @test Base.isempty(fel)
            @test safe_dequeue!(fel) === nothing
            @test peek_time(fel) == Inf
        end

        @testset "Events dequeued in ascending time order" begin
            fel = FutureEventList()
            schedule!(fel, NullEvent(), 3.0)
            schedule!(fel, NullEvent(), 1.0)
            schedule!(fel, NullEvent(), 2.0)
            r1 = safe_dequeue!(fel); @test r1 !== nothing && r1[2] == 1.0
            r2 = safe_dequeue!(fel); @test r2 !== nothing && r2[2] == 2.0
            r3 = safe_dequeue!(fel); @test r3 !== nothing && r3[2] == 3.0
            @test safe_dequeue!(fel) === nothing
        end

        @testset "Cancelled events are skipped (DES-S-08 partial)" begin
            fel = FutureEventList()
            id1 = schedule!(fel, EntityArrival(UInt64(1), 1, 1.0), 1.0)
            id2 = schedule!(fel, EntityArrival(UInt64(2), 1, 2.0), 2.0)
            _   = schedule!(fel, EntityArrival(UInt64(3), 1, 3.0), 3.0)
            cancel!(fel, id2)              # FEL-local cancel — no global lock
            r1 = safe_dequeue!(fel); @test r1[2] == 1.0
            r2 = safe_dequeue!(fel); @test r2[2] == 3.0   # t=2.0 was skipped
            @test safe_dequeue!(fel) === nothing
        end

        @testset "peek_time does not consume event" begin
            fel = FutureEventList()
            schedule!(fel, NullEvent(), 5.0)
            @test peek_time(fel) == 5.0
            @test peek_time(fel) == 5.0   # still there
        end
    end

    # ── DES-S-08: Large-scale cancellation accuracy ───────────────────────────
    @testset "DES-S-08: Event cancellation — 500/1000 events execute" begin
        fel = FutureEventList()
        ids = [schedule!(fel, NullEvent(), float(i)) for i in 1:1000]
        # Cancel the even-numbered events (500 of them)
        for i in 2:2:1000
            cancel!(fel, ids[i])           # FEL-local cancel — no global lock
        end
        executed = 0
        while true
            r = safe_dequeue!(fel)
            r === nothing && break
            executed += 1
        end
        @test executed == 500
    end

    # ── ZoneConfig / ServiceDist ──────────────────────────────────────────────
    @testset "ZoneConfig and ServiceDist" begin

        @testset "exponential_service: mean = 1/μ (n=1000)" begin
            sd = exponential_service(3.0)
            rng = MersenneTwister(1)
            samples = [sd(rng) for _ in 1:1000]
            @test all(s > 0 for s in samples)
            @test abs(sum(samples)/length(samples) - 1/3.0) < 0.05
        end

        @testset "deterministic_service always returns d" begin
            sd  = deterministic_service(3.0)
            rng = MersenneTwister(1)
            @test all(sd(rng) ≈ 3.0 for _ in 1:20)
        end

        @testset "erlang_service: mean ≈ 1/μ (n=5000)" begin
            μ = 2.0; k = 3
            sd = erlang_service(k, μ)
            rng = MersenneTwister(7)
            samples = [sd(rng) for _ in 1:5000]
            @test abs(sum(samples)/length(samples) - 1/μ) < 0.02
        end

        @testset "ZoneConfig argument validation" begin
            @test_throws ArgumentError ZoneConfig(id=1, num_servers=0,
                service_dist=exponential_service(1.0))
            @test_throws ArgumentError ZoneConfig(id=1, capacity=0,
                service_dist=exponential_service(1.0))
            @test_throws ArgumentError ZoneConfig(id=1, arrival_rate=-1.0,
                service_dist=exponential_service(1.0))
        end

        @testset "build_world! registers zones" begin
            world = SimWorld()
            cfg1 = ZoneConfig(id=1, service_dist=exponential_service(2.0))
            cfg2 = ZoneConfig(id=2, service_dist=exponential_service(3.0))
            build_world!(world, cfg1, cfg2)
            @test entity_count(world).zones == 2
        end
    end

    # ── WelchDetector ─────────────────────────────────────────────────────────
    @testset "WelchDetector" begin

        @testset "Not complete before 3 windows" begin
            wd = WelchDetector(window_size=10, threshold=0.05)
            for i in 1:25; update!(wd, float(i)); end
            @test !warmup_complete(wd)   # needs 30 obs for 3 windows
        end

        @testset "Detects convergence on stable signal" begin
            wd = WelchDetector(window_size=20, threshold=0.10)
            for v in 1.0:1.0:40.0; update!(wd, v); end   # transient ramp
            for _ in 1:60; update!(wd, 5.0); end          # stable signal
            @test warmup_complete(wd)
        end

        @testset "Zero queue → immediately complete" begin
            wd = WelchDetector(window_size=5, threshold=0.05)
            for _ in 1:20; update!(wd, 0.0); end
            @test warmup_complete(wd)
        end
    end

# ═══════════════════════════════════════════════════════════════════════════════
# SPRINT 2B — Queueing Theory Validation (DES-S-01..09)
#
# Tolerances: ±10-15% for most metrics; ±5% for utilization; ±3% abs for blocking.
# Full ±2% accuracy: see experiments/scripts/des/des_validation.jl
# n_arrivals kept small for speed; statistical accuracy verified by CI bounds.
# ═══════════════════════════════════════════════════════════════════════════════

    # ── DES-S-01: M/M/1 ρ=0.5 ────────────────────────────────────────────────
    @testset "DES-S-01: M/M/1 ρ=0.50 — L≈1.0, Wq≈0.25, W≈0.5 (±15%)" begin
        λ = 2.0; μ = 4.0; ρ = λ/μ   # ρ = 0.5
        stats = run_mm1!(λ, μ; n_arrivals=20_000, seed=42)
        sm    = sim_summary(stats)

        L_th  = mm1_L(ρ)
        Wq_th = mm1_Wq(μ, ρ)
        W_th  = mm1_W(μ, ρ)

        @test abs(sm.L         - L_th)  / L_th  < 0.15
        @test abs(sm.Wq        - Wq_th) / Wq_th < 0.15
        @test abs(sm.W         - W_th)  / W_th  < 0.10
        @test abs(sm.utilization - ρ)           < 0.05
    end

    # ── DES-S-02: M/M/1 ρ=0.9 ────────────────────────────────────────────────
    @testset "DES-S-02: M/M/1 ρ=0.90 — L≈9.0, W≈1.0 (±25%; high variance)" begin
        λ = 9.0; μ = 10.0; ρ = λ/μ   # ρ = 0.9
        # ρ=0.9 has very high variance → needs more arrivals; ±25% tolerance
        stats = run_mm1!(λ, μ; n_arrivals=50_000, seed=42)
        sm    = sim_summary(stats)

        L_th  = mm1_L(ρ)     # = 9.0
        W_th  = mm1_W(μ, ρ)  # = 1.0
        Wq_th = mm1_Wq(μ, ρ) # = 0.9

        @test abs(sm.L  - L_th)  / L_th  < 0.25
        @test abs(sm.W  - W_th)  / W_th  < 0.20
        @test abs(sm.Wq - Wq_th) / Wq_th < 0.25
        @test abs(sm.utilization - ρ)     < 0.05
    end

    # ── DES-S-03: M/M/1 sweep ρ ∈ {0.3,0.5,0.7,0.9} — L monotone ────────────
    @testset "DES-S-03: M/M/1 sweep — L strictly increases with ρ" begin
        μ = 10.0
        ρs = [0.3, 0.5, 0.7, 0.9]
        # Use fewer arrivals per point; just checking monotonicity
        Ls = [sim_summary(run_mm1!(ρ*μ, μ; n_arrivals=15_000, seed=i*7)).L
              for (i, ρ) in enumerate(ρs)]
        for i in 1:length(Ls)-1
            @test Ls[i] < Ls[i+1]  # strictly increasing
        end
        # Theory check: each L within 25% of mm1_L(ρ)
        for (ρ, L_sim) in zip(ρs, Ls)
            L_th = mm1_L(ρ)
            @test abs(L_sim - L_th) / L_th < 0.25
        end
    end

    # ── DES-S-04: M/M/c (c=4, λ=8, μ=3, ρ/server=0.667) ────────────────────
    @testset "DES-S-04: M/M/c c=4 — Erlang-C Wq & utilization" begin
        λ = 8.0; μ = 3.0; c = 4
        a = λ / μ
        ρ_per_server = a / c   # = 2/3 ≈ 0.6667

        # Exact Erlang-C analytical benchmark
        inv_p0 = sum(a^k / factorial(k) for k in 0:(c - 1)) + a^c / (factorial(c) * (1.0 - ρ_per_server))
        p_wait = (a^c / (factorial(c) * (1.0 - ρ_per_server))) / inv_p0
        Wq_theory = p_wait / (c * μ - λ)

        stats = run_mmc!(λ, μ, c; n_arrivals=60_000, seed=42)
        sm    = sim_summary(stats)

        @test abs(sm.utilization - ρ_per_server) < 0.05
        @test abs(sm.Wq - Wq_theory) / Wq_theory < 0.08
    end

    # ── DES-S-05: M/M/1/K (K=5, ρ=1.0) — blocking ≈ 1/6 ────────────────────
    @testset "DES-S-05: M/M/1/K K=5 ρ=1.0 — blocking_prob ≈ 1/6 (±3%)" begin
        λ = 2.0; μ = 2.0; K = 5
        pb_theory = mm1k_pb(1.0, K)   # = 1/6 ≈ 0.1667

        stats = run_mm1k!(λ, μ, K; n_arrivals=50_000, seed=99)
        sm    = sim_summary(stats)

        @test abs(sm.blocking_prob - pb_theory) < 0.03   # within 3% absolute
    end

    @testset "DES-S-05b: M/M/1/K blocking monotone in K" begin
        λ = 2.0; μ = 2.0
        pbs = [sim_summary(run_mm1k!(λ, μ, K; n_arrivals=20_000, seed=3)).blocking_prob
               for K in [2, 5, 10, 20]]
        for i in 1:length(pbs)-1
            @test pbs[i] > pbs[i+1]   # larger K → less blocking
        end
    end

    # ── DES-S-06: M/D/1 (ρ=0.8) — Wq (P-K formula) ─────────────────────────
    @testset "DES-S-06: M/D/1 ρ=0.8 — Wq≈2.0, W≈3.0 (±15%; P-K)" begin
        λ = 0.8; d = 1.0                        # ρ = λ·d = 0.8
        Wq_th = md1_Wq(λ, d)   # = 2.0
        W_th  = md1_W(λ, d)    # = 3.0

        stats = run_md1!(λ, d; n_arrivals=20_000, seed=42)
        sm    = sim_summary(stats)

        @test abs(sm.Wq - Wq_th) / Wq_th < 0.15
        @test abs(sm.W  - W_th)  / W_th  < 0.10
        @test sm.Wq < sim_summary(run_mm1!(λ, 1/d; n_arrivals=20_000, seed=42)).Wq + 0.1
        # M/D/1 Wq < M/M/1 Wq at same ρ (P-K: half the variance → half Wq)
    end

    # ── DES-S-07: M/G/1 Erlang-2 (P-K formula) ───────────────────────────────
    @testset "DES-S-07: M/G/1 Erlang-2 — Wq vs P-K formula (±15%)" begin
        λ = 1.0; μ = 2.0; k = 2
        Wq_th = mg1_Wq_erlang(λ, μ, k)   # = 0.375

        stats = run_mg1!(λ, μ, k; n_arrivals=20_000, seed=42)
        sm    = sim_summary(stats)

        @test abs(sm.Wq - Wq_th) / Wq_th < 0.15

        # M/G/1 Erlang-k: Wq non-increasing as k increases (less service variance)
        wqs = [sim_summary(run_mg1!(λ, μ, ki; n_arrivals=10_000, seed=42)).Wq
               for ki in [1, 2, 4, 8]]
        for i in 1:length(wqs)-1
            @test wqs[i] >= wqs[i+1] - 0.04   # allow small Monte Carlo noise
        end
    end

    # ── DES-S-09: SimClock fidelity ───────────────────────────────────────────
    @testset "DES-S-09: SimClock speed fidelity" begin

        @testset "Inf speed: no sleep" begin
            clock = SimClock(Inf)
            t_start = time()
            throttle!(clock, 1000.0)
            @test time() - t_start < 0.05   # < 50ms for 1000 simulated seconds
        end

        @testset "Paused: blocks until unpaused" begin
            clock = SimClock(Inf)
            pause!(clock)
            @async begin sleep(0.05); unpause!(clock) end
            t0 = time()
            throttle!(clock, 1.0)
            @test time() - t0 >= 0.04
        end

        @testset "1× real-time: ~0.1s wall for 0.1 sim-seconds" begin
            clock = SimClock(1.0)
            t0 = time()
            throttle!(clock, 0.1)
            elapsed = time() - t0
            @test elapsed >= 0.05
            @test elapsed <= 0.50
        end
    end

    # ── M/M/c multi-server qualitative ───────────────────────────────────────
    @testset "M/M/c qualitative" begin

        @testset "More servers → lower Wq (same load)" begin
            # λ=6, μ=3 per server; c=3 → ρ=0.667; c=6 → ρ=0.333
            s3 = run_mmc!(6.0, 3.0, 3; n_arrivals=15_000, seed=5)
            s6 = run_mmc!(6.0, 3.0, 6; n_arrivals=15_000, seed=5)
            @test sim_summary(s6).Wq <= sim_summary(s3).Wq + 0.05
        end
    end

    # ── ResourceFailure / Repair ──────────────────────────────────────────────
    @testset "ResourceFailure and Repair dispatch" begin
        world   = SimWorld()
        fel     = FutureEventList()
        cfg     = ZoneConfig(id=1, num_servers=2,
                             service_dist=exponential_service(1.0),
                             arrival_rate=0.5)
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        world.stats.warmup_complete = true   # force warmup for short run
        rng   = MersenneTwister(1)
        clock = SimClock(Inf)

        for i in 1:10
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, float(i)*0.5), float(i)*0.5)
        end
        schedule!(fel, ResourceFailure(1, 1.0f0, 0.5), 0.5)

        sim_loop!(world, fel, configs, clock, rng; t_end=50.0)

        sm = sim_summary(world.stats)
        @test sm.total_arrivals > 0
        @test sm.total_events   > 0
    end

    @testset "Conveyor outlet backpressure waits for downstream server in every mode" begin
        for mode in (:free_flow, :accumulating, :indexing)
            world = SimWorld()
            fel = FutureEventList()
            conveyor = ZoneConfig(
                id=1, num_servers=1, capacity=1,
                service_dist=deterministic_service(1.0),
                routing=FixedRoute(2),
                conveyor_mode=mode,
                conveyor_pitch=0.5,
                conveyor_index_interval=1.0,
                path_length=1.0,
                nominal_speed=1.0,
                is_conveyor=true
            )
            server = ZoneConfig(
                id=2, num_servers=1, capacity=1,
                service_dist=deterministic_service(10.0),
                routing=ExitSystem()
            )
            configs = Dict(1 => conveyor, 2 => server)
            build_world!(world, conveyor, server)
            rng = MersenneTwister(700 + findfirst(==(mode), [:free_flow, :accumulating, :indexing]))
            clock = SimClock(Inf)
            busy_entity = new_entity_id!(world)
            conveyor_entity = new_entity_id!(world)
            schedule!(fel, EntityArrival(busy_entity, 2, 0.0), 0.0)
            schedule!(fel, EntityArrival(conveyor_entity, 1, 0.0), 0.0)

            sim_loop!(world, fel, configs, clock, rng; t_end=30.0)

            @test world.zone_stats[2].total_arrivals == 2
            @test world.zone_stats[2].total_departures == 2
            @test world.stats.blocked_count == 0
            @test get_des_agent(world, conveyor_entity) === nothing
            @test !haskey(world.entity_kinematics, conveyor_entity)
        end
    end

    @testset "Blocked conveyor keeps products apart and stationary" begin
        # (mode, gap, arrival times, expected resting distances front-to-back on a 4 m belt)
        cases = (
            (:free_flow,    0.0,  (0.0, 1.0, 2.0), (4.0, 3.0, 2.0)),
            (:accumulating, 0.25, (0.0, 1.0, 2.0), (4.0, 3.25, 2.5)),
            (:accumulating, 0.0,  (0.0, 1.0, 2.0), (4.0, 3.5, 3.0)),
            (:indexing,     0.5,  (0.0, 1.1, 2.2), (4.0, 3.0, 2.0)),
        )
        for (mode, gap, arrivals, expected) in cases
            function run_case(t_end)
                world = SimWorld()
                fel = FutureEventList()
                conveyor = ZoneConfig(
                    id=1, num_servers=5, capacity=5,
                    service_dist=deterministic_service(4.0),
                    routing=FixedRoute(2),
                    conveyor_mode=mode, conveyor_pitch=0.5, conveyor_gap=gap,
                    conveyor_index_interval=1.0,
                    path_length=4.0, nominal_speed=1.0, is_conveyor=true
                )
                server = ZoneConfig(id=2, num_servers=1, capacity=1,
                                    service_dist=deterministic_service(20.0), routing=ExitSystem())
                configs = Dict(1 => conveyor, 2 => server)
                build_world!(world, conveyor, server)
                schedule!(fel, EntityArrival(new_entity_id!(world), 2, 0.0), 0.0)
                ids = [new_entity_id!(world) for _ in arrivals]
                for (id, ta) in zip(ids, arrivals)
                    schedule!(fel, EntityArrival(id, 1, ta), ta)
                end
                sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(900); t_end=t_end)
                return world, ids
            end

            world, ids = run_case(10.0)
            dists = [SimCore.kinematics_distance(world.entity_kinematics[id], 10.0) for id in ids]
            speeds = [world.entity_kinematics[id].current_speed for id in ids]
            @test dists ≈ collect(expected) atol=1e-6
            @test all(==(0.0), speeds)
            @test world.stats.blocked_count == 0

            world, _ = run_case(200.0)
            @test world.zone_stats[2].total_arrivals == 4
            @test world.zone_stats[2].total_departures == 4
            @test isempty(world.entity_kinematics)
            @test world.stats.blocked_count == 0
        end
    end

    @testset "Conveyor inlet defers a product that would overlap the one ahead" begin
        world = SimWorld()
        fel = FutureEventList()
        conveyor = ZoneConfig(
            id=1, num_servers=5, capacity=5, service_dist=deterministic_service(4.0),
            routing=ExitSystem(), conveyor_mode=:accumulating, conveyor_pitch=0.5, conveyor_gap=0.25,
            path_length=4.0, nominal_speed=1.0, is_conveyor=true)
        build_world!(world, conveyor)
        ids = [new_entity_id!(world) for _ in 1:2]
        schedule!(fel, EntityArrival(ids[1], 1, 0.0), 0.0)
        schedule!(fel, EntityArrival(ids[2], 1, 0.1), 0.1)
        sim_loop!(world, fel, Dict(1 => conveyor), SimClock(Inf), MersenneTwister(1); t_end=0.5)
        @test length(world.entity_kinematics) == 1

        world = SimWorld(); fel = FutureEventList(); build_world!(world, conveyor)
        ids = [new_entity_id!(world) for _ in 1:2]
        schedule!(fel, EntityArrival(ids[1], 1, 0.0), 0.0)
        schedule!(fel, EntityArrival(ids[2], 1, 0.1), 0.1)
        sim_loop!(world, fel, Dict(1 => conveyor), SimClock(Inf), MersenneTwister(1); t_end=50.0)
        @test world.zone_stats[1].total_departures == 2
        @test world.stats.blocked_count == 0
    end

    @testset "Conveyor outlet with several destinations only uses one that is open" begin
        mk_routing = Dict(
            :prob    => () -> ProbRoute([(2, 0.9), (3, 0.1)]),
            :rr      => () -> RoundRobinRoute([2, 3]),
            :sq      => () -> ShortestQueueRoute([2, 3]),
            :dynamic => () -> DynamicPolicyRoute([2, 3], (w, id, ag, c) -> c[1]),
        )
        function run_multi(routing, blocker3_service, t_end)
            world = SimWorld(); fel = FutureEventList()
            conv = ZoneConfig(id=1, num_servers=2, capacity=2, service_dist=deterministic_service(2.0),
                              routing=routing, path_length=2.0, nominal_speed=1.0, is_conveyor=true)
            s2 = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(100.0), routing=ExitSystem())
            s3 = ZoneConfig(id=3, num_servers=2, capacity=2, service_dist=deterministic_service(blocker3_service), routing=ExitSystem())
            build_world!(world, conv, s2, s3)
            schedule!(fel, EntityArrival(new_entity_id!(world), 2, 0.0), 0.0)
            schedule!(fel, EntityArrival(new_entity_id!(world), 3, 0.0), 0.0)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 1.0, 0, false), 1.0)
            sim_loop!(world, fel, Dict(1 => conv, 2 => s2, 3 => s3), SimClock(Inf), MersenneTwister(3); t_end=t_end)
            return world
        end

        for (name, mk) in mk_routing
            world = run_multi(mk(), 5.0, 12.0)
            @test world.zone_stats[3].total_arrivals == 2
            @test world.zone_stats[2].total_arrivals == 1
            @test world.stats.blocked_count == 0
        end

        # Every destination full: the product waits on the belt, then goes to whichever frees first.
        for (name, mk) in mk_routing
            world = SimWorld(); fel = FutureEventList()
            conv = ZoneConfig(id=1, num_servers=2, capacity=2, service_dist=deterministic_service(2.0),
                              routing=mk(), path_length=2.0, nominal_speed=1.0, is_conveyor=true)
            s2 = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(100.0), routing=ExitSystem())
            s3 = ZoneConfig(id=3, num_servers=1, capacity=1, service_dist=deterministic_service(20.0), routing=ExitSystem())
            build_world!(world, conv, s2, s3)
            schedule!(fel, EntityArrival(new_entity_id!(world), 2, 0.0), 0.0)
            schedule!(fel, EntityArrival(new_entity_id!(world), 3, 0.0), 0.0)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, 1.0, 0, false), 1.0)
            cfgs = Dict(1 => conv, 2 => s2, 3 => s3)
            sim_loop!(world, fel, cfgs, SimClock(Inf), MersenneTwister(3); t_end=10.0)
            @test length(world.entity_kinematics) == 3   # two busy servers plus the held product
            @test world.zone_stats[3].total_arrivals == 1
            @test world.stats.blocked_count == 0
        end
    end

    @testset "Sources and servers feeding a conveyor are held, never dropped" begin
        function run_feed(feeder, t_end)
            world = SimWorld(); fel = FutureEventList()
            conv = ZoneConfig(id=1, num_servers=2, capacity=2, service_dist=deterministic_service(4.0),
                              routing=FixedRoute(2), path_length=4.0, nominal_speed=1.0, is_conveyor=true)
            sink = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(20.0), routing=ExitSystem())
            cfgs = Dict(1 => conv, 2 => sink)
            if feeder === :source
                build_world!(world, conv, sink)
                schedule!(fel, EntityArrival(new_entity_id!(world), 2, 0.0), 0.0)
                for ta in 0.0:1.0:4.0
                    schedule!(fel, EntityArrival(new_entity_id!(world), 1, ta, 0, true), ta)
                end
            else
                feed = ZoneConfig(id=3, num_servers=1, capacity=10, service_dist=deterministic_service(0.5), routing=FixedRoute(1))
                cfgs[3] = feed
                build_world!(world, conv, sink, feed)
                schedule!(fel, EntityArrival(new_entity_id!(world), 2, 0.0), 0.0)
                for ta in 0.0:1.0:4.0
                    schedule!(fel, EntityArrival(new_entity_id!(world), 3, ta, 0, false), ta)
                end
            end
            sim_loop!(world, fel, cfgs, SimClock(Inf), MersenneTwister(5); t_end=t_end)
            return world
        end

        for feeder in (:source, :server)
            world = run_feed(feeder, 15.0)
            on_belt = count(k -> k.zone_id == 1, values(world.entity_kinematics))
            @test on_belt == 2                         # belt capacity respected while the sink is busy
            @test world.stats.blocked_count == 0

            world = run_feed(feeder, 500.0)
            @test world.zone_stats[2].total_arrivals == 6     # 1 pre-load + 5 fed products, none lost
            @test world.zone_stats[2].total_departures == 6
            @test world.stats.blocked_count == 0
        end
    end

    @testset "Same-time senders reserve one shared destination slot" begin
        world = SimWorld()
        fel = FutureEventList()
        first = ZoneConfig(id=1, capacity=1, service_dist=deterministic_service(1.0), routing=FixedRoute(3))
        second = ZoneConfig(id=2, capacity=1, service_dist=deterministic_service(1.0), routing=FixedRoute(3))
        destination = ZoneConfig(id=3, capacity=1, service_dist=deterministic_service(10.0))
        configs = Dict(1 => first, 2 => second, 3 => destination)
        build_world!(world, first, second, destination)
        for zone_id in (1, 2)
            schedule!(fel, EntityArrival(new_entity_id!(world), zone_id, 0.0, 0, false), 0.0)
        end
        rng = MersenneTwister(2024)
        claims_observed = false
        while isfinite(peek_time(fel))
            event, time = safe_dequeue!(fel)
            world.time = time
            dispatch!(world, fel, configs, rng, event.inner, time)
            pending = SimCore.get_zone_attribute(world, 3, "_pending_arrivals", Set{UInt64}())
            claims_observed |= !isempty(pending)
            zone = world.zone_states[3]
            @test zone.queue_length + zone.busy_servers + length(pending) <= 1
        end
        @test claims_observed
        @test world.zone_stats[3].total_departures == 2
        @test world.stats.blocked_count == 0
        @test isempty(world.des_agents)
        @test isempty(SimCore.get_zone_attribute(world, 3, "_pending_arrivals", Set{UInt64}()))
    end

    @testset "External arrivals cannot steal reserved internal capacity" begin
        world = SimWorld()
        fel = FutureEventList()
        destination = ZoneConfig(id=1, capacity=1, service_dist=deterministic_service(1.0))
        build_world!(world, destination)
        reserved_item = new_entity_id!(world)
        SimDES._schedule_routed_arrival!(world, fel, reserved_item, 1, 0, 0.0)
        external_item = new_entity_id!(world)
        rng = MersenneTwister(2024)
        dispatch!(world, fel, Dict(1 => destination), rng,
            EntityArrival(external_item, 1, 0.0), 0.0)
        @test world.stats.blocked_count == 1
        sim_loop!(world, fel, Dict(1 => destination), SimClock(Inf), rng)
        @test world.zone_stats[1].total_arrivals == 1
        @test world.zone_stats[1].total_departures == 1
        @test isempty(world.des_agents)
    end

    @testset "Internal transfers between stations are lossless" begin
        world = SimWorld(); fel = FutureEventList()
        a = ZoneConfig(id=1, num_servers=1, capacity=10, service_dist=deterministic_service(1.0), routing=FixedRoute(2))
        b = ZoneConfig(id=2, num_servers=1, capacity=2, service_dist=deterministic_service(10.0), routing=ExitSystem())
        build_world!(world, a, b)
        for ta in (0.0, 0.1, 0.2, 0.3, 0.4)
            schedule!(fel, EntityArrival(new_entity_id!(world), 1, ta, 0, false), ta)
        end
        sim_loop!(world, fel, Dict(1 => a, 2 => b), SimClock(Inf), MersenneTwister(2); t_end=200.0)
        @test world.zone_stats[2].total_arrivals == 5
        @test world.zone_stats[2].total_departures == 5
        @test world.stats.blocked_count == 0
    end

    @testset "Hook-chosen destinations (route_to!) wait for room instead of dropping products" begin
        for sender in (:conveyor, :server)
            world = SimWorld(); fel = FutureEventList()
            a = sender === :conveyor ?
                ZoneConfig(id=1, num_servers=5, capacity=5, service_dist=deterministic_service(2.0), routing=ExitSystem(),
                           path_length=2.0, nominal_speed=1.0, is_conveyor=true) :
                ZoneConfig(id=1, num_servers=1, capacity=10, service_dist=deterministic_service(1.0), routing=ExitSystem())
            b = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(10.0), routing=ExitSystem())
            build_world!(world, a, b)
            for (i, ta) in enumerate((0.0, 0.1, 0.2, 0.3))
                id = new_entity_id!(world)
                world.entity_route_overrides[id] = 2
                schedule!(fel, EntityArrival(id, 1, ta, 0, false), ta)
            end
            sim_loop!(world, fel, Dict(1 => a, 2 => b), SimClock(Inf), MersenneTwister(4); t_end=200.0)
            @test world.zone_stats[2].total_arrivals == 4
            @test world.zone_stats[2].total_departures == 4
            @test world.stats.blocked_count == 0
        end
    end

    # ── TransferOut routing ───────────────────────────────────────────────────
    @testset "TransferOut routes entity to downstream zone" begin
        world   = SimWorld()
        fel     = FutureEventList()
        cfg1    = ZoneConfig(id=1, service_dist=deterministic_service(1.0),
                             arrival_rate=0.0, lookahead=0.5)
        cfg2    = ZoneConfig(id=2, service_dist=deterministic_service(1.0),
                             arrival_rate=0.0)
        configs = Dict(1 => cfg1, 2 => cfg2)
        build_world!(world, cfg1, cfg2)
        world.stats.warmup_complete = true
        rng   = MersenneTwister(42)
        clock = SimClock(Inf)

        entity_id = new_entity_id!(world)
        schedule!(fel, TransferOut(entity_id, 2, 0.5), 0.5)

        sim_loop!(world, fel, configs, clock, rng; t_end=5.0)

        @test world.stats.total_arrivals > 0   # zone 2 received arrival
    end

    @testset "Task 24D — ProcessComplete hybrid departure hook" begin
        @testset "Exit completion queues pending hybrid departure and preserves pipeline stats" begin
            world   = SimWorld()
            fel     = FutureEventList()
            cfg     = ZoneConfig(id=1, service_dist=deterministic_service(1.0), arrival_rate=0.0)
            configs = Dict(1 => cfg)
            build_world!(world, cfg)
            rng     = MersenneTwister(11)
            clock   = SimClock(Inf)
            pipe    = StatsPipeline(warmup=WARMUP_NONE)
            bufs    = HybridSyncBuffers(8)

            entity_id = new_entity_id!(world)
            bufs.d_agent_in_service[entity_id] = true
            schedule!(fel, EntityArrival(entity_id, 1, 0.0), 0.0)

            sim_loop!(world, fel, configs, clock, rng; t_end=5.0, pipeline=pipe, sync_bufs=bufs)

            @test bufs.pending_departures == [Int32(entity_id)]
            @test get_des_agent(world, entity_id) === nothing
            @test world.stats.total_arrivals == 1
            @test world.stats.total_departures == 1

            sm = sim_summary(pipe)
            @test sm.total_arrivals == 1
            @test sm.total_departures == 1
            @test sm.warmup_complete == true
        end

        @testset "Routed completion does not queue hybrid departure before DES exit" begin
            world   = SimWorld()
            fel     = FutureEventList()
            cfg1    = ZoneConfig(id=1, service_dist=deterministic_service(1.0), arrival_rate=0.0,
                                 routing=FixedRoute(2))
            cfg2    = ZoneConfig(id=2, service_dist=deterministic_service(1.0), arrival_rate=0.0)
            configs = Dict(1 => cfg1, 2 => cfg2)
            build_world!(world, cfg1, cfg2)
            rng     = MersenneTwister(17)
            bufs    = HybridSyncBuffers(8)

            entity_id = new_entity_id!(world)
            agent = DESAgent(0.0, 1, 0, 0.0)
            add_des_agent!(world, entity_id, agent)
            world.entry_times[entity_id] = 0.0
            zone1 = get_zone(world, 1)
            zone1.busy_servers = 1

            dispatch!(world, fel, configs, rng, ProcessComplete(entity_id, 1, 1.0), 1.0; sync_bufs=bufs)

            @test isempty(bufs.pending_departures)
            routed_agent = get_des_agent(world, entity_id)
            @test routed_agent !== nothing
            @test routed_agent.current_zone == 2
            next_ev = safe_dequeue!(fel)
            @test next_ev !== nothing
            @test next_ev[1].inner isa EntityArrival
            @test next_ev[1].inner.zone_id == 2
        end
    end

    # ── sim_loop! t_end boundary ─────────────────────────────────────────────
    @testset "sim_loop! respects t_end" begin
        world   = SimWorld()
        fel     = FutureEventList()
        cfg     = ZoneConfig(id=1, service_dist=exponential_service(2.0),
                             arrival_rate=1.0)
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        rng   = MersenneTwister(0)
        clock = SimClock(Inf)
        schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.1), 0.1)

        sim_loop!(world, fel, configs, clock, rng; t_end=10.0)

        @test world.time <= 10.0
    end

    # ── Wq tracking correctness via M/M/1 Little's Law ───────────────────────
    @testset "Wq + 1/μ ≈ W for M/M/1 (Little's Law consistency)" begin
        λ = 2.0; μ = 5.0; ρ = λ/μ   # ρ = 0.4
        stats = run_mm1!(λ, μ; n_arrivals=15_000, seed=13)
        sm    = sim_summary(stats)
        # By Little's Law: W = Wq + E[S] = Wq + 1/μ
        @test abs((sm.Wq + 1/μ) - sm.W) / sm.W < 0.05   # within 5%
        # Wq should now be correctly tracked (not 0)
        @test sm.Wq > 0.0
        @test sm.Wq < sm.W
    end

end  # @testset "SimDES"

# ═══════════════════════════════════════════════════════════════════════════════
# SPRINT 2C — Medium DES Scenarios (DES-M-01..07)
# ═══════════════════════════════════════════════════════════════════════════════

@testset "Sprint 2C — Medium DES Scenarios" begin

    # ── DES-M-01: Tandem Queue (Jackson's theorem) ───────────────────────────
    @testset "DES-M-01: Tandem queue — W_total ≈ 1.5 (±20%)" begin
        r = run_tandem!(λ=1.0, μ1=2.0, μ2=3.0, n_arrivals=8_000, seed=42)
        # Jackson's theorem: W_total = W₁ + W₂ = 1/(μ₁-λ) + 1/(μ₂-λ) = 1.0 + 0.5 = 1.5
        W_theory = 1/(2.0-1.0) + 1/(3.0-1.0)
        @test abs(r.W_total - W_theory) / W_theory < 0.20
        @test abs(r.W1 - 1.0) / 1.0 < 0.20    # node 1 sojourn
        @test abs(r.W2 - 0.5) / 0.5 < 0.20    # node 2 sojourn
        @test abs(r.util1 - 0.5) < 0.05        # node 1 utilisation ρ₁=0.5
        @test abs(r.util2 - 1/3) < 0.05        # node 2 utilisation ρ₂=0.333
        @test r.arrivals2 > 0                   # entities actually transferred
        @test abs(r.arrivals1 - r.arrivals2) < 0.10 * r.arrivals1  # departures ≈ arrivals
    end

    # ── DES-M-02: Jackson 4-node open network ────────────────────────────────
    @testset "DES-M-02: Jackson 4-node — utilisation matches M/M/1 (±20%)" begin
        r = run_jackson!(n_arrivals=5_000, seed=42)
        # Theory utilisation: ρᵢ = λᵢ/μᵢ
        for i in 1:4
            if r.arrivals[i] > 100    # skip nodes that got too few arrivals
                @test abs(r.utils[i] - r.theory_utils[i]) < 0.25
            end
        end
        # All nodes received entities via routing
        @test r.arrivals[3] > 0    # node 3 is downstream target
        @test r.arrivals[4] > 0    # node 4 is downstream target
        # Routing produces sensible Wq (not NaN, not negative)
        for i in 1:4
            if r.arrivals[i] > 100
                @test isfinite(r.Wqs[i])
                @test r.Wqs[i] >= 0.0
            end
        end
    end

    # ── DES-M-03: Priority Queue (non-preemptive HOL) ────────────────────────
    @testset "DES-M-03: Priority queue — empirical NP-HOL class waits" begin
        r = run_priority!(λ_H=0.3, λ_L=0.5, μ=1.0, n_arrivals=60_000, seed=42)
        @test r.Wq_H_theory < r.Wq_L_theory
        @test abs(r.util - 0.8) < 0.06
        @test isfinite(r.Wq_H_sim) && isfinite(r.Wq_L_sim)
        @test abs(r.Wq_H_sim - r.Wq_H_theory) / r.Wq_H_theory < 0.08
        @test abs(r.Wq_L_sim - r.Wq_L_theory) / r.Wq_L_theory < 0.08
        @test r.n_arrivals > 40_000
    end

    # ── DES-M-04: Machine with Failures ──────────────────────────────────────
    @testset "DES-M-04: Machine failures — availability ≈ 0.9091 (±0.03)" begin
        r = run_with_failures!(λ=1.5, μ=2.0, α=0.1, β=1.0, n_arrivals=30_000, seed=42)
        @test abs(r.theory_A - (1.0 / 1.1)) < 1e-6
        @test abs(sim_summary(r.pipeline).availability - r.theory_A) < 0.03
        @test abs(r.availability - r.theory_A) < 0.03
        @test r.total_departures + r.remaining_in_system == r.total_arrivals
        @test r.total_arrivals > 10_000
        @test r.W > 0.0
    end

    # ── DES-M-06: NHPP Time-Varying Arrivals ─────────────────────────────────
    @testset "DES-M-06: NHPP thinning — total arrivals within ±15% of expectation" begin
        r = run_nhpp!(n_periods=3, seed=42)
        # Thinning should produce Poisson arrivals matching the schedule
        @test r.actual_total > 0
        @test abs(r.ratio - 1.0) < 0.15    # within ±15% of expected total
        @test r.expected_total > 0.0
    end

    # ── DES-M-07: Fork-Join ──────────────────────────────────────────────────
    @testset "DES-M-07: Fork-join — E[join] > max(E[Sᵢ]) (Baccelli-Makowski)" begin
        r = run_forkjoin!(λ=0.8, μ1=2.0, μ2=3.0, μ3=1.5, n_orders=5_000, seed=42)
        # Baccelli-Makowski bound: E[max(S₁,S₂,S₃)] ≥ max(E[S₁], E[S₂], E[S₃])
        @test r.W_join > r.lower_bound * 0.90   # join time exceeds lower bound (±10%)
        @test r.n_completed > 1_000              # simulation actually ran
        @test isfinite(r.W_join)
        @test r.W_join > 0.0
    end

    # ── Routing correctness: ExitSystem, FixedRoute, ProbRoute ───────────────
    @testset "Phase 2C: Routing policy types compile and dispatch" begin
        @test ExitSystem()    isa RoutingPolicy
        @test FixedRoute(2)   isa RoutingPolicy
        @test ProbRoute([(2, 0.5)]) isa RoutingPolicy
        @test ForkJoinConfig([2,3], 0) isa ForkJoinConfig
    end

    # ── NHPP: ArrivalRateSchedule API ────────────────────────────────────────
    @testset "ArrivalRateSchedule: rate_at correctness" begin
        sched = ArrivalRateSchedule([0.0, 6.0, 12.0, 24.0], [1.0, 5.0, 0.5])
        @test rate_at(sched, 0.0) == 1.0
        @test rate_at(sched, 3.0) == 1.0
        @test rate_at(sched, 6.0) == 5.0
        @test rate_at(sched, 11.0) == 5.0
        @test rate_at(sched, 12.0) == 0.5
        @test rate_at(sched, 25.0) == 0.0   # past schedule end
        @test sched.λ_max == 5.0
    end

    # ── ProbRoute: sample_destination covers all outcomes ────────────────────
    @testset "ProbRoute: destination sampling correctness" begin
        rng = MersenneTwister(1)
        route = ProbRoute([(2, 0.30), (3, 0.40)])  # 30% exit (residual)
        samples = [sample_destination(route, rng) for _ in 1:1000]
        n2 = count(==(2), samples)
        n3 = count(==(3), samples)
        n_exit = count(isnothing, samples)
        @test n2 > 200 && n2 < 400    # ≈30%
        @test n3 > 300 && n3 < 500    # ≈40%
        @test n_exit > 200 && n_exit < 400  # ≈30% residual
    end

    # ── ZoneConfig: new fields have correct defaults ──────────────────────────
    @testset "ZoneConfig: new Phase 2C/2D fields and defaults" begin
        cfg = ZoneConfig(id=1, service_dist=exponential_service(2.0))
        @test cfg.routing          isa ExitSystem
        @test cfg.queue_discipline == FIFO          # default is FIFO enum value
        @test cfg.arrival          isa NoArrival    # no arrival_rate → NoArrival
        @test cfg.failures         isa NoFailure    # no failure_rate → NoFailure
        @test cfg.fork_join        === nothing

        # Legacy kwargs still accepted and auto-converted (backward compat)
        cfg2 = ZoneConfig(id=2, service_dist=exponential_service(1.0),
                          routing=FixedRoute(3), queue_discipline=:priority,
                          failure_rate=0.1, repair_rate=0.5)
        @test cfg2.routing          isa FixedRoute
        @test cfg2.queue_discipline == PRIORITY_HOL     # Symbol :priority → PRIORITY_HOL enum
        @test cfg2.failures         isa BernoulliFailure
        @test cfg2.failures.α       == 0.1              # failure_rate → BernoulliFailure.α
        @test cfg2.failures.β       == 0.5              # repair_rate  → BernoulliFailure.β

        # Typed ArrivalProcess kwargs (preferred form)
        cfg3 = ZoneConfig(id=3, service_dist=exponential_service(1.0),
                          arrival=PoissonArrival(2.5))
        @test cfg3.arrival isa PoissonArrival
        @test cfg3.arrival.rate == 2.5

        # Legacy arrival_rate kwarg auto-converts to PoissonArrival
        cfg4 = ZoneConfig(id=4, service_dist=exponential_service(1.0), arrival_rate=1.0)
        @test cfg4.arrival isa PoissonArrival
        @test cfg4.arrival.rate == 1.0

        # Typed FailureModel kwargs (preferred form)
        cfg5 = ZoneConfig(id=5, service_dist=exponential_service(1.0),
                          failures=BernoulliFailure(0.2, 2.0))
        @test cfg5.failures isa BernoulliFailure
        @test cfg5.failures.α == 0.2
        @test cfg5.failures.β == 2.0
    end


    # ── EntityArrival: backward-compatible with priority ──────────────────────
    @testset "EntityArrival: 3-arg backward compat + 4-arg priority" begin
        e1 = EntityArrival(UInt64(1), 1, 0.5)
        @test e1.priority == 0         # default = FIFO
        e2 = EntityArrival(UInt64(2), 1, 0.5, 5)
        @test e2.priority == 5
        @test e1.entity_id == UInt64(1)
    end

    # ── Task 20: optional StatsPipeline bridge in runners ───────────────────
    @testset "Task 20 — run_mm1! optional pipeline bridge" begin
        λ = 2.0
        μ = 4.0

        p = StatsPipeline(warmup=WARMUP_NONE)
        legacy_stats = run_mm1!(λ, μ; n_arrivals=20_000, seed=42, pipeline=p)

        # Backward-compatible return contract: runner still returns SimStats.
        @test legacy_stats isa SimStats

        sm = sim_summary(p)
        if !(sm.total_departures > 0 && sm.warmup_complete)
            _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task20_bridge_smoke")
        end
        @test sm.total_departures > 0
        @test sm.warmup_complete == true
        @test isfinite(sm.W) && sm.W > 0.0
        @test isfinite(sm.Wq) && sm.Wq >= 0.0
        @test isfinite(sm.L) && sm.L >= 0.0
        @test isfinite(sm.utilization)

        ok, _ = check_littles_law(sm; tol=0.20)
        ok || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task20_bridge_little")
        @test ok
    end

    # ── Task 21: StatsPipeline integration (SimDES + queueing theory) ──────
    @testset "Task 21 — StatsPipeline integration" begin
        λ = 2.0
        μ = 4.0
        ρ = λ / μ

        p = StatsPipeline(
            warmup=WARMUP_FIXED,
            warmup_n=2_000,
            sojourn_quantile=0.95,
            wait_quantile=0.95,
        )

        # Add P50/P95 custom collectors for explicit quantile monotonicity check.
        p50 = P2QuantileCollector(0.50)
        p95 = P2QuantileCollector(0.95)
        add_collector!(p, :W_p50, p50; trigger=:departure, extract=d -> d.sojourn)
        add_collector!(p, :W_p95, p95; trigger=:departure, extract=d -> d.sojourn)

        _ = run_mm1!(λ, μ; n_arrivals=60_000, seed=42, pipeline=p)
        sm = sim_summary(p)

        # Theory references for M/M/1
        L_th  = mm1_L(ρ)
        W_th  = mm1_W(μ, ρ)
        Wq_th = mm1_Wq(μ, ρ)

        # Diagnostic-first: print full stats before asserting when a condition fails.
        cond_L = isfinite(sm.L) && abs(sm.L - L_th) / L_th < 0.15
        cond_W = isfinite(sm.W) && abs(sm.W - W_th) / W_th < 0.15
        cond_Wq = isfinite(sm.Wq) && abs(sm.Wq - Wq_th) / Wq_th < 0.15
        cond_ρ = isfinite(sm.utilization) && abs(sm.utilization - ρ) < 0.05
        cond_L || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task21_mm1_L")
        cond_W || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task21_mm1_W")
        cond_Wq || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task21_mm1_Wq")
        cond_ρ || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task21_mm1_rho")
        @test cond_L
        @test cond_W
        @test cond_Wq
        @test cond_ρ

        ok_little, _ = check_littles_law(sm; tol=0.10)
        ok_little || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task21_littles_law")
        @test ok_little

        # Throughput should be close to λ for stable M/M/1.
        cond_thr = isfinite(sm.throughput) && abs(sm.throughput - λ) / λ < 0.10
        cond_thr || _debug_stats(sm; λ_expected=λ, μ_expected=μ, label="task21_throughput")
        @test cond_thr

        # Quantile sanity: P95 should be >= P50 for sojourn distribution.
        @test haskey(sm, :W_p50)
        @test haskey(sm, :W_p95)
        @test isfinite(sm.W_p50)
        @test isfinite(sm.W_p95)
        @test sm.W_p95 >= sm.W_p50
    end

    @testset "Task 21 — warmup semantics" begin
        λ = 1.0
        μ = 2.0

        # WARMUP_NONE: immediate collection from first observations.
        p_none = StatsPipeline(warmup=WARMUP_NONE)
        _ = run_mm1!(λ, μ; n_arrivals=5_000, seed=7, pipeline=p_none)
        sm_none = sim_summary(p_none)
        @test sm_none.warmup_complete == true
        @test isfinite(sm_none.W)
        @test isfinite(sm_none.Wq)

        # WARMUP_FIXED with threshold larger than produced departures: remains closed.
        p_fixed_closed = StatsPipeline(warmup=WARMUP_FIXED, warmup_n=10_000)
        _ = run_mm1!(λ, μ; n_arrivals=2_000, seed=7, pipeline=p_fixed_closed)
        sm_closed = sim_summary(p_fixed_closed)
        @test sm_closed.warmup_complete == false
        @test isnan(sm_closed.W)
        @test isnan(sm_closed.Wq)
        @test isnan(sm_closed.L)

        # WARMUP_FIXED with reachable threshold: opens and records stats.
        p_fixed_open = StatsPipeline(warmup=WARMUP_FIXED, warmup_n=500)
        _ = run_mm1!(λ, μ; n_arrivals=8_000, seed=7, pipeline=p_fixed_open)
        sm_open = sim_summary(p_fixed_open)
        @test sm_open.warmup_complete == true
        @test isfinite(sm_open.W)
        @test isfinite(sm_open.Wq)
        @test isfinite(sm_open.L)
    end

    @testset "Queue disciplines (LIFO, SPT, EDD) & OP_PAUSE_CONVEYOR/OP_RESUME_CONVEYOR" begin
        # 1. LIFO: simultaneous burst while server is busy -> LIFO pops last arrival first
        let rng = MersenneTwister(11)
            world = SimWorld()
            fel = FutureEventList()
            cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0), queue_discipline=LIFO)
            configs = Dict(1 => cfg)
            build_world!(world, cfg)
            clock = SimClock(Inf)
            for (k, t_arr) in enumerate((0.0, 0.1, 0.2, 0.3))
                schedule!(fel, EntityArrival(UInt64(k), 1, t_arr), t_arr)
            end
            sim_loop!(world, fel, configs, clock, rng; t_end=2.5)
            # At t=2.5: entity 1 exited at t=2.0, entity 4 (last in) entered service, [3, 2] remain in LIFO order
            @test world.zone_states[1].queue == UInt64[3, 2]
            @test world.zone_states[1].busy_servers == 1
        end

        # 2. SPT: shorter estimated_service enters service before longer queued items
        let rng = MersenneTwister(12)
            world = SimWorld()
            fel = FutureEventList()
            cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0), queue_discipline=SPT)
            configs = Dict(1 => cfg)
            build_world!(world, cfg)
            clock = SimClock(Inf)
            SimCore.set_entity_attribute!(world, UInt64(1), "service_time", 2.0)
            SimCore.set_entity_attribute!(world, UInt64(2), "service_time", 10.0)
            SimCore.set_entity_attribute!(world, UInt64(3), "service_time", 1.0)
            SimCore.set_entity_attribute!(world, UInt64(4), "service_time", 5.0)
            for (k, t_arr) in enumerate((0.0, 0.1, 0.2, 0.3))
                schedule!(fel, EntityArrival(UInt64(k), 1, t_arr), t_arr)
            end
            sim_loop!(world, fel, configs, clock, rng; t_end=2.5)
            # At t=2.5: entity 1 exited at t=2.0, entity 3 (service_time=1.0) entered service, [4, 2] remain
            @test world.zone_states[1].queue == UInt64[4, 2]
        end

        # 3. EDD: earliest due_date enters service first and reduces total tardiness vs FIFO
        let
            due_dates = [2.0, 10.0, 3.0, 4.0]
            function run_edd_or_fifo(disc)
                rng = MersenneTwister(13)
                world = SimWorld()
                fel = FutureEventList()
                cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0), queue_discipline=disc)
                configs = Dict(1 => cfg)
                build_world!(world, cfg)
                clock = SimClock(Inf)
                for k in 1:4
                    SimCore.set_entity_attribute!(world, UInt64(k), "due_date", due_dates[k])
                    schedule!(fel, EntityArrival(UInt64(k), 1, 0.05 * (k - 1)), 0.05 * (k - 1))
                end
                eng = SerialDESEngine(fel)
                step_des_engine_until!(eng, world, configs, 2.5; rng=rng)
                q_mid = copy(world.zone_states[1].queue)
                step_des_engine_until!(eng, world, configs, 10.0; rng=rng)
                return q_mid, world.stats.total_departures
            end
            q_edd, dep_edd = run_edd_or_fifo(EDD)
            q_fifo, dep_fifo = run_edd_or_fifo(FIFO)
            @test dep_edd == 4 && dep_fifo == 4
            # Under EDD: entity 1 exits at t=2.0, entity 3 (due=3.0) enters service, leaving [4, 2]
            @test q_edd == UInt64[4, 2]
            @test q_fifo == UInt64[3, 4]
        end

        # 4. OP_PAUSE_CONVEYOR / OP_RESUME_CONVEYOR bytecode hooks shift exit time cleanly
        let rng = MersenneTwister(14)
            world = SimWorld()
            fel = FutureEventList()
            cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(1.0))
            configs = Dict(1 => cfg)
            build_world!(world, cfg)
            clock = SimClock(Inf)
            schedule!(fel, EntityArrival(UInt64(1), 1, 0.0), 0.0)
            eng = SerialDESEngine(fel)
            step_des_engine_until!(eng, world, configs, 0.5; rng=rng)
            @test world.stats.total_departures == 0

            ctx = SimCore.HookContext(world, UInt64(0), 1, "z1", 0.5; fel=fel, configs=configs)
            push!(ctx.commands, SimCore.HookCommand(SimCore.OP_PAUSE_CONVEYOR; target_id=1))
            SimDES.apply_hook_commands!(world, fel, configs, rng, ctx)
            @test world.zone_states[1].is_paused == true

            # Advance past original t=1.0 completion while paused -> must NOT depart
            step_des_engine_until!(eng, world, configs, 2.5; rng=rng)
            @test world.stats.total_departures == 0

            ctx2 = SimCore.HookContext(world, UInt64(0), 1, "z1", 2.5; fel=fel, configs=configs)
            push!(ctx2.commands, SimCore.HookCommand(SimCore.OP_RESUME_CONVEYOR; target_id=1))
            SimDES.apply_hook_commands!(world, fel, configs, rng, ctx2)
            @test world.zone_states[1].is_paused == false

            # Remaining 0.5s finishes at t=3.0
            step_des_engine_until!(eng, world, configs, 3.1; rng=rng)
            @test world.stats.total_departures == 1
        end
    end

end  # Sprint 2C testset

@testset "Wave 1 (M-07): Unhandled HookOpCode Dispatch Parity" begin
    # 1. OP_HOLD_ENTITY & OP_RELEASE_ENTITY (held separately from zone.parked)
    let rng = MersenneTwister(101)
        world = SimWorld()
        fel = FutureEventList()
        cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0))
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0), 0.0)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 0.5; rng=rng)
        @test world.zone_states[1].busy_servers == 1

        ctx_h = SimCore.HookContext(world, UInt64(1), 1, "z1", 0.5; fel=fel, configs=configs)
        push!(ctx_h.commands, SimCore.HookCommand(SimCore.OP_HOLD_ENTITY; target_id=1, int_arg=1))
        SimDES.apply_hook_commands!(world, fel, configs, rng, ctx_h)
        @test get(world.held_entities, UInt64(1), 0) == 1
        @test isempty(world.zone_states[1].parked)
        @test world.zone_states[1].busy_servers == 0

        # Advancing past t=2.0 must NOT release or complete held entity 1
        step_des_engine_until!(eng, world, configs, 3.0; rng=rng)
        @test world.stats.total_departures == 0

        ctx_r = SimCore.HookContext(world, UInt64(1), 1, "z1", 3.0; fel=fel, configs=configs)
        push!(ctx_r.commands, SimCore.HookCommand(SimCore.OP_RELEASE_ENTITY; target_id=1, int_arg=0))
        SimDES.apply_hook_commands!(world, fel, configs, rng, ctx_r)
        @test !haskey(world.held_entities, UInt64(1))
        step_des_engine_until!(eng, world, configs, 3.5; rng=rng)
        @test world.stats.total_departures == 1
    end

    # 2. OP_PREEMPT_SERVER works even with NoFailure() and resumes preempted work on completion
    let rng = MersenneTwister(102)
        world = SimWorld()
        fel = FutureEventList()
        cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(4.0)) # NoFailure()
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0), 0.0)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 1.0; rng=rng)
        @test length(world.zone_states[1].in_service) == 1

        ctx_p = SimCore.HookContext(world, UInt64(0), 1, "z1", 1.0; fel=fel, configs=configs)
        push!(ctx_p.commands, SimCore.HookCommand(SimCore.OP_PREEMPT_SERVER; target_id=1))
        SimDES.apply_hook_commands!(world, fel, configs, rng, ctx_p)
        @test world.zone_states[1].busy_servers == 0
        @test length(world.zone_states[1].preempted) == 1
        @test world.zone_states[1].preempted[1][2] ≈ 3.0

        # Arrival of high-priority entity 2 runs for 4.0s (until t=5.0), then preempted entity 1 resumes (+3.0s -> t=8.0)
        schedule!(fel, EntityArrival(UInt64(2), 1, 1.0), 1.0)
        step_des_engine_until!(eng, world, configs, 6.0; rng=rng)
        @test world.stats.total_departures == 1
        step_des_engine_until!(eng, world, configs, 8.5; rng=rng)
        @test world.stats.total_departures == 2
    end

    # 3. OP_SET_DISTANCE, OP_SEIZE_CAPACITY, OP_RELEASE_CAPACITY (wakes queue), Crowd/VisualFX forwarding
    let rng = MersenneTwister(103)
        world = SimWorld()
        fel = FutureEventList()
        cfg = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0), conveyor_mode=:free_flow)
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        world.zone_states[1].is_conveyor = true
        world.zone_states[1].path_length = 10.0
        world.zone_states[1].nominal_speed = 1.0
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.0), 0.0)
        schedule!(fel, EntityArrival(UInt64(2), 1, 0.1), 0.1)
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 0.5; rng=rng)
        @test world.zone_states[1].queue_length == 1

        # Warp entity 1 near end (9.0m of 10.0m at 1 m/s -> completes at t=1.5 instead of t=10.0)
        ctx_d = SimCore.HookContext(world, UInt64(1), 1, "z1", 0.5; fel=fel, configs=configs)
        k_warped = get(world.entity_kinematics, UInt64(1), nothing)
        if k_warped !== nothing
            k_warped.base_distance = clamp(9.0, 0.0, k_warped.path_length)
            k_warped.last_update_time = ctx_d.t
        end
        push!(ctx_d.commands, SimCore.HookCommand(SimCore.OP_SET_DISTANCE; target_id=Int64(1), float_arg=9.0))
        SimDES.apply_hook_commands!(world, fel, configs, rng, ctx_d)
        step_des_engine_until!(eng, world, configs, 1.6; rng=rng)
        @test world.stats.total_departures == 1

        # Seize & Release capacity wakes queued items
        ctx_cap = SimCore.HookContext(world, UInt64(0), 1, "z1", 1.6; fel=fel, configs=configs)
        push!(ctx_cap.commands, SimCore.HookCommand(SimCore.OP_SEIZE_CAPACITY; target_id=1, int_arg=1))
        push!(ctx_cap.commands, SimCore.HookCommand(SimCore.OP_SET_PROCESS_MODE; target_id=1, sym_arg=:custom))
        push!(ctx_cap.commands, SimCore.HookCommand(SimCore.OP_SET_AGENT_SPEED; target_id=77, float_arg=2.2))
        push!(ctx_cap.commands, SimCore.HookCommand(SimCore.OP_SET_HUD_BANNER; str_arg="Alert", sym_arg=:warning))
        push!(ctx_cap.commands, SimCore.HookCommand(SimCore.OP_RELEASE_CAPACITY; target_id=1, int_arg=1))
        SimDES.apply_hook_commands!(world, fel, configs, rng, ctx_cap)
        @test world.zone_states[1].process_mode === :custom
        @test length(world.crowd_commands) == 1
        @test length(world.visual_fx_commands) == 1
    end
end

# ── Phase 1 PDES Foundation Tests (FlatBinaryMinHeap, EventKey, Per-Zone RNG) ──
include("test_flat_fel_and_eventkey.jl")

# ── Phase 2 Conservative PDES Core Tests (SubModel, Promise, SyncEvent, Engine) ──
include("test_pdes_engine.jl")

# ── Phase 3B PDES Capability Traits & Control Bindings ────────────────────────
include("test_pdes_traits_and_control.jl")

# ── Optional Extension Tests ──────────────────────────────────────────────────
include("test_makie_ext.jl")

# ── README Snippets Verification ──────────────────────────────────────────────
include("test_readme_snippets.jl")
include("test_ext_event_lifecycle.jl")
include("test_dead_end_blocking.jl")
include("test_v22a_manufacturing_mechanics.jl")
include("test_v22b_flow_blocks.jl")
include("test_v22c_material_handling.jl")
include("test_bm3_extensions.jl")
include("test_trace.jl")
include("test_comprehensive_coverage.jl")
