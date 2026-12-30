# 08_combiner_diverter_separator_cell.jl — Palletizing, Attribute Sorting & Unpacking Cell
#
# Demonstrates:
#   - `CombinerRuntime` (`:pack` BOM palletizing of 4 boxes onto 1 pallet + `output_entity_type`)
#   - `DiverterRuntime` with `AttributeRuleRoute` (`priority == "EXPRESS"` vs. standard) + `:overflow_port`
#   - `SeparatorRuntime` (`:unpack` reversible depalletizing restoring original child boxes & SKUs)
#   - Exact conservation of parent pallets and child components end-to-end

using SimCore
using SimDES
using Random

println("=== SimDES Example 8: Combiner, Diverter & Separator Flow Cell ===")

world = SimWorld()
fel   = FutureEventList()

# Topology:
#   Zone 1: Palletizer (Combiner :pack — 1 pallet on port 1 + 4 boxes on port 2 -> Zone 2)
#   Zone 2: Shipping Sorter (Diverter — AttributeRuleRoute: "EXPRESS" -> Zone 3, default -> Zone 4, overflow -> Zone 5)
#   Zone 3: Express Unpack (Separator :unpack — pallet -> Zone 6, boxes -> Zone 7)
#   Zone 4: Standard Unpack (Separator :unpack — pallet -> Zone 6, boxes -> Zone 7)
#   Zone 5: Overflow Dock (ExitSystem)
#   Zone 6: Empty Pallet Return Sink (ExitSystem)
#   Zone 7: Unpacked Box Shipping Sink (ExitSystem)

c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 100, service_dist = deterministic_service(3.0),
                routing = FixedRoute(2), output_entity_type = "loaded_pallet")
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 10,  service_dist = deterministic_service(0.2),
                routing = AttributeRuleRoute(
                    [AttributeRuleSpec("tier", :eq, "EXPRESS", 3)],
                    4,
                ))
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 2,   service_dist = deterministic_service(2.0), routing = ExitSystem())
c4 = ZoneConfig(id = 4, num_servers = 1, capacity = 20,  service_dist = deterministic_service(2.5), routing = ExitSystem())
c5 = ZoneConfig(id = 5, num_servers = 1, capacity = 50,  service_dist = deterministic_service(0.5), routing = ExitSystem())
c6 = ZoneConfig(id = 6, num_servers = 1, capacity = 200, service_dist = deterministic_service(0.1), routing = ExitSystem())
c7 = ZoneConfig(id = 7, num_servers = 1, capacity = 500, service_dist = deterministic_service(0.1), routing = ExitSystem())

configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4, 5 => c5, 6 => c6, 7 => c7)
build_world!(world, c1, c2, c3, c4, c5, c6, c7)
world.stats.warmup_complete = true
for z in 1:7; world.zone_stats[z].warmup_complete = true; end

# Register Combiner, Diverter, and Separators
register_combiner!(world, CombinerConfig(
    zone_id = 1, mode = :pack,
    bom = [BOMPortSpec("box_in", 4; port_idx = 2, buffer_capacity = 400)],
    carrier_buffer_cap = 100,
    output_entity_type = "loaded_pallet",
    attribute_merge_rules = [AttributeMergeRule("weight_kg", :sum)],
))

div_state = register_diverter!(world, DiverterConfig(
    zone_id = 2, strategy = :attribute_rules,
    blocked_behavior = :overflow_port, overflow_zone_id = 5,
    switch_time_sec = 0.25,
    out_ports = [("express", 3), ("standard", 4)],
))

sep_exp = register_separator!(world, SeparatorConfig(
    zone_id = 3, mode = :unpack, out_targets = [6, 7],
    out_port_ids = ["pallet_out", "box_out"],
    unpack_qty = 0, destroy_empty_carrier = false, release_order = :members_first,
))
sep_std = register_separator!(world, SeparatorConfig(
    zone_id = 4, mode = :unpack, out_targets = [6, 7],
    out_port_ids = ["pallet_out", "box_out"],
    unpack_qty = 0, destroy_empty_carrier = false, release_order = :members_first,
))

# Seed 30 pallets (port 1) + 120 boxes (port 2)
n_pallets = 30
for p in 1:n_pallets
    t_arr = 4.0 * (p - 1)
    pid = new_entity_id!(world)
    set_entity_attribute!(world, pid, "tier", isodd(p) ? "EXPRESS" : "STANDARD")
    set_entity_attribute!(world, pid, "weight_kg", 15.0)   # empty pallet mass
    schedule!(fel, EntityArrival(pid, 1, t_arr, 0, false, UInt16(1)), t_arr)
    for k in 1:4
        bid = new_entity_id!(world)
        set_entity_attribute!(world, bid, "sku", "CARTON-$k")
        set_entity_attribute!(world, bid, "weight_kg", 5.0)
        schedule!(fel, EntityArrival(bid, 1, t_arr, 0, false, UInt16(2)), t_arr)
    end
end

sim_loop!(world, fel, configs, SimClock(Inf), MersenneTwister(88); t_end = 500.0)

cz = get_extension(world, CombinerRuntime).zones[1]
println("Combiner packed:     ", cz.combined_count, " pallets (", cz.packed_count, " boxes)")
println("Diverter routing:    ", div_state.counts_by_port, " | overflow = ", div_state.overflow_count)
println("Express unpacked:    ", sep_exp.separated_parents, " pallets -> ", sep_exp.members_released, " boxes")
println("Standard unpacked:   ", sep_std.separated_parents, " pallets -> ", sep_std.members_released, " boxes")
println("Empty pallets back:  ", world.zone_stats[6].total_departures)
println("Boxes shipped:       ", world.zone_stats[7].total_departures)

unpacked_pallets = sep_exp.separated_parents + sep_std.separated_parents
@assert cz.combined_count == n_pallets && cz.packed_count == 4 * n_pallets
@assert unpacked_pallets + world.zone_stats[5].total_departures == n_pallets
@assert world.zone_stats[6].total_departures == unpacked_pallets
@assert world.zone_stats[7].total_departures == 4 * unpacked_pallets
println("All combiner, diverter, and separator conservation assertions passed.")
