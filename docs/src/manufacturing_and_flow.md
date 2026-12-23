# Manufacturing Operations & Flow Control (`v0.3.0`)

## Generalized MTBF/MTTR Reliability

`GeneralizedFailureModel` extends station and resource-pool availability beyond simple Markovian exponential interruptions via composable `FailureProfile` definitions:

- **Three clock bases (`clock_mode`)**:
  - `:operating_time` (default for new profiles): accrues wear strictly while `STATE_WORKING`, pausing automatically when starved, blocked, paused, or off-shift.
  - `:calendar_time`: accrues continuous wall simulation time (with optional `pause_off_shift`).
  - `:cycle_count`: triggers breakdowns after a sampled number of completed work cycles.
- **Eight statistical distributions (`FailureDistSpec`)**: `:constant`, `:exponential`, `:weibull`, `:lognormal`, `:gamma`, `:triangular`, `:uniform`, `:normal`.
- **All four `InterruptionPolicy` modes**: `INTERRUPT_FINISH_CURRENT`, `INTERRUPT_PREEMPT_RESUME`, `INTERRUPT_PREEMPT_RESTART`, `INTERRUPT_PREEMPT_SCRAP`.

Seed initialized zones with `init_failure_clocks!(world, fel, configs, rng, t)`.

---

## Sequence-Dependent Changeovers (`SetupPolicy`)

`SetupPolicy` separates family/SKU changeover work from productive cycle time so changeover durations accrue strictly into `STATE_SETUP` instead of inflating `Working` utilization:

- Attributes are extracted per entity via `attribute_key` (e.g., `:sku`).
- `evaluate_setup_duration` resolves `(from, to)` pairs cleanly with fallback order: hook override (`world.zone_setup_time`) → exact `(from, to)` → same family (`0.0`) → `(:*, to)` → `(from, :*)` → `default_changeover`.
- Supports `__init__` transitions via `first_part_setup` and `SetupComplete` (`EV_SETUP_COMPLETE`) interruption handling.

---

## Shift Calendars & Roser Bottleneck Scoring

- **Sparse Shift Boundaries (`init_shift_schedules!`)**: Binds `SimCore.ShiftSchedule` calendars onto stations, `ResourcePoolRuntime` pools, and `TransporterRuntime` fleets using `ScheduledChange{:ShiftChange}` boundary events, modulating active capacity with `capacity_scale` and enforcing off-shift preemption policies.
- **7-State Residency & Active-Period Bottleneck Detection**: `compute_bottleneck_scores(world)` implements Roser-Nakano-Tanaka active-period scoring (`0.0..100.0%`) across scheduled non-off-shift time using uninterrupted active streaks (`Working`, `Setup`, `Failed`, `WaitingResource`).
- **`BlockAtOutlet`**: Routing policy enforcing physical end-stop backpressure when no downstream destination is connected, holding completed entities at the outlet (`zone.parked` or conveyor `path_length`) and stalling upstream feeders until capacity opens.

---

## Flow Transformation & Decision Hubs

### `CombinerRuntime` (`:pack`, `:join`, `:batch`)

- Configured via `CombinerConfig` and `BOMPortSpec` rules and registered with `register_combiner!(world, cfg)` / `register_combiner_input_port!`.
- Each arrival port (`carrier_in` and component ports) owns an independent staging buffer so slow feeders cannot head-of-line deadlock other ports.
- Supports reversible hierarchical packing (`:pack`), permanent component merge (`:join`), keyed `match_attribute` synchronization, `AttributeMergeRule` propagation, and `ScheduledChange{:BatchTimeout}` partial-batch timeouts.

### `SeparatorRuntime` (`:unpack`, `:dismantle`, `:clone`)

- Configured via `SeparatorConfig` and `DismantleEntry` tables and registered with `register_separator!(world, cfg)`.
- Unpacks parent containers (`:unpack`, FIFO/LIFO with optional carrier destruction), permanently tears down BOM kits (`:dismantle`), or emits parallel clones (`:clone`).
- Staggers releases via `release_interval_sec` and tracks per-port downstream blocking into `STATE_BLOCKED`.

### `DiverterRuntime`

- Zero-code multi-output routing hub (`DiverterConfig`, `register_diverter!`) supporting zero-delay (`0.0 s`) or nonzero switch times and deterministic committed-branch state under upstream blocking.
- Supports 8 declarative strategies (`LowestUtilizationRoute`, `MostFreeCapacityRoute`, `SequencePatternRoute`, `AttributeRuleRoute` / `AttributeRuleSpec`, `PriorityBandRoute`, `RoundRobinRoute`, `ProbRoute`, `ShortestQueueRoute`) plus `:custom_hook` and `blocked_behavior ∈ (:block_upstream, :reroute_open, :overflow_port)`.
