# Material Handling, Storage & Labor (`v0.3.0`)

## Path Networks (`PathNetworkRuntime`)

`PathNetworkRuntime` supports multiple independent spatial path graphs (`PathNode`, `PathEdge`) within a single `SimWorld`:

- **Shortest Paths & Dynamic Rerouting**: `rebuild_shortest_paths!` precomputes all-pairs distance, travel-time, and next-hop matrices via Dijkstra. When dynamic obstacles (`set_edge_blocked!`, `set_node_blocked!`) block segments during runtime, `compute_path!` switches automatically to zero-allocation A* rerouting.
- **Control Points & Mutual Exclusion**: `try_claim_node!`, `release_node!`, `try_claim_area!`, and `release_area!` enforce finite node/edge capacities and single-lane `ControlAreaState` locking, while `detect_deadlock_cycle(net)` detects wait-for cycles.
- **Dock Alignment (`dock_face`, `approach_yaw_rad`)**: `PathNode` stores an optional facing orientation (`approach_yaw_rad`) so arriving vehicles and mobile operators align cleanly with workstation or rack docks upon arrival.

---

## Shared Labor & Tool Pools (`ResourcePoolRuntime`)

`ResourcePoolRuntime` (`ResourcePoolConfig`, `register_resource_pool!`) models stationary tools and mobile walking operators bound to a `PathNetworkRuntime`:

- **Multi-Phase Seize (`ResourceRequirement`)**: Stations declare requirements via `register_station_resource_requirements!` across `PHASE_SETUP`, `PHASE_PROCESS`, `PHASE_REPAIR`, `PHASE_DRIVER`, `PHASE_RACK_LIFT`, and `PHASE_RETURN_HOME`.
- **Skills, Dispatch & Preemption**: Filters eligible units by `required_skill`, selects via `:nearest_idle`, `:least_utilized`, `:fifo`, or `:best_skill_match`, and honors `:no_preempt`, `:preempt_resume`, and `:preempt_cancel`.
- **6-State Residency**: `resource_pool_state_percentages(pool, t)` reports exact breakdowns across `idle`, `travel_to_job`, `working`, `travel_home`, `driving_transporter`, and `off_shift`.

---

## 3D Storage Racks (`StorageRackRuntime`)

`StorageRackRuntime` (`StorageRackConfig`, `RackSlot`, `register_storage_rack!`) models addressable `bay × level × depth` warehousing zones:

- **Depth Disciplines**: `:single_deep`, `:lifo_deep` (drive-in), and `:fifo_flow` (gravity pallet flow).
- **Putaway Policies (7)**: `:first_open`, `:closest_to_infeed`, `:lowest_level_first`, `:same_sku_bay`, `:by_sku_zone` (via `sku_zone_map`), `:random_open`, and `:custom_hook` (`select_putaway_slot`).
- **Retrieval Policies (6)**: `:fifo`, `:lifo`, `:fefo` (`expiry_attr`), `:oldest_dwell`, `:by_sku_match`, and `:custom_hook` (`select_retrieve_slot`).
- **Dwell, Lift & Coordinates**: Models vertical lift + reach timing plus `min_dwell_sec` via `SimCore.RackReadyEvent`, enforces downstream backpressure until the next zone opens, and computes exact 3D slot positions via `rack_slot_world_pos`.

---

## Transporters & AGVs (`TransporterRuntime`)

`TransporterRuntime` (`TransporterConfig`, `register_transporter!`) models autonomous fleets (`:agv`) and human-operated vehicles (`:forklift`, `:tugger`):

- **Autonomous vs. Manual Operation**: In `:automatic` mode, vehicles execute pickup/delivery missions driverless; in `:manual` mode, vehicles seize a licensed driver (`driver_pool_id`, `driver_required_skill`) from `ResourcePoolRuntime` and release them after `driver_stay_grace_sec`.
- **Zero-Code Wire Pickup/Delivery (`WireTransportBinding`)**: `register_wire_transport!` and `register_station_dock!` route material automatically between station dock nodes (`submit_wire_transport!`) without custom hook code.
- **Battery & Opportunity Charging**: Tracks loaded, empty, and idle power drain (`drain_loaded_w`, `drain_empty_w`, `drain_idle_w`), dispatches automatic charging detours at `low_battery_pct`, and supports `opportunity_charge_when_idle`.
- **8-State Fleet Residency**: `transporter_state_percentages(fleet, t)` reports percentages across `idle_parked`, `waiting_driver`, `traveling_empty`, `loading`, `traveling_loaded`, `unloading`, `charging`, and `off_shift_failed`.
