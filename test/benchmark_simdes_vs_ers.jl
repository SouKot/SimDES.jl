# Phase 2D: Head-to-Head Benchmark & Determinism Suite (`SimDES` vs `ERS 0.8.1`)
#
# Run:
#   julia -t 16 --project=ABM/packages/SimDES ABM/packages/SimDES/test/benchmark_simdes_vs_ers.jl

using SimCore
using SimDES
using Random
using Distributions: Exponential
using Test

const HAS_ERS = try
    get(ENV, "HERMES_SKIP_ERS", "0") != "1" && SimDES.ERS.ers_available()
catch
    false
end

@inline function _mk_bench_world(cfgs::Vector{ZoneConfig}; seed::Integer, delays = Dict{Tuple{Int, Int}, Float64}())
    world = SimWorld(seed = seed, use_zone_rngs = true, use_partitioned_entity_ids = true)
    configs = Dict{Int, ZoneConfig}(c.id => c for c in cfgs)
    build_world!(world, cfgs...)
    world.stats.warmup_complete = true
    for z in keys(configs)
        world.zone_stats[z].warmup_complete = true
    end
    s0 = SimStats()
    s0.warmup_complete = true
    world.zone_stats[0] = s0
    for ((u, v), d) in delays
        set_wire_delay!(world, u, v, d)
    end
    return world, configs
end

function _seed_external_arrivals!(world::SimWorld, fel::FutureEventList, configs::Dict{Int, ZoneConfig})
    for zid in sort!(collect(keys(configs)))
        cfg = configs[zid]
        cfg.arrival isa PoissonArrival || continue
        t1 = rand(get_zone_rng(world, zid), Exponential(1.0 / cfg.arrival.rate))
        schedule!(fel, EntityArrival(new_entity_id!(world, zid), zid, t1), t1)
    end
end

function _step_loop!(eng::AbstractDESEngine, world::SimWorld, configs::Dict{Int, ZoneConfig},
                     t_start::Float64, t_end::Float64, frame::Float64)
    t = t_start
    while t < t_end
        t = min(t_end, t + frame)
        step_des_engine_until!(eng, world, configs, t)
    end
    return world
end

function _run_serial(cfgs::Vector{ZoneConfig}, T::Float64; seed::Integer = 1,
                     delays = Dict{Tuple{Int, Int}, Float64}(), frame::Float64 = 100.0)
    world, configs = _mk_bench_world(cfgs; seed = seed, delays = delays)
    fel = FutureEventList(deterministic_mode = true)
    _seed_external_arrivals!(world, fel, configs)
    eng = SerialDESEngine(fel; deterministic_mode = true)
    _step_loop!(eng, world, configs, 0.0, T, frame)
    return world, eng
end

function _run_pdes(cfgs::Vector{ZoneConfig}, parts::Vector{Vector{Int}}, T::Float64; seed::Integer = 1,
                   delays = Dict{Tuple{Int, Int}, Float64}(), frame::Float64 = 100.0,
                   n_workers::Int = Threads.nthreads(), force_parallel::Bool = true)
    world, configs = _mk_bench_world(cfgs; seed = seed, delays = delays)
    fel = FutureEventList(deterministic_mode = true)
    _seed_external_arrivals!(world, fel, configs)
    eng = ConservativePDESEngine(
        world, configs, parts;
        initial_fel = fel, n_workers = n_workers, force_parallel = force_parallel, seed = seed,
    )
    _step_loop!(eng, world, configs, 0.0, T, frame)
    return world, eng
end

function _run_ers(cfgs::Vector{ZoneConfig}, parts::Vector{Vector{Int}}, T::Float64; seed::Integer = 1,
                  delays = Dict{Tuple{Int, Int}, Float64}(), frame::Float64 = 100.0)
    world, configs = _mk_bench_world(cfgs; seed = seed, delays = delays)
    eng = ErsDESEngine(world, configs, parts; seed = seed)
    _step_loop!(eng, world, configs, 0.0, T, frame)
    total_ev = eng.total_events
    close(eng)
    return world, total_ev
end

# ── Network Builders ──────────────────────────────────────────────────────────

function _mm1_cfgs(λ::Float64, μ::Float64)
    return [ZoneConfig(id = 1, num_servers = 1, service_dist = exponential_service(μ),
                       routing = ExitSystem(), arrival_rate = λ)]
end

function _mmc_cfgs(c::Int, λ::Float64, μ::Float64)
    return [ZoneConfig(id = 1, num_servers = c, service_dist = exponential_service(μ),
                       routing = ExitSystem(), arrival_rate = λ)]
end

function _tandem4_cfgs()
    return (
        [ZoneConfig(id = 1, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(2), arrival_rate = 3.5),
         ZoneConfig(id = 2, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(3)),
         ZoneConfig(id = 3, num_servers = 2, service_dist = exponential_service(5.0), routing = FixedRoute(4)),
         ZoneConfig(id = 4, num_servers = 2, service_dist = exponential_service(5.0), routing = ExitSystem())],
        Dict((1, 2) => 0.2, (2, 3) => 0.2, (3, 4) => 0.2),
        [[1], [2], [3], [4]],
    )
end

function _facility64_cfgs()
    cfgs = ZoneConfig[]
    delays = Dict{Tuple{Int, Int}, Float64}()
    parts = [Int[] for _ in 1:4]
    for line in 1:16
        sm = cld(line, 4)
        base = (line - 1) * 4
        for s in 1:4
            zid = base + s
            push!(parts[sm], zid)
            rt = s < 4 ? FixedRoute(zid + 1) : ExitSystem()
            arr = s == 1 ? 3.5 : 0.0
            push!(cfgs, ZoneConfig(id = zid, num_servers = 2, service_dist = exponential_service(5.0),
                                   routing = rt, arrival_rate = arr))
            s < 4 && (delays[(zid, zid + 1)] = 0.2)
        end
    end
    return cfgs, delays, parts
end

function _wealth_of_rows_cfgs(n_rows::Int = 50, stations_per_row::Int = 10; arrival_rate::Float64 = 1.0, service_rate::Float64 = 2.0)
    cfgs = ZoneConfig[]
    delays = Dict{Tuple{Int, Int}, Float64}()
    parts = Vector{Vector{Int}}()
    sink_id = n_rows * stations_per_row + 1
    for r in 1:n_rows
        base = (r - 1) * stations_per_row
        row_zids = Int[]
        for s in 1:stations_per_row
            zid = base + s
            push!(row_zids, zid)
            rt = s < stations_per_row ? FixedRoute(zid + 1) : FixedRoute(sink_id)
            arr = s == 1 ? arrival_rate : 0.0
            push!(cfgs, ZoneConfig(id = zid, num_servers = 2, service_dist = exponential_service(service_rate),
                                   routing = rt, arrival_rate = arr))
            if s == stations_per_row
                delays[(zid, sink_id)] = 1.0
            end
        end
        push!(parts, row_zids)
    end
    push!(cfgs, ZoneConfig(id = sink_id, num_servers = 8, service_dist = exponential_service(Float64(n_rows) * arrival_rate),
                           routing = ExitSystem()))
    push!(parts, [sink_id])
    return cfgs, delays, parts, sink_id
end

println("==========================================================================")
println(" HERMES Phase 2D Benchmark Suite: Native SimDES vs ERS 0.8.1")
println(" Threads.nthreads() = ", Threads.nthreads(), " | Sys.CPU_THREADS = ", Sys.CPU_THREADS, " | HAS_ERS = ", HAS_ERS)
println("==========================================================================")

# ── 1. Single-Station M/M/1 & M/M/4 ───────────────────────────────────────────
println("\n--- [1] Single-Station M/M/1 (λ=2, μ=4, T=50,000s) & M/M/4 (λ=10, μ=4, T=50,000s) ---")

function _bench_single_station(label::String, cfgs::Vector{ZoneConfig}, T::Float64)
    # Warmup compile
    _run_serial(cfgs, 200.0; seed = 11, frame = 100.0)
    t_ser = @timed _run_serial(cfgs, T; seed = 11, frame = 100.0)
    w_s, e_s = t_ser.value
    ev_s = w_s.stats.total_events

    # Steady-state compiled step allocation check (past 20,000-sample SimStats ring fill)
    w_ss, cfg_ss = _mk_bench_world(cfgs; seed = 11)
    fel_ss = FutureEventList(deterministic_mode = true)
    _seed_external_arrivals!(w_ss, fel_ss, cfg_ss)
    eng_ss = SerialDESEngine(fel_ss; deterministic_mode = true)
    t_warm = max(2500.0, 22_000.0 / cfgs[1].arrival.rate)
    _step_loop!(eng_ss, w_ss, cfg_ss, 0.0, t_warm, 100.0)
    alloc_ss = @allocated _step_loop!(eng_ss, w_ss, cfg_ss, t_warm, t_warm + 1000.0, 100.0)
    @assert alloc_ss == 0 "Expected 0 steady-state allocations, got $alloc_ss bytes"

    println(rpad("  " * label * " SerialDESEngine", 42),
            " wall = ", lpad(round(t_ser.time; digits = 3), 6), " s",
            " | exits = ", w_s.zone_stats[0].sojourn_time_samples,
            " | ", round(Int, ev_s / t_ser.time), " ev/s",
            " | steady_alloc(1000s) = ", alloc_ss, " B")

    if HAS_ERS
        _run_ers(cfgs, [[1]], 200.0; seed = 11, frame = 100.0)
        t_ers = @timed _run_ers(cfgs, [[1]], T; seed = 11, frame = 100.0)
        w_e, _ = t_ers.value
        @assert abs(w_e.zone_stats[0].sojourn_time_samples - w_s.zone_stats[0].sojourn_time_samples) <= 10
        ev_e = w_e.stats.total_events
        println(rpad("  " * label * " ErsDESEngine (1p)", 42),
                " wall = ", lpad(round(t_ers.time; digits = 3), 6), " s",
                " | exits = ", w_e.zone_stats[0].sojourn_time_samples,
                " | ", round(Int, ev_e / t_ers.time), " ev/s",
                " | Serial vs ERS = ", round(t_ers.time / t_ser.time; digits = 2), "x")
    end
end

_bench_single_station("M/M/1", _mm1_cfgs(2.0, 4.0), 50_000.0)
_bench_single_station("M/M/4", _mmc_cfgs(4, 10.0, 4.0), 50_000.0)

# ── 2. 4-Zone Tandem & 64-Zone 4-SubModel Facility ────────────────────────────
println("\n--- [2] 4-Zone Tandem (T=50,000s) & 64-Zone 4-SubModel Facility (T=5,000s) ---")

c_t4, d_t4, p_t4 = _tandem4_cfgs()
_run_serial(c_t4, 200.0; delays = d_t4, frame = 100.0)
_run_pdes(c_t4, p_t4, 200.0; delays = d_t4, frame = 100.0, n_workers = min(4, Threads.nthreads()))
t_t4_ser = @elapsed (w_t4_ser, _) = _run_serial(c_t4, 50_000.0; delays = d_t4, frame = 100.0)
t_t4_p4  = @elapsed (w_t4_p4, _)  = _run_pdes(c_t4, p_t4, 50_000.0; delays = d_t4, frame = 100.0, n_workers = min(4, Threads.nthreads()))
@assert w_t4_ser.zone_stats[0].sojourn_time_samples == w_t4_p4.zone_stats[0].sojourn_time_samples
println("  [4-Zone Tandem T=50,000s] departures = ", w_t4_ser.zone_stats[0].sojourn_time_samples)
println("    SerialDESEngine (1T):          wall = ", round(t_t4_ser; digits = 3), " s  (~", round(Int, 2 * w_t4_ser.stats.total_arrivals / t_t4_ser), " station ev/s)")
println("    ConservativePDES (4p, 4T):     wall = ", round(t_t4_p4; digits = 3), " s  (~", round(Int, 2 * w_t4_p4.stats.total_arrivals / t_t4_p4), " station ev/s)")
if HAS_ERS
    _run_ers(c_t4, [[1, 2, 3, 4]], 200.0; delays = d_t4, frame = 100.0)
    _run_ers(c_t4, p_t4, 200.0; delays = d_t4, frame = 100.0)
    t_t4_e1 = @elapsed (w_t4_e1, _) = _run_ers(c_t4, [[1, 2, 3, 4]], 50_000.0; delays = d_t4, frame = 100.0)
    t_t4_e4 = @elapsed (w_t4_e4, _) = _run_ers(c_t4, p_t4, 50_000.0; delays = d_t4, frame = 100.0)
    println("    ErsDESEngine (1p):             wall = ", round(t_t4_e1; digits = 3), " s  (~", round(Int, 2 * w_t4_e1.stats.total_arrivals / t_t4_e1), " station ev/s)")
    println("    ErsDESEngine (4p, 4T):         wall = ", round(t_t4_e4; digits = 3), " s  (~", round(Int, 2 * w_t4_e4.stats.total_arrivals / t_t4_e4), " station ev/s)")
end

c_f64, d_f64, p_f64 = _facility64_cfgs()
_run_serial(c_f64, 100.0; delays = d_f64, frame = 100.0)
_run_pdes(c_f64, p_f64, 100.0; delays = d_f64, frame = 100.0, n_workers = min(4, Threads.nthreads()))
t_f64_ser = @elapsed (w_f64_ser, _) = _run_serial(c_f64, 5_000.0; delays = d_f64, frame = 100.0)
t_f64_p4  = @elapsed (w_f64_p4, _)  = _run_pdes(c_f64, p_f64, 5_000.0; delays = d_f64, frame = 100.0, n_workers = min(4, Threads.nthreads()))
@assert w_f64_ser.zone_stats[0].sojourn_time_samples == w_f64_p4.zone_stats[0].sojourn_time_samples
println("  [64-Zone 4-SubModel Facility T=5,000s] departures = ", w_f64_ser.zone_stats[0].sojourn_time_samples)
println("    SerialDESEngine (1T):          wall = ", round(t_f64_ser; digits = 3), " s  (~", round(Int, 2 * w_f64_ser.stats.total_arrivals / t_f64_ser), " station ev/s)")
println("    ConservativePDES (4p, 4T):     wall = ", round(t_f64_p4; digits = 3), " s  (~", round(Int, 2 * w_f64_p4.stats.total_arrivals / t_f64_p4), " station ev/s)")
if HAS_ERS
    _run_ers(c_f64, [collect(1:64)], 100.0; delays = d_f64, frame = 100.0)
    _run_ers(c_f64, p_f64, 100.0; delays = d_f64, frame = 100.0)
    t_f64_e1 = @elapsed (w_f64_e1, _) = _run_ers(c_f64, [collect(1:64)], 5_000.0; delays = d_f64, frame = 100.0)
    t_f64_e4 = @elapsed (w_f64_e4, _) = _run_ers(c_f64, p_f64, 5_000.0; delays = d_f64, frame = 100.0)
    println("    ErsDESEngine (1p):             wall = ", round(t_f64_e1; digits = 3), " s  (~", round(Int, 2 * w_f64_e1.stats.total_arrivals / t_f64_e1), " station ev/s)")
    println("    ErsDESEngine (4p, 4T):         wall = ", round(t_f64_e4; digits = 3), " s  (~", round(Int, 2 * w_f64_e4.stats.total_arrivals / t_f64_e4), " station ev/s) | PDES vs ERS(4p) = ", round(t_f64_e4 / t_f64_p4; digits = 2), "x")
end

# ── 3. 51-SubModel "Wealth of Rows" Parallel Benchmark ────────────────────────
println("\n--- [3] 51-SubModel 'Wealth of Rows' (50 rows x 10 stations + 1 sink = 501 zones, T=5,000s) ---")

c_wor, d_wor, p_wor, wor_sink = _wealth_of_rows_cfgs(50, 10; arrival_rate = 1.0, service_rate = 2.0)
T_wor = 5_000.0

_run_serial(c_wor, 100.0; delays = d_wor, frame = 100.0)
t_wor_ser = @elapsed (w_wor_ser, eng_wor_ser) = _run_serial(c_wor, T_wor; delays = d_wor, frame = 100.0)
exits_ref = w_wor_ser.zone_stats[0].sojourn_time_samples
arrs_ref = w_wor_ser.stats.total_arrivals
ev_ref = w_wor_ser.stats.total_events
println("  SerialDESEngine (1T):            wall = ", lpad(round(t_wor_ser; digits = 3), 6), " s | exits = ", exits_ref, " | ~", round(Int, 2 * arrs_ref / t_wor_ser), " station ev/s")

thread_counts = [nw for nw in (1, 2, 4, 8, 16) if nw <= Threads.nthreads()]
wor_pdes_times = Dict{Int, Float64}()
wor_pdes_worlds = Dict{Int, SimWorld}()
wor_pdes_engines = Dict{Int, ConservativePDESEngine}()

for nw in thread_counts
    _run_pdes(c_wor, p_wor, 100.0; delays = d_wor, frame = 100.0, n_workers = nw, force_parallel = nw > 1)
    res = @timed _run_pdes(c_wor, p_wor, T_wor; delays = d_wor, frame = 100.0, n_workers = nw, force_parallel = nw > 1)
    w_nw, e_nw = res.value
    wor_pdes_times[nw] = res.time
    wor_pdes_worlds[nw] = w_nw
    wor_pdes_engines[nw] = e_nw
    speedup_vs_serial = round(t_wor_ser / res.time; digits = 2)
    speedup_vs_1t = round(wor_pdes_times[1] / res.time; digits = 2)
    println("  ConservativePDES (51p, ", lpad(nw, 2), "T):     wall = ", lpad(round(res.time; digits = 3), 6),
            " s | exits = ", w_nw.zone_stats[0].sojourn_time_samples,
            " | ~", round(Int, 2 * w_nw.stats.total_arrivals / res.time), " station ev/s",
            " | ", speedup_vs_serial, "x vs Serial (", speedup_vs_1t, "x vs PDES-1T)")
end

# Steady-state PDES allocation check on 51-SubModel Wealth of Rows
w_woss, cfg_woss = _mk_bench_world(c_wor; seed = 1, delays = d_wor)
fel_woss = FutureEventList(deterministic_mode = true)
_seed_external_arrivals!(w_woss, fel_woss, cfg_woss)
eng_woss = ConservativePDESEngine(w_woss, cfg_woss, p_wor; initial_fel = fel_woss, n_workers = min(4, Threads.nthreads()), force_parallel = true)
_step_loop!(eng_woss, w_woss, cfg_woss, 0.0, 1000.0, 100.0)
alloc_wor_ss = @allocated step_des_engine_until!(eng_woss, w_woss, cfg_woss, 1100.0)
println("  ConservativePDES 51p steady-state step(100s) @allocated = ", alloc_wor_ss, " bytes")

if HAS_ERS
    _run_ers(c_wor, [collect(1:501)], 100.0; delays = d_wor, frame = 100.0)
    _run_ers(c_wor, p_wor, 100.0; delays = d_wor, frame = 100.0)
    t_wor_ers1 = @elapsed (w_wor_e1, _) = _run_ers(c_wor, [collect(1:501)], T_wor; delays = d_wor, frame = 100.0)
    t_wor_ersp = @elapsed (w_wor_ep, _) = _run_ers(c_wor, p_wor, T_wor; delays = d_wor, frame = 100.0)
    println("  ErsDESEngine (1p):               wall = ", lpad(round(t_wor_ers1; digits = 3), 6), " s | exits = ", w_wor_e1.zone_stats[0].sojourn_time_samples,
            " | ~", round(Int, 2 * w_wor_e1.stats.total_arrivals / t_wor_ers1), " station ev/s")
    println("  ErsDESEngine (51p, FreeEd 4T):   wall = ", lpad(round(t_wor_ersp; digits = 3), 6), " s | exits = ", w_wor_ep.zone_stats[0].sojourn_time_samples,
            " | ~", round(Int, 2 * w_wor_ep.stats.total_arrivals / t_wor_ersp), " station ev/s")
end

# ── 4. Memory Footprint per 10^5 Concurrent Entities ──────────────────────────
println("\n--- [4] Memory Footprint per 100,000 Concurrent Entities ---")
n_ent = 100_000
w_base = SimWorld(seed = 1, use_zone_rngs = true, use_partitioned_entity_ids = true)
c_mem = ZoneConfig(id = 1, num_servers = 1, service_dist = exponential_service(1.0), routing = ExitSystem())
build_world!(w_base, c_mem)
sz_base = Base.summarysize(w_base)

w_full = SimWorld(seed = 1, use_zone_rngs = true, use_partitioned_entity_ids = true)
build_world!(w_full, c_mem)
fel_mem = FutureEventList(deterministic_mode = true)
for i in 1:n_ent
    uid = new_entity_id!(w_full, 1)
    w_full.des_agents[uid] = DESAgent(Float64(i) * 0.01, 1, 0, Inf)
    w_full.entry_times[uid] = Float64(i) * 0.01
    schedule!(fel_mem, ProcessComplete(uid, 1, Float64(i) * 0.01 + 10.0), Float64(i) * 0.01 + 10.0)
end
sz_delta_world = Base.summarysize(w_full) - sz_base
sz_fel = Base.summarysize(fel_mem)
println("  World delta (100k DESAgent + entry_times):  ", round(sz_delta_world / (1024^2); digits = 2), " MB (", round(sz_delta_world / n_ent; digits = 1), " B/entity)")
println("  FutureEventList (100k PackedEvent nodes):  ", round(sz_fel / (1024^2); digits = 2), " MB (", round(sz_fel / n_ent; digits = 1), " B/event)")
println("  Combined live state (world + FEL):         ", round((sz_delta_world + sz_fel) / (1024^2); digits = 2), " MB (", round((sz_delta_world + sz_fel) / n_ent; digits = 1), " B/entity)")

# ── 5. Bit-for-Bit Determinism Verification Across Thread Counts ──────────────
println("\n--- [5] Bit-for-Bit Determinism Verification Across Thread Counts (", join(thread_counts, ", "), ") ---")
@testset "Phase 2D Benchmark Bit-for-Bit Determinism" begin
    w_ref = wor_pdes_worlds[1]
    e_ref = wor_pdes_engines[1]
    for nw in thread_counts
        w_nw = wor_pdes_worlds[nw]
        e_nw = wor_pdes_engines[nw]
        @test e_nw.total_events == e_ref.total_events == eng_wor_ser.total_events
        @test w_nw.stats.total_arrivals == w_ref.stats.total_arrivals == w_wor_ser.stats.total_arrivals
        @test w_nw.stats.total_departures == w_ref.stats.total_departures == w_wor_ser.stats.total_departures
        # Bit-for-bit identical global Float64 sums across all PDES thread counts (1, 2, 4, 8, 16)
        @test w_nw.stats.wait_time_sum == w_ref.stats.wait_time_sum
        @test w_nw.stats.sojourn_time_sum == w_ref.stats.sojourn_time_sum
        # IEEE 754 ULP-associative parity (~1e-14) vs SerialDESEngine global accumulator
        @test isapprox(w_nw.stats.wait_time_sum, w_wor_ser.stats.wait_time_sum; rtol = 1e-12)
        @test isapprox(w_nw.stats.sojourn_time_sum, w_wor_ser.stats.sojourn_time_sum; rtol = 1e-12)
        @test w_nw.zone_stats[0].sojourn_time_samples == w_wor_ser.zone_stats[0].sojourn_time_samples
        @test w_nw.zone_stats[0].sojourn_time_sum == w_wor_ser.zone_stats[0].sojourn_time_sum
        @test w_nw.zone_stats[wor_sink].total_departures == w_wor_ser.zone_stats[wor_sink].total_departures
    end
end
println("  All thread counts (", join(thread_counts, ", "), ") match bit-for-bit across threads and agree with SerialDESEngine!")
