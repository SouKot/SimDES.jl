# Changelog

All notable changes to `SimDES.jl` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [v0.3.0] - 2026-12-23

### Added
- **Generalized MTBF/MTTR Reliability Engine (`failures.jl`):** Added multi-mode `GeneralizedFailureModel`, `FailureProfile`, and `FailureDistSpec` supporting `:operating_time` (default for new profiles, pausing while starved/blocked/paused/off-shift), `:calendar_time`, and `:cycle_count` clocks across 8 distributions (`constant`, `exponential`, `weibull`, `lognormal`, `gamma`, `triangular`, `uniform`, `normal`) and all 4 `InterruptionPolicy` modes (`:finish_current`, `:preempt_resume`, `:preempt_restart`, `:preempt_scrap`).
- **Declarative Sequence-Dependent Changeovers (`setup.jl`):** Added `SetupPolicy` and `SetupComplete` (`EV_SETUP_COMPLETE`) execution with attribute-keyed `(from, to)` + wildcard tables so changeover durations accrue strictly into `STATE_SETUP` instead of inflating `Working` utilization.
- **First-Class Shift Schedules (`shifts.jl`):** Added sparse `ScheduledChange{:ShiftChange}` boundary scheduling, fractional `capacity_scale` modulation, and off-shift preemption/resumption semantics.
- **7-State Residency & Bottleneck Scoring:** Integrated exact 8-state slot decomposition into `_update_time_averages!`, `sim_loop!` `t_end` flushing, `pause_zone!`/`resume_zone!`, and Roser active-period `compute_bottleneck_scores(world)`.
- **Physical Dead-End Blocking (`BlockAtOutlet`):** Added and exported `BlockAtOutlet <: RoutingPolicy` (`routing_kind = 0x03`) so disconnected conveyors (`:free_flow`, `:accumulating`, `:indexing`), servers, and queues physically hold finished entities at their outlet/end-stop (`entity_kinematics` at `path_length` or `zone.parked`) with upstream backpressure instead of silently discarding them via `ExitSystem()`.
- **Flow Transformation & Routing Blocks (`combiner.jl`, `separator.jl`, `diverter.jl`, `zone.jl`, `dispatch.jl`, `V2.2b`):**
  - Added `CombinerRuntime` (`CombinerConfig`, `BOMPortSpec`, `AttributeMergeRule`) supporting `:pack` (BOM containment), `:join` (permanent consumption), and `:batch` (homogeneous N-batch) modes, independent per-port staging buffers, `match_attribute` key matching, attribute merge rules, and `ScheduledChange{:BatchTimeout}` timeouts.
  - Added `SeparatorRuntime` (`SeparatorConfig`, `DismantleEntry`) supporting `:unpack`, `:dismantle`, and `:clone` modes, per-port `pending_out` discharge buffers, staggered `release_interval_sec` (`CustomUserEvent :_sep_release`), full `STATE_BLOCKED` accounting via `zone.parked`, and unwired (`< 0`) vs Sink-wired (`== 0`) outlet distinction.
  - Added `DiverterRuntime` (`DiverterConfig`) with zero-delay (`0.0 s`) option, 8 routing strategies (`LowestUtilizationRoute`, `MostFreeCapacityRoute`, `SequencePatternRoute`, `AttributeRuleRoute` / `AttributeRuleSpec`, `PriorityBandRoute`, plus round-robin, random weighted, shortest queue, and `:custom_hook`), `blocked_behavior` (`:block_upstream`, `:reroute_open`, `:overflow_port`), deterministic committed branch state under blocking, and sink-port count tracking.
  - Wired `EntityArrival.port_idx` into `dispatch.jl`, `_dest_wait(from_zone_id=...)` backpressure wakeups, and `_record_system_exit!` containment cleanup.
- **Material Handling, Storage & Labor Runtimes (`path_network.jl`, `resources.jl`, `storage_rack.jl`, `transporter.jl`, `V2.2c`):**
  - Added multi-network `PathNetworkRuntime` with compile-time Dijkstra distance/next-hop tables, zero-alloc runtime A* rerouting under dynamic `set_edge_blocked!` / `set_node_blocked!`, `ControlAreaState` mutual exclusion, and wait-for-graph cycle deadlock detection.
  - Added standalone `ResourcePoolRuntime` supporting stationary & mobile walking operators, skill tags, atomic multi-unit seize across `setup`/`process`/`repair`/`driver` phases, `preempt_resume` interruption, shift binding, 6-state unit residency, and exact `STATE_WAITING_RESOURCE` accounting.
  - Added `StorageRackRuntime` (`bay × level × depth`) with 7 putaway policies (including `by_sku_zone`), 6 retrieval policies (`fifo`/`lifo`/`fefo`/`oldest_dwell`/`by_sku_match`/`custom_hook`), 3 depth modes (`single_deep`/`lifo_deep`/`fifo_flow`), `RackReadyEvent` min dwell / lift timing, and `rack_slot_world_pos`.
  - Added standalone `TransporterRuntime` (`agv`/`forklift`/`tugger`) supporting both `:automatic` and `:manual` modes (seizing licensed drivers from a `ResourcePoolRuntime` or running simplified implicit-driver mode), `WireTransportBinding` zero-code pickup/delivery, battery consumption + auto-charging detours, destination backpressure, and 8-state vehicle residency.
  - Added `dock_face::Symbol` and `approach_yaw_rad::Float64` (`has_approach_yaw`) to `PathNode`, automatically orienting arriving `TransporterVehicle`s and walking `ResourceUnitState`s to face docks/workstations upon arrival (`V2.2c-6`).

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
