using Test
using Random
using SimCore
using SimDES

const _TEST_CAIRO_AVAILABLE = try
    @eval using CairoMakie
    true
catch
    false
end

const _TEST_MAKIE_AVAILABLE = _TEST_CAIRO_AVAILABLE || try
    @eval using Makie
    true
catch
    false
end

@testset "SimDESMakieExt (Optional Extension)" begin
    if _TEST_MAKIE_AVAILABLE
        _Makie = _TEST_CAIRO_AVAILABLE ? CairoMakie.Makie : Makie
        qa_dir = get(ENV, "SIMDES_MAKIE_QA_DIR", "")
        out_dir = isempty(qa_dir) ? mktempdir() : (mkpath(qa_dir); qa_dir)

        function _assert_png(fig, fname::String)
            @test fig isa _Makie.Figure
            if _TEST_CAIRO_AVAILABLE
                p = joinpath(out_dir, fname)
                CairoMakie.save(p, fig)
                @test isfile(p)
                sz = filesize(p)
                @test sz > 2_000
                hdr = read(p, 8)
                @test hdr[1:4] == UInt8[0x89, 0x50, 0x4e, 0x47]
            end
        end

        # ── Build rich multi-state manufacturing cell (Source -> CNC -> QC Diverter -> Pack / Rework loop) ──
        world = SimWorld()
        fel   = FutureEventList()

        wins = [
            ShiftWindow(0.0, 45.0; capacity_scale = 1.0, kind = :work, label = "Shift"),
            ShiftWindow(45.0, 55.0; capacity_scale = 0.0, kind = :break, label = "Break"),
        ]
        world.shift_schedules[:day] = ShiftSchedule(:day, 55.0, wins; interruption_policy = INTERRUPT_PREEMPT_RESUME)
        mat = Dict{Tuple{Symbol, Symbol}, FailureDistSpec}(
            (:A, :B) => FailureDistSpec(:constant, 2.5),
            (:B, :A) => FailureDistSpec(:constant, 2.5),
        )
        setup = SetupPolicy(; attribute_key = :sku, matrix = mat, first_part_setup = false)
        fprof = FailureProfile(;
            name = :spindle, clock_mode = :operating_time,
            ttf = FailureDistSpec(:constant, 18.0), ttr = FailureDistSpec(:constant, 4.0),
            interruption_policy = INTERRUPT_PREEMPT_RESUME,
        )

        c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 30,
                        service_dist = deterministic_service(1.2),
                        arrival = NoArrival(), routing = FixedRoute(2))
        c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 25,
                        service_dist = deterministic_service(2.2),
                        arrival = NoArrival(), routing = FixedRoute(3),
                        failures = GeneralizedFailureModel([fprof]),
                        setup_policy = setup, shift_schedule_name = :day)
        c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 10,
                        service_dist = deterministic_service(0.2),
                        arrival = NoArrival(),
                        routing = ProbRoute([(4, 0.75), (5, 0.25)]))
        c4 = ZoneConfig(id = 4, num_servers = 1, capacity = 2,
                        service_dist = deterministic_service(3.5),
                        arrival = NoArrival(), routing = ExitSystem())
        c5 = ZoneConfig(id = 5, num_servers = 1, capacity = 10,
                        service_dist = deterministic_service(3.0),
                        arrival = NoArrival(), routing = FixedRoute(2))
        configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4, 5 => c5)
        build_world!(world, c1, c2, c3, c4, c5)
        register_diverter!(world, DiverterConfig(
            zone_id = 3, strategy = :probabilistic, blocked_behavior = :block_upstream,
            out_ports = [("pass", 4), ("rework", 5)],
        ))

        world.stats.warmup_complete = true
        for z in 1:5
            world.zone_stats[z].warmup_complete = true
        end

        rng = MersenneTwister(42)
        init_shift_schedules!(world, fel, configs, 0.0; rng = rng)
        init_failure_clocks!(world, fel, configs, rng, 0.0)
        for k in 1:30
            eid = new_entity_id!(world)
            set_entity_attribute!(world, eid, "sku", isodd(k) ? "A" : "B")
            schedule!(fel, EntityArrival(eid, 1, 1.8 * (k - 1)), 1.8 * (k - 1))
        end

        trace = SimTrace(zone_ids = [1, 2, 3, 4, 5], sample_interval = 4.0)
        sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 90.0, trace = trace)

        names = Dict(1 => "Infeed", 2 => "CNC Mill", 3 => "QC Sorter", 4 => "Packaging", 5 => "Rework")

        # ── 1. simplot (DAG + feedback loop + live utilization + themes) ──
        _assert_png(simplot(configs; world = world, layout = :dag, names = names,
                            title = "CNC + Rework Cell (DAG & Utilization)"), "01_simplot_dag_light.png")
        _assert_png(simplot(configs; world = world, layout = :dag, names = names,
                            theme = :hermes_dark, title = "CNC + Rework Cell (Dark Theme)"), "01b_simplot_dag_dark.png")
        _assert_png(simplot(c1, c2, c4; layout = :horizontal, theme = :nord), "01c_simplot_horizontal_nord.png")
        _assert_png(simplot(configs; layout = :grid), "01d_simplot_grid.png")

        # ── 2. plot_station_states / plot_bottlenecks ──
        _assert_png(plot_station_states(world; names = names), "02_station_states_light.png")
        _assert_png(plot_bottlenecks(world; names = names, theme = :hermes_dark), "02b_bottlenecks_dark.png")

        # ── 3. plot_queue_history (SimTrace + legacy vectors) ──
        _assert_png(plot_queue_history(trace; zone_ids = [2, 4], names = names), "03_queue_history_trace.png")
        _assert_png(plot_queue_history(trace; zone_ids = [2], names = names, show_wip = true,
                                       theory_mean = 2.5), "03b_wip_single_theory.png")
        _assert_png(plot_queue_history([0.0, 1.2, 2.5, 3.1, 4.0], [0, 1, 2, 1, 0];
                                       t_end = 5.0, theory_mean = 1.0), "03c_queue_legacy.png")

        # ── 4. plot_gantt (SimTrace 7-state + t_range + legacy records) ──
        _assert_png(plot_gantt(trace; names = names), "04_gantt_7state.png")
        _assert_png(plot_gantt(trace; names = names, t_range = (0.0, 60.0), theme = :nord), "04b_gantt_window_nord.png")
        legacy_recs = [
            (server_id = 1, state = :busy,    t_start = 0.0, t_end = 2.0),
            (server_id = 1, state = :idle,    t_start = 2.0, t_end = 3.5),
            (server_id = 2, state = :blocked, t_start = 1.0, t_end = 3.0),
            (server_id = 2, state = :failed,  t_start = 3.0, t_end = 4.5),
        ]
        _assert_png(plot_gantt(legacy_recs), "04c_gantt_legacy.png")

        # ── 5 & 6. plot_replications & plot_scenario_comparison ──
        rep_1 = replicate(6; seed_offset = 100) do seed
            p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 300)
            run_mm1!(0.75, 1.0; n_arrivals = 2_500, seed = seed, pipeline = p)
            sim_summary(p)
        end
        rep_2 = replicate(6; seed_offset = 200) do seed
            p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 300)
            run_mmc!(0.75, 1.0, 2; n_arrivals = 2_500, seed = seed, pipeline = p)
            sim_summary(p)
        end
        theory_mm1 = Dict(:L => 3.0, :Lq => 2.25, :W => 4.0, :Wq => 3.0, :utilization => 0.75)
        _assert_png(plot_replications(rep_1; metrics = [:L, :Lq, :W, :Wq, :utilization],
                                      theory = theory_mm1,
                                      title = "M/M/1 Validation (ρ = 0.75, 6 Replications)"),
                    "05_replications_ci.png")
        _assert_png(plot_scenario_comparison(["1 Server (M/M/1)" => rep_1, "2 Servers (M/M/2)" => rep_2];
                                             metric = :W, ylabel = "Mean Sojourn Time W (s)",
                                             title = "Capacity Expansion Impact on Lead Time"),
                    "06_scenario_comparison.png")

        # ── 7. plot_welch ──
        rng_w = MersenneTwister(7)
        traces_w = [ [3.0 * (1.0 - exp(-i / 18.0)) + 0.35 * randn(rng_w) for i in 1:80] for _ in 1:8 ]
        _assert_png(plot_welch(traces_w; window = 5, warmup_index = 45,
                               ylabel = "Mean Queue Length", title = "Welch Warmup Diagnostic (8 Replications)"),
                    "07_welch_warmup.png")

        # ── 8. plot_rack_heatmap (:occupancy, :sku, :dwell + depth=2) ──
        w_wh = SimWorld()
        rk = register_storage_rack!(w_wh, StorageRackConfig(
            zone_id = 10, bays = 6, levels = 4, depth = 2,
            depth_mode = :lifo_deep, putaway_policy = :by_sku_zone,
        ))
        skus_demo = ["SKU-A", "SKU-B", "SKU-C", "SKU-A", "SKU-B"]
        for idx in 1:30
            sl = rk.slots[idx]
            sl.entity_id = UInt64(100 + idx)
            sl.sku       = skus_demo[mod1(idx, length(skus_demo))]
            sl.stored_at = Float64(idx * 5)
            sl.ready_at  = Float64(idx * 5)
            rk.occupied_count += 1
        end
        _assert_png(plot_rack_heatmap(rk; mode = :sku, title = "Warehouse 2-Deep Rack by SKU"), "08_rack_heatmap_sku.png")
        _assert_png(plot_rack_heatmap(rk; mode = :dwell, theme = :hermes_dark), "08b_rack_heatmap_dwell_dark.png")
        _assert_png(plot_rack_heatmap(rk; mode = :occupancy), "08c_rack_heatmap_occ.png")

        # ── 9. plot_path_network (1W, 2W, blocked aisle, dock yaw, AGV + operator) ──
        nodes = [
            PathNode(1, "Receiving", (0.0, 0.0, 0.0); role = :dock, approach_yaw_rad = 0.0),
            PathNode(2, "Aisle_W",   (6.0, 0.0, 0.0); role = :waypoint),
            PathNode(3, "Aisle_N",   (6.0, 6.0, 0.0); role = :control_point),
            PathNode(4, "Rack_Dock", (14.0, 6.0, 0.0); role = :dock, approach_yaw_rad = pi / 2),
            PathNode(5, "Detour_S",  (14.0, 0.0, 0.0); role = :waypoint),
            PathNode(6, "ChargePad", (0.0, 6.0, 0.0); role = :charge_station),
        ]
        edges = [
            PathEdge(1, "e12", 1, 2; bidirectional = true),
            PathEdge(2, "e23", 2, 3; bidirectional = false),
            PathEdge(3, "e34", 3, 4; bidirectional = false, blocked = true),
            PathEdge(4, "e25", 2, 5; bidirectional = true),
            PathEdge(5, "e54", 5, 4; bidirectional = true),
            PathEdge(6, "e36", 3, 6; bidirectional = true),
            PathEdge(7, "e61", 6, 1; bidirectional = true),
        ]
        net = register_path_network!(w_wh, PathNetworkRuntime(:agv_net; nodes = nodes, edges = edges))
        fleet = register_transporter!(w_wh, TransporterConfig(
            id = :agv_fleet, path_network_id = :agv_net, home_node_id = "Receiving",
            fleet_size = 2, battery_enabled = true,
        ))
        fleet.vehicles[1].pos = (6.0, 0.0, 0.0); fleet.vehicles[1].state = :traveling_loaded; fleet.vehicles[1].battery_pct = 78.0
        fleet.vehicles[2].pos = (0.0, 6.0, 0.0); fleet.vehicles[2].state = :charging;         fleet.vehicles[2].battery_pct = 34.0
        ops = register_resource_pool!(w_wh, ResourcePoolConfig(
            id = :operators, capacity = 1, path_network_id = :agv_net, home_node_id = "Rack_Dock",
        ))
        ops.units[1].pos = (14.0, 6.0, 0.0)
        _assert_png(plot_path_network(net; fleet = fleet, pools = ops,
                                      title = "Warehouse Guidepath — Blocked Aisle & Live Fleet"),
                    "09_path_network.png")

        # ── 10. plot_dashboard (with SimTrace and without SimTrace) ──
        _assert_png(plot_dashboard(world, configs; trace = trace, names = names,
                                   title = "CNC & Rework Cell — Executive Dashboard"),
                    "10_dashboard_full.png")
        _assert_png(plot_dashboard(world, configs; names = names, theme = :hermes_dark,
                                   title = "CNC & Rework Cell — Compact KPI Dashboard"),
                    "10b_dashboard_notrace_dark.png")

        # ── 11. animate_sim (legacy snapshots + SimTrace) ──
        snapshots = [
            (t = 0.0, items = [(x = 0.0, y = 0.0)]),
            (t = 1.0, items = [(x = 1.5, y = 0.0)]),
        ]
        fig_anim, obs = animate_sim(snapshots)
        @test obs isa _Makie.Observable
        obs[] = 2
        _assert_png(fig_anim, "11a_animate_legacy.png")

        fig_anim2, obs2 = animate_sim(trace, configs; names = names)
        @test obs2 isa _Makie.Observable
        obs2[] = min(5, length(trace.snapshots))
        _assert_png(fig_anim2, "11b_animate_trace.png")

        # ── Edge cases (empty structures must never crash) ──
        @test simplot(ZoneConfig[]) isa _Makie.Figure
        @test plot_station_states(SimWorld()) isa _Makie.Figure
        @test plot_queue_history(SimTrace()) isa _Makie.Figure
        @test plot_gantt(SimTrace()) isa _Makie.Figure
        @test plot_replications((x = (mean = NaN, ci_lo = NaN, ci_hi = NaN, std_dev = NaN),)) isa _Makie.Figure
        @test plot_scenario_comparison(Pair{String, NamedTuple}[]) isa _Makie.Figure
        @test plot_rack_heatmap(register_storage_rack!(SimWorld(), StorageRackConfig(zone_id = 99, bays = 2, levels = 2))) isa _Makie.Figure
        @test plot_path_network(register_path_network!(SimWorld(), PathNetworkRuntime(:empty_net))) isa _Makie.Figure
    else
        @info "Makie not loaded — skipping SimDESMakieExt tests (clean headless behavior)"
        @test true
    end
end
