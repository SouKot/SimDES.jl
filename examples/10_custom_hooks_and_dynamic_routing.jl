# 10_custom_hooks_and_dynamic_routing.jl — DynamicPolicyRoute, HookContext & Custom dispatch!
#
# Demonstrates:
#   - `DynamicPolicyRoute`: state-dependent routing combining item priority & live queue lengths
#   - `HookContext` + `with_hook_context` + `apply_hook_commands!` (programmatic service overrides)
#   - Extending `SimDES.dispatch!` via Julia multiple dispatch for custom domain events
#   - Coupling a `SimCore.ControlNetwork` alarm directly into a DES station via `OP_PAUSE_CONVEYOR`

using SimCore
using SimDES
using Random

println("=== SimDES Example 10: Dynamic Routing, HookContext & Custom dispatch! ===")

# 1. Define a custom SimEvent subtype handled via Julia multiple dispatch
struct QualityAuditEvent <: SimEvent
    zone_id :: Int
    time    :: Float64
end

const AUDIT_LOG = Tuple{Float64, Int, Int}[]

function SimDES.dispatch!(world::SimWorld, fel::FutureEventList,
                          configs::Dict{Int, ZoneConfig}, rng::AbstractRNG,
                          ev::QualityAuditEvent, t::Float64; kwargs...)
    z = get_zone(world, ev.zone_id)
    push!(AUDIT_LOG, (t, ev.zone_id, z.queue_length + z.busy_servers))
    # Reschedule periodic audit every 25s
    if t + 25.0 <= 100.0
        schedule!(fel, QualityAuditEvent(ev.zone_id, t + 25.0), t + 25.0)
    end
    return nothing
end

# 2. DynamicPolicyRoute: send VIP items to Fast Lane (Zone 2) unless severely backed up,
#    otherwise load-balance across Zone 2 (fast) and Zone 3 (standard) by live WIP.
smart_router = DynamicPolicyRoute([2, 3], (world, eid, agent, candidates, rng, t) -> begin
    is_vip = get_entity_attribute(world, eid, "vip", false) == true
    z2 = get_zone(world, 2)
    z3 = get_zone(world, 3)
    wip2 = z2.queue_length + z2.busy_servers
    wip3 = z3.queue_length + z3.busy_servers
    if is_vip && wip2 <= 3
        return 2
    end
    return wip2 <= wip3 ? 2 : 3
end)

world = SimWorld()
fel   = FutureEventList()
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 50, service_dist = deterministic_service(1.0), routing = smart_router)
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 20, service_dist = deterministic_service(1.8), routing = ExitSystem())
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 20, service_dist = deterministic_service(3.2), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

rng = MersenneTwister(1010)

# 3. Demonstrate HookContext + apply_hook_commands! overriding service time for a rush order
rush_id = new_entity_id!(world)
set_entity_attribute!(world, rush_id, "vip", true)
ctx = HookContext(world, rush_id, 2, "fast_lane", 0.0; fel = fel, configs = configs)
with_hook_context(ctx) do c
    push!(c.commands, HookCommand(SimCore.OP_SET_SERVICE_TIME; target_id = Int64(rush_id), float_arg = 0.5))
end
apply_hook_commands!(world, fel, configs, rng, ctx)
schedule!(fel, EntityArrival(rush_id, 1, 0.5), 0.5)

# Seed 40 additional mixed VIP/Standard items + periodic custom QualityAuditEvent
for k in 1:40
    eid = new_entity_id!(world)
    set_entity_attribute!(world, eid, "vip", mod(k, 4) == 0)
    schedule!(fel, EntityArrival(eid, 1, 1.5 * k), 1.5 * k)
end
empty!(AUDIT_LOG)
schedule!(fel, QualityAuditEvent(2, 25.0), 25.0)

sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 120.0)

println("Fast Lane (Zone 2) served:     ", world.zone_stats[2].total_departures)
println("Standard Lane (Zone 3) served: ", world.zone_stats[3].total_departures)
println("Custom QualityAuditEvent logs: ", AUDIT_LOG)

@assert world.zone_stats[2].total_departures + world.zone_stats[3].total_departures == 41
@assert world.zone_stats[2].total_departures > world.zone_stats[3].total_departures
@assert length(AUDIT_LOG) == 4
println("All custom hook, dynamic routing, and dispatch! assertions passed.")
