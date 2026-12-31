# SimDES.jl

*Mathematically verified discrete-event simulation engine in pure Julia — queueing networks, physical conveyors, manufacturing operations, intralogistics, deterministic Conservative PDES, and 10 Makie visualization recipes.*

[![CI](https://github.com/SouKot/SimDES.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/SouKot/SimDES.jl/actions/workflows/CI.yml)
[![Version](https://juliahub.com/docs/packages/SimDES/version.svg)](https://juliahub.com/ui/Packages/General/SimDES)
[![Coverage](https://codecov.io/gh/SouKot/SimDES.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/SouKot/SimDES.jl)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL%20v3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)

```@raw html
<p align="center">
  <img src="assets/conveyor_simulation.gif" alt="SimDES Interactive Conveyor Simulation" width="850">
  <br>
  <em>Physical conveyor kinematics with GLMakie (Example 6): optical safety interlock gating, Zero-Pressure Accumulation (ZPA) queuing without overlap, and smooth flow resumption.</em>
</p>
```

---

## Choosing Between `SimDES.jl`, `SimCore.jl`, and HERMES Studio

- Use **`SimDES.jl`** when you want a ready-to-run Julia discrete-event simulator delivering **`18.9M` serial / `72.4M` 8-thread PDES events/s** (`20×–260×` faster and `8,130×–47,200×` lower heap allocation than coroutine/callback peers, and `2.6×` faster than `Agents.jl` on multi-cell plants — see [Benchmarks & Ecosystem Comparison](@ref Benchmarks-and-Comparison)) with built-in queueing networks, ZPA conveyors, manufacturing cells (breakdowns, changeovers, shifts, combiners, diverters, separators), warehouses (3D racks, path networks, AGVs, walking operators), textbook output analysis, and 10 Makie visualization recipes.
- Use **[`SimCore.jl`](https://SouKot.github.io/SimCore.jl/)** directly if you are building a custom simulator from scratch and only need the underlying event kernel, clocks, streaming statistics, PLC control networks, or hardware planner.
- Use **[HERMES Studio](https://soukot.github.io/HERMES-Studio/)** if you want an interactive 2D/3D desktop visual authoring environment built on `SimCore.jl` and `SimDES.jl`.

---

## Installation

```julia
using Pkg
Pkg.add(["SimCore", "SimDES"])
```

For publication plotting or interactive GUIs via `SimDESMakieExt` (zero overhead when unloaded):

```julia
Pkg.add("CairoMakie")  # headless PNG / SVG / PDF
# or
Pkg.add("GLMakie")     # hardware-accelerated interactive windows
```

---

## 20-Line Quickstart (With Live Dashboard)

Build a 3-station line, capture a zero-overhead `SimTrace`, and render a 2×2 executive dashboard in one call:

```@example idx_qs
using SimCore, SimDES, CairoMakie, Random

world, fel = SimWorld(), FutureEventList()
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 30, service_dist = deterministic_service(1.2), routing = FixedRoute(2))
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 25, service_dist = erlang_service(3, 1.0 / 2.1), routing = FixedRoute(3))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 20, service_dist = deterministic_service(1.5), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

for k in 1:35
    schedule!(fel, EntityArrival(new_entity_id!(world), 1, 1.8 * (k - 1)), 1.8 * (k - 1))
end

trace = SimTrace()
sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(42); t_end = 90.0, trace = trace)
names = Dict(1 => "Infeed", 2 => "CNC Mill", 3 => "Inspection")

fig = plot_dashboard(world, configs; trace = trace, names = names, title = "3-Station Cell Executive Summary")
save("index_dashboard.png", fig)
nothing # hide
```

![3-Station Cell Executive Summary](index_dashboard.png)

---

## "How Do I…?" Method-to-Example Lookup

| Goal | Primary APIs | Guide | Standalone Script |
| :--- | :--- | :--- | :--- |
| Audit $M/M/1$, $M/M/c$, $M/M/1/K$, $M/D/1$, $M/G/1$ | `run_mm1!`, `run_mmc!`, `run_mm1k!`, `run_md1!`, `run_mg1!` | [Queueing Theory](@ref Queueing-Theory) | `examples/01_mm1_analytical_audit.jl` |
| Model an open Jackson network with feedback | `run_jackson!`, `ProbRoute` | [Queueing Theory](@ref Queueing-Theory) | `examples/02_jackson_open_network.jl` |
| Simulate ZPA, free-flow & indexing conveyors | `ZoneConfig(is_conveyor=true, conveyor_mode=...)`, `BlockAtOutlet` | [Conveyor Kinematics](@ref Conveyors) | `examples/03_conveyor_accumulation.jl` |
| Generate time-varying NHPP arrivals | `NHPPArrival`, `ArrivalRateSchedule`, `run_nhpp!` | [Queueing Theory](@ref Queueing-Theory) | `examples/04_nhpp_call_center.jl` |
| Add MTBF/MTTR failures, SKU changeovers & shifts | `GeneralizedFailureModel`, `SetupPolicy`, `ShiftSchedule`, `compute_bottleneck_scores` | [Manufacturing & Flow](@ref Manufacturing-and-Flow) | `examples/07_bottlenecks_failures_changeovers_shifts.jl` |
| Pack pallets, branch by attributes & unpack | `CombinerRuntime`, `DiverterRuntime`, `SeparatorRuntime`, `output_entity_type` | [Manufacturing & Flow](@ref Manufacturing-and-Flow) | `examples/08_combiner_diverter_separator_cell.jl` |
| Model 3D racks, path networks, AGVs & operators | `PathNetworkRuntime`, `StorageRackRuntime`, `ResourcePoolRuntime`, `TransporterRuntime` | [Material Handling](@ref Material-Handling) | `examples/09_warehouse_racks_paths_agv_operators.jl` |
| Write dynamic routing, hooks & custom events | `DynamicPolicyRoute`, `HookContext`, `apply_hook_commands!`, `SimDES.dispatch!` | [Hooks & Custom Logic](@ref Hooks-and-Custom-Logic) | `examples/10_custom_hooks_and_dynamic_routing.jl` |
| Compare scenarios with 95% Student-$t$ CIs | `replicate_parallel`, `StatsPipeline`, `plot_replications`, `plot_scenario_comparison` | [Quickstart](@ref Quickstart) · [Makie Recipes](@ref Makie-Recipes) | `examples/11_replications_warmup_and_scenarios.jl` |
| Run bit-exact multi-threaded Conservative PDES | `SerialDESEngine`, `ConservativePDESEngine`, `set_wire_delay!`, `sync_submodel_worlds_to_master!` | [Parallel DES & Engines](@ref PDES-and-Engines) | `examples/12_conservative_pdes_and_scaling.jl` |
| Plot all 10 diagnostic & publication figures | `SimTrace`, `simplot`, `plot_bottlenecks`, `plot_gantt`, `plot_dashboard`, `animate_sim` | [Makie Recipes](@ref Makie-Recipes) | `examples/05_makie_visualization.jl` |
| Run an interactive GLMakie conveyor GUI | `GLMakie`, `step_sim!`, `Observable` | [Makie Recipes](@ref Makie-Recipes) | `examples/06_interactive_conveyor_makie.jl` |

---

## Development Status & AI Collaboration Disclosure

`SimDES.jl` is actively developed pre-`v1.0`. Every queueing model, kinematic conveyor invariant, manufacturing flow hub, intralogistics subsystem, and serial/PDES parity path is continuously verified in `test/runtests.jl` and the 12 self-checking scripts in `examples/`. Portions of this codebase were developed with AI pair-programming assistance under human engineering review and formal mathematical verification.

---

## Manual Contents

```@contents
Pages = [
    "quickstart.md",
    "queueing_theory.md",
    "conveyors.md",
    "manufacturing_and_flow.md",
    "material_handling.md",
    "hooks_and_custom_logic.md",
    "pdes_and_engines.md",
    "makie_recipes.md",
    "benchmarks_and_comparison.md",
    "examples.md",
    "api.md",
]
Depth = 2
```
