"""
    SimDES

Serial Discrete Event Simulation engine for Hermes.jl (Tier 1 — single-threaded).

Provides:
- `FutureEventList` — typed wrapper around DataStructures.PriorityQueue with FEL-local cancel set
- `ZoneConfig`      — static zone parameters (servers, capacity, service dist, routing)
- `sim_loop!`       — main event loop with SimClock throttle and optional auto-warmup
- `dispatch!`       — multiple-dispatch event handler (extensible)
- DES primitive elements: M/M/1, M/M/c, M/M/1/K, M/G/1, M/D/1
- Phase 2C: routing, priority queuing, NHPP, machine failures, fork-join
- Sprint 2D: ArrivalProcess hierarchy, FailureModel hierarchy, FEL-local cancellation
- Machine failure / repair event handlers
- Welch-method warmup detection

Design refs: §7.1–7.5 (FEL, events), §7.8 (SimClock), §7.11–7.12 (dispatch)
Depends on: SimCore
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
include("path_network.jl")
include("resources.jl")
include("storage_rack.jl")
include("transporter.jl")
include("dispatch.jl")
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

# Main loop & stepping
export sim_loop!, step_sim!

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
function simplot end
function animate_sim end
function plot_queue_history end
function plot_gantt end

export simplot, animate_sim, plot_queue_history, plot_gantt

end
