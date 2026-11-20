using Test
using Random
using Distributions: Exponential
using SimCore
using SimDES

# Phase 1B: ErsDESEngine — SimDES zone networks executed by the InControl ERS engine.
# Skipped when libers-engine.so is absent or HERMES_SKIP_ERS=1.

function _ers_mk_world(cfgs::Vector{ZoneConfig}; seed::Integer, delays = Dict{Tuple{Int,Int},Float64}())
    world = SimWorld(seed = seed, use_zone_rngs = true, use_partitioned_entity_ids = true)
    configs = Dict{Int, ZoneConfig}(c.id => c for c in cfgs)
    build_world!(world, cfgs...)
    world.stats.warmup_complete = true
    for z in keys(configs)
        world.zone_stats[z].warmup_complete = true
    end
    s0 = SimStats(); s0.warmup_complete = true
    world.zone_stats[0] = s0
    for ((u, v), d) in delays
        set_wire_delay!(world, u, v, d)
    end
    return world, configs
end

function _ers_run_serial(cfgs, T; seed, delays = Dict{Tuple{Int,Int},Float64}(), frame = 10.0)
    world, configs = _ers_mk_world(cfgs; seed = seed, delays = delays)
    fel = FutureEventList(deterministic_mode = true)
    for (zid, cfg) in configs
        cfg.arrival isa PoissonArrival || continue
        t1 = rand(get_zone_rng(world, zid), Exponential(1.0 / cfg.arrival.rate))
        schedule!(fel, EntityArrival(new_entity_id!(world, zid), zid, t1), t1)
    end
    eng = SerialDESEngine(fel; deterministic_mode = true)
    t = 0.0
    while t < T
        t = min(T, t + frame)
        step_des_engine_until!(eng, world, configs, t)
    end
    return world
end

function _ers_run_ers(cfgs, T, parts; seed, delays = Dict{Tuple{Int,Int},Float64}(), frame = 10.0)
    world, configs = _ers_mk_world(cfgs; seed = seed, delays = delays)
    eng = ErsDESEngine(world, configs, parts; seed = seed)
    t = 0.0
    while t < T
        t = min(T, t + frame)
        step_des_engine_until!(eng, world, configs, t)
    end
    close(eng)
    return world, eng
end

_util(world, z) = utilization(world.zone_stats[z])
_thr(world, z, T) = world.zone_stats[z].total_departures / T

function _tandem_cfgs()
    return [ZoneConfig(id = 1, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(2), arrival_rate = 3.5),
            ZoneConfig(id = 2, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(3)),
            ZoneConfig(id = 3, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(4)),
            ZoneConfig(id = 4, num_servers = 2, service_dist = exponential_service(5.0), routing = ExitSystem())]
end
const _TANDEM_DELAYS = Dict((1, 2) => 0.2, (2, 3) => 0.2, (3, 4) => 0.2)

if get(ENV, "HERMES_SKIP_ERS", "0") == "1" || !SimDES.ERS.ers_available()
    @info "Skipping ErsDESEngine tests (ERS library not found or HERMES_SKIP_ERS=1)"
else
@testset "ErsDESEngine (Phase 1B)" begin

    @testset "M/M/1 against queueing theory" begin
        λ, μ, T = 2.0, 4.0, 20_000.0
        ρ = λ / μ
        cfg = [ZoneConfig(id = 1, num_servers = 1, service_dist = exponential_service(μ), arrival_rate = λ)]
        world, eng = _ers_run_ers(cfg, T, [[1]]; seed = 42, frame = 50.0)
        sm = sim_summary(world.zone_stats[1])
        @test abs(sm.L - ρ / (1 - ρ)) / (ρ / (1 - ρ)) < 0.10
        @test abs(sm.W - 1 / (μ - λ)) / (1 / (μ - λ)) < 0.08
        @test abs(sm.utilization - ρ) < 0.03
        @test abs(sm.total_arrivals / T - λ) / λ < 0.03
        @test eng.total_events > 0
        @info "ERS M/M/1" L = sm.L W = sm.W util = sm.utilization events = eng.total_events
    end

    @testset "4-partition tandem with transit delays matches SerialDESEngine" begin
        T = 5_000.0
        w_ser = _ers_run_serial(_tandem_cfgs(), T; seed = 777, delays = _TANDEM_DELAYS)
        w_ers, eng = _ers_run_ers(_tandem_cfgs(), T, [[1], [2], [3], [4]]; seed = 777,
                                  delays = _TANDEM_DELAYS, frame = 1.0)
        @test length(eng.partitions) == 4
        @test length(eng.promises) == 3
        @test all(==(SimDES.ERS.to_ticks(0.2, eng.precision)), values(eng.promises))
        for z in 1:4
            @test abs(_util(w_ers, z) - _util(w_ser, z)) < 0.03
        end
        @test abs(_thr(w_ers, 4, T) - _thr(w_ser, 4, T)) / _thr(w_ser, 4, T) < 0.05
        W_ers = mean_sojourn_time(w_ers.zone_stats[0])
        W_ser = mean_sojourn_time(w_ser.zone_stats[0])
        @test abs(W_ers - W_ser) / W_ser < 0.10
        # End-to-end sojourn includes the three 0.2 s transits.
        @test W_ers > 0.6
        # Both engines draw from identical per-zone Xoshiro streams in the same order, so
        # the ERS run reproduces the SimDES sample path up to 1 µs tick quantization.
        for z in 0:4
            @test w_ers.zone_stats[z].total_departures == w_ser.zone_stats[z].total_departures
        end
        @test W_ers ≈ W_ser rtol = 1e-6
        @info "tandem" W_ers W_ser thr_ers = _thr(w_ers, 4, T) thr_ser = _thr(w_ser, 4, T)
    end

    @testset "Jackson network with feedback across partitions matches SerialDESEngine" begin
        T = 5_000.0
        cfgs() = [ZoneConfig(id = 1, num_servers = 2, service_dist = exponential_service(6.0),
                             routing = ProbRoute([(2, 0.6), (3, 0.4)]), arrival_rate = 4.0),
                  ZoneConfig(id = 2, num_servers = 2, service_dist = exponential_service(5.0),
                             routing = ProbRoute([(4, 0.8), (1, 0.2)])),
                  ZoneConfig(id = 3, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(4)),
                  ZoneConfig(id = 4, num_servers = 2, service_dist = exponential_service(7.0),
                             routing = ProbRoute([(nothing, 0.85), (2, 0.15)]))]
        delays = Dict((1, 2) => 0.15, (1, 3) => 0.20, (2, 4) => 0.15, (2, 1) => 0.25, (3, 4) => 0.15, (4, 2) => 0.20)
        w_ser = _ers_run_serial(cfgs(), T; seed = 99, delays = delays)
        w_ers, eng = _ers_run_ers(cfgs(), T, [[1], [2], [3], [4]]; seed = 99, delays = delays, frame = 2.0)
        @test length(eng.promises) == 6
        for z in 1:4
            @test abs(_util(w_ers, z) - _util(w_ser, z)) < 0.04
        end
        sys_thr(w) = w.zone_stats[0].sojourn_time_samples / T
        @test abs(sys_thr(w_ers) - sys_thr(w_ser)) / sys_thr(w_ser) < 0.05
        @test abs(sys_thr(w_ers) - 4.0) / 4.0 < 0.05     # flow balance: exits = external arrivals
        @info "jackson" W_ers = mean_sojourn_time(w_ers.zone_stats[0]) W_ser = mean_sojourn_time(w_ser.zone_stats[0]) exits_ers = w_ers.zone_stats[0].sojourn_time_samples exits_ser = w_ser.zone_stats[0].sojourn_time_samples
    end

    @testset "deterministic and independent of frame size" begin
        T = 500.0
        w_a, _ = _ers_run_ers(_tandem_cfgs(), T, [[1], [2], [3], [4]]; seed = 5, delays = _TANDEM_DELAYS, frame = 1.0)
        w_b, _ = _ers_run_ers(_tandem_cfgs(), T, [[1], [2], [3], [4]]; seed = 5, delays = _TANDEM_DELAYS, frame = 25.0)
        w_c, _ = _ers_run_ers(_tandem_cfgs(), T, [[1, 2], [3, 4]]; seed = 5, delays = _TANDEM_DELAYS, frame = 7.0)
        for z in 0:4
            a, b, c = w_a.zone_stats[z], w_b.zone_stats[z], w_c.zone_stats[z]
            @test a.total_arrivals == b.total_arrivals == c.total_arrivals
            @test a.total_departures == b.total_departures == c.total_departures
            @test a.sojourn_time_sum ≈ b.sojourn_time_sum rtol = 1e-12
            @test a.sojourn_time_sum ≈ c.sojourn_time_sum rtol = 1e-12
        end
    end

    @testset "world state is synchronized for the GUI" begin
        cfgs = [ZoneConfig(id = 1, num_servers = 1, service_dist = exponential_service(1.0), routing = FixedRoute(2), arrival_rate = 0.9),
                ZoneConfig(id = 2, num_servers = 1, service_dist = exponential_service(1.2), routing = ExitSystem())]
        world, configs = _ers_mk_world(cfgs; seed = 3, delays = Dict((1, 2) => 1.0))
        eng = ErsDESEngine(world, configs, [[1], [2]]; seed = 3)
        step_des_engine_until!(eng, world, configs, 300.0)
        @test world.time == 300.0
        in_zone = Dict(1 => 0, 2 => 0)
        for (_, ag) in world.des_agents
            in_zone[ag.current_zone] += 1
        end
        for z in 1:2
            zs = world.zone_states[z]
            @test in_zone[z] == zs.queue_length + zs.busy_servers
            @test length(zs.queue) == zs.queue_length
        end
        @test all(haskey(world.entry_times, uid) for uid in keys(world.des_agents))
        close(eng)
    end

    @testset "free-flow conveyor enforces inlet spacing and zero overlap" begin
        conv = [
            ZoneConfig(id = 1, arrival_rate = 1.0, service_dist = deterministic_service(4.0),
                       num_servers = 16, capacity = 16, routing = ExitSystem(),
                       is_conveyor = true, conveyor_mode = :free_flow,
                       conveyor_pitch = 0.48, conveyor_gap = 0.12,
                       path_length = 8.0, nominal_speed = 2.0),
        ]
        w, c = _ers_mk_world(conv; seed = 5)
        eng = ErsDESEngine(w, c)
        min_pitch = 0.48 + 0.12
        for t in 5.0:1.0:100.0
            step_des_engine_until!(eng, w, c, t)
            dists = sort!([SimCore.kinematics_distance(k, t) for k in values(w.entity_kinematics)]; rev = true)
            for i in 1:(length(dists) - 1)
                @test (dists[i] - dists[i + 1]) >= min_pitch - 1e-5
            end
        end
        @test w.zone_stats[1].total_departures > 75
        @test mean_sojourn_time(w.zone_stats[1]) >= 4.0 - 1e-4
        close(eng)
    end

    @testset "accumulating conveyor packs behind busy machine without overlap" begin
        # Fast arrivals onto an 8m accumulating belt (2 m/s, 0.48m tote + 0.14m gap = 0.62m pitch)
        # feeding a slow single-server machine (capacity = 1, 2.5s service) so totes visibly accumulate!
        cfgs = [
            ZoneConfig(id = 1, arrival_rate = 1.2, service_dist = deterministic_service(4.0),
                       num_servers = 12, capacity = 12, routing = FixedRoute(2),
                       is_conveyor = true, conveyor_mode = :accumulating,
                       conveyor_pitch = 0.48, conveyor_gap = 0.14,
                       path_length = 8.0, nominal_speed = 2.0),
            ZoneConfig(id = 2, num_servers = 1, capacity = 1,
                       service_dist = deterministic_service(2.5), routing = ExitSystem()),
        ]
        w, c = _ers_mk_world(cfgs; seed = 9)
        eng = ErsDESEngine(w, c, [[1, 2]])
        min_pitch = 0.48 + 0.14
        saw_accumulated = false
        for t in 2.0:1.0:40.0
            step_des_engine_until!(eng, w, c, t)
            ks = [k for k in values(w.entity_kinematics) if k.zone_id == 1]
            dists = sort!([SimCore.kinematics_distance(k, t) for k in ks]; rev = true)
            for i in 1:(length(dists) - 1)
                @test (dists[i] - dists[i + 1]) >= min_pitch - 1e-5
            end
            n_stopped = count(k -> k.current_speed == 0.0, ks)
            n_stopped >= 2 && (saw_accumulated = true)
        end
        @test saw_accumulated
        @test w.zone_stats[2].total_departures >= 10
        close(eng)
    end

    @testset "runtime routing override and hazard avoidance (Phase 1C)" begin
        cfgs = [
            ZoneConfig(id = 1, num_servers = 4, service_dist = deterministic_service(0.2),
                       routing = ProbRoute([(2, 0.7), (3, 0.3)]), arrival_rate = 4.0),
            ZoneConfig(id = 2, num_servers = 4, service_dist = deterministic_service(0.2),
                       routing = ExitSystem()),
            ZoneConfig(id = 3, num_servers = 4, service_dist = deterministic_service(0.2),
                       routing = ExitSystem()),
        ]
        w, c = _ers_mk_world(cfgs; seed = 77)
        eng = ErsDESEngine(w, c)
        step_des_engine_until!(eng, w, c, 20.0)
        z2_before = w.zone_stats[2].total_arrivals
        z3_before = w.zone_stats[3].total_arrivals
        @test z2_before > 20 && z3_before > 5

        ov = reroute_ers_avoid_zones!(eng, [2])
        @test haskey(ov, 1)
        @test ov[1] isa FixedRoute && ov[1].to == 3

        step_des_engine_until!(eng, w, c, 40.0)
        z2_after = w.zone_stats[2].total_arrivals
        z3_after = w.zone_stats[3].total_arrivals
        # No new arrivals routed into hazard zone 2 after the override
        @test z2_after == z2_before
        @test z3_after - z3_before > 50
        close(eng)
    end

    @testset "unsupported models are rejected, not approximated" begin
        conv = [ZoneConfig(id = 1, arrival_rate = 1.0, routing = ExitSystem(),
                           is_conveyor = true, conveyor_mode = :indexing)]
        w, c = _ers_mk_world(conv; seed = 1)
        @test_throws ArgumentError ErsDESEngine(w, c)
        prio = [ZoneConfig(id = 1, arrival_rate = 1.0, queue_discipline = PRIORITY_HOL)]
        w, c = _ers_mk_world(prio; seed = 1)
        @test_throws ArgumentError ErsDESEngine(w, c)
        # A zero-delay edge cannot cross a partition (no lookahead for the promise).
        w, c = _ers_mk_world(_tandem_cfgs(); seed = 1)
        @test_throws ArgumentError ErsDESEngine(w, c, [[1], [2, 3, 4]])
        # Overlapping or incomplete partitions.
        w, c = _ers_mk_world(_tandem_cfgs(); seed = 1, delays = _TANDEM_DELAYS)
        @test_throws ArgumentError ErsDESEngine(w, c, [[1, 2], [2, 3, 4]])
        @test_throws ArgumentError ErsDESEngine(w, c, [[1, 2], [3]])
    end
end
end
