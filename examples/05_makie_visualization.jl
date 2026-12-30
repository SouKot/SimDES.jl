# 05_makie_visualization.jl — Full 10-Recipe SimDESMakieExt Visualization Gallery
#
# Demonstrates all 10 publication & diagnostic recipes provided by `SimDESMakieExt`
# when `CairoMakie` or `GLMakie` is loaded:
#   1. `simplot` (topological DAG + live utilization/bottleneck coloring + rework arc)
#   2. `plot_station_states` / `plot_bottlenecks` (SEMI E10 7-state stacked bars)
#   3. `plot_queue_history` (exact time-weighted mean + multi-zone `SimTrace`)
#   4. `plot_gantt` (7-state timeline directly from `SimTrace`)
#   5. `plot_replications` (mean ± 95% Student-t CI with analytical theory markers)
#   6. `plot_scenario_comparison` (side-by-side design comparison)
#   7. `plot_welch` (Welch moving-average warm-up diagnostic)
#   8. `plot_rack_heatmap` (2D/multi-deep `Bay × Level` SKU & occupancy heatmap)
#   9. `plot_path_network` (1W/2W guidepaths, blocked aisles & live AGVs/operators)
#  10. `plot_dashboard` (2×2 executive summary) & `animate_sim` (live flow replay)

using SimCore
using SimDES
using Random

const _CAIRO_OK = try
    @eval using CairoMakie
    true
catch
    false
end

const _GLMAKIE_OK = !_CAIRO_OK && try
    @eval using GLMakie
    true
catch
    false
end

println("=== SimDES Example 5: Full 10-Recipe Makie Visualization Gallery ===")

if !(_CAIRO_OK || _GLMAKIE_OK)
    println("""
[INFO] No Makie backend is loaded in the active environment.
To render all 10 figures, run with CairoMakie (headless PNG/SVG) or GLMakie (interactive):

    using Pkg; Pkg.add("CairoMakie")
    using CairoMakie, SimDES
    include("examples/05_makie_visualization.jl")
""")
else
    out_dir = get(ENV, "SIMDES_EXAMPLES_OUT", joinpath(tempdir(), "simdes_example05_plots"))
    mkpath(out_dir)
    _save(fname, fig) = _CAIRO_OK ? CairoMakie.save(joinpath(out_dir, fname), fig) :
                                    GLMakie.save(joinpath(out_dir, fname), fig)

    # 1. Run a compact CNC + QC Rework manufacturing cell with SimTrace
    world = SimWorld()
    fel   = FutureEventList()
    wins  = [
        ShiftWindow(0.0, 45.0; capacity_scale = 1.0, kind = :work, label = "Shift"),
        ShiftWindow(45.0, 55.0; capacity_scale = 0.0, kind = :break, label = "Break"),
    ]
    world.shift_schedules[:day] = ShiftSchedule(:day, 55.0, wins; interruption_policy = INTERRUPT_PREEMPT_RESUME)
    setup = SetupPolicy(; attribute_key = :sku,
        matrix = Dict((:A, :B) => FailureDistSpec(:constant, 2.5),
                      (:B, :A) => FailureDistSpec(:constant, 2.5)),
        first_part_setup = false)
    fmod = GeneralizedFailureModel([FailureProfile(; name = :spindle, clock_mode = :operating_time,
        ttf = FailureDistSpec(:constant, 18.0), ttr = FailureDistSpec(:constant, 4.0),
        interruption_policy = INTERRUPT_PREEMPT_RESUME)])

    c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 30, service_dist = deterministic_service(1.2), routing = FixedRoute(2))
    c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 25, service_dist = deterministic_service(2.2),
                    routing = FixedRoute(3), failures = fmod, setup_policy = setup, shift_schedule_name = :day)
    c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 10, service_dist = deterministic_service(0.2),
                    routing = ProbRoute([(4, 0.75), (5, 0.25)]))
    c4 = ZoneConfig(id = 4, num_servers = 1, capacity = 2,  service_dist = deterministic_service(3.5), routing = ExitSystem())
    c5 = ZoneConfig(id = 5, num_servers = 1, capacity = 10, service_dist = deterministic_service(3.0), routing = FixedRoute(2))
    configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4, 5 => c5)
    build_world!(world, c1, c2, c3, c4, c5)
    register_diverter!(world, DiverterConfig(zone_id = 3, strategy = :probabilistic,
        out_ports = [("pass", 4), ("rework", 5)]))
    world.stats.warmup_complete = true
    for z in 1:5; world.zone_stats[z].warmup_complete = true; end

    rng = MersenneTwister(42)
    init_shift_schedules!(world, fel, configs, 0.0; rng = rng)
    init_failure_clocks!(world, fel, configs, rng, 0.0)
    for k in 1:28
        eid = new_entity_id!(world)
        set_entity_attribute!(world, eid, "sku", isodd(k) ? "A" : "B")
        schedule!(fel, EntityArrival(eid, 1, 1.8 * (k - 1)), 1.8 * (k - 1))
    end

    trace = SimTrace(sample_interval = 4.0)
    sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 90.0, trace = trace)
    names = Dict(1 => "Infeed", 2 => "CNC Mill", 3 => "QC Sorter", 4 => "Packaging", 5 => "Rework")

    _save("01_simplot_dag.png",        simplot(configs; world = world, names = names))
    _save("02_bottlenecks.png",        plot_bottlenecks(world; names = names))
    _save("03_queue_history.png",      plot_queue_history(trace; zone_ids = [2, 4], names = names))
    _save("04_gantt_7state.png",       plot_gantt(trace; names = names))
    _save("05_dashboard.png",          plot_dashboard(world, configs; trace = trace, names = names))
    fig_anim, obs = animate_sim(trace, configs; names = names)
    obs[] = min(5, length(trace.snapshots))
    _save("06_animate_frame.png",      fig_anim)

    # 2. Replications, Scenario Comparison & Welch Warmup
    rep1 = replicate(6; seed_offset = 100) do s
        p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 200)
        run_mm1!(0.75, 1.0; n_arrivals = 1_500, seed = s, pipeline = p)
        sim_summary(p)
    end
    rep2 = replicate(6; seed_offset = 200) do s
        p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 200)
        run_mmc!(0.75, 1.0, 2; n_arrivals = 1_500, seed = s, pipeline = p)
        sim_summary(p)
    end
    _save("07_replications_ci.png",    plot_replications(rep1; metrics = [:L, :Lq, :W, :Wq, :utilization],
                                                         theory = Dict(:L => 3.0, :Lq => 2.25, :W => 4.0, :Wq => 3.0, :utilization => 0.75)))
    _save("08_scenario_compare.png",   plot_scenario_comparison(["M/M/1" => rep1, "M/M/2" => rep2]; metric = :W))
    rng_w = Xoshiro(7)
    w_traces = [[3.0 * (1 - exp(-i / 18.0)) + 0.3 * randn(rng_w) for i in 1:80] for _ in 1:8]
    _save("09_welch_warmup.png",       plot_welch(w_traces; window = 5, warmup_index = 45))

    # 3. Rack Heatmap & Path Network
    w_wh = SimWorld()
    rk = register_storage_rack!(w_wh, StorageRackConfig(zone_id = 10, bays = 6, levels = 4, depth = 1))
    for i in 1:16
        rk.slots[i].entity_id = UInt64(i)
        rk.slots[i].sku = ("SKU-A", "SKU-B", "SKU-C")[mod1(i, 3)]
        rk.slots[i].stored_at = Float64(i * 4)
        rk.occupied_count += 1
    end
    _save("10_rack_heatmap.png",       plot_rack_heatmap(rk; mode = :sku))

    net = register_path_network!(w_wh, PathNetworkRuntime(:agv;
        nodes = [PathNode(1, "In", (0.0, 0.0, 0.0); role = :dock),
                 PathNode(2, "Mid", (8.0, 0.0, 0.0); role = :control_point),
                 PathNode(3, "Rack", (8.0, 6.0, 0.0); role = :dock, approach_yaw_rad = pi / 2),
                 PathNode(4, "Charge", (0.0, 6.0, 0.0); role = :charge_station)],
        edges = [PathEdge(1, "e1", 1, 2; bidirectional = false),
                 PathEdge(2, "e2", 2, 3; bidirectional = true),
                 PathEdge(3, "e3", 3, 4; bidirectional = true, blocked = true),
                 PathEdge(4, "e4", 4, 1; bidirectional = true)]))
    _save("11_path_network.png",       plot_path_network(net))

    println("Saved 11 verified Makie figures into: ", out_dir)
end
