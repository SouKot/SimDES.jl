# SimDES.jl

*Mathematically verified discrete-event simulation engine with analytical queueing benchmarks, conveyor kinematics, and Makie visualization recipes.*

[![CI](https://github.com/SouKot/SimDES.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/SouKot/SimDES.jl/actions/workflows/CI.yml)
[![Version](https://juliahub.com/docs/packages/SimDES/version.svg)](https://juliahub.com/ui/Packages/General/SimDES)
[![Coverage](https://codecov.io/gh/SouKot/SimDES.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/SouKot/SimDES.jl)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL%20v3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)

```@raw html
<p align="center">
  <img src="assets/conveyor_simulation.gif" alt="SimDES Interactive Conveyor Simulation" width="850">
  <br>
  <em>Physical conveyor kinematics with GLMakie: Optical safety interlock gating, Zero-Pressure Accumulation (ZPA) queuing without item volume destruction, and smooth flow resumption.</em>
</p>
```

---

## Overview

`SimDES.jl` is a high-performance discrete-event simulation library in pure Julia designed for operations research, manufacturing logistics, and queueing network analysis.

Every component in `SimDES.jl` is grounded in closed-form numerical mathematics and backed by continuous integration tests that verify simulation output against analytical queueing theory.

### Key Capabilities

1. **Analytical Queueing Benchmark Verification:**
   - Single and multi-server queues ($M/M/1$, $M/M/c$, $M/M/1/K$, $M/D/1$, $M/G/1$).
   - Multi-node networks: Jackson open product-form networks with routing probability matrices.
   - Non-homogeneous arrival processes: NHPP via Lewis-Shedler thinning.
   - Non-preemptive Head-Of-Line (HOL) priority queues.
   - Server availability degradation with stochastic failure/repair cycles.
   - Fork-Join synchronization systems audited against Baccelli-Makowski bounds.
2. **Physical Conveyor Kinematics:**
   - Free-flow, zero-pressure accumulation (ZPA), and indexing conveyors.
   - Physical non-overlapping headway constraints with strict zero-collision guarantees.
3. **Swappable DES Execution Engines & Conservative PDES (`v0.2.0`):**
   - Contiguous `FlatBinaryMinHeap` FEL ordered by picosecond-quantized `EventKey` (supporting zero-allocation `PackedEvent` scheduling via `schedule_packed!`).
   - `SerialDESEngine` with deterministic bit-for-bit replay parity.
   - Multi-threaded `ConservativePDESEngine` with `SubModelPartition` shards, promise horizons (`SubModelDependencyGraph`), lock-free `LockFreeMPSCQueue` cross-partition handoffs, and EWMA event-density gating.
   - Dynamic state-dependent routing (`DynamicPolicyRoute`), `HookContext` command application (`apply_hook_commands!`), and configurable multi-port intake arbitration (`:slot_order`, `:round_robin`, `:longest_queue`, `:highest_fill`).
4. **Manufacturing Operations, Flow Transformation & Material Handling (`v0.3.0`):**
   - **Generalized Reliability, Changeovers & Shifts:** `GeneralizedFailureModel` (`:operating_time`, `:calendar_time`, `:cycle_count` clocks across 8 distributions), sequence-dependent `SetupPolicy`, sparse `ShiftSchedule` calendars, 7-state residency + Roser active-period `compute_bottleneck_scores`, and `BlockAtOutlet` dead-end blocking.
   - **Flow Transformation & Decision Hubs:** `CombinerRuntime` (`:pack`, `:join`, `:batch`), `SeparatorRuntime` (`:unpack`, `:dismantle`, `:clone`), and `DiverterRuntime` with 8 declarative routing policies.
   - **Path Networks, Shared Labor, 3D Racks & Transporters:** Multi-network `PathNetworkRuntime` (Dijkstra + runtime A* rerouting, control areas, deadlock detection), `ResourcePoolRuntime`, 3D `StorageRackRuntime` (`bay × level × depth`), and `TransporterRuntime` (`:automatic` and `:manual` fleets with battery & dock orientation).
5. **Makie Package Extension (`SimDESMakieExt`):**
   - 2D process network schematics with flow vectors (`simplot`).
   - Discrete step-charts of queue occupancy over simulated time (`plot_queue_history`).
   - Server state schedules and Gantt timelines (`plot_gantt`).
   - Observable-backed entity flow animation (`animate_sim`).

---

## Installation & Dependencies

`SimDES.jl` **depends directly on `SimCore.jl`** for foundational simulation primitives (`SimWorld`, `FutureEventList`, event stepping, entity kinematics, and state management):

```julia
using Pkg
Pkg.add(["SimCore", "SimDES"])
```

For interactive Makie visualizations or publication plotting, install a Makie backend (e.g. `GLMakie` or `CairoMakie`):
```julia
Pkg.add("GLMakie") # or Pkg.add("CairoMakie")
```

---

## Early Stage Advisory (`v0.3.0`)

> **Notice:** `SimDES.jl` is currently at version `v0.3.0`. While all queueing invariants, analytical benchmarks, manufacturing flow blocks, and deterministic PDES tests pass automated verification, the public API may experience refinements prior to `v1.0.0`. Users in numerical mathematics and operations research are encouraged to audit their models and file feedback on [GitHub Issues](https://github.com/SouKot/SimDES.jl/issues).

---

## AI Collaboration Disclosure

This codebase was developed with the assistance of **Google DeepMind Antigravity**, an agentic AI pair programmer. All queueing theorems (Pollaczek-Khinchine, Erlang-B/C, Jackson's product form, Baccelli-Makowski bounds) and kinematic algorithms are empirically audited against closed-form mathematical equations.

---

## Runnable Verification Examples

`SimDES.jl` ships with 6 standalone, executable examples in its `examples/` directory:

| Script | Theoretical / Algorithmic Scope |
| :--- | :--- |
| `01_mm1_analytical_audit.jl` | $M/M/1$ queue benchmarked against closed-form theory. |
| `02_jackson_open_network.jl` | 3-station open Jackson network with product-form routing. |
| `03_conveyor_accumulation.jl` | Zero-Pressure Accumulation (ZPA) physical line under bottleneck. |
| `04_nhpp_call_center.jl` | Time-varying Poisson demand via Lewis-Shedler thinning. |
| `05_makie_visualization.jl` | Makie recipes, live Observable animation, and schedule timelines. |
| `06_interactive_conveyor_makie.jl` | Interactive GLMakie GUI with animated conveyor, obstruction gate, and ZPA/rigid modes. |

### Running from the Terminal
```bash
julia --project=. examples/01_mm1_analytical_audit.jl
julia --project=. examples/06_interactive_conveyor_makie.jl
```

### Running from the Julia REPL
```julia
using Pkg; Pkg.activate(".")
include("examples/01_mm1_analytical_audit.jl")
include("examples/05_makie_visualization.jl")
include("examples/06_interactive_conveyor_makie.jl")
```

---

## Environment & Local Documentation Build

* **Operating System**: **Ubuntu 26.04.1 LTS** (`x86_64`)
* **Julia Compatibility**: Julia 1.10+ LTS and Julia 1.13.0 (456/456 test assertions passing clean)
* **CI/CD Status**: Automated GitHub Actions workflows (`CI.yml`, `Documentation.yml`, `TagBot.yml`) run on pushes and pull requests to `main`.
* **Building Documentation Locally**:
  ```bash
  julia --project=docs -e 'using Pkg; Pkg.develop([PackageSpec(path="../SimCore"), PackageSpec(path=pwd())]); Pkg.instantiate(); include("docs/make.jl")'
  ```

---

## Manual Contents

```@contents
Pages = [
    "queueing_theory.md",
    "conveyors.md",
    "manufacturing_and_flow.md",
    "material_handling.md",
    "pdes_and_engines.md",
    "makie_recipes.md",
    "api.md",
]
Depth = 2
```
