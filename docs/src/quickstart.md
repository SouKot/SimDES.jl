# [Quickstart (5 Minutes)](@id Quickstart)

This walkthrough covers the four progressive modeling patterns in `SimDES.jl`: **one-line queueing benchmarks**, **custom multi-station topologies with `SimTrace`**, **event-by-event stepping**, and **multi-seed statistical replications**.

---

## 1. One-Line Analytical Queueing Benchmark

Built-in runners (`run_mm1!`, `run_mmc!`, `run_mm1k!`, `run_md1!`, `run_mg1!`) let you evaluate standard queues and cross-check Little's Law in three lines:

```@example des_qs
using SimCore, SimDES

pipe = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 1_000)
run_mm1!(2.0, 4.0; n_arrivals = 25_000, seed = 42, pipeline = pipe)
sm = sim_summary(pipe)
ok, err = check_littles_law(sm; tol = 0.05)

println("Utilization ρ = ", round(sm.utilization; digits = 3), " (exact 0.500)")
println("Mean sojourn W = ", round(sm.W; digits = 3), " (exact 0.500)")
println("P95 sojourn W  = ", round(sm.W_quantile; digits = 3))
println("Little's Law holds: ", ok, " (rel err = ", round(100 * err; digits = 2), "%)")
```

---

## 2. Building a Multi-Station Topology & Tracing It

Every zone is configured declaratively via `ZoneConfig`, registered into a `SimWorld` with `build_world!`, and driven by a `FutureEventList` inside `sim_loop!`. Pass an opt-in `SimTrace()` whenever you want full time-series histories and 7-state Gantt intervals (passing `trace = nothing` incurs zero overhead):

```@example des_qs
using CairoMakie, Random

world, fel = SimWorld(), FutureEventList()
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 40,
                service_dist = exponential_service(1.2),
                arrival = PoissonArrival(0.8), routing = FixedRoute(2))
c2 = ZoneConfig(id = 2, num_servers = 2, capacity = 30,
                service_dist = erlang_service(2, 0.7),
                routing = ProbRoute([(3, 0.85), (4, 0.15)]))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 20,
                service_dist = deterministic_service(0.9), routing = ExitSystem())
c4 = ZoneConfig(id = 4, num_servers = 1, capacity = 15,
                service_dist = deterministic_service(1.6), routing = FixedRoute(2))
configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
build_world!(world, c1, c2, c3, c4)
world.stats.warmup_complete = true
for z in 1:4; world.zone_stats[z].warmup_complete = true; end

rng = MersenneTwister(7)
schedule!(fel, EntityArrival(new_entity_id!(world), 1, 0.0), 0.0)

trace = SimTrace()
sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 150.0, trace = trace)

names = Dict(1 => "Infeed", 2 => "Assembly (2x)", 3 => "Shipping", 4 => "Rework")
fig = simplot(configs; world = world, names = names, title = "4-Station Assembly & Rework Loop")
save("qs_simplot.png", fig)

t_q, q2 = queue_series(trace, 2)
println("Completed shipments = ", world.zone_stats[3].total_departures,
        " | Assembly time-weighted Q̄ = ", round(time_weighted_mean(t_q, q2; t_end = trace.t_end); digits = 2))
```

![4-Station Assembly & Rework Loop](qs_simplot.png)

---

## 3. Event-by-Event Stepping (`step_sim!`)

When embedding `SimDES.jl` inside an interactive UI, reinforcement learning loop, or custom debugger, advance one event at a time via `step_sim!`:

```@example des_qs
w_step = SimWorld()
fel_s  = FutureEventList()
cfg_s  = ZoneConfig(id = 1, num_servers = 1, service_dist = deterministic_service(2.5), routing = ExitSystem())
cfgs_s = Dict(1 => cfg_s)
build_world!(w_step, cfg_s)

for k in 1:3
    schedule!(fel_s, EntityArrival(new_entity_id!(w_step), 1, Float64(k)), Float64(k))
end

rng_s = MersenneTwister(1)
for i in 1:4
    info = step_sim!(w_step, fel_s, cfgs_s, rng_s)
    info === nothing && break
    println("Step $i | t = ", round(info.t; digits = 2),
            " | event = ", nameof(typeof(info.event)),
            " | queue = ", get_zone(w_step, 1).queue_length)
end
```

---

## 4. Multi-Seed Replications & 95% Student-$t$ Confidence Intervals

Because `SimWorld` holds zero global mutable state, `replicate_parallel` runs independent seeds concurrently across Julia threads and aggregates exact 95% Student-$t$ confidence intervals:

```@example des_qs
rep_1srv = replicate_parallel(8; seed_offset = 100) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 300)
    run_mm1!(0.75, 1.0; n_arrivals = 3_000, seed = s, pipeline = p)
    sim_summary(p)
end

rep_2srv = replicate_parallel(8; seed_offset = 200) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 300)
    run_mmc!(0.75, 1.0, 2; n_arrivals = 3_000, seed = s, pipeline = p)
    sim_summary(p)
end

println("1 Server (M/M/1): W = ", round(rep_1srv.W.mean; digits = 3),
        " ∈ [", round(rep_1srv.W.ci_lo; digits = 3), ", ", round(rep_1srv.W.ci_hi; digits = 3), "]")
println("2 Servers (M/M/2): W = ", round(rep_2srv.W.mean; digits = 3),
        " ∈ [", round(rep_2srv.W.ci_lo; digits = 3), ", ", round(rep_2srv.W.ci_hi; digits = 3), "]")
```

Next: explore [Analytical Queueing Theory](@ref Queueing-Theory), [Manufacturing & Flow Control](@ref Manufacturing-and-Flow), or the full [Makie Visualization Recipes](@ref Makie-Recipes) gallery.
