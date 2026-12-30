# [Hooks, Dynamic Routing & Custom Logic](@id Hooks-and-Custom-Logic)

## Declarative Policies vs. Custom Hooks

Prefer declarative `SimDES` primitives whenever they express your rule — they incur zero closure overhead and remain 100% compatible with multi-threaded `ConservativePDESEngine`:

| Need | Prefer Declarative First | Escalate to Custom Hook / Dispatch When… |
| :--- | :--- | :--- |
| Branch by SKU, priority, queue length, utilization, or sequence | `DiverterRuntime` (`AttributeRuleRoute`, `PriorityBandRoute`, `LowestUtilizationRoute`, `SequencePatternRoute`, `ShortestQueueRoute`) | Routing depends on external optimization, ML inference, or cross-zone custom formulas → **`DynamicPolicyRoute`** |
| Change outgoing entity type or apply template defaults | `ZoneConfig(output_entity_type = "...")` | Service time, priority, or destination must be mutated dynamically per item → **`HookContext` + `apply_hook_commands!`** |
| Schedule periodic inspections, custom alarms, or domain physics | `ShiftSchedule`, `GeneralizedFailureModel`, `ControlNetwork` | Introducing new domain event types into the FEL → **extend `SimDES.dispatch!`** |

---

## 1. State-Dependent Routing (`DynamicPolicyRoute`)

`DynamicPolicyRoute(candidates, policy_fn)` passes `(world, entity_id, agent, candidates, rng, t)` at departure time and returns the chosen downstream zone ID:

```@example hooks_live
using SimCore, SimDES, Random

# Route VIP orders to Fast Lane (Zone 2) unless its WIP > 3; otherwise load-balance by WIP
smart_router = DynamicPolicyRoute([2, 3], (world, eid, agent, candidates, rng, t) -> begin
    is_vip = get_entity_attribute(world, eid, "vip", false) == true
    z2, z3 = get_zone(world, 2), get_zone(world, 3)
    wip2 = z2.queue_length + z2.busy_servers
    wip3 = z3.queue_length + z3.busy_servers
    return (is_vip && wip2 <= 3) ? 2 : (wip2 <= wip3 ? 2 : 3)
end)

world, fel = SimWorld(), FutureEventList()
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 50, service_dist = deterministic_service(1.0), routing = smart_router)
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 20, service_dist = deterministic_service(1.8), routing = ExitSystem())
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 20, service_dist = deterministic_service(3.2), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

for k in 1:30
    eid = new_entity_id!(world)
    set_entity_attribute!(world, eid, "vip", mod(k, 4) == 0)
    schedule!(fel, EntityArrival(eid, 1, 1.5 * k), 1.5 * k)
end

sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(10); t_end = 100.0)
println("Fast Lane (Zone 2) served = ", world.zone_stats[2].total_departures,
        " | Standard Lane (Zone 3) served = ", world.zone_stats[3].total_departures)
```

---

## 2. Programmatic Overrides via `HookContext` & `apply_hook_commands!`

When user scripts emit buffered mutations (`HookCommand`: `OP_SET_SERVICE_TIME`, `OP_ROUTE_TO`, `OP_SET_PRIORITY`, `OP_PAUSE_CONVEYOR`, etc.), `apply_hook_commands!` applies them safely to `SimWorld` and the active `FutureEventList`:

```@example hooks_live
w2, fel2 = SimWorld(), FutureEventList()
cfg = ZoneConfig(id = 1, num_servers = 1, capacity = 10, service_dist = deterministic_service(5.0), routing = ExitSystem())
cfgs2 = Dict(1 => cfg)
build_world!(w2, cfg)

rush_id = new_entity_id!(w2)
ctx = HookContext(w2, rush_id, 1, "cnc_1", 0.0; fel = fel2, configs = cfgs2)
with_hook_context(ctx) do c
    push!(c.commands, HookCommand(SimCore.OP_SET_SERVICE_TIME; target_id = Int64(rush_id), float_arg = 0.75))
end
apply_hook_commands!(w2, fel2, cfgs2, MersenneTwister(1), ctx)

schedule!(fel2, EntityArrival(rush_id, 1, 0.0), 0.0)
sim_loop!(w2, fel2, cfgs2, SimClock(Inf), MersenneTwister(1); t_end = 10.0)
println("Rush order completed at t = ", round(w2.time; digits = 2), " s (overridden from 5.0 s -> 0.75 s)")
```

---

## 3. Extending `SimDES.dispatch!` for Custom Events

Any subtype of `SimCore.SimEvent` can be scheduled directly on `FutureEventList` and handled via Julia multiple dispatch:

```@example hooks_live
struct PeriodicWIPProbe <: SimEvent
    zone_id :: Int
    time    :: Float64
end

const PROBE_LOG = Tuple{Float64, Int}[]

function SimDES.dispatch!(world::SimWorld, fel::FutureEventList,
                          configs::Dict{Int, ZoneConfig}, rng::AbstractRNG,
                          ev::PeriodicWIPProbe, t::Float64; kwargs...)
    z = get_zone(world, ev.zone_id)
    push!(PROBE_LOG, (t, z.queue_length + z.busy_servers))
    if t + 20.0 <= 60.0
        schedule!(fel, PeriodicWIPProbe(ev.zone_id, t + 20.0), t + 20.0)
    end
    return nothing
end

w3, fel3 = SimWorld(), FutureEventList()
c_probe = ZoneConfig(id = 1, num_servers = 1, capacity = 20, service_dist = deterministic_service(3.0), routing = ExitSystem())
build_world!(w3, c_probe)
for k in 1:25
    schedule!(fel3, EntityArrival(new_entity_id!(w3), 1, 2.0 * (k - 1)), 2.0 * (k - 1))
end
empty!(PROBE_LOG)
schedule!(fel3, PeriodicWIPProbe(1, 20.0), 20.0)
sim_loop!(w3, fel3, Dict(1 => c_probe), SimClock(Inf), MersenneTwister(3); t_end = 65.0)
println("Periodic WIP snapshots (t, wip): ", PROBE_LOG)
```

---

## 4. Multi-Port Intake Arbitration (`intake_mode`)

When multiple upstream stations contend to discharge into a single finite-capacity zone, set `ZoneConfig(intake_mode = ...)`:

| Mode | Arbitration Rule |
| :--- | :--- |
| `:slot_order` | Deterministic upstream registration order (default). |
| `:round_robin` | Cyclic turn-taking across waiting upstream feeders. |
| `:longest_queue` | Pulls first from the upstream zone with the largest waiting backlog. |
| `:highest_fill` | Prioritizes the upstream buffer closest to full capacity (`wip / capacity`). |
| `:custom` | Delegates to a custom discipline function. |

See standalone script `examples/10_custom_hooks_and_dynamic_routing.jl`.
