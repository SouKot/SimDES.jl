"""
    SimDES

Discrete-Event Simulation engine in pure Julia for queueing networks, physical
conveyors, manufacturing operations, intralogistics material handling, and
deterministic multi-threaded Conservative PDES.

Key capabilities:
- **Deterministic FEL & Execution Engines**: `FutureEventList` (`FlatBinaryMinHeap`,
  `schedule_packed!`), `SerialDESEngine`, and multi-threaded `ConservativePDESEngine`
  with bit-exact serial/PDES replay parity.
- **Analytical Queueing Benchmarks**: `run_mm1!`, `run_mmc!`, `run_mm1k!`, `run_md1!`,
  `run_mg1!`, `run_tandem!`, `run_jackson!`, `run_priority!`, `run_with_failures!`,
  `run_nhpp!`, and `run_forkjoin!`.
- **Physical Conveyors & Flow Control**: `:free_flow`, `:accumulating` (ZPA), and
  `:indexing` conveyors, `BlockAtOutlet` backpressure, `CombinerRuntime`,
  `SeparatorRuntime`, `DiverterRuntime`, and `DynamicPolicyRoute`.
- **Manufacturing & Intralogistics**: `GeneralizedFailureModel`, sequence-dependent
  `SetupPolicy`, `ShiftSchedule` calendars, Roser `compute_bottleneck_scores`,
  `PathNetworkRuntime`, `ResourcePoolRuntime`, 3D `StorageRackRuntime`, and
  `TransporterRuntime` (AGVs & manual driver-coupled fleets).
- **Diagnostics & Visualization**: opt-in `SimTrace` recorder and 10 publication /
  diagnostic Makie recipes via `SimDESMakieExt` (`CairoMakie`, `GLMakie`, `WGLMakie`).

Depends on: [`SimCore`](https://github.com/SouKot/SimCore.jl).
"""
module SimDES

using SimCore
using SimCore: EventKindTag, EV_NULL, EV_ENTITY_ARRIVAL, EV_PROCESS_COMPLETE, EV_TRANSFER_OUT,
               EV_RESOURCE_FAILURE, EV_SCHEDULED_CHANGE, EV_LOADING_START, EV_LOADING_COMPLETE,
               EV_UNLOADING_START, EV_UNLOADING_COMPLETE, EV_CUSTOM_USER, EV_EXTERNAL_EXT,
               EV_SETUP_COMPLETE, EV_TRANSPORTER_ARRIVE, EV_RESOURCE_GRANTED, EV_RACK_READY
import SimCore: cancel!   # explicit import so fel.jl extends SimCore.cancel!
                          # (not a new SimDES-local binding, which would cause ambiguity)
import DataStructures: enqueue!, dequeue!, dequeue_pair!, isempty
using DataStructures: PriorityQueue
using Distributions: Exponential, Erlang, Dirac, UnivariateDistribution, mean
using Random: AbstractRNG, MersenneTwister, Xoshiro, default_rng

# ── Source files ──────────────────────────────────────────────────────────────
include("fel.jl")
include("zone.jl")
include("failures.jl")
include("setup.jl")
include("shifts.jl")
include("port_intake.jl")
include("combiner.jl")
include("separator.jl")
include("diverter.jl")
include("bm3_extensions.jl")
include("path_network.jl")
include("resources.jl")
include("storage_rack.jl")
include("transporter.jl")
include("dispatch.jl")
include("trace.jl")
include("warmup.jl")
include("loop.jl")
include("runners.jl")
include("pdes/dependency_graph.jl")
include("pdes/sync_event.jl")
include("pdes/engine.jl")

# ── Exports ───────────────────────────────────────────────────────────────────

# FEL
# cancel!(fel, id::UInt64) — FEL-local, no lock; extended onto SimCore.cancel! via
# 'import SimCore: cancel!' above. Same function object → no dual-export ambiguity.
export FutureEventList, FlatBinaryMinHeap, HeapNode,
       schedule!, schedule_packed!, schedule_key!, safe_dequeue!, safe_dequeue_node!,
       peek_time, peek_key, cancel!

# Zone configuration
export ZoneConfig, ServiceDist, build_world!
export exponential_service, deterministic_service, erlang_service

# Phase 2C + 7E + V2.2b: routing policies & flow transformation blocks
export RoutingPolicy, ExitSystem, BlockAtOutlet, FixedRoute, ProbRoute
export ShortestQueueRoute, RoundRobinRoute, DynamicPolicyRoute
export LowestUtilizationRoute, MostFreeCapacityRoute, SequencePatternRoute
export AttributeRuleSpec, AttributeRuleRoute, PriorityBandRoute
export sample_destination
export BOMPortSpec, AttributeMergeRule, CombinerConfig, CombinerZoneState, CombinerRuntime
export register_combiner!, register_combiner_input_port!
export DismantleEntry, SeparatorConfig, SeparatorZoneState, SeparatorRuntime
export register_separator!
export DiverterConfig, DiverterZoneState, DiverterRuntime
export register_diverter!
export FirstAvailableRoute, SequenceTableRoute
export ZoneServiceRules, ServiceTimeRuleExtension, register_zone_service_rules!
export SequenceStepSpec, RoutingSequenceExtension, register_routing_sequence!,
       get_entity_sequence, set_entity_sequence!, get_entity_sequence_step,
       set_entity_sequence_step!, peek_next_sequence_step, advance_entity_sequence!
export OnlineSojournBucket, EntityTypeExitStatsExtension,
       ensure_exit_stats_extension!, register_sink_zone_name!, reset_exit_stats!

# V2.2c: Path networks, shared resources, storage racks & transporters
export PathNode, PathEdge, ControlAreaState, PathNetworkRuntime
export register_path_network!, get_path_network, rebuild_shortest_paths!,
       compute_path!, shortest_path_distance, set_edge_blocked!, set_node_blocked!,
       try_claim_node!, release_node!, try_claim_area!, release_area!, detect_deadlock_cycle
export PHASE_SETUP, PHASE_PROCESS, PHASE_REPAIR, PHASE_DRIVER, PHASE_RACK_LIFT, PHASE_RETURN_HOME
export ResourceRequirement, ResourceUnitState, ResourcePoolConfig, ResourcePoolRuntime
export register_resource_pool!, get_resource_pool_runtime,
       register_station_resource_requirements!, request_resource!,
       release_resource_units!, resource_pool_state_percentages
export RackSlot, StorageRackConfig, StorageRackRuntime
export register_storage_rack!, rack_slot_at, rack_capacity, rack_occupancy,
       rack_open_count, rack_has_open_slot, rack_slot_world_pos,
       select_putaway_slot, select_retrieve_slot
export TR_EV_NODE_STEP, TR_EV_LOAD_DONE, TR_EV_UNLOAD_DONE,
       TR_EV_CHARGE_DONE, TR_EV_DRIVER_BOARDED, TR_EV_DRIVER_DISMOUNT
export WireTransportBinding, TransporterVehicle, TransportJob,
       TransporterConfig, TransporterRuntime
export register_transporter!, get_transporter_runtime, register_wire_transport!,
       register_station_dock!, submit_wire_transport!, transporter_state_percentages

# Phase 2C: NHPP
export ArrivalRateSchedule, rate_at, next_nhpp_arrival

# Phase 2C: fork-join
export ForkJoinConfig

# Queue discipline (type-safe enum; Symbol :fifo/:priority also accepted for backward compat)
export QueueDiscipline, FIFO, PRIORITY_HOL, LIFO, EDD, SPT

# Sprint 2D: ArrivalProcess hierarchy (replaces flat arrival_rate/arrival_schedule fields)
export ArrivalProcess, NoArrival, PoissonArrival, NHPPArrival

# Sprint 2D + V2.2a: FailureModel, SetupPolicy, ShiftRuntime & Manufacturing Metrics
export FailureModel, NoFailure, BernoulliFailure,
       FailureDistSpec, FailureProfile, GeneralizedFailureModel, sample_dist,
       SetupPolicy, evaluate_setup_duration, init_failure_clocks!, init_shift_schedules!,
       compute_bottleneck_scores

# Dispatch (generic — users can extend with their own methods)
export dispatch!, dispatch_packed!, apply_hook_commands!, enqueue_control_bindings!

# Warmup detector
export WelchDetector, update!, warmup_complete

# Main loop, stepping & opt-in trace recording
export sim_loop!, step_sim!
export SimTrace, init_trace!, record_trace_event!, finalize_trace!,
       queue_series, wip_series, zone_gantt_records, time_weighted_mean

# Statistics summary
export sim_summary

# Convenience runners — Phase 2A+2B
export run_mm1!, run_mmc!, run_mm1k!, run_mg1!, run_md1!

# Convenience runners — Phase 2C
export run_tandem!, run_jackson!, run_priority!
export run_with_failures!, run_nhpp!, run_forkjoin!

# Phase 2 Conservative PDES Core
export SubModelDependency, SubModelDependencyGraph
export add_submodel_dependency!, set_promise_ps!, update_outgoing_promises!, propagate_promises!
export safe_horizon_ps, min_positive_promise_ps
export CrossSubModelSyncEvent, on_sender_side!, on_target_side!
export LockFreeMPSCQueue, push_sync_event!, drain_sync_events!
export AbstractDESEngine, SerialDESEngine, SubModelPartition, ConservativePDESEngine
export wants_detector_hazard_zones, on_detector_trip!
export PDESWorkerSlot, PersistentPDESWorkerPool, get_pdes_worker_pool
export set_wire_delay!, get_wire_delay, step_des_engine_until!, sync_submodel_worlds_to_master!, consolidate_to_serial_fel!

# ── Visualization extension hooks (implemented in SimDESMakieExt) ─────────────

"""
    simplot(configs; world=nothing, layout=:dag, names=Dict(), resolution=(960, 480),
            title="Discrete-Event Network Schematic", theme=:hermes_light) -> Figure

Render a 2D process network schematic of discrete-event zones (implemented by `SimDESMakieExt`
when any Makie backend such as `CairoMakie`, `GLMakie`, or `WGLMakie` is loaded).

Supports layered topological `:dag` layout (plus `:horizontal` and `:grid`), role-colored
station cards (`Source`, `Queue`, `Server`, `Conveyor`, `Combiner`, `Separator`, `Diverter`,
`Rack`, `Sink`), edge routing annotations, and optional live utilization heat-coloring when
`world::SimWorld` is provided.
"""
function simplot end

"""
    plot_station_states(world::SimWorld; zone_ids=Int[], names=Dict(), sort_by=:bottleneck,
                        show_scores=true, resolution=(920, 460),
                        title="Station 7-State Residency & Bottlenecks",
                        theme=:hermes_light) -> Figure

Render a 7-state SEMI E10 horizontal stacked bar chart (`Working`, `Setup`,
`Waiting Resource`, `Starved`, `Blocked`, `Failed`, `Off-Shift`) across all stations in
`world`, annotated with Roser-Nakano-Tanaka active-period bottleneck scores (implemented by
`SimDESMakieExt`).
"""
function plot_station_states end

"""
    plot_bottlenecks(world::SimWorld; kwargs...) -> Figure

Alias for [`plot_station_states`](@ref) sorted by Roser active-period bottleneck score.
"""
function plot_bottlenecks end

"""
    plot_queue_history(trace::SimTrace; zone_ids=Int[], names=Dict(), show_wip=false,
                       after_warmup=false, theory_mean=nothing, resolution=(880, 420),
                       title="Queue Occupancy Q(t)", theme=:hermes_light) -> Figure
    plot_queue_history(times, queue_lengths; t_end=last(times), theory_mean=nothing,
                       title="Queue Occupancy Q(t)", resolution=(850, 400),
                       label="Q(t)", theme=:hermes_light) -> Figure

Render a discrete step-chart of queue occupancy `Q(t)` (or total WIP `N(t)`) over simulated
time with an exact Riemann time-weighted mean line and optional analytical theory reference
(implemented by `SimDESMakieExt`).
"""
function plot_queue_history end

"""
    plot_gantt(trace::SimTrace; zone_ids=Int[], names=Dict(), t_range=nothing,
               title="Station 7-State Timeline (Gantt)", resolution=(940, 440),
               theme=:hermes_light) -> Figure
    plot_gantt(records::AbstractVector{<:NamedTuple}; kwargs...) -> Figure

Render a Gantt timeline of station operational states across all 7 SEMI E10 states
(`:working`/`:busy`, `:setup`, `:waiting_resource`, `:starved`/`:idle`, `:blocked`,
`:failed`, `:off_shift`, `:paused`) directly from a [`SimTrace`](@ref) or manual interval
records (implemented by `SimDESMakieExt`).
"""
function plot_gantt end

"""
    plot_replications(rep::NamedTuple; metrics=nothing, theory=Dict(),
                      title="Multi-Seed Replication Summary (95% CI)",
                      resolution=(920, 420), theme=:hermes_light) -> Figure

Plot mean ± 95% Student-t confidence intervals from `SimCore.replicate` or
`SimCore.replicate_parallel`, with optional analytical reference markers (implemented by
`SimDESMakieExt`).
"""
function plot_replications end

"""
    plot_scenario_comparison(scenarios::AbstractVector{<:Pair{<:AbstractString,<:NamedTuple}};
                             metric::Symbol=:W, ylabel=string(metric),
                             title="Scenario Comparison (95% CI)",
                             resolution=(860, 420), theme=:hermes_light) -> Figure

Compare a chosen KPI across multiple replicated system scenarios side-by-side with exact
95% Student-t confidence intervals (implemented by `SimDESMakieExt`).
"""
function plot_scenario_comparison end

"""
    plot_welch(traces; window::Int=5, warmup_index=nothing,
               title="Welch Warmup Diagnostic", xlabel="Observation Index",
               ylabel="Metric", resolution=(880, 420), theme=:hermes_light) -> Figure

Render a Welch moving-average warm-up diagnostic chart overlaying per-replication curves,
the smoothed ensemble average, and an optional steady-state cutoff marker (implemented by
`SimDESMakieExt`).
"""
function plot_welch end

"""
    plot_rack_heatmap(rack::StorageRackRuntime; mode::Symbol=:occupancy,
                      title="Storage Rack Utilization Heatmap",
                      resolution=(900, 460), theme=:hermes_light) -> Figure

Render a 2D `Bay × Level` heatmap (faceted across `Depth` when multi-deep) of a
[`StorageRackRuntime`](@ref), colored by `:occupancy`, `:sku`, or `:dwell` (implemented by
`SimDESMakieExt`).
"""
function plot_rack_heatmap end

"""
    plot_path_network(net::PathNetworkRuntime; fleet=nothing, pools=nothing,
                      show_labels=true, title="Material Handling Path Network",
                      resolution=(920, 560), theme=:hermes_light) -> Figure

Render a 2D spatial guidepath graph distinguishing one-way (`1W`) and two-way (`2W`) edges,
highlighting blocked nodes/edges, drawing dock orientation ticks, and overlaying live
transporter (`fleet`) and walking operator (`pools`) positions (implemented by `SimDESMakieExt`).
"""
function plot_path_network end

"""
    plot_dashboard(world::SimWorld, configs; trace=nothing, names=Dict(),
                   title="SimDES Simulation Dashboard", resolution=(1320, 820),
                   theme=:hermes_light) -> Figure

Render a one-line 2×2 executive summary figure combining utilization-colored `simplot`,
7-state `plot_station_states`, `plot_queue_history` (or KPI scorecard), and `plot_gantt`
(implemented by `SimDESMakieExt`).
"""
function plot_dashboard end

"""
    animate_sim(trajectory_snapshots::AbstractVector{<:NamedTuple}; resolution=(800, 500),
                theme=:hermes_light) -> (Figure, Observable)
    animate_sim(trace::SimTrace, configs; names=Dict(), resolution=(920, 460),
                theme=:hermes_light) -> (Figure, Observable)

Create an `Observable`-backed Makie animation canvas for replaying entity trajectories
interactively in `GLMakie` or recording to GIF/MP4 in `CairoMakie` (implemented by
`SimDESMakieExt`).
"""
function animate_sim end

export simplot, plot_station_states, plot_bottlenecks, plot_queue_history, plot_gantt,
       plot_replications, plot_scenario_comparison, plot_welch,
       plot_rack_heatmap, plot_path_network, plot_dashboard, animate_sim

end
