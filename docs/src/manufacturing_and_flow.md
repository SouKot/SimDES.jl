# [Manufacturing Operations & Flow Control](@id Manufacturing-and-Flow)

`SimDES.jl` provides declarative manufacturing primitives that track mutually exclusive SEMI E10 7-state residency, Roser active-period bottlenecks, sequence-dependent changeovers, shift calendars, and flow transformation hubs without requiring imperative hook scripts.

---

## Generalized Reliability, Changeovers, Shifts & 7-State Bottlenecks

- **`GeneralizedFailureModel` & `FailureProfile`**: Compose multiple independent failure modes on a station or resource pool across 3 wear clocks (`:operating_time`, `:calendar_time`, `:cycle_count`), 8 distributions (`FailureDistSpec`: `:constant`, `:exponential`, `:weibull`, `:lognormal`, `:gamma`, `:triangular`, `:uniform`, `:normal`), and 4 interruption policies (`INTERRUPT_FINISH_CURRENT`, `INTERRUPT_PREEMPT_RESUME`, `INTERRUPT_PREEMPT_RESTART`, `INTERRUPT_PREEMPT_SCRAP`). Initialize clocks via `init_failure_clocks!`.
- **`SetupPolicy`**: Separates SKU/family changeovers from productive machining into `STATE_SETUP`. Lookup order: hook override → exact `(from, to)` → same family (`0.0`) → `(:*, to)` → `(from, :*)` → `default_changeover`.
- **`ShiftSchedule` (`init_shift_schedules!`)**: Sparse boundary scheduling (`ScheduledChange{:ShiftChange}`) modulating active capacity (`capacity_scale`) and accruing off-shift time cleanly into `STATE_OFF_SHIFT`.
- **Roser Bottleneck Detection (`compute_bottleneck_scores`)**: Implements the Roser–Nakano–Tanaka active-period method across uninterrupted active streaks (`Working`, `Setup`, `Failed`, `WaitingResource`).

### Live Example: 3-Stage CNC Cell With Bottleneck & Gantt Diagnostics

```@example mfg_live
using SimCore, SimDES, CairoMakie, Random

world, fel = SimWorld(), FutureEventList()

# 1. Repeating 60-minute shift (50 min production + 10 min break)
wins = [
    ShiftWindow(0.0,    3000.0; capacity_scale = 1.0, kind = :work,  label = "Work"),
    ShiftWindow(3000.0, 3600.0; capacity_scale = 0.0, kind = :break, label = "Break"),
]
world.shift_schedules[:shift_60m] = ShiftSchedule(:shift_60m, 3600.0, wins;
                                                  interruption_policy = INTERRUPT_PREEMPT_RESUME)

# 2. SKU changeover matrix & Weibull operating-time spindle wear on CNC Mill
cnc_setup = SetupPolicy(;
    attribute_key = :sku,
    matrix = Dict((:A, :B) => FailureDistSpec(:constant, 45.0),
                  (:B, :A) => FailureDistSpec(:constant, 30.0),
                  (:*, :C) => FailureDistSpec(:constant, 60.0)),
    first_part_setup = false,
)
wear = FailureProfile(;
    name = :spindle_wear, clock_mode = :operating_time,
    ttf = FailureDistSpec(:weibull, 2.2, 1200.0, 0.0),
    ttr = FailureDistSpec(:lognormal, 180.0, 45.0),
    interruption_policy = INTERRUPT_PREEMPT_RESUME,
)

c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 50, service_dist = deterministic_service(20.0), routing = FixedRoute(2))
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 40, service_dist = erlang_service(3, 1.0 / 32.0), routing = FixedRoute(3),
                failures = GeneralizedFailureModel([wear]), setup_policy = cnc_setup, shift_schedule_name = :shift_60m)
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 3,  service_dist = deterministic_service(24.0), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

rng = MersenneTwister(2026)
init_shift_schedules!(world, fel, configs, 0.0; rng = rng)
init_failure_clocks!(world, fel, configs, rng, 0.0)

skus = ("A", "A", "B", "B", "C")
for k in 1:120
    eid = new_entity_id!(world)
    set_entity_attribute!(world, eid, "sku", skus[mod1(k, length(skus))])
    schedule!(fel, EntityArrival(eid, 1, 45.0 * (k - 1)), 45.0 * (k - 1))
end

trace = SimTrace()
sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 7200.0, trace = trace)

names = Dict(1 => "Prep", 2 => "CNC Mill", 3 => "Inspection")
bn = compute_bottleneck_scores(world)
println("Roser Bottleneck Scores: ", Dict(names[k] => round(v; digits = 1) for (k, v) in bn))

save("mfg_bottlenecks.png", plot_bottlenecks(world; names = names, title = "7-State SEMI E10 Breakdown & Bottleneck Scores"))
save("mfg_gantt.png", plot_gantt(trace; names = names, t_range = (0.0, 3600.0), title = "First-Hour Station State Timeline"))
nothing # hide
```

![7-State Breakdown & Bottlenecks](mfg_bottlenecks.png)

![First-Hour 7-State Gantt Timeline](mfg_gantt.png)

---

## Flow Transformation & Decision Hubs

| Hub | Runtime / Config | Modes & Key Features |
| :--- | :--- | :--- |
| **Combiner** | `CombinerRuntime` / `CombinerConfig` / `BOMPortSpec` | `:pack` (reversible container packing), `:join` (permanent BOM assembly), `:batch` (fixed lot), per-port staging buffers, `match_attribute` keyed sync, `AttributeMergeRule`, `output_entity_type`. |
| **Diverter** | `DiverterRuntime` / `DiverterConfig` | Zero-code branch sorter with 8 strategies (`LowestUtilizationRoute`, `MostFreeCapacityRoute`, `SequencePatternRoute`, `AttributeRuleRoute`, `PriorityBandRoute`, `RoundRobinRoute`, `ProbRoute`, `ShortestQueueRoute`), nonzero `switch_time_sec`, and `blocked_behavior ∈ (:block_upstream, :reroute_open, :overflow_port)`. |
| **Separator** | `SeparatorRuntime` / `SeparatorConfig` / `DismantleEntry` | `:unpack` (extract packed children FIFO/LIFO), `:dismantle` (BOM teardown), `:clone` (parallel copies), staggered `release_interval_sec`, per-port backpressure. |

### Declarative Entity-Type Transformation (`output_entity_type`)

Setting `output_entity_type = "loaded_pallet"` on a Server, Combiner, or Separator `:dismantle` entry automatically updates `"entity_type"` / `"type"` on outgoing items and applies matching template defaults from `world.globals["entity_type_templates"]` with zero hook code.

### Live Example: Palletizing → Attribute Sorting → Reversible Unpacking

```@example mfg_flow
using SimCore, SimDES, Random

world, fel = SimWorld(), FutureEventList()
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 100, service_dist = deterministic_service(3.0),
                routing = FixedRoute(2), output_entity_type = "loaded_pallet")
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 10,  service_dist = deterministic_service(0.2),
                routing = AttributeRuleRoute([AttributeRuleSpec("tier", :eq, "EXPRESS", 3)], 4))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 10,  service_dist = deterministic_service(2.0), routing = ExitSystem())
c4 = ZoneConfig(id = 4, num_servers = 1, capacity = 20,  service_dist = deterministic_service(2.5), routing = ExitSystem())
c5 = ZoneConfig(id = 5, num_servers = 1, capacity = 200, service_dist = deterministic_service(0.1), routing = ExitSystem())
c6 = ZoneConfig(id = 6, num_servers = 1, capacity = 400, service_dist = deterministic_service(0.1), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4, 5 => c5, 6 => c6)
build_world!(world, c1, c2, c3, c4, c5, c6)
world.stats.warmup_complete = true
for z in 1:6; world.zone_stats[z].warmup_complete = true; end

register_combiner!(world, CombinerConfig(
    zone_id = 1, mode = :pack,
    bom = [BOMPortSpec("box_in", 4; port_idx = 2, buffer_capacity = 200)],
    carrier_buffer_cap = 50, output_entity_type = "loaded_pallet",
    attribute_merge_rules = [AttributeMergeRule("weight_kg", :sum)],
))
div_st = register_diverter!(world, DiverterConfig(
    zone_id = 2, strategy = :attribute_rules,
    out_ports = [("express", 3), ("standard", 4)],
))
sep_e = register_separator!(world, SeparatorConfig(zone_id = 3, mode = :unpack, out_targets = [5, 6], unpack_qty = 0))
sep_s = register_separator!(world, SeparatorConfig(zone_id = 4, mode = :unpack, out_targets = [5, 6], unpack_qty = 0))

for p in 1:16
    ta = 4.0 * (p - 1)
    pid = new_entity_id!(world)
    set_entity_attribute!(world, pid, "tier", isodd(p) ? "EXPRESS" : "STANDARD")
    set_entity_attribute!(world, pid, "weight_kg", 15.0)
    schedule!(fel, EntityArrival(pid, 1, ta, 0, false, UInt16(1)), ta)
    for k in 1:4
        bid = new_entity_id!(world)
        set_entity_attribute!(world, bid, "weight_kg", 5.0)
        schedule!(fel, EntityArrival(bid, 1, ta, 0, false, UInt16(2)), ta)
    end
end

sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(88); t_end = 300.0)
println("Diverter counts = ", div_st.counts_by_port)
println("Pallets returned = ", world.zone_stats[5].total_departures,
        " | Individual boxes shipped = ", world.zone_stats[6].total_departures)
```

---

## Declarative Routing Sequences, Priority Dispatch & Per-Sink Exit Statistics

For multi-product job shops, heterogeneous parallel machines, and re-entrant manufacturing cells, `SimDES.jl` provides zero-hook, PDES-safe extensions:

- **`RoutingSequenceExtension` & `SequenceTableRoute`**: Attach named multi-step itineraries (`SequenceStepSpec(zone_id, element_id, service_override)`) per entity type. Each visit can optionally override the station's default service distribution — allowing re-entrant loops through the same cell with different cycle times on Visit 1 vs. Visit 2.
- **`ServiceTimeRuleExtension` (`register_zone_service_rules!`)**: Apply per-entity-type `FailureDistSpec` overrides and a multiplicative machine `speed_factor` (e.g. `0.8` for a 20% faster upgraded machine) without modifying hook code.
- **`FirstAvailableRoute`**: Scans candidate parallel machines in priority order, picking the first idle machine with an empty queue (falling back to lowest WIP on ties).
- **Zero-Time `:sink` Zones & `EntityTypeExitStatsExtension`**: Zones with `process_mode = :sink` record per-sink (`register_sink_zone_name!`) and per-entity-type online Welford departure/sojourn statistics (`OnlineSojournBucket`) while preserving incoming transfer delays and merging losslessly across Conservative PDES partitions.

### Live Example: Multi-Product Job Shop With Per-Step Overrides & Sink KPIs

```@example mfg_seq
using SimCore, SimDES, Random

world, fel = SimWorld(seed = 42), FutureEventList()

# Zones: 1 = Cell A, 2 = Cell B (upgraded 0.8x speed), 3 = Inspection, 4 = Finished Sink
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 100, service_dist = deterministic_service(4.0),
                routing = SequenceTableRoute(4, [2, 3, 4]))
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 100, service_dist = deterministic_service(5.0),
                routing = SequenceTableRoute(4, [1, 3, 4]))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 100, service_dist = deterministic_service(2.0),
                routing = SequenceTableRoute(4, [4]))
c4 = ZoneConfig(id = 4, num_servers = 1, capacity = typemax(Int), service_dist = deterministic_service(0.0),
                process_mode = :sink, routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
build_world!(world, c1, c2, c3, c4)
world.stats.warmup_complete = true
for z in 1:4; world.zone_stats[z].warmup_complete = true; end

# Upgraded Cell B runs 20% faster and uses part-specific times
register_zone_service_rules!(world, 2; speed_factor = 0.8,
    by_type = Dict(:part_a => FailureDistSpec(:constant, 4.0), :part_b => FailureDistSpec(:constant, 6.0)))

# Part A visits Cell A -> Cell B -> Inspection -> Sink
# Part B visits Cell B -> Cell A -> Cell B (re-entrant with 3.0s override) -> Sink
register_routing_sequence!(world, :part_a, [
    SequenceStepSpec(1, "cell_a", nothing),
    SequenceStepSpec(2, "cell_b", nothing),
    SequenceStepSpec(3, "inspect", nothing),
    SequenceStepSpec(4, "sink_out", nothing),
])
register_routing_sequence!(world, :part_b, [
    SequenceStepSpec(2, "cell_b", nothing),
    SequenceStepSpec(1, "cell_a", nothing),
    SequenceStepSpec(2, "cell_b", FailureDistSpec(:constant, 3.0)),
    SequenceStepSpec(4, "sink_out", nothing),
])
register_sink_zone_name!(world, 4, "sink_out")

for k in 1:40
    ta = 6.0 * (k - 1)
    eid = new_entity_id!(world)
    pt = isodd(k) ? :part_a : :part_b
    set_entity_attribute!(world, eid, "entity_type", String(pt))
    set_entity_sequence!(world, eid, pt; step = 1)
    first_z = pt === :part_a ? 1 : 2
    schedule!(fel, EntityArrival(eid, first_z, ta), ta)
end

sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(42); t_end = 600.0)
ext = ensure_exit_stats_extension!(world)
for (pt, b) in sort!(collect(ext.by_entity_type); by = first)
    println("Type ", pt, ": exits = ", b.count, ", mean sojourn = ", round(b.sojourn_sum / max(1, b.count); digits = 2), " s")
end
```

See standalone scripts `examples/07_bottlenecks_failures_changeovers_shifts.jl`, `examples/08_combiner_diverter_separator_cell.jl`, and `examples/13_routing_sequences_and_sinks.jl`.
