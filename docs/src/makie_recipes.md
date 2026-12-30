# [Makie Visualization Recipes](@id Makie-Recipes)

`SimDES.jl` ships 10 publication and diagnostic plotting recipes in the optional package extension `SimDESMakieExt`. Load any Makie backend (`CairoMakie` for headless PNG/SVG/PDF or `GLMakie`/`WGLMakie` for interactive windows) to activate all recipes with zero overhead for headless users.

Every recipe accepts a `theme` keyword supporting three built-in palettes:
- **`:hermes_light`** (default) — crisp publication white with colorblind-aware Okabe–Ito / SEMI E10 colors
- **`:hermes_dark`** — dark slate studio theme for dashboards & presentations
- **`:nord`** — muted arctic slate palette for print/slides

---

## Shared Demo Run (`SimTrace`)

First we run a compact 5-station CNC + QC Rework manufacturing cell with `SimTrace(sample_interval = 4.0)` so every recipe below plots real live simulation output:

```@example makie_gal
using SimCore, SimDES, CairoMakie, Random

world, fel = SimWorld(), FutureEventList()
wins = [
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
println("Trace recorded ", length(trace.snapshots), " spatial snapshots across t ∈ [0, ", trace.t_end, "] s")
```

---

## 1. Topological Network Schematic (`simplot`)

`simplot(configs; world, names, layout = :dag)` lays out directed acyclic and cyclic rework networks automatically, detects station roles (Source, Server, Conveyor, Combiner, Diverter, Separator, Rack, Sink), draws curved feedback arcs, and heat-colors stations by live bottleneck/utilization pressure when `world` is passed:

```@example makie_gal
save("mk_01_simplot.png", simplot(configs; world = world, names = names, title = "CNC & Rework Cell — Live Bottleneck Heat"))
nothing # hide
```

![simplot DAG](mk_01_simplot.png)

---

## 2. 7-State SEMI E10 Breakdown & Bottlenecks (`plot_station_states` / `plot_bottlenecks`)

Horizontal 100%-stacked bars showing exact residency across `Working`, `Setup`, `Failed`, `WaitingResource`, `Blocked`, `Starved`, and `Off-Shift`, sorted by Roser active-period bottleneck score (`plot_bottlenecks`):

```@example makie_gal
save("mk_02_bottlenecks.png", plot_bottlenecks(world; names = names, title = "Station 7-State Breakdown & Roser Bottleneck Scores"))
nothing # hide
```

![plot_bottlenecks](mk_02_bottlenecks.png)

---

## 3. Queue Occupancy Step-Chart (`plot_queue_history`)

Plots right-continuous (`:post`) queue trajectories $Q(t)$ with exact Riemann `time_weighted_mean` reference lines — supports both raw `(times, q_len)` vectors and multi-zone `SimTrace` objects:

```@example makie_gal
save("mk_03_queue.png", plot_queue_history(trace; zone_ids = [2, 4], names = names,
                                           title = "Multi-Zone Queue Occupancy Q(t) & Time-Weighted Mean"))
nothing # hide
```

![plot_queue_history](mk_03_queue.png)

---

## 4. 7-State Gantt Timeline (`plot_gantt`)

Renders color-coded horizontal station state intervals directly from `SimTrace` (with optional `t_range = (t0, t1)` slicing) or legacy `(server_id, state, t_start, t_end)` tuples:

```@example makie_gal
save("mk_04_gantt.png", plot_gantt(trace; names = names, title = "7-State SEMI E10 Station Timeline"))
nothing # hide
```

![plot_gantt](mk_04_gantt.png)

---

## 5. Multi-Seed Replications (`plot_replications`) & Scenario Comparison (`plot_scenario_comparison`)

Plot mean ± 95% Student-$t$ confidence intervals from `replicate` / `replicate_parallel`, optionally overlaid with red analytical theory diamonds, or compare competing system designs side-by-side:

```@example makie_gal
rep_mm1 = replicate(6; seed_offset = 100) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 200)
    run_mm1!(0.75, 1.0; n_arrivals = 1_500, seed = s, pipeline = p)
    sim_summary(p)
end
rep_mm2 = replicate(6; seed_offset = 200) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 200)
    run_mmc!(0.75, 1.0, 2; n_arrivals = 1_500, seed = s, pipeline = p)
    sim_summary(p)
end

save("mk_05_reps.png", plot_replications(rep_mm1; metrics = [:L, :Lq, :W, :Wq, :utilization],
    theory = Dict(:L => 3.0, :Lq => 2.25, :W => 4.0, :Wq => 3.0, :utilization => 0.75),
    title = "M/M/1 (ρ = 0.75): 95% Student-t CIs vs. Theory"))
save("mk_06_compare.png", plot_scenario_comparison(["1 Server (M/M/1)" => rep_mm1, "2 Servers (M/M/2)" => rep_mm2];
    metric = :W, ylabel = "Mean Sojourn Time W (s)", title = "Capacity Design Comparison (95% CI)"))
nothing # hide
```

![plot_replications](mk_05_reps.png)

![plot_scenario_comparison](mk_06_compare.png)

---

## 6. Welch Warm-Up Diagnostic (`plot_welch`)

Overlays individual replication trajectories, the cross-replication ensemble mean, the Welch moving average ($w$), and a proposed truncation cutoff index:

```@example makie_gal
rng_w = Xoshiro(7)
w_traces = [[3.0 * (1 - exp(-i / 18.0)) + 0.3 * randn(rng_w) for i in 1:80] for _ in 1:8]
save("mk_07_welch.png", plot_welch(w_traces; window = 5, warmup_index = 45, title = "Welch Moving-Average Warm-Up Diagnostic"))
nothing # hide
```

![plot_welch](mk_07_welch.png)

---

## 7. Storage Rack Heatmap (`plot_rack_heatmap`) & Path Network (`plot_path_network`)

Inspect 3D warehouse racks by `:occupancy`, `:sku`, or `:dwell` (automatically faceting multi-deep lanes cleanly) and render guidepath networks with one-way/two-way arrows, blocked aisles, dock orientations, and live AGV/operator markers:

```@example makie_gal
w_wh = SimWorld()
rk = register_storage_rack!(w_wh, StorageRackConfig(zone_id = 10, bays = 6, levels = 4, depth = 1))
for i in 1:16
    rk.slots[i].entity_id = UInt64(i)
    rk.slots[i].sku = ("SKU-A", "SKU-B", "SKU-C")[mod1(i, 3)]
    rk.slots[i].stored_at = Float64(i * 4)
    rk.occupied_count += 1
end
net = register_path_network!(w_wh, PathNetworkRuntime(:agv;
    nodes = [PathNode(1, "In", (0.0, 0.0, 0.0); role = :dock),
             PathNode(2, "Mid", (8.0, 0.0, 0.0); role = :control_point),
             PathNode(3, "Rack", (8.0, 6.0, 0.0); role = :dock, approach_yaw_rad = pi / 2),
             PathNode(4, "Charge", (0.0, 6.0, 0.0); role = :charge_station)],
    edges = [PathEdge(1, "e1", 1, 2; bidirectional = false),
             PathEdge(2, "e2", 2, 3; bidirectional = true),
             PathEdge(3, "e3", 3, 4; bidirectional = true, blocked = true),
             PathEdge(4, "e4", 4, 1; bidirectional = true)]))

save("mk_08_rack.png", plot_rack_heatmap(rk; mode = :sku, title = "Warehouse Storage Rack (SKU Map)"))
save("mk_09_path.png", plot_path_network(net; title = "AGV Guidepath (1W/2W & Blocked Aisle)"))
nothing # hide
```

![plot_rack_heatmap](mk_08_rack.png)

![plot_path_network](mk_09_path.png)

---

## 8. 2×2 Executive Dashboard (`plot_dashboard`), Themes & Animation (`animate_sim`)

`plot_dashboard` composes network topology, 7-state bottlenecks, queue history, and a live KPI scorecard in one figure — shown here in the built-in **`:hermes_dark`** theme:

```@example makie_gal
save("mk_10_dashboard_dark.png", plot_dashboard(world, configs; trace = trace, names = names,
                                                theme = :hermes_dark, title = "Executive Dashboard (:hermes_dark)"))
fig_anim, obs = animate_sim(trace, configs; names = names)
obs[] = min(6, length(trace.snapshots))
save("mk_11_animate_frame.png", fig_anim)
nothing # hide
```

![plot_dashboard in dark theme](mk_10_dashboard_dark.png)

![animate_sim snapshot](mk_11_animate_frame.png)

---

## Interactive `GLMakie` Real-Time Streaming With `step_sim!`

In an interactive Julia REPL session with `GLMakie`, stream queue length live as each discrete event executes:

```julia
using GLMakie, SimCore, SimDES, Random

t_obs = Observable(Float64[0.0])
q_obs = Observable(Int[0])

fig = Figure(size = (850, 400))
ax  = Axis(fig[1, 1]; title = "Live Buffer Occupancy Q(t)",
           xlabel = "Simulated Time (s)", ylabel = "Queue Length")
stairs!(ax, t_obs, q_obs; step = :post, color = :royalblue, linewidth = 2)
display(fig)

world, fel = SimWorld(), FutureEventList()
cfg = ZoneConfig(id = 1, arrival = PoissonArrival(1.5), num_servers = 1,
                 service_dist = exponential_service(1.8))
configs = Dict(1 => cfg)
build_world!(world, cfg)
rng = MersenneTwister(42)
schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.5), 0.5)

for _ in 1:60
    step = step_sim!(world, fel, configs, rng)
    step === nothing && break
    push!(t_obs[], step.t)
    push!(q_obs[], get_zone(world, 1).queue_length)
    notify(t_obs); notify(q_obs)
    autolimits!(ax)
    sleep(0.05)
end
```

See standalone scripts `examples/05_makie_visualization.jl` (generates all 11 figures headlessly) and `examples/06_interactive_conveyor_makie.jl` (interactive `GLMakie` conveyor GUI).
