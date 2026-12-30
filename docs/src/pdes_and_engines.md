# [Parallel DES & Execution Engines](@id PDES-and-Engines)

`SimDES.jl` separates discrete-event semantics from event scheduling via an `AbstractDESEngine` layer supporting both deterministic single-threaded execution (`SerialDESEngine`) and multi-threaded Conservative PDES (`ConservativePDESEngine`) with **bit-for-bit identical results**.

---

## Total-Order FEL (`FlatBinaryMinHeap`) & Zero-Boxing `PackedEvent`

`FutureEventList` wraps a contiguous `FlatBinaryMinHeap` ordered lexicographically by `SimCore.EventKey(t_ps, priority_eps, source_zone, seq)`:

- **Picosecond Quantization (`t_ps::Int64`)**: Eliminates IEEE-754 tie drift across serial and partitioned submodels.
- **Deterministic Tie-Breaking**: `(priority_eps, source_zone, seq)` establishes a strict total order.
- **Zero-Boxing Fast Path (`schedule_packed!`)**: Standard discrete events (`EntityArrival`, `ProcessComplete`, `TransferOut`, etc.) are inserted as 48-byte `isbitstype` `PackedEvent` payloads without heap-allocating abstract `SimEvent` wrappers.

When `use_zone_rngs = true` and `use_partitioned_entity_ids = true` are set on `SimWorld` (alongside `deterministic_mode = true`), each zone draws from an isolated `Xoshiro` RNG stream and disjoint entity-ID block, ensuring bit-exact serial vs. parallel replay parity.

---

## Swappable Execution Engines

Both engines advance simulation time via `step_des_engine_until!(engine, world, configs, t_target)`:

1. **`SerialDESEngine`**: Single `FutureEventList` with optional `deterministic_mode = true`.
2. **`ConservativePDESEngine`**: Splits zones into cache-isolated `SubModelPartition` shards, each owning its own local `SimWorld`, `FutureEventList`, and lock-free `LockFreeMPSCQueue` inbox:
   - **`SubModelDependencyGraph`**: Tracks directed inter-partition links (`SubModelDependency`), transport delays (`set_wire_delay!` / `get_wire_delay`), and lookahead promise horizons (`safe_horizon_ps`).
   - **Two-Phase Sync**: Cross-partition arrivals enqueue typed `CrossSubModelSyncEvent` messages onto the target shard's lock-free MPSC inbox.
   - **Adaptive EWMA Gating**: Monitors events per window and switches smoothly between multi-worker `PersistentPDESWorkerPool` windows and low-overhead serial windows when event density is sparse.
   - **Master Reconciliation**: `sync_submodel_worlds_to_master!` and `consolidate_to_serial_fel!` merge distributed shard state cleanly back into the master `SimWorld`.

---

## Live Verification: Serial vs. Conservative PDES Bit-Exact Parity

```@example pdes_live
using SimCore, SimDES
using Distributions: Exponential

function run_tandem(; use_pdes::Bool, t_end::Float64 = 100.0)
    world = SimWorld(seed = 2026, use_zone_rngs = true, use_partitioned_entity_ids = true)
    c1 = ZoneConfig(id = 1, num_servers = 2, capacity = typemax(Int),
                    service_dist = exponential_service(3.5), arrival = PoissonArrival(2.4), routing = FixedRoute(2))
    c2 = ZoneConfig(id = 2, num_servers = 2, capacity = typemax(Int),
                    service_dist = erlang_service(2, 3.8), routing = FixedRoute(3))
    c3 = ZoneConfig(id = 3, num_servers = 2, capacity = typemax(Int),
                    service_dist = exponential_service(4.0), routing = FixedRoute(4))
    c4 = ZoneConfig(id = 4, num_servers = 2, capacity = typemax(Int),
                    service_dist = erlang_service(3, 4.2), routing = ExitSystem())
    configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
    build_world!(world, c1, c2, c3, c4)
    world.stats.warmup_complete = true
    for z in 1:4; world.zone_stats[z].warmup_complete = true; end

    # Positive lookahead delay (0.5 s) across the partition boundary 2 -> 3
    set_wire_delay!(world, 2, 3, 0.5)

    fel = FutureEventList(deterministic_mode = true)
    t0 = rand(get_zone_rng(world, 1), Exponential(1.0 / 2.4))
    schedule!(fel, EntityArrival(new_entity_id!(world, 1), 1, t0), t0)

    engine = if use_pdes
        ConservativePDESEngine(world, configs, [[1, 2], [3, 4]];
                               initial_fel = fel,
                               n_workers = min(2, max(1, Threads.nthreads())))
    else
        SerialDESEngine(fel; deterministic_mode = true)
    end

    for step in 1:20
        step_des_engine_until!(engine, world, configs, 5.0 * step)
    end
    use_pdes && sync_submodel_worlds_to_master!(engine, world)
    return world
end

ws = run_tandem(use_pdes = false)
wp = run_tandem(use_pdes = true)

println("Zone | Serial Dep | PDES Dep | Serial Mean WIP | PDES Mean WIP | Bit-Exact?")
println("-----+------------+----------+-----------------+---------------+-----------")
for z in 1:4
    ds, dp = ws.zone_stats[z].total_departures, wp.zone_stats[z].total_departures
    ls, lp = mean_queue_length(ws.zone_stats[z]), mean_queue_length(wp.zone_stats[z])
    exact = (ds == dp) && isapprox(ls, lp; atol = 1e-12)
    println("  $z  | ", lpad(ds, 10), " | ", lpad(dp, 8), " | ",
            lpad(round(ls; digits = 4), 15), " | ", lpad(round(lp; digits = 4), 13), " | ", exact)
end
```

---

## When to Use Conservative PDES vs. `SerialDESEngine`

- **Use `SerialDESEngine` (or `replicate_parallel` across seeds)** when evaluating small-to-medium models or tight feedback loops with zero lookahead — running 16 independent replications across 16 CPU threads scales near-linearly with zero synchronization overhead.
- **Use `ConservativePDESEngine`** when a single massive factory/airport graph naturally partitions into weakly coupled submodels separated by positive conveyor transit or AGV transport delays (`set_wire_delay! > 0`) and high per-window event counts.

See standalone script `examples/12_conservative_pdes_and_scaling.jl`.
