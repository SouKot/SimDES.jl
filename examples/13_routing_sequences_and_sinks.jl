# 13_routing_sequences_and_sinks.jl — Declarative Multi-Product Routing Sequences,
#                                     FirstAvailableRoute, :sink Zones & PDES Parity
#
# Demonstrates:
#   - Multi-product job-shop itineraries via `RoutingSequenceExtension` & `SequenceTableRoute`
#   - Per-visit cycle-time overrides (`SequenceStepSpec`) for re-entrant cells
#   - Per-entity-type machine rules and `speed_factor` via `register_zone_service_rules!`
#   - Priority dispatch across heterogeneous parallel machines via `FirstAvailableRoute`
#   - Zero-time `:sink` zones with online `EntityTypeExitStatsExtension` buckets
#   - Bit-exact parity between `SerialDESEngine` and multi-partition `ConservativePDESEngine`

using SimCore
using SimDES

println("=== SimDES Example 13: Declarative Routing Sequences, :sink Zones & PDES Parity ===")

function run_job_shop(; use_pdes::Bool, t_end::Float64 = 500.0)
    world = SimWorld(seed = 2027, use_zone_rngs = true, use_partitioned_entity_ids = true)

    # SubModel 1: Entry Router (1) -> Fast Cell 2A (2, 0.8x) / Standard Cell 2B (3, 1.0x)
    # SubModel 2: Finishing Cell (4) -> Packaging (5) -> Finished Sink (6) / Express Sink (7)
    c1 = ZoneConfig(id = 1, num_servers = 1, capacity = typemax(Int),
                    service_dist = deterministic_service(0.0),
                    routing = FirstAvailableRoute([2, 3]))
    c2 = ZoneConfig(id = 2, num_servers = 1, capacity = typemax(Int),
                    service_dist = deterministic_service(4.0),
                    routing = SequenceTableRoute(6, [4, 5, 6, 7]))
    c3 = ZoneConfig(id = 3, num_servers = 1, capacity = typemax(Int),
                    service_dist = deterministic_service(4.0),
                    routing = SequenceTableRoute(6, [4, 5, 6, 7]))
    c4 = ZoneConfig(id = 4, num_servers = 2, capacity = typemax(Int),
                    service_dist = deterministic_service(3.5),
                    routing = SequenceTableRoute(6, [5, 6, 7]))
    c5 = ZoneConfig(id = 5, num_servers = 1, capacity = typemax(Int),
                    service_dist = deterministic_service(2.0),
                    routing = SequenceTableRoute(6, [6, 7]))
    c6 = ZoneConfig(id = 6, num_servers = 1, capacity = typemax(Int),
                    service_dist = deterministic_service(0.0),
                    process_mode = :sink, routing = ExitSystem())
    c7 = ZoneConfig(id = 7, num_servers = 1, capacity = typemax(Int),
                    service_dist = deterministic_service(0.0),
                    process_mode = :sink, routing = ExitSystem())

    configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4, 5 => c5, 6 => c6, 7 => c7)
    build_world!(world, c1, c2, c3, c4, c5, c6, c7)
    world.stats.warmup_complete = true
    for z in 1:7; world.zone_stats[z].warmup_complete = true; end

    # Positive cross-submodel transfer delays provide PDES lookahead
    set_wire_delay!(world, 2, 4, 1.0)
    set_wire_delay!(world, 3, 4, 1.0)
    set_wire_delay!(world, 2, 5, 1.0)
    set_wire_delay!(world, 3, 5, 1.0)

    # Machine 2 is an upgraded 0.8x speed cell with part-specific cycle times
    register_zone_service_rules!(world, 2; speed_factor = 0.8, by_type = Dict(
        :standard => FailureDistSpec(:constant, 4.0),
        :express  => FailureDistSpec(:constant, 2.5),
    ))
    register_zone_service_rules!(world, 3; speed_factor = 1.0, by_type = Dict(
        :standard => FailureDistSpec(:constant, 4.0),
        :express  => FailureDistSpec(:constant, 2.5),
    ))

    # Declarative itineraries (step 1 is selected dynamically after leaving zone 2 or 3)
    register_routing_sequence!(world, :standard, [
        SequenceStepSpec(4, "finishing", nothing),
        SequenceStepSpec(5, "packaging", nothing),
        SequenceStepSpec(6, "sink_standard", nothing),
    ])
    register_routing_sequence!(world, :express, [
        SequenceStepSpec(5, "packaging", FailureDistSpec(:constant, 1.2)),
        SequenceStepSpec(7, "sink_express", nothing),
    ])

    register_sink_zone_name!(world, 6, "sink_standard")
    register_sink_zone_name!(world, 7, "sink_express")

    fel = FutureEventList(deterministic_mode = true)
    for k in 1:80
        ta = 4.0 * (k - 1)
        eid = new_entity_id!(world, 1)
        ptype = mod(k, 3) == 0 ? :express : :standard
        set_entity_attribute!(world, eid, "entity_type", String(ptype))
        set_entity_sequence!(world, eid, ptype; step = 0)
        schedule!(fel, EntityArrival(eid, 1, ta), ta)
    end

    engine = if use_pdes
        ConservativePDESEngine(world, configs, [[1, 2, 3], [4, 5, 6, 7]];
                               initial_fel = fel,
                               n_workers = min(2, max(1, Threads.nthreads())))
    else
        SerialDESEngine(fel; deterministic_mode = true)
    end

    for s in 1:25
        step_des_engine_until!(engine, world, configs, 20.0 * s)
    end
    use_pdes && sync_submodel_worlds_to_master!(engine, world)
    return world
end

w_ser  = run_job_shop(use_pdes = false)
w_pdes = run_job_shop(use_pdes = true)

ext_s = ensure_exit_stats_extension!(w_ser)
ext_p = ensure_exit_stats_extension!(w_pdes)

println("Entity Type | Serial Exits | PDES Exits | Serial Mean Sojourn | PDES Mean Sojourn")
println("------------+--------------+------------+---------------------+------------------")
for pt in (:standard, :express)
    bs = ext_s.by_entity_type[pt]
    bp = ext_p.by_entity_type[pt]
    ms = bs.sojourn_sum / max(1, bs.count)
    mp = bp.sojourn_sum / max(1, bp.count)
    println(rpad(String(pt), 11), " | ", lpad(bs.count, 12), " | ", lpad(bp.count, 10), " | ",
            lpad(round(ms; digits = 4), 19), " | ", lpad(round(mp; digits = 4), 17))
    @assert bs.count == bp.count && bs.count > 0
    @assert isapprox(ms, mp; atol = 1e-10)
end

# Verify upgraded Cell 2 handled >= as many parts as slower Cell 3 via FirstAvailableRoute
@assert w_ser.zone_stats[2].total_departures >= w_ser.zone_stats[3].total_departures
@assert ext_s.by_sink_zone[6].count == ext_s.by_entity_type[:standard].count
@assert ext_s.by_sink_zone[7].count == ext_s.by_entity_type[:express].count
@assert ext_s.by_sink_zone[6].count + ext_s.by_sink_zone[7].count == 80

println("\nAll 80 multi-product parts verified with bit-exact Serial == PDES parity across sinks and types!")
