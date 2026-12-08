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
ProbRoute
ShortestQueueRoute
RoundRobinRoute
DynamicPolicyRoute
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
ErsDESEngine
ErsJob
sync_ers_to_world!
set_ers_routing_override!
reroute_ers_avoid_zones!
ers_submodel_telemetry
ers_promise_telemetry
```

---

## Visualization Recipes (Extension)

```@docs
simplot
plot_queue_history
plot_gantt
animate_sim
```
