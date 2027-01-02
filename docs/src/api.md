# [API Reference](@id API-Reference)

Every exported symbol defined in `SimDES.jl` is grouped below by subsystem. Re-exported statistics and warm-up symbols (`sim_summary`, `WelchDetector`, `update!`, `warmup_complete`) are documented in the [`SimCore.jl` API Reference](https://SouKot.github.io/SimCore.jl/dev/api/).

## Module Overview

```@docs
SimDES
```

## Simulation World & Future Event List

```@docs
FutureEventList
FlatBinaryMinHeap
HeapNode
schedule!
schedule_packed!
schedule_key!
safe_dequeue!
safe_dequeue_node!
peek_time
peek_key
cancel!
```

---

## Zone Configuration, Arrivals & Routing

```@docs
ZoneConfig
ServiceDist
exponential_service
deterministic_service
erlang_service
build_world!
QueueDiscipline
ArrivalProcess
NoArrival
PoissonArrival
NHPPArrival
ArrivalRateSchedule
rate_at
next_nhpp_arrival
ForkJoinConfig
RoutingPolicy
ExitSystem
BlockAtOutlet
FixedRoute
ProbRoute
ShortestQueueRoute
RoundRobinRoute
DynamicPolicyRoute
LowestUtilizationRoute
MostFreeCapacityRoute
SequencePatternRoute
AttributeRuleSpec
AttributeRuleRoute
PriorityBandRoute
FirstAvailableRoute
SequenceTableRoute
sample_destination
```

---

## Declarative Routing Sequences, Per-Type Service Rules & Exit Statistics

```@docs
ZoneServiceRules
ServiceTimeRuleExtension
register_zone_service_rules!
SequenceStepSpec
RoutingSequenceExtension
register_routing_sequence!
get_entity_sequence
set_entity_sequence!
get_entity_sequence_step
set_entity_sequence_step!
peek_next_sequence_step
advance_entity_sequence!
OnlineSojournBucket
EntityTypeExitStatsExtension
ensure_exit_stats_extension!
register_sink_zone_name!
reset_exit_stats!
```

---

## Simulation Loop, Tracing & Analytical Runners

```@docs
sim_loop!
step_sim!
dispatch!
dispatch_packed!
apply_hook_commands!
enqueue_control_bindings!
SimTrace
init_trace!
record_trace_event!
finalize_trace!
queue_series
wip_series
zone_gantt_records
time_weighted_mean
run_mm1!
run_mmc!
run_mm1k!
run_md1!
run_mg1!
run_tandem!
run_jackson!
run_priority!
run_with_failures!
run_nhpp!
run_forkjoin!
```

---

## Reliability, Changeovers, Shifts & Flow Transformation

```@docs
FailureModel
NoFailure
BernoulliFailure
FailureDistSpec
FailureProfile
GeneralizedFailureModel
sample_dist
SetupPolicy
evaluate_setup_duration
init_failure_clocks!
init_shift_schedules!
compute_bottleneck_scores
BOMPortSpec
AttributeMergeRule
CombinerConfig
CombinerZoneState
CombinerRuntime
register_combiner!
register_combiner_input_port!
DismantleEntry
SeparatorConfig
SeparatorZoneState
SeparatorRuntime
register_separator!
DiverterConfig
DiverterZoneState
DiverterRuntime
register_diverter!
```

---

## Path Networks, Shared Labor, 3D Racks & Transporters

```@docs
PathNode
PathEdge
ControlAreaState
PathNetworkRuntime
register_path_network!
get_path_network
rebuild_shortest_paths!
compute_path!
shortest_path_distance
set_edge_blocked!
set_node_blocked!
try_claim_node!
release_node!
try_claim_area!
release_area!
detect_deadlock_cycle
ResourceRequirement
ResourceUnitState
ResourcePoolConfig
ResourcePoolRuntime
register_resource_pool!
get_resource_pool_runtime
register_station_resource_requirements!
request_resource!
release_resource_units!
resource_pool_state_percentages
RackSlot
StorageRackConfig
StorageRackRuntime
register_storage_rack!
rack_slot_at
rack_capacity
rack_occupancy
rack_open_count
rack_has_open_slot
rack_slot_world_pos
select_putaway_slot
select_retrieve_slot
WireTransportBinding
TransporterVehicle
TransportJob
TransporterConfig
TransporterRuntime
register_transporter!
get_transporter_runtime
register_station_dock!
register_wire_transport!
submit_wire_transport!
transporter_state_percentages
```

---

## Execution Engines & Conservative PDES

```@docs
AbstractDESEngine
SerialDESEngine
SubModelPartition
ConservativePDESEngine
SubModelDependency
SubModelDependencyGraph
add_submodel_dependency!
set_promise_ps!
update_outgoing_promises!
propagate_promises!
safe_horizon_ps
min_positive_promise_ps
CrossSubModelSyncEvent
on_sender_side!
on_target_side!
LockFreeMPSCQueue
push_sync_event!
drain_sync_events!
set_wire_delay!
get_wire_delay
step_des_engine_until!
sync_submodel_worlds_to_master!
consolidate_to_serial_fel!
wants_detector_hazard_zones
on_detector_trip!
PDESWorkerSlot
PersistentPDESWorkerPool
get_pdes_worker_pool
```

---

## Makie Visualization Recipes (`SimDESMakieExt`)

```@docs
simplot
plot_station_states
plot_bottlenecks
plot_queue_history
plot_gantt
plot_replications
plot_scenario_comparison
plot_welch
plot_rack_heatmap
plot_path_network
plot_dashboard
animate_sim
```
