# [Benchmarks & Ecosystem Comparison](@id Benchmarks-and-Comparison)

`SimDES.jl` + `SimCore.jl` are engineered for **high-throughput, deterministic discrete-event simulation** with **built-in industrial primitives, textbook output analysis, and publication-grade Makie diagnostics** — rather than leaving users to assemble queues, conveyors, breakdowns, shifts, racks, statistics, and plots from raw coroutines or callback loops.

---

## Why `SimDES.jl` Scales to `72M+ ev/s` (Architectural Advantage)

Traditional process-oriented DES packages (`ConcurrentSim.jl`, `SimPy`) allocate a resumable coroutine/generator state machine and closure listeners for every arriving entity. Callback-oriented frameworks (`DiscreteEvents.jl`) allocate closure-wrapped action objects per scheduled transition. General-purpose ABM event queues (`Agents.jl`'s `EventQueueABM`) achieve fast single-threaded raw loops when users hand-write minimal state structs, but run strictly single-threaded per simulation run and do not provide built-in industrial DES primitives, PASTA residency accounting, or parallel PDES.

By contrast, `SimDES.jl` + `SimCore.jl` combine:
1. **48-byte `isbitstype` `PackedEvent` payloads** stored directly inside a contiguous array-backed `FlatBinaryMinHeap` — cutting cumulative heap traffic on a 2,000,000-event $M/M/1$ run from **`2–12 GiB` down to `0.255 MiB` (`0.13 bytes/event`)** while maintaining full per-entity tracking, PASTA queue integrals, and 7-state SEMI E10 residency accounting.
2. **Picosecond-quantized 128-bit `EventKey`** `(t_ps, priority_eps, source_zone, seq)` plus per-zone `Xoshiro` RNGs and bounded wave-front `ConservativePDESEngine` execution — eliminating IEEE-754 tie-breaking drift and scaling to **`72.4M events/s` on 8 cores** with **bit-for-bit identical (`==`)** results against `SerialDESEngine`.

---

## Disclosed Hardware, Versions & Methodology

| Parameter | Measured Configuration |
| :--- | :--- |
| **CPU / OS** | 12th Gen Intel Core i9-12900KF (16C / 24T), Linux `x86_64` |
| **Primary Stack** | `Julia v1.13.0`, `SimCore.jl`, `SimDES.jl` (`-t 1` to `-t 8` for PDES) |
| **Peer Libraries** | `Agents.jl v7.1.3` (`EventQueueABM`), `ConcurrentSim.jl v1.5.2` (`ResumableFunctions v1.0.8`), `DiscreteEvents.jl v0.3.5`, `Python 3.14.4` + `SimPy 4.1.2` |
| **Protocol** | Median wall-clock time across `3` full runs after JIT warm-up; every peer coded using its fastest idiomatic API (`EventQueueABM` with `autogenerate_on_add = false` for `Agents.jl`, `@resumable` + `Resource` for `ConcurrentSim.jl`, pure `event!` callbacks avoiding `Channel`/`Task` overhead for `DiscreteEvents.jl`) |
| **Correctness Gate** | Every run asserts simulated mean wait/sojourn within analytical queueing theory; every PDES run asserts **bit-for-bit (`==`) equality** with `SerialDESEngine` across all per-zone accumulators |

---

## Benchmark 1 — $M/M/1$ Single-Server Queue (`~2.0M` Events)

Continuous-time $M/M/1$ queue ($\lambda = 0.8\,\mathrm{s}^{-1}$, $\mu = 1.0\,\mathrm{s}^{-1}$, $\rho = 0.80$, $t_{\text{end}} = 1{,}250{,}000\,\mathrm{s}$, ~1M arrivals / ~2M discrete transitions), checked against exact analytical $W_q = \frac{\rho}{\mu(1-\rho)} = 4.000\,\mathrm{s}$:

| Engine | Style | Events | Median Wall | Throughput | Speedup (`SimDES` vs. Peer) | Heap Allocated | Measured $W_q$ (Theory `4.000 s`) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`Agents.jl v7.1.3`** *(hand-coded station)* | 1 persistent agent, minimal custom loop (1T) | 1,999,887 | 0.055 s | 36.16M ev/s | `0.52×` *(minimal loop, no DES stats/entities)* | 0.09 MiB | 4.085 s (`2.12%`) |
| **`Agents.jl v7.1.3`** *(customer-as-agent)* | `add_agent!`/`remove_agent!` per customer (1T) | 1,999,887 | 0.087 s | 22.90M ev/s | `0.83×` *(uses `122×` more RAM)* | 31.09 MiB | 4.085 s (`2.12%`) |
| **`SimDES.jl` Serial** | Full DES engine (packed FEL, entities, PASTA & 7-state residency) | 1,999,887 | **0.106 s** | **18.91M ev/s** | `1.0×` *(fastest full DES)* | **0.255 MiB** (`0.13 B/ev`) | 4.085 s (`2.12%`) |
| **`DiscreteEvents.jl v0.3.5`** | Pure `event!` callbacks | 1,999,887 | 2.119 s | 0.944M ev/s | **`20.0×` faster** | 2,073.7 MiB (`~8,130×` more) | 4.085 s (`2.12%`) |
| **`SimPy 4.1.2`** (Python) | Generator coroutines | 1,995,199 | 4.256 s | 0.469M ev/s | **`40.2×` faster** | Python GC | 3.995 s (`0.13%`) |
| **`ConcurrentSim.jl v1.5.2`** | `@resumable` coroutines | 2,000,670 | 7.057 s | 0.284M ev/s | **`66.7×` faster** | 12,042.0 MiB (`~47,200×` more) | 4.091 s (`2.28%`) |

!!! note "Why `Agents.jl` Is Faster on 1 Core — and Why `SimDES.jl` / HERMES Studio Pulls Ahead on Real Models"
    On a single core, the gap on $M/M/1$ is only **~25 nanoseconds per event** (`~53 ns/ev` in `SimDES.jl` vs. `~28 ns/ev` in `Agents.jl` `fast_station`), reflecting four concrete pieces of built-in work that `SimDES.jl` (and HERMES Studio) performs automatically on every transition:

    1. **Picosecond total-order FEL vs. raw `Float64` queue (~12–15 ns/ev):** `Agents.jl`'s `EventQueueABM` keys events on a bare `Float64` timestamp (`8 B`) + `(agent_id, event_idx)`, which is lightweight on 1 core but subject to IEEE-754 floating-point tie drift (`0.1 + 0.2 != 0.3`). `SimDES.jl` quantizes every timestamp to integer picoseconds (`to_picoseconds`), packs a universal 48-byte `PackedEvent` with a 24-byte 4-tuple `EventKey(t_ps, priority_eps, source_zone, seq)` (`88 B` node), and supports lazy event cancellation (`cancel!`) — the exact substrate required for bit-exact multi-core PDES.
    2. **Real tracked entities vs. scalar counters (~6–8 ns/ev):** `Agents.jl`'s `fast_station` loop has **no customer entities at all** — just `busy::Bool` and a `Vector{Float64}` of arrival times. When customers are modeled as actual agents (`add_agent!`/`remove_agent!`), `Agents.jl` drops from `36.2M` to `22.9M ev/s` (within `1.21×` of `SimDES.jl`) while allocating **`31.1 MiB`** (`122×` more than `SimDES.jl`'s **`0.255 MiB`**). `SimDES.jl` tracks every entity in `DirectEntityTable{DESAgent}`, `entry_times`, and `zone.in_service` by default so preemption, breakdowns, attribute routing, live HERMES Studio inspection, and `SimTrace` work with zero model rewrites.
    3. **Automatic PASTA queue integrals & 7-state SEMI E10 residency (~6–8 ns/ev):** The `Agents.jl` script increments only 4 scalar counters (`arrivals`, `departures`, `wait_sum`, `sojourn_sum`) with no time-weighted $\bar{L}$, no per-zone utilization/uptime breakdown, and no bottleneck accounting. `SimDES.jl` computes exact PASTA integrals, 7-state SEMI E10 residency, and Roser active-period streaks on both `world.stats` and every `zone_stats[z]` automatically.
    4. **Direct synchronous callbacks vs. genuine FEL routing (64-zone 1T):** In our `Agents.jl` 64-zone script, intra-line hops (`stage 1→2→3→4`, `5→6→7→8`) call `_enqueue_station!` synchronously inside the departure handler, skipping `~1.44M` heap push/pop cycles. `SimDES.jl` routes every inter-station transfer through the FEL so wire delays, blocking backpressure, hooks, and cross-SubModel PDES boundaries behave uniformly on every edge.

    **Where `SimDES.jl` & HERMES Studio win decisively:** `Agents.jl`'s `EventQueueABM` runs strictly single-threaded per simulation run (`27.8M ev/s` ceiling on the 64-zone plant; `ensemblerun!` only parallelizes independent seeds). `SimDES.jl`'s `ConservativePDESEngine` scales cleanly across cores to **`43.6M ev/s` (4T, `1.57×` faster than `Agents.jl`)** and **`72.4M ev/s` (8T, `2.60×` faster than `Agents.jl`)** with **bit-for-bit identical (`==`)** results across thread counts.

---

## Benchmark 2 — 64-Zone / 16-SubModel Plant (Multi-Core PDES Scaling)

Realistic **64-zone fulfillment plant** (`8` parallel lines × `8` stations partitioned into `16` `SubModelPartition` shards of `4` zones each, $\lambda = 20\,\mathrm{s}^{-1}$, $\mu = 25\,\mathrm{s}^{-1}$, `5.0 s` inter-cell conveyor lookahead, $t_{\text{end}} = 1{,}500\,\mathrm{s}$ = **`3,818,045` events**, analytical $W_{\text{total}} = 6.60\,\mathrm{s}$):

| Engine Mode | Threads | Events | Median Wall | Throughput | Speedup vs. Serial | Speedup vs. `ConcurrentSim` | Measured $W_{\text{total}}$ (`6.60 s`) | 64-Zone Parity |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **`ConcurrentSim.jl v1.5.2`** | 1 | 3,812,944 | 13.753 s | 0.277M ev/s | `0.03×` | `1.0×` | 6.609 s (`0.14%`) | — |
| **`Agents.jl v7.1.3` `EventQueueABM`** *(1T max)* | 1 | 3,824,638 | 0.137 s | 27.83M ev/s | `2.76×` | `100.1×` | 6.590 s (`0.15%`) | Single-threaded only |
| **`SimDES.jl` Serial** | 1 | 3,818,045 | 0.379 s | 10.06M ev/s | `1.00×` | **`36.2×`** | 6.592 s (`0.12%`) | **Baseline** |
| **`SimDES.jl` PDES (1T)** | 1 | 3,818,045 | 0.281 s | 13.60M ev/s | **`1.35×`** | **`49.0×`** | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |
| **`SimDES.jl` PDES (2T)** | 2 | 3,818,045 | 0.156 s | 24.42M ev/s | **`2.43×`** | **`88.0×`** | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |
| **`SimDES.jl` PDES (4T)** | 4 | 3,818,045 | **0.088 s** | **43.56M ev/s** | **`4.33×`** | **`156.9×`** (`1.57×` vs. `Agents.jl`) | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |
| **`SimDES.jl` PDES (8T)** | 8 | 3,818,045 | **0.053 s** | **72.39M ev/s** | **`7.19×`** | **`260.7×`** (`2.60×` vs. `Agents.jl`) | 6.592 s (`0.12%`) | **Bit-Exact (`==`)** |

!!! note "Even Small 4-Stage Pipelines Now Scale With PDES"
    Thanks to bounded wave-front cross-SubModel execution, even a small **4-stage tandem conveyor** (`1.60M` events, `5.0 s` belts) scales from `10.39M ev/s` (`0.154 s`, Serial) to **`18.20M ev/s`** (`0.088 s`, `1.75×` faster than Serial, `44.2×` faster than `SimPy`) on 4 cores with bit-exact parity. For sparse workloads with minimal lookahead, `ConservativePDESEngine`'s adaptive EWMA gate stays serial automatically, and `SimCore.replicate_parallel` remains the fastest way to scale independent multi-seed Monte Carlo experiments across cores.

---

## Full Ecosystem Capability Matrix

Beyond raw speed, the largest day-to-day productivity difference is what ships **built-in and analytically verified** vs. what you must hand-code from low-level primitives (`DIY`):

| Capability | `SimDES.jl` + `SimCore.jl` | `Agents.jl` (`EventQueueABM`) | `ConcurrentSim.jl` | `DiscreteEvents.jl` | `SimPy` (Python) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Core Paradigm** | Zone-graph + packed FEL + multiple-dispatch `dispatch!` & hooks | Agent-based `EventQueueABM` (event callbacks on agents) | Process-oriented `@resumable` / `@yield` coroutines | Event / clock callback scheduling | Process-oriented Python generators |
| **Throughput ($M/M/1$ · 64-Zone)** | **`18.9M` (1T) · `72.4M` (8T PDES)** (`0.13 B/ev`) | `22.9M–36.2M` (1T) · `27.8M` (1T max) | `0.28M` (1T) · `0.28M` (1T) | `0.94M` (1T) | `0.47M` (1T, GIL) |
| **Deterministic Multi-Core PDES** | **Built-in** (`ConservativePDESEngine`, bit-exact `1T == 8T`) | No (1T per run; `ensemblerun!` for multi-seed) | No (single-threaded) | Experimental multi-clock | No (single-threaded) |
| **Physical Conveyors** | **Built-in** (`:free_flow`, `:accumulating` ZPA, `:indexing`, `BlockAtOutlet`) | DIY | DIY | DIY | DIY |
| **MTBF/MTTR Failures & Changeovers** | **Built-in** (3 wear clocks, 8 dists, 4 interruption policies, `SetupPolicy` SKU matrices) | DIY | DIY | DIY | DIY |
| **Shift Calendars & 7-State Bottlenecks** | **Built-in** (`ShiftSchedule`, SEMI E10 7-state residency, Roser `compute_bottleneck_scores`) | DIY | DIY | DIY | DIY |
| **Combiner / Separator / Diverter** | **Built-in** (`:pack`/`:join`/`:batch`, `:unpack`/`:dismantle`/`:clone`, 8 routing policies) | DIY | DIY | DIY | DIY |
| **Racks, Path Networks, AGVs & Labor** | **Built-in** (3D racks ABC/FEFO, Dijkstra + dynamic A* detour, battery AGVs, manual driver-seized forklifts) | Spatial grids / graphs (industrial logistics DIY) | DIY | DIY | DIY |
| **Output Analysis & Warm-Up** | **Built-in** ($O(1)$ Welford + $P^2$ quantiles, Riemann means, `WelchDetector`, `check_littles_law`, `batch_means_ci`, `replicate_parallel` 95% Student-$t$ CIs) | `run!` data collection (queueing stats DIY) | DIY | DIY | DIY |
| **Analytical Verification Suite** | **Built-in CI** ($M/M/1$, $M/M/c$, $M/M/1/K$, $M/D/1$, $M/G/1$, Jackson, HOL priority, NHPP, Fork–Join) | User tests | User tests | User tests | User tests |
| **Native Visualization (`Makie`)** | **Built-in optional extension** (`SimDESMakieExt`: 10 recipes, 3 themes, 2×2 dashboards, `SimTrace` replay) | `abmplot` (spatial ABM focus) | None built-in | None built-in | None built-in |
| **Imperative `@yield` Coroutine Style** | Not used (use `DynamicPolicyRoute`, `HookContext`, or custom `dispatch!`) | Not used (callback actions) | **Best-in-class in Julia** | Supported via `Channel`/`Task` | **Best-in-class in Python** |
| **Open-Source License** | **AGPLv3** *(commercial OEM option)* | **MIT** | **MIT** | **MIT** | **MIT** |

---

## When to Choose Which Package

- **Choose `SimDES.jl` + `SimCore.jl`** when you are modeling queueing networks, manufacturing lines, conveyors, warehouses, or intralogistics; need **19M–72M ev/s** throughput, deterministic multi-core PDES (`2.6×` faster than `Agents.jl` on 64-zone plants), or large multi-seed parameter sweeps; want built-in 7-state bottlenecks, Student-$t$ CIs, and publication-ready Makie plots without writing boilerplate; or want an upgrade path to interactive 3D modeling in [HERMES Studio](https://soukot.github.io/HERMES-Studio/).
- **Choose `Agents.jl`** when your primary model is spatial/ecological/social agent-based modeling (grids, graphs, continuous space, ABM behavioral rules) or a lightweight single-threaded custom event loop under an **MIT** license.
- **Choose `ConcurrentSim.jl`** (or `SimPy` in Python) when your model is best expressed as short imperative `@resumable`/`@yield` coroutine scripts with custom ad-hoc synchronization and you specifically need an **MIT** license.
- **Choose `DiscreteEvents.jl`** when you want lightweight arbitrary Julia function/expression callbacks scheduled on a simple clock under an **MIT** license. *(Note: `DiscreteEvents v0.3.5` currently throws a `Base.isfull(Channel)` method-overwrite precompilation error on Julia `1.13.0`, falling back to runtime loading.)*

---

## Reproducing Every Benchmark Locally

All peer comparison scripts (`SimDES.jl`, `Agents.jl`, `ConcurrentSim.jl`, `DiscreteEvents.jl`, `SimPy`) are publicly reproducible from the [HERMES Studio Benchmarks repository](https://github.com/SouKot/HERMES-Studio/tree/main/docs_portal/benchmarks):

```bash
git clone https://github.com/SouKot/HERMES-Studio.git
cd HERMES-Studio/docs_portal/benchmarks
bash run_all.sh --full
julia --project=. -t 8 bench_pdes_scaling_simdes.jl --t-end 1500 --repeats 3
```
