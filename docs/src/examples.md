# [Examples Gallery](@id Examples-Gallery)

`SimDES.jl` ships **13 standalone, self-verifying scripts** in [`examples/`](https://github.com/SouKot/SimDES.jl/tree/main/examples) covering queueing theory, physical conveyors, manufacturing operations, warehouse intralogistics, multi-product routing sequences, hooks, replications, multi-threaded PDES, and Makie visualizations.

## Running Any Example

From a terminal inside the `SimDES.jl` repository:

```bash
julia --project=. examples/01_mm1_analytical_audit.jl
julia --project=. examples/07_bottlenecks_failures_changeovers_shifts.jl
```

For Makie plotting scripts (`05` and `06`), activate an environment that includes `CairoMakie` (headless PNG/SVG) or `GLMakie` (interactive windows):

```bash
julia --project=. -e 'using CairoMakie; include("examples/05_makie_visualization.jl")'
julia --project=. -e 'using GLMakie; include("examples/06_interactive_conveyor_makie.jl")'
```

---

## Complete Catalog (13 Scripts)

### Level 1 — Queueing Theory & Physical Conveyors

| Script | Topic | Key APIs Demonstrated |
| :--- | :--- | :--- |
| `01_mm1_analytical_audit.jl` | $M/M/1$ mathematical audit vs. exact Kleinrock formulas & Little's Law | `run_mm1!`, `StatsPipeline`, `sim_summary`, `check_littles_law` |
| `02_jackson_open_network.jl` | 3-station open Jackson network with feedback routing | `run_jackson!`, `sim_summary`, product-form verification |
| `03_conveyor_accumulation.jl` | Zero-Pressure Accumulation (ZPA) conveyor under downstream bottleneck | `ZoneConfig(is_conveyor=true, conveyor_mode=:accumulating)`, `kinematics_distance` |
| `04_nhpp_call_center.jl` | 5-day diurnal call center with time-varying Poisson demand | `ArrivalRateSchedule`, `NHPPArrival`, `run_nhpp!` |

### Level 2 — Manufacturing Operations & Intralogistics

| Script | Topic | Key APIs Demonstrated |
| :--- | :--- | :--- |
| `07_bottlenecks_failures_changeovers_shifts.jl` | 7-state SEMI E10 bottlenecks, Weibull wear, SKU setups & shift calendars | `GeneralizedFailureModel`, `SetupPolicy`, `ShiftSchedule`, `compute_bottleneck_scores`, `SimTrace` |
| `08_combiner_diverter_separator_cell.jl` | Palletizing, attribute sorting with overflow & reversible unpacking | `CombinerRuntime`, `DiverterRuntime`, `SeparatorRuntime`, `output_entity_type` |
| `09_warehouse_racks_paths_agv_operators.jl` | End-to-end warehouse: A* detour, ABC 3D rack, battery AGVs & manual forklifts | `PathNetworkRuntime`, `StorageRackRuntime`, `ResourcePoolRuntime`, `TransporterRuntime`, `WireTransportBinding` |
| `13_routing_sequences_and_sinks.jl` | Zero-hook multi-product job shop, priority dispatch, `:sink` zones & PDES parity | `RoutingSequenceExtension`, `SequenceTableRoute`, `FirstAvailableRoute`, `ServiceTimeRuleExtension`, `EntityTypeExitStatsExtension` |

### Level 3 — Custom Logic, Output Analysis, PDES & Visualization

| Script | Topic | Key APIs Demonstrated |
| :--- | :--- | :--- |
| `10_custom_hooks_and_dynamic_routing.jl` | State-dependent routing, `HookContext` commands & custom `dispatch!` events | `DynamicPolicyRoute`, `HookContext`, `apply_hook_commands!`, `SimDES.dispatch!` |
| `11_replications_warmup_and_scenarios.jl` | Multi-threaded independent replications & 95% Student-$t$ scenario comparison | `replicate_parallel`, `WARMUP_FIXED`, `run_mm1!`, `run_mmc!` |
| `12_conservative_pdes_and_scaling.jl` | Bit-exact `SerialDESEngine` vs. 2-partition `ConservativePDESEngine` parity | `SerialDESEngine`, `ConservativePDESEngine`, `set_wire_delay!`, `sync_submodel_worlds_to_master!` |
| `05_makie_visualization.jl` | Full 10-recipe headless Makie publication & diagnostics gallery (11 PNGs) | `simplot`, `plot_bottlenecks`, `plot_queue_history`, `plot_gantt`, `plot_replications`, `plot_scenario_comparison`, `plot_welch`, `plot_rack_heatmap`, `plot_path_network`, `plot_dashboard`, `animate_sim` |
| `06_interactive_conveyor_makie.jl` | Interactive `GLMakie` conveyor GUI with optical gate & ZPA/rigid toggle | `GLMakie`, `step_sim!`, `Observable`, `--gif` headless export |
