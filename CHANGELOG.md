# Changelog

All notable changes to `SimDES.jl` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [v0.5.0] - 2027-01-02

### Added
- **Declarative Routing Sequences, Priority Dispatch & Per-Type Service Rules (`bm3_extensions.jl`, `diverter.jl`, `dispatch.jl`):** Added `FirstAvailableRoute`, `SequenceTableRoute` (including loop tap-off pass-through when `fallback_dest > 0`), `ServiceTimeRuleExtension` (`ZoneServiceRules` with `speed_factor` and `by_type` overrides), `RoutingSequenceExtension` (`SequenceStepSpec` with optional per-step service overrides), `EntityTypeExitStatsExtension` (per-sink and per-entity-type online sojourn buckets), and `:lognormal_log` in `sample_dist`.
- **First-Class Zero-Time `:sink` Zones:** Zones with `process_mode === :sink` now process arrivals at zero service time while preserving incoming wire delays, transporter deliveries, and per-sink / per-entity-type departure & sojourn statistics without double-counting station totals.
- **Documentation & Standalone Example 13 (`docs/`, `examples/13_routing_sequences_and_sinks.jl`):** Documented all 19 new routing-sequence, per-type service-rule, and exit-statistics APIs with strict Documenter export coverage and added a self-verifying multi-product job-shop & Conservative PDES parity example.

### Fixed
- **Unfused Queue Parked-Wait & Zero-Delay Diverter Backpressure:** Tracked parked wait time (`t - svc_end_t`) on `:queue_buffer` and zero-delay diverter zones and propagated backpressure wakeups through empty zero-delay diverters, eliminating queue-length/wait bias on `Queue -> Diverter -> Server` topologies.
- **Conservative PDES Extension Sharding, Lock-Free Type Interning & O(1) Upstream Release (`pdes/engine.jl`, `bm3_extensions.jl`, `dispatch.jl`):** Preserved shift schedules, entity-type templates, diverters, separators, combiners, failures, setups, racks, service rules, routing sequence progress (`seq_id`/`seq_step` across SubModels), and exit stats across PDES shards with bit-exact `Serial == PDES-1T == PDES-4T == PDES-8T` parity; added shard-local lock-free `str_to_sym` caches on entity-type extensions; and optimized `_release_upstream!` to skip remote PDES zones and return in O(1) when no conveyors, parked items, or racks exist (`20×` speedup on 64-zone multi-part PDES: `22.8M events/s` on 8 cores).
- **Direct External Arrivals Into `StorageRack` (`dispatch.jl`):** Fixed `EntityArrival(is_external=true)` arriving directly at a `StorageRack` zone so subsequent external arrivals reschedule continuously.
- **Partial Shift Scale-Down Under `INTERRUPT_FINISH_CURRENT` (`shifts.jl`, `dispatch.jl`):** Prevented partial capacity reductions (e.g. `2 -> 1` active servers) from setting `num_servers = 0` when in-flight jobs finish, and fixed `scheduled_cap`/`up_cap` residency accounting during finish-current drain.

## [v0.4.1] - 2026-12-30

### Changed
- **Major Serial & Multi-Core PDES Performance Overhaul (`dispatch.jl`, `fel.jl`, `zone.jl`, `loop.jl`, `pdes/engine.jl`):**
  - Boosted single-threaded $M/M/1$ throughput from `9.5M` to **`18.9M events/s`** while slashing total heap allocations from `3.47 MiB` down to **`0.255 MiB` (`0.13 bytes/event`)**, and boosted 64-zone 8-thread Conservative PDES throughput from `13.8M` (`v0.4.0`) / `29.8M` (`v0.2.0`) to **`72.4M events/s`** (`7.19×` faster than serial, bit-exact parity).
  - Introduced bounded wave-front cross-SubModel execution in `ConservativePDESEngine` (`_PDES_MAX_OUTBOX_PER_WINDOW = 512`), eliminating downstream inbox/FEL/table overflow on DAG topologies and allowing even small 4-stage pipelines to scale cleanly (`18.2M events/s` on 4 cores, `1.75×` faster than serial).
  - Split cold 8-state/multi-feature dispatch logic into `@noinline` slow paths, pre-synchronized `ZoneConfig` caches at loop entry to eliminate per-event `Dict` lookups, skipped redundant `pending_arrivals` set mutations on unbounded non-conveyor zones, shrank `HeapNode` to 88 bytes, and eliminated keyword-wrapper overhead in packed event scheduling/dispatch.
- **Updated Benchmarks & `Agents.jl` Comparison (`docs/src/benchmarks_and_comparison.md`, `README.md`):** Added reproducible head-to-head `Agents.jl v7.1.3` (`EventQueueABM`) benchmarks alongside `ConcurrentSim.jl`, `DiscreteEvents.jl`, and `SimPy`.

## [v0.4.0] - 2026-12-30

### Added
- **Six New Standalone Examples & Upgraded 10-Recipe Gallery (`examples/05`, `07..12`):** Upgraded `05_makie_visualization.jl` to render all 10 Makie recipes and added self-verifying scripts covering 7-state bottlenecks/failures/changeovers/shifts (`07`), Combiner/Diverter/Separator cells (`08`), intralogistics path networks/3D racks/AGVs/operators (`09`), dynamic routing/`HookContext`/custom `dispatch!` (`10`), multi-seed replications & scenario comparison (`11`), and bit-exact Serial vs. Conservative PDES parity (`12`), plus an automated CI `examples-and-makie` job (`test/test_examples.jl`, `test/test_makie_ext.jl`).
- **Live Executable Documentation With Embedded Makie Figures & Ecosystem Benchmarks (`docs/`, `README.md`):** Reorganized the Documenter manual with a 5-minute Quickstart, "How Do I…?" lookup table, dedicated Hooks & Custom Logic guide, Benchmarks & Ecosystem Comparison page (`SimDES.jl` vs. `ConcurrentSim.jl`, `DiscreteEvents.jl`, and `SimPy`), Examples Gallery, and strict live `@example` execution rendering 18 live `CairoMakie` figures directly across documentation pages (`checkdocs = :exports`, zero suppressed warnings).
- **Expanded 10-Recipe `SimDESMakieExt` Suite (`ext/SimDESMakieExt.jl`):** Upgraded `simplot` (cycle-safe topological `:dag` layout with live utilization/bottleneck heat-coloring and curved feedback arcs), `plot_queue_history` (exact Riemann `time_weighted_mean`, right-continuous `:post` steps, `SimTrace` multi-zone & warmup markers), `plot_gantt` (all 7 SEMI E10 states + `t_range` window slicing), and `animate_sim` (`SimTrace` live flow replay), and added 6 new recipes: `plot_station_states` / `plot_bottlenecks`, `plot_replications`, `plot_scenario_comparison`, `plot_welch`, `plot_rack_heatmap` (`:occupancy` / `:sku` / `:dwell`, multi-deep faceting), `plot_path_network` (`1W`/`2W`/blocked aisles + dock yaw + live fleets/operators), and `plot_dashboard` (2×2 executive summary) across `:hermes_light`, `:hermes_dark`, and `:nord` themes.
- **Opt-In `SimTrace` Recorder & Exact Time-Weighted Mean (`trace.jl`, `loop.jl`):** Added `SimTrace`, `init_trace!`, `record_trace_event!`, `finalize_trace!`, `queue_series`, `wip_series`, `zone_gantt_records`, and exact Riemann `time_weighted_mean` with zero overhead when `trace === nothing`, plus 100% export docstring coverage and expanded `SimDESMakieExt` visualization stubs.
- **Declarative `output_entity_type` on `ZoneConfig` & Unified Template Transformation:** Added backwards-compatible `output_entity_type::String` to `ZoneConfig` (preserving 11-, 21-, and 23-argument positional constructors) and `_apply_entity_type_template!` across server completion (`dispatch.jl`), combiner merges (`combiner.jl`), and separator dismantle spawns (`separator.jl`), synchronizing `"entity_type"` / `"type"` attributes and applying `entity_type_templates` visuals and default attributes automatically.

## [v0.3.0] - 2026-12-23

### Added
- **Generalized MTBF/MTTR Reliability Engine (`failures.jl`):** Added multi-mode `GeneralizedFailureModel`, `FailureProfile`, and `FailureDistSpec` supporting `:operating_time` (default for new profiles, pausing while starved/blocked/paused/off-shift), `:calendar_time`, and `:cycle_count` clocks across 8 distributions (`constant`, `exponential`, `weibull`, `lognormal`, `gamma`, `triangular`, `uniform`, `normal`) and all 4 `InterruptionPolicy` modes (`:finish_current`, `:preempt_resume`, `:preempt_restart`, `:preempt_scrap`).
- **Declarative Sequence-Dependent Changeovers (`setup.jl`):** Added `SetupPolicy` and `SetupComplete` (`EV_SETUP_COMPLETE`) execution with attribute-keyed `(from, to)` + wildcard tables so changeover durations accrue strictly into `STATE_SETUP` instead of inflating `Working` utilization.
- **First-Class Shift Schedules (`shifts.jl`):** Added sparse `ScheduledChange{:ShiftChange}` boundary scheduling, fractional `capacity_scale` modulation, and off-shift preemption/resumption semantics.
- **7-State Residency & Bottleneck Scoring:** Integrated exact 8-state slot decomposition into `_update_time_averages!`, `sim_loop!` `t_end` flushing, `pause_zone!`/`resume_zone!`, and Roser active-period `compute_bottleneck_scores(world)`.
- **Physical Dead-End Blocking (`BlockAtOutlet`):** Added and exported `BlockAtOutlet <: RoutingPolicy` (`routing_kind = 0x03`) so disconnected conveyors (`:free_flow`, `:accumulating`, `:indexing`), servers, and queues physically hold finished entities at their outlet/end-stop (`entity_kinematics` at `path_length` or `zone.parked`) with upstream backpressure instead of silently discarding them via `ExitSystem()`.
- **Flow Transformation & Routing Blocks (`combiner.jl`, `separator.jl`, `diverter.jl`, `zone.jl`, `dispatch.jl`):**
  - Added `CombinerRuntime` (`CombinerConfig`, `BOMPortSpec`, `AttributeMergeRule`) supporting `:pack` (BOM containment), `:join` (permanent consumption), and `:batch` (homogeneous N-batch) modes, independent per-port staging buffers, `match_attribute` key matching, attribute merge rules, and `ScheduledChange{:BatchTimeout}` timeouts.
  - Added `SeparatorRuntime` (`SeparatorConfig`, `DismantleEntry`) supporting `:unpack`, `:dismantle`, and `:clone` modes, per-port `pending_out` discharge buffers, staggered `release_interval_sec` (`CustomUserEvent :_sep_release`), full `STATE_BLOCKED` accounting via `zone.parked`, and unwired (`< 0`) vs Sink-wired (`== 0`) outlet distinction.
  - Added `DiverterRuntime` (`DiverterConfig`) with zero-delay (`0.0 s`) option, 8 routing strategies (`LowestUtilizationRoute`, `MostFreeCapacityRoute`, `SequencePatternRoute`, `AttributeRuleRoute` / `AttributeRuleSpec`, `PriorityBandRoute`, plus round-robin, random weighted, shortest queue, and `:custom_hook`), `blocked_behavior` (`:block_upstream`, `:reroute_open`, `:overflow_port`), deterministic committed branch state under blocking, and sink-port count tracking.
  - Wired `EntityArrival.port_idx` into `dispatch.jl`, `_dest_wait(from_zone_id=...)` backpressure wakeups, and `_record_system_exit!` containment cleanup.
- **Material Handling, Storage & Labor Runtimes (`path_network.jl`, `resources.jl`, `storage_rack.jl`, `transporter.jl`):**
  - Added multi-network `PathNetworkRuntime` with compile-time Dijkstra distance/next-hop tables, zero-alloc runtime A* rerouting under dynamic `set_edge_blocked!` / `set_node_blocked!`, `ControlAreaState` mutual exclusion, and wait-for-graph cycle deadlock detection.
  - Added standalone `ResourcePoolRuntime` supporting stationary & mobile walking operators, skill tags, atomic multi-unit seize across `setup`/`process`/`repair`/`driver` phases, `preempt_resume` interruption, shift binding, 6-state unit residency, and exact `STATE_WAITING_RESOURCE` accounting.
  - Added `StorageRackRuntime` (`bay × level × depth`) with 7 putaway policies (including `by_sku_zone`), 6 retrieval policies (`fifo`/`lifo`/`fefo`/`oldest_dwell`/`by_sku_match`/`custom_hook`), 3 depth modes (`single_deep`/`lifo_deep`/`fifo_flow`), `RackReadyEvent` min dwell / lift timing, and `rack_slot_world_pos`.
  - Added standalone `TransporterRuntime` (`agv`/`forklift`/`tugger`) supporting both `:automatic` and `:manual` modes (seizing licensed drivers from a `ResourcePoolRuntime` or running simplified implicit-driver mode), `WireTransportBinding` zero-code pickup/delivery, battery consumption + auto-charging detours, destination backpressure, and 8-state vehicle residency.
  - Added `dock_face::Symbol` and `approach_yaw_rad::Float64` (`has_approach_yaw`) to `PathNode`, automatically orienting arriving `TransporterVehicle`s and walking `ResourceUnitState`s to face docks/workstations upon arrival.

### Fixed
- **Outlet Blocking & Paused Utilization Inflation:** Fixed `_update_time_averages!` and `_release_outlet!` so outlet-blocked (`zone.parked`) and paused (`zone.is_paused`) station time no longer accrues into `busy_time` / `working_time`, and updated `OP_TRIGGER_FAILURE` to preempt-resume active jobs cleanly.
- **Downstream Pull Guard (`port_intake.jl` & `dispatch.jl`):** Prevented pull-enabled downstream stations and diverters from prematurely pulling unprocessed items out of active push-station or conveyor queues (`_des_can_pull_from_zone` and `_is_diverter_zone`), restoring exact Jackson network utilization and Little's Law WIP parity.

## [v0.2.0]

### Added
- External-event arena slot reclamation via `SimCore.release_packed_event!` across `sim_loop!`, `step_sim!`, `SerialDESEngine`, `ConservativePDESEngine`, lazy cancellations (`safe_dequeue!`, `safe_dequeue_node!`, `peek_time`, `peek_key`), and `empty!(fel)`.
- Support and compatibility constraint for registered `SimCore` `0.3`.
- Contiguous `FlatBinaryMinHeap` Future Event List with zero-boxing `schedule_packed!` and total-order `EventKey` scheduling.
- Swappable execution engines (`AbstractDESEngine`, `SerialDESEngine`, and multi-threaded `ConservativePDESEngine` with `SubModelPartition`, `SubModelDependencyGraph`, `LockFreeMPSCQueue`).
- State-dependent `DynamicPolicyRoute`, multi-port intake modes (`:slot_order`, `:round_robin`, `:longest_queue`, `:highest_fill`), and `apply_hook_commands!`.
- Updated `README.md` Quickstart and `test/test_readme_snippets.jl` CI check.

## [v0.1.0]

### Added
- Initial discrete-event simulation engine with closed-form queueing theory verification ($M/M/1$, $M/M/c$, $M/M/1/K$, $M/D/1$, $M/G/1$, Jackson networks, NHPP, HOL priority, failures, fork-join), Zero-Pressure Accumulation conveyor kinematics, and `SimDESMakieExt`.
