# [Conveyor Kinematics & Accumulation](@id Conveyors)

## Physical Conveyor Mechanics

Unlike point queues where waiting entities occupy zero physical length, conveyors in `SimDES.jl` track continuous 1D positions (`SimCore.EntityKinematics`) along a path of length $L$ moving at nominal velocity $v_0$:

1. **Free-Flow Transit Time:** $T_0 = L / v_0$.
2. **Product Pitch & Safety Gap:** Each item occupies physical pitch $p$ (`conveyor_pitch`) plus minimum clearance $g$ (`conveyor_gap`).
3. **Strict Non-Overlapping Headway Invariant:** Any consecutive items $i$ (leading) and $i+1$ (trailing) satisfy:

$$d_i(t) - d_{i+1}(t) \ge p + g$$

---

## Operating Modes & `BlockAtOutlet`

| Mode | `conveyor_mode` | Behavior When Downstream Blocks |
| :--- | :--- | :--- |
| **Free-Flow** | `:free_flow` | Entire belt halts synchronously when the lead item reaches $L$ while downstream is full; trailing items freeze in place preserving their entry spacing. |
| **Zero-Pressure Accumulation (ZPA)** | `:accumulating` | Lead item halts at $L$ while trailing items continue advancing independently until stopping at exact headway $p + g$ behind their predecessor with zero collision or overlap. |
| **Indexing** | `:indexing` | Belt advances in discrete pulses every `conveyor_index_interval` seconds, holding items in pitch-aligned cells. |
| **Dead-End Backpressure** | `routing = BlockAtOutlet()` | Holds completed items physically at the outlet (`path_length` on conveyors, `zone.parked` on stations) instead of discarding them when no downstream zone is connected. |

---

## Live Comparison: `:free_flow` vs. `:accumulating` vs. `:indexing`

Below we run a 4 m belt (`v = 1.0 m/s`, `pitch = 0.5 m`, `gap = 0.25 m`) feeding a slow workstation (`20 s` service time) and inspect exact resting positions via `SimCore.kinematics_distance`:

```@example conv_live
using SimCore, SimDES, Random

for mode in (:free_flow, :accumulating, :indexing)
    world, fel = SimWorld(), FutureEventList()
    conv = ZoneConfig(
        id = 1, num_servers = 5, capacity = 5,
        service_dist = deterministic_service(4.0),
        routing = FixedRoute(2),
        is_conveyor = true,
        conveyor_mode = mode,
        conveyor_pitch = 0.5,
        conveyor_gap = mode === :free_flow ? 0.0 : 0.25,
        conveyor_index_interval = 1.0,
        path_length = 4.0,
        nominal_speed = 1.0,
    )
    server = ZoneConfig(
        id = 2, num_servers = 1, capacity = 1,
        service_dist = deterministic_service(20.0),
        routing = ExitSystem(),
    )
    configs = Dict(1 => conv, 2 => server)
    build_world!(world, conv, server)

    # Pre-occupy downstream server so items accumulate on the belt
    schedule!(fel, EntityArrival(new_entity_id!(world), 2, 0.0), 0.0)
    ids = [new_entity_id!(world) for _ in 1:3]
    for (id, ta) in zip(ids, (0.0, 1.1, 2.2))
        schedule!(fel, EntityArrival(id, 1, ta), ta)
    end

    sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(1); t_end = 10.0)
    dists = [round(SimCore.kinematics_distance(world.entity_kinematics[id], 10.0); digits = 2) for id in ids]
    println(rpad(string(mode), 13), " | resting positions at t=10s: ", dists,
            " | blocked drops = ", world.stats.blocked_count)
end
```

Notice how:
- In `:free_flow`, the belt stops as soon as item 1 hits `4.0 m`, preserving the exact `1.1 m` spacing between items (`[4.0, 2.9, 1.8]`).
- In `:accumulating` (ZPA), trailing items continue gliding up to the exact `0.5 + 0.25 = 0.75 m` headway (`[4.0, 3.25, 2.5]`) with zero collisions and zero dropped items.

---

## Dead-End Physical Accumulation with `BlockAtOutlet`

Use `routing = BlockAtOutlet()` whenever a conveyor or station has no downstream sink and should stall upstream feeders once full:

```@example conv_live
w_blk, fel_blk = SimWorld(), FutureEventList()
dead_belt = ZoneConfig(
    id = 1, num_servers = 4, capacity = 4,
    service_dist = deterministic_service(3.0),
    routing = BlockAtOutlet(),
    is_conveyor = true, conveyor_mode = :accumulating,
    conveyor_pitch = 0.5, conveyor_gap = 0.25,
    path_length = 3.0, nominal_speed = 1.0,
)
build_world!(w_blk, dead_belt)
for k in 1:3
    schedule!(fel_blk, EntityArrival(new_entity_id!(w_blk), 1, 1.0 * (k - 1)), 1.0 * (k - 1))
end
sim_loop!(w_blk, fel_blk, Dict(1 => dead_belt), SimClock(Inf), MersenneTwister(2); t_end = 12.0)
println("Items held physically on dead-end belt at t=12s: ", length(w_blk.entity_kinematics),
        " | departures = ", w_blk.zone_stats[1].total_departures)
```

For an interactive `GLMakie` conveyor simulation with an optical safety interlock gate and live ZPA/rigid toggling, see `examples/06_interactive_conveyor_makie.jl` and `examples/03_conveyor_accumulation.jl`.
