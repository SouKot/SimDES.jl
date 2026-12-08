# Parallel DES, Engines & Routing Extensions (`v0.2.0`)

`SimDES.jl v0.2.0` introduces a deterministic total-order Future Event List, a swappable `AbstractDESEngine` abstraction supporting multi-threaded Conservative PDES execution, an optional external `SimDES.ERS` backend (`ErsDESEngine`), dynamic policy routing, and multi-port intake arbitration.

---

## Total-Order FEL (`FlatBinaryMinHeap`) & Packed Events

The Future Event List (`FutureEventList`) wraps a contiguous array-backed `FlatBinaryMinHeap` ordered lexicographically by `SimCore.EventKey(t_ps, priority_eps, source_zone, seq)`:

* **Picosecond Quantization (`t_ps::Int64`)**: Eliminates IEEE-754 floating-point drift across parallel submodels and replayed runs.
* **Deterministic Ordering**: `(priority_eps, source_zone, seq)` guarantees strict FIFO/causal tie-breaking.
* **Zero-Boxing Fast Path (`schedule_packed!`)**: Standard discrete events (`EntityArrival`, `ProcessComplete`, `TransferOut`) can be inserted as immutable `PackedEvent` structs without heap-allocating abstract `SimEvent` wrappers.

When `deterministic_mode=true` (or enabled on `SerialDESEngine`), events draw sequence numbers per origin zone and service/arrival distributions draw from per-zone `Xoshiro` RNGs (`SimCore.enable_zone_rngs!`), producing bit-for-bit identical outcomes between serial and parallel runs.

---

## Swappable Execution Engines (`AbstractDESEngine`)

All engine implementations advance a model via `step_des_engine_until!(engine, world, configs, t_target)`:

1. **`SerialDESEngine`**:
   Wraps a single `FutureEventList` (`FlatBinaryMinHeap`). Setting `deterministic_mode=true` enables full `EventKey` ordering and per-zone RNGs to match `ConservativePDESEngine` bit-for-bit.
2. **`ConservativePDESEngine`**:
   Partitions stations into `SubModelPartition` shards, each owning an isolated local `SimWorld`, `FutureEventList`, and lock-free `LockFreeMPSCQueue` inbox:
   * **`SubModelDependencyGraph`**: Tracks directed inter-partition links (`SubModelDependency`), configured transport wire delays (`set_wire_delay!` / `get_wire_delay`), and lookahead promise horizons (`safe_horizon_ps`).
   * **Two-Phase Handoff**: Cross-partition arrivals enqueue typed `CrossSubModelSyncEvent` messages on the target shard's lock-free MPSC inbox without contending on shared dictionaries.
   * **Adaptive EWMA Gating**: Monitors events per window and dynamically toggles between parallel multi-worker execution (`PersistentPDESWorkerPool`) and low-overhead serial windows when activity is sparse.
   * **Master State Sync**: `sync_submodel_worlds_to_master!` and `consolidate_to_serial_fel!` reconcile distributed shard state back into a master `SimWorld` / `FutureEventList`.
3. **Optional `SimDES.ERS` (`ErsDESEngine`)**:
   Wraps the external InControl ERS engine C/C++ shared library when explicitly initialized via `SimDES.ERS.initialize!()`, mapping partition submodels, promises, and `ErsJob` components to native ERS simulators while mirroring zone telemetry and supporting dynamic detector-trip route overrides (`on_detector_trip!`, `reroute_ers_avoid_zones!`). `SimDES` operates in pure Julia without loading ERS unless initialized.

---

## Dynamic Routing, Intake Modes & Hook Commands

### State-Dependent Routing (`DynamicPolicyRoute`)

In addition to `FixedRoute`, `ProbRoute`, `ShortestQueueRoute`, and `RoundRobinRoute`, stations may route departures dynamically using `DynamicPolicyRoute(candidates, policy_fn)`:

```julia
policy = DynamicPolicyRoute([2, 3], (world, entity_id, agent, candidates, rng, t) -> begin
    # Select downstream zone based on live queue lengths or attributes
    q2 = SimCore.queue_length(world, 2)
    q3 = SimCore.queue_length(world, 3)
    return q2 <= q3 ? 2 : 3
end)
```

### Multi-Port Intake Arbitration (`intake_mode`)

`ZoneConfig` accepts `intake_mode::Symbol` to arbitrate among multiple upstream feeders waiting to discharge into a finite-capacity or accumulating zone (or onto idle servers):

| Mode | Behavior |
| :--- | :--- |
| `:slot_order` | Default deterministic port order by upstream registration index. |
| `:round_robin` | Fair cyclic service across contending upstream feeders. |
| `:longest_queue` | Pulls first from the upstream feeder with the largest waiting backlog. |
| `:highest_fill` | Prioritizes upstream buffers closest to their capacity limit. |
| `:custom` | Delegates selection to a user-provided discipline function. |

### Hook Integration (`apply_hook_commands!`)

When simulation hooks mutate `SimCore.HookContext` (such as priority overrides, destination route overrides, delayed releases, or zone state requests), `apply_hook_commands!(world, fel, configs, rng, ctx)` applies those buffered mutations safely onto the active `SimWorld` and `FutureEventList`.
