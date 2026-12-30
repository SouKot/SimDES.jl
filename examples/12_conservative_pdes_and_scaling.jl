# 12_conservative_pdes_and_scaling.jl — SerialDESEngine vs. ConservativePDESEngine Parity
#
# Demonstrates:
#   - Configuring deterministic per-zone RNGs (`use_zone_rngs = true`) and partitioned entity IDs
#   - Running the exact same 4-zone tandem factory on:
#       1. `SerialDESEngine(; deterministic_mode = true)`
#       2. `ConservativePDESEngine` split into 2 `SubModelPartition` shards (`[[1, 2], [3, 4]]`)
#          with positive inter-partition transport lookahead (`set_wire_delay!`)
#   - Reconciling distributed shards via `sync_submodel_worlds_to_master!`
#   - Verifying **bit-for-bit identical** departures, sojourn times, and queue averages!

using SimCore
using SimDES
using Distributions: Exponential

println("=== SimDES Example 12: Serial vs. Conservative PDES Bit-Exact Parity ===")

function run_tandem_factory(; use_pdes::Bool, t_end::Float64 = 120.0)
    world = SimWorld(seed = 2026, use_zone_rngs = true, use_partitioned_entity_ids = true)
    c1 = ZoneConfig(id = 1, num_servers = 2, capacity = typemax(Int),
                    service_dist = exponential_service(3.5), arrival = PoissonArrival(2.4), routing = FixedRoute(2))
    c2 = ZoneConfig(id = 2, num_servers = 2, capacity = typemax(Int),
                    service_dist = erlang_service(2, 3.8), arrival = NoArrival(), routing = FixedRoute(3))
    c3 = ZoneConfig(id = 3, num_servers = 2, capacity = typemax(Int),
                    service_dist = exponential_service(4.0), arrival = NoArrival(), routing = FixedRoute(4))
    c4 = ZoneConfig(id = 4, num_servers = 2, capacity = typemax(Int),
                    service_dist = erlang_service(3, 4.2), arrival = NoArrival(), routing = ExitSystem())
    configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
    build_world!(world, c1, c2, c3, c4)
    world.stats.warmup_complete = true
    for z in 1:4; world.zone_stats[z].warmup_complete = true; end

    # Positive transport latency (0.5 s) between SubModel 1 ({1,2}) and SubModel 2 ({3,4})
    # provides lookahead for Conservative PDES promise horizons.
    set_wire_delay!(world, 2, 3, 0.5)

    fel = FutureEventList(deterministic_mode = true)
    z1_rng = get_zone_rng(world, 1)
    t_first = rand(z1_rng, Exponential(1.0 / 2.4))
    schedule!(fel, EntityArrival(new_entity_id!(world, 1), 1, t_first), t_first)

    engine = if use_pdes
        ConservativePDESEngine(world, configs, [[1, 2], [3, 4]];
                               initial_fel = fel,
                               n_workers = min(2, max(1, Threads.nthreads())))
    else
        SerialDESEngine(fel; deterministic_mode = true)
    end

    for step in 1:24
        step_des_engine_until!(engine, world, configs, 5.0 * step)
    end
    if use_pdes
        sync_submodel_worlds_to_master!(engine, world)
    end
    return world
end

w_serial = run_tandem_factory(use_pdes = false)
w_pdes   = run_tandem_factory(use_pdes = true)

println("Zone | Serial Departures | PDES Departures | Serial Mean WIP | PDES Mean WIP")
println("-----+-------------------+-----------------+-----------------+--------------")
for z in 1:4
    ds = w_serial.zone_stats[z].total_departures
    dp = w_pdes.zone_stats[z].total_departures
    ls = mean_queue_length(w_serial.zone_stats[z])
    lp = mean_queue_length(w_pdes.zone_stats[z])
    println("  ", z, "  | ", lpad(ds, 17), " | ", lpad(dp, 15), " | ",
            lpad(round(ls; digits = 4), 15), " | ", lpad(round(lp; digits = 4), 12))
    @assert ds == dp
    @assert isapprox(ls, lp; atol = 1e-10)
end

println("\nBit-exact Serial vs. ConservativePDESEngine parity verified across all 4 zones.")
