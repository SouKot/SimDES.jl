# API Reference

## Simulation World & Future Event List

```@docs
SimWorld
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

## Zone Configuration & Routing

```@docs
ZoneConfig
RoutingPolicy
FixedRoute
BlockAtOutlet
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
ExitSystem
ArrivalProcess
PoissonArrival
NHPPArrival
NoArrival
```

---

## Simulation Runners & Loop

```@docs
sim_loop!
step_sim!
apply_hook_commands!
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
FailureDistSpec
FailureProfile
GeneralizedFailureModel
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
DiverterConfig
DiverterZoneState
DiverterRuntime
```

---

## Path Networks, Resources, Racks & Transporters

```@docs
PathNode
PathEdge
ControlAreaState
PathNetworkRuntime
register_path_network!
rebuild_shortest_paths!
compute_path!
shortest_path_distance
set_edge_blocked!
set_node_blocked!
detect_deadlock_cycle
ResourceRequirement
request_resource!
release_resource_units!
RackSlot
rack_slot_world_pos
select_putaway_slot
select_retrieve_slot
WireTransportBinding
submit_wire_transport!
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

## Visualization Recipes (Extension)

```@docs
simplot
plot_queue_history
plot_gantt
animate_sim
```
