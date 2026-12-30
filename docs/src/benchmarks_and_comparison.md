# [Benchmarks & Ecosystem Comparison](@id Benchmarks-and-Comparison)

`SimDES.jl` + `SimCore.jl` are engineered for **high-throughput, deterministic discrete-event simulation** with **built-in industrial primitives, textbook output analysis, and publication-grade Makie diagnostics** — rather than leaving users to assemble queues, conveyors, breakdowns, shifts, racks, statistics, and plots from raw coroutines or callback loops.

---

## Why `SimDES.jl` Is `15×–107×` Faster (Architectural Advantage)

Traditional process-oriented DES packages (`ConcurrentSim.jl`, `SimPy`) allocate a resumable coroutine/generator state machine and closure listeners for every arriving entity. Callback-oriented frameworks (`DiscreteEvents.jl`) allocate closure-wrapped action objects per scheduled transition.

By contrast, `SimDES.jl` + `SimCore.jl` use:
1. **48-byte `isbitstype` `PackedEvent` payloads** stored directly inside a contiguous array-backed `FlatBinaryMinHeap` — cutting cumulative heap traffic on a 2,000,000-event simulation from **`2–12 GiB` down to `3.47 MiB` (`~1.8 bytes/event`)**.
2. **Picosecond-quantized 128-bit `EventKey`** `(t_ps, priority_eps, source_zone, seq)` plus per-zone `Xoshiro` RNGs — eliminating IEEE-754 tie-breaking drift and enabling **bit-for-bit identical** multi-core execution via `ConservativePDESEngine`.

---

## Disclosed Hardware, Versions & Methodology

| Parameter | Measured Configuration |
| :--- | :--- |
| **CPU / OS** | 12th Gen Intel Core i9-12900KF (16C / 24T), Linux `x86_64` |
| **Primary Stack** | `Julia v1.13.0`, `SimCore.jl`, `SimDES.jl` (`-t 1` to `-t 8` for PDES) |
| **Peer Libraries** | `ConcurrentSim.jl v1.5.2` (`ResumableFunctions v1.0.8`), `DiscreteEvents.jl v0.3.5`, `Python 3.14.4` + `SimPy 4.1.2` |
| **Protocol** | Median wall-clock time across `3` full runs after JIT warm-up; every peer coded using its fastest idiomatic API (`@resumable` + `Resource` for `ConcurrentSim.jl`, pure `event!` callbacks avoiding `Channel`/`Task` overhead for `DiscreteEvents.jl`) |
| **Correctness Gate** | Every run asserts simulated mean wait/sojourn within analytical queueing theory; every PDES run asserts **bit-for-bit (`==`) equality** with `SerialDESEngine` across all per-zone accumulators |

---

## Benchmark 1 — $M/M/1$ Single-Server Queue (`~2.0M` Events)

Continuous-time $M/M/1$ queue ($\lambda = 0.8\,\mathrm{s}^{-1}$, $\mu = 1.0\,\mathrm{s}^{-1}$, $\rho = 0.80$, $t_{\text{end}} = 1{,}250{,}000\,\mathrm{s}$, ~1M arrivals / ~2M discrete transitions), checked against exact analytical $W_q = \frac{\rho}{\mu(1-\rho)} = 4.000\,\mathrm{s}$:

| Engine | Style | Events | Median Wall | Throughput | Speedup (`SimDES` vs. Peer) | Heap Allocated | Measured $W_q$ (Theory `4.000 s`) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`SimDES.jl` Serial** | Packed 48 B flat heap | 1,999,887 | **0.145 s** | **13.79M ev/s** | `1.0×` *(fastest)* | **3.47 MiB** (`~1.8 B/ev`) | 4.085 s (`2.12%`) |
| **`DiscreteEvents.jl v0.3.5`** | Pure `event!` callbacks | 1,999,887 | 2.119 s | 0.944M ev/s | **`14.6×` faster** | 2,073.7 MiB (`597×` more) | 4.085 s (`2.12%`) |
| **`SimPy 4.1.2`** (Python) | Generator coroutines | 1,995,199 | 4.256 s | 0.469M ev/s | **`29.4×` faster** | Python GC | 3.995 s (`0.13%`) |
| **`ConcurrentSim.jl v1.5.2`** | `@resumable` coroutines | 2,000,670 | 7.057 s | 0.284M ev/s | **`48.7×` faster** | 12,042.0 MiB (`3,468×` more) | 4.091 s (`2.28%`) |

---

## Benchmark 2 — 64-Zone / 16-SubModel Plant (Multi-Core PDES Scaling)

Realistic **64-zone fulfillment plant** (`8` parallel lines × `8` stations partitioned into `16` `SubModelPartition` shards of `4` zones each, $\lambda = 20\,\mathrm{s}^{-1}$, $\mu = 25\,\mathrm{s}^{-1}$, `5.0 s` inter-cell conveyor lookahead, $t_{\text{end}} = 1{,}500\,\mathrm{s}$ = **`3,818,045` events**, analytical $W_{\text{total}} = 6.60\,\mathrm{s}$):

| Engine Mode | Threads | Events | Median Wall | Throughput | Speedup vs. Serial | Speedup vs. `ConcurrentSim` | Measured $W_{\text{total}}$ (`6.60 s`) | 64-Zone Parity |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **`ConcurrentSim.jl v1.5.2`** | 1 | 3,812,944 | 13.753 s | 0.277M ev/s | `0.04×` | `1.0×` | 6.609 s (`0.14%`) | — |
| **`SimDES.jl` Serial** | 1 | 3,818,045 | 0.557 s | 6.86M ev/s | `1.00×` | **`24.7×`** | 6.592 s (`0.12%`) | **Baseline** |
| **`SimDES.jl` PDES (2T)** | 2 | 3,818,045 | 0.375 s | 10.18M ev/s | **`1.48×`** | **`36.7×`** | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |
| **`SimDES.jl` PDES (4T)** | 4 | 3,818,045 | 0.217 s | 17.60M ev/s | **`2.57×`** | **`63.4×`** | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |
| **`SimDES.jl` PDES (8T)** | 8 | 3,818,045 | **0.128 s** | **29.80M ev/s** | **`4.34×`** | **`107.4×`** | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |

!!! note "Honest Crossover Guidance (Small vs. Large Models)"
    Conservative PDES accelerates large, multi-cell models with positive inter-partition lookahead (e.g., conveyors or AGV transfers). On small 4-station pipelines with trivial per-event math, cross-thread mailbox overhead makes `SerialDESEngine` faster (`7.54M ev/s` vs. `2.64M ev/s`, still `18.3×` faster than `SimPy`) — which is why `ConservativePDESEngine`'s adaptive EWMA gate stays serial automatically on sparse workloads, and why `SimCore.replicate_parallel` is the fastest way to scale multi-seed Monte Carlo experiments across cores.

---

## Full Ecosystem Capability Matrix

Beyond raw speed, the largest day-to-day productivity difference is what ships **built-in and analytically verified** vs. what you must hand-code from low-level primitives (`DIY`):

| Capability | `SimDES.jl` + `SimCore.jl` | `ConcurrentSim.jl` | `DiscreteEvents.jl` | `SimPy` (Python) |
| :--- | :--- | :--- | :--- | :--- |
| **Core Paradigm** | Zone-graph + packed FEL + multiple-dispatch `dispatch!` & hooks | Process-oriented `@resumable` / `@yield` coroutines | Event / clock callback scheduling | Process-oriented Python generators |
| **Throughput ($M/M/1$)** | **`13.79M ev/s`** (`~1.8 B/ev`) | `0.28M ev/s` (`~6 KB/ev`) | `0.94M ev/s` (`~1 KB/ev`) | `0.47M ev/s` (GIL) |
| **Deterministic Multi-Core PDES** | **Built-in** (`ConservativePDESEngine`, bit-exact `1T == 8T`) | No (single-threaded) | Experimental multi-clock | No (single-threaded) |
| **Physical Conveyors** | **Built-in** (`:free_flow`, `:accumulating` ZPA, `:indexing`, `BlockAtOutlet`) | DIY | DIY | DIY |
| **MTBF/MTTR Failures & Changeovers** | **Built-in** (3 wear clocks, 8 dists, 4 interruption policies, `SetupPolicy` SKU matrices) | DIY | DIY | DIY |
| **Shift Calendars & 7-State Bottlenecks** | **Built-in** (`ShiftSchedule`, SEMI E10 7-state residency, Roser `compute_bottleneck_scores`) | DIY | DIY | DIY |
| **Combiner / Separator / Diverter** | **Built-in** (`:pack`/`:join`/`:batch`, `:unpack`/`:dismantle`/`:clone`, 8 routing policies) | DIY | DIY | DIY |
| **Racks, Path Networks, AGVs & Labor** | **Built-in** (3D racks ABC/FEFO, Dijkstra + dynamic A* detour, battery AGVs, manual driver-seized forklifts) | DIY | DIY | DIY |
| **Output Analysis & Warm-Up** | **Built-in** ($O(1)$ Welford + $P^2$ quantiles, Riemann means, `WelchDetector`, `check_littles_law`, `batch_means_ci`, `replicate_parallel` 95% Student-$t$ CIs) | DIY | DIY | DIY |
| **Analytical Verification Suite** | **Built-in CI** ($M/M/1$, $M/M/c$, $M/M/1/K$, $M/D/1$, $M/G/1$, Jackson, HOL priority, NHPP, Fork–Join) | User tests | User tests | User tests |
| **Native Visualization (`Makie`)** | **Built-in optional extension** (`SimDESMakieExt`: 10 recipes, 3 themes, 2×2 dashboards, `SimTrace` replay) | None built-in | None built-in | None built-in |
| **Imperative `@yield` Coroutine Style** | Not used (use `DynamicPolicyRoute`, `HookContext`, or custom `dispatch!`) | **Best-in-class in Julia** | Supported via `Channel`/`Task` | **Best-in-class in Python** |
| **Open-Source License** | **AGPLv3** *(commercial OEM option)* | **MIT** | **MIT** | **MIT** |

---

## When to Choose Which Package

- **Choose `SimDES.jl` + `SimCore.jl`** when you are modeling queueing networks, manufacturing lines, conveyors, warehouses, or intralogistics; need **10M–30M ev/s** throughput, multi-core bit-exact PDES, or large multi-seed parameter sweeps; want built-in 7-state bottlenecks, Student-$t$ CIs, and publication-ready Makie plots without writing boilerplate; or want an upgrade path to interactive 3D modeling in [HERMES Studio](https://soukot.github.io/HERMES-Studio/).
- **Choose `ConcurrentSim.jl`** (or `SimPy` in Python) when your model is best expressed as short imperative `@resumable`/`@yield` coroutine scripts with custom ad-hoc synchronization and you specifically need an **MIT** license.
- **Choose `DiscreteEvents.jl`** when you want lightweight arbitrary Julia function/expression callbacks scheduled on a simple clock under an **MIT** license. *(Note: `DiscreteEvents v0.3.5` currently throws a `Base.isfull(Channel)` method-overwrite precompilation error on Julia `1.13.0`, falling back to runtime loading.)*

---

## Reproducing Every Benchmark Locally

All peer comparison scripts (`SimDES.jl`, `ConcurrentSim.jl`, `DiscreteEvents.jl`, `SimPy`) are publicly reproducible from the [HERMES Studio Benchmarks repository](https://github.com/SouKot/HERMES-Studio/tree/main/docs_portal/benchmarks):

```bash
git clone https://github.com/SouKot/HERMES-Studio.git
cd HERMES-Studio/docs_portal/benchmarks
bash run_all.sh --full
julia --project=. -t 8 bench_pdes_scaling_simdes.jl --t-end 1500 --repeats 3
```
