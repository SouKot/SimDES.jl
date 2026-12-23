# SimDES.jl

[![CI](https://github.com/SouKot/SimDES.jl/actions/workflows/CI.yml/badge.svg?branch=main)](https://github.com/SouKot/SimDES.jl/actions/workflows/CI.yml?query=branch%3Amain)
[![Dev](https://img.shields.io/badge/docs-dev-blue.svg)](https://SouKot.github.io/SimDES.jl/dev/)
[![Coverage](https://codecov.io/gh/SouKot/SimDES.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/SouKot/SimDES.jl)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPLv3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)

**A discrete-event simulation engine in Julia for queueing networks, material handling, and parallel DES execution, verified against closed-form analytical queueing theory.**

<p align="center">
  <img src="docs/src/assets/conveyor_simulation.gif" alt="SimDES Interactive Conveyor Simulation" width="850">
  <br>
  <em>Live material handling simulation using <code>SimDES.jl</code> and <code>GLMakie</code> (Example 6): physical conveyor transport, optical safety interlock gating, Zero-Pressure Accumulation (ZPA) queuing, and smooth flow resumption.</em>
</p>

---

## Installation

`SimDES.jl` depends on [`SimCore.jl`](https://github.com/SouKot/SimCore.jl) for foundational clocks, event keys, and online statistics:

```julia
using Pkg
Pkg.add("SimDES")
```

Or from the Pkg REPL (press `]`):

```julia-pkg
pkg> add SimDES
```

For interactive GUIs or publication plotting via the optional `SimDESMakieExt` extension, install a Makie backend (`GLMakie` or `CairoMakie`):

```julia
Pkg.add("GLMakie") # or Pkg.add("CairoMakie")
```

---

## Quickstart

Run an $M/M/1$ queue and inspect steady-state queueing metrics:

```julia
using SimDES, SimCore

# M/M/1 queue: λ = 2.0 arrivals/s, μ = 4.0 services/s (theoretical ρ = 0.50, W = 0.50)
stats = run_mm1!(2.0, 4.0; n_arrivals = 20_000, seed = 42)

summary = sim_summary(stats)
println("Server Utilization: ", round(summary.utilization; digits=3))
println("Mean System Wait W: ", round(summary.W; digits=3))
```

---

## Core Capabilities

1. **Analytically Verified Queueing Models**:
   All core dispatch paths are benchmarked against closed-form equations in [`test/runtests.jl`](test/runtests.jl):

   | System | Analytical Benchmark |
   | :--- | :--- |
   | $M/M/1$, $M/M/c$ | Exact steady-state $L$, $W$, $W_q$, and Erlang-C delay |
   | $M/M/1/K$ | Finite-buffer blocking / loss probability $P_b$ |
   | $M/D/1$, $M/G/1$ | Pollaczek–Khinchine mean waiting time |
   | Little's Law | Time-average $L = \lambda_{\text{eff}} \cdot W$ across topologies |
   | NHPP Arrivals | Lewis–Shedler non-homogeneous Poisson thinning |
   | Fork–Join & Jackson | Baccelli–Makowski bounds & product-form open networks |

2. **Physical Conveyor Kinematics**:
   - Free-flow, Zero-Pressure Accumulation (ZPA), and indexing conveyors with strict non-overlapping headway and upstream backpressure.
3. **Deterministic Total-Order FEL & Parallel PDES**:
   - `FlatBinaryMinHeap`: Contiguous array-backed binary min-heap ordered by picosecond `EventKey`, supporting zero-boxing `schedule_packed!`.
   - `SerialDESEngine` & `ConservativePDESEngine`: Swappable `AbstractDESEngine` layer with cache-isolated `SubModelPartition` shards, `SubModelDependencyGraph` promise horizons, lock-free `LockFreeMPSCQueue` handoffs, `DynamicPolicyRoute`, and multi-port `intake_mode`.
4. **Manufacturing Operations, Flow Transformation & Material Handling (`v0.3.0`)**:
   - **Reliability, Changeovers & Shifts**: Multi-mode `GeneralizedFailureModel` (`:operating_time`, `:calendar_time`, `:cycle_count` clocks across 8 distributions), declarative `SetupPolicy` changeover matrices, sparse `ShiftSchedule` calendars, 7-state residency + Roser active-period `compute_bottleneck_scores`, and `BlockAtOutlet` dead-end backpressure.
   - **Flow Control & Routing**: `CombinerRuntime` (`:pack`, `:join`, `:batch`), `SeparatorRuntime` (`:unpack`, `:dismantle`, `:clone`), `DiverterRuntime` with 8 declarative routing strategies (`LowestUtilizationRoute`, `MostFreeCapacityRoute`, `SequencePatternRoute`, `AttributeRuleRoute`, `PriorityBandRoute`, etc.).
   - **Material Handling & Shared Labor**: Multi-network `PathNetworkRuntime` (Dijkstra + runtime A* rerouting, `ControlAreaState`, `detect_deadlock_cycle`), standalone `ResourcePoolRuntime` (stationary & walking operators), 3D `StorageRackRuntime` (`bay × level × depth`), and `TransporterRuntime` (`:automatic` AGVs and `:manual` driver-coupled forklifts/tuggers).
5. **Optional Makie Extension (`SimDESMakieExt`)**:
   Loads automatically with `CairoMakie` or `GLMakie` with zero graphics overhead in headless usage:

   ```julia
   using SimDES, CairoMakie

   fig_q = plot_queue_history([0.0, 1.0, 2.0, 3.0], [0, 2, 1, 0]; title = "Queue Q(t)")
   save("queue_occupancy_chart.png", fig_q)
   ```

---

## Interactive Stepping & Examples

### Event-by-Event Stepping (`step_sim!`)

```julia
using SimDES, SimCore, Random

world   = SimWorld()
fel     = FutureEventList()
cfg     = ZoneConfig(id=1, arrival_rate=1.5, num_servers=1)
configs = Dict(1 => cfg)
build_world!(world, cfg)
rng     = MersenneTwister(42)

schedule!(fel, EntityArrival(UInt64(1), 1, 1.0), 1.0)
step_info = step_sim!(world, fel, configs, rng)
println("Processed $(typeof(step_info.event)) at simulated time t = $(step_info.t)")
```

### Playback Speed Control (`SimClock`)

```julia
using SimCore

clock = SimClock(1.0)     # 1 simulated second = 1 wall-clock second
set_speed!(clock, 5.0)    # Accelerate to 5x real-time
set_speed!(clock, Inf)    # Unthrottled CPU execution
pause!(clock)             # Pause simulation clock
```

### Example Scripts

Six standalone scripts in [`examples/`](examples/) demonstrate analytical audits, conveyors, and GLMakie UIs:

| Script | Scope |
| :--- | :--- |
| [`01_mm1_analytical_audit.jl`](examples/01_mm1_analytical_audit.jl) | $M/M/1$ benchmark vs. closed-form theory. |
| [`02_jackson_open_network.jl`](examples/02_jackson_open_network.jl) | 3-station open Jackson network with feedback routing. |
| [`03_conveyor_accumulation.jl`](examples/03_conveyor_accumulation.jl) | Zero-Pressure Accumulation conveyor under bottleneck. |
| [`04_nhpp_call_center.jl`](examples/04_nhpp_call_center.jl) | Time-varying arrivals via Lewis–Shedler thinning. |
| [`05_makie_visualization.jl`](examples/05_makie_visualization.jl) | Network schematic, queue chart, Gantt timeline, and animation. |
| [`06_interactive_conveyor_makie.jl`](examples/06_interactive_conveyor_makie.jl) | Interactive GLMakie GUI (or `--gif` headless export). |

```bash
julia --project=. examples/01_mm1_analytical_audit.jl
julia --project=. examples/06_interactive_conveyor_makie.jl --gif
```

---

## Documentation & Compatibility

- **Online Documentation**: [SimDES.jl Dev Docs](https://SouKot.github.io/SimDES.jl/dev/)
- **Local Documentation Build**:
  ```bash
  julia --project=docs -e 'using Pkg; Pkg.develop([PackageSpec(path="../SimCore"), PackageSpec(path=pwd())]); Pkg.instantiate(); include("docs/make.jl")'
  ```
- **Julia Compatibility**: Requires **Julia ≥ 1.10**; continuously tested across Linux, Windows, and macOS via GitHub Actions.

---

## Companion 3D Desktop Studio (HERMES Studio)

`SimDES.jl` is a 100% standalone Julia package with zero GUI dependencies. If you want an interactive 2D/3D visual modeling environment built on `SimDES.jl` (with 3D ZPA conveyors, coupled pedestrian crowd flow, live Dear ImGui/ImPlot charts, and embedded Julia scripting — 100% offline with zero telemetry), see [**HERMES Studio (Community Beta)**](https://github.com/SouKot/HERMES-Studio) and its [documentation portal](https://soukot.github.io/HERMES-Studio/).

---

## Development Status, AI Disclosure & License

`SimDES.jl` is currently in pre-`v1.0` development (`v0.3.0`). Core queueing primitives, event dispatch, manufacturing flow control, and PDES parity are verified against closed-form formulas and analytical invariants in [`test/runtests.jl`](test/runtests.jl); high-level builder APIs may still evolve before `v1.0`.

Portions of this codebase were developed with AI pair-programming assistance under human engineering review and analytical test verification.

Licensed under the [GNU Affero General Public License v3.0 or later (AGPL-3.0-or-later)](LICENSE).
