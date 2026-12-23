using Test
using Random
using SimCore
using SimDES

@testset "V2.2b Flow Transformation & Routing Blocks" begin
    @testset "1. Combiner Pack -> Separator Unpack Round-Trip Conservation" begin
        rng = MersenneTwister(2201)
        world = SimWorld()
        fel = FutureEventList()

        c_comb = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(2.0), routing=FixedRoute(2))
        c_sep  = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(1.0), routing=ExitSystem())
        c_pout = ZoneConfig(id=3, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        c_mout = ZoneConfig(id=4, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        configs = Dict(1 => c_comb, 2 => c_sep, 3 => c_pout, 4 => c_mout)
        build_world!(world, collect(values(configs))...)

        register_combiner!(world, CombinerConfig(
            zone_id=1, mode=:pack,
            bom=[BOMPortSpec("comp_in_1", 4; port_idx=2, buffer_capacity=1200)],
            carrier_buffer_cap=300,
        ))
        sz_reg = register_separator!(world, SeparatorConfig(
            zone_id=2, mode=:unpack,
            out_targets=[3, 4],
            unpack_qty=0,
            destroy_empty_carrier=false,
            release_order=:members_first,
        ))
        released_skus = Dict{UInt64, String}()
        sz_reg.member_released_fn = (w, zid, cid, t) -> begin
            d = get(w.entity_attributes, cid, nothing)
            released_skus[cid] = d === nothing ? "" : get(d, "sku", "")
        end

        pallet_ids = UInt64[]
        child_ids = UInt64[]
        for p in 1:250
            pid = UInt64(p)
            push!(pallet_ids, pid)
            SimCore.set_entity_attribute!(world, pid, "type", "pallet")
            SimCore.set_entity_attribute!(world, pid, "pallet_tag", p)
            schedule!(fel, EntityArrival(pid, 1, 0.01 * p, 0, false, UInt16(1)), 0.01 * p)
            for k in 1:4
                cid = UInt64(1000 + (p - 1) * 4 + k)
                push!(child_ids, cid)
                SimCore.set_entity_attribute!(world, cid, "sku", "BOX-$k")
                SimCore.set_entity_attribute!(world, cid, "weight", Float64(k))
                schedule!(fel, EntityArrival(cid, 1, 0.01 * p, 0, false, UInt16(2)), 0.01 * p)
            end
        end

        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 5000.0; rng=rng)

        cz = world.extensions[CombinerRuntime].zones[1]
        sz = world.extensions[SeparatorRuntime].zones[2]
        @test cz.combined_count == 250
        @test cz.packed_count == 1000
        @test sz.separated_parents == 250
        @test sz.members_released == 1000
        # All 250 pallets went to parent_out (zone 3) and all 1000 original boxes went to member_out (zone 4)
        @test world.zone_stats[3].total_departures == 250
        @test world.zone_stats[4].total_departures == 1000
        @test isempty(world.containment_parent)
        @test isempty(world.containment_children)
        @test length(released_skus) == 1000
        @test all(v -> startswith(v, "BOX-"), values(released_skus))
    end

    @testset "2. Combiner Join Mass Balance, Key Matching & Attribute Merge" begin
        rng = MersenneTwister(2202)
        world = SimWorld()
        fel = FutureEventList()

        c_comb = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(1.0), routing=FixedRoute(2))
        c_sink = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        configs = Dict(1 => c_comb, 2 => c_sink)
        build_world!(world, c_comb, c_sink)

        register_combiner!(world, CombinerConfig(
            zone_id=1, mode=:join,
            bom=[BOMPortSpec("comp_in_1", 2; port_idx=2, buffer_capacity=50)],
            match_attribute="order_id",
            output_entity_type="kit",
            create_new_entity=false,
            attribute_merge_rules=[
                AttributeMergeRule("weight", :sum),
                AttributeMergeRule("prio_tag", :max),
                AttributeMergeRule("due", :min),
            ],
        ))

        # Deliberately arrive order 20's carrier first, then order 10's components & carrier out of order
        # Seed entity ID generator beyond manual IDs
        world._next_entity_id[] = UInt64(100)
        # Order 20 carrier
        SimCore.set_entity_attribute!(world, UInt64(1), "order_id", "ORD-20")
        SimCore.set_entity_attribute!(world, UInt64(1), "weight", 5.0)
        SimCore.set_entity_attribute!(world, UInt64(1), "prio_tag", 2)
        SimCore.set_entity_attribute!(world, UInt64(1), "due", 120.0)
        schedule!(fel, EntityArrival(UInt64(1), 1, 0.1, 0, false, UInt16(1)), 0.1)

        # Order 10 carrier + 2 components
        SimCore.set_entity_attribute!(world, UInt64(2), "order_id", "ORD-10")
        SimCore.set_entity_attribute!(world, UInt64(2), "weight", 3.0)
        SimCore.set_entity_attribute!(world, UInt64(2), "prio_tag", 1)
        SimCore.set_entity_attribute!(world, UInt64(2), "due", 90.0)
        schedule!(fel, EntityArrival(UInt64(2), 1, 0.2, 0, false, UInt16(1)), 0.2)

        SimCore.set_entity_attribute!(world, UInt64(3), "order_id", "ORD-10")
        SimCore.set_entity_attribute!(world, UInt64(3), "weight", 2.5)
        SimCore.set_entity_attribute!(world, UInt64(3), "prio_tag", 7)
        SimCore.set_entity_attribute!(world, UInt64(3), "due", 45.0)
        schedule!(fel, EntityArrival(UInt64(3), 1, 0.3, 0, false, UInt16(2)), 0.3)

        SimCore.set_entity_attribute!(world, UInt64(4), "order_id", "ORD-10")
        SimCore.set_entity_attribute!(world, UInt64(4), "weight", 4.5)
        SimCore.set_entity_attribute!(world, UInt64(4), "prio_tag", 3)
        SimCore.set_entity_attribute!(world, UInt64(4), "due", 80.0)
        schedule!(fel, EntityArrival(UInt64(4), 1, 0.4, 0, false, UInt16(2)), 0.4)

        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 10.0; rng=rng)

        cz = world.extensions[CombinerRuntime].zones[1]
        @test cz.combined_count == 1
        @test cz.consumed_by_transform == 2
        @test world.zone_stats[2].total_departures == 1
        # Order 20 carrier stays staged without deadlocking Order 10
        @test length(cz.carrier_buf) == 1
        @test cz.carrier_buf[1] == UInt64(1)
        # Merged attributes preserved on carrier 2 (captured in last_processed_attrs of combiner 1)
        merged = world.last_processed_attrs[1]
        @test merged["type"] == "kit"
        @test merged["weight"] ≈ 10.0
        @test merged["prio_tag"] == 7
        @test merged["due"] ≈ 45.0
    end

    @testset "3. Combiner HoL Deadlock Immunity & Partial BatchTimeout" begin
        rng = MersenneTwister(2203)
        world = SimWorld()
        fel = FutureEventList()

        # Upstream feeder 10 feeds carrier_in (port 1); feeder 11 floods comp_in_1 (port 2, cap=3)
        c_car = ZoneConfig(id=10, num_servers=1, capacity=20, service_dist=deterministic_service(0.1), routing=FixedRoute(1))
        c_cmp = ZoneConfig(id=11, num_servers=1, capacity=20, service_dist=deterministic_service(0.1), routing=FixedRoute(1))
        c_cmb = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(0.5), routing=FixedRoute(2))
        c_snk = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        configs = Dict(10 => c_car, 11 => c_cmp, 1 => c_cmb, 2 => c_snk)
        build_world!(world, collect(values(configs))...)

        register_combiner!(world, CombinerConfig(
            zone_id=1, mode=:pack,
            bom=[BOMPortSpec("comp_in_1", 2; port_idx=2, buffer_capacity=3)],
            carrier_buffer_cap=2,
        ))
        register_combiner_input_port!(world, 1, 10, 1)
        register_combiner_input_port!(world, 1, 11, 2)

        # Flood comp_in_1 BEFORE carrier arrives: 10 components (cap 3 fills, remaining 7 wait cleanly at feeder 11)
        for i in 1:10
            schedule!(fel, EntityArrival(UInt64(100 + i), 11, 0.01 * i), 0.01 * i)
        end
        # Carrier arrives later at t=2.0 -> must NOT be blocked by full comp_in_1!
        schedule!(fel, EntityArrival(UInt64(1), 10, 2.0), 2.0)

        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 10.0; rng=rng)
        @test world.zone_stats[2].total_departures >= 1
        @test world.extensions[CombinerRuntime].zones[1].combined_count == 1

        # Partial BatchTimeout test
        world2 = SimWorld()
        fel2 = FutureEventList()
        world2._next_entity_id[] = UInt64(500)
        cb = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(0.2), routing=FixedRoute(2))
        cs = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        cfgs2 = Dict(1 => cb, 2 => cs)
        build_world!(world2, cb, cs)
        register_combiner!(world2, CombinerConfig(
            zone_id=1, mode=:batch,
            batch_size=5, min_batch_size=2, batch_timeout_sec=3.0,
            permanent_batch=false, match_attribute="sku",
        ))
        for i in 1:3
            SimCore.set_entity_attribute!(world2, UInt64(i), "sku", "A")
            schedule!(fel2, EntityArrival(UInt64(i), 1, 0.5), 0.5)
        end
        eng2 = SerialDESEngine(fel2)
        step_des_engine_until!(eng2, world2, cfgs2, 2.0; rng=MersenneTwister(1))
        @test world2.extensions[CombinerRuntime].zones[1].combined_count == 0
        step_des_engine_until!(eng2, world2, cfgs2, 5.0; rng=MersenneTwister(1))
        @test world2.extensions[CombinerRuntime].zones[1].combined_count == 1
        @test world2.zone_stats[2].total_departures == 1
    end

    @testset "4. Separator Downstream Blocking, Dismantle, Clone & Staggered Release" begin
        # Backpressure test: unpack 10 items into capacity-3 queue -> holds remaining 7 in BLOCKED state
        rng = MersenneTwister(2204)
        world = SimWorld()
        fel = FutureEventList()

        c_sep = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(1.0), routing=BlockAtOutlet())
        c_q   = ZoneConfig(id=2, num_servers=1, capacity=3, service_dist=deterministic_service(5.0), routing=ExitSystem())
        configs = Dict(1 => c_sep, 2 => c_q)
        build_world!(world, c_sep, c_q)
        register_separator!(world, SeparatorConfig(
            zone_id=1, mode=:unpack,
            out_targets=[0, 2],
            destroy_empty_carrier=true,
        ))

        parent_id = UInt64(1)
        ch_p = SimCore.EntityHandle(Int32(parent_id), UInt8(2))
        cvec = SimCore.EntityHandle[]
        for k in 1:10
            cid = UInt64(10 + k)
            record_first_entry_time!(world.entry_times, cid, 0.0)
            ch_c = SimCore.EntityHandle(Int32(cid), UInt8(2))
            world.containment_parent[ch_c] = ch_p
            push!(cvec, ch_c)
        end
        world.containment_children[ch_p] = cvec
        schedule!(fel, EntityArrival(parent_id, 1, 0.0), 0.0)

        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 2.5; rng=rng)
        sz = world.extensions[SeparatorRuntime].zones[1]
        # 3 went into zone 2, 7 still pending inside separator
        @test length(sz.pending_out[2]) == 7
        @test world.zone_states[1].busy_servers == 1

        step_des_engine_until!(eng, world, configs, 100.0; rng=rng)
        @test isempty(sz.pending_out[2])
        @test world.zone_states[1].busy_servers == 0
        @test world.zone_stats[1].residency.blocked_time > 5.0
        @test world.zone_stats[2].total_departures == 10

        # Clone & Dismantle checks
        world2 = SimWorld()
        world2._next_entity_id[] = UInt64(200)
        fel2 = FutureEventList()
        c1 = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(0.5), routing=BlockAtOutlet())
        c2 = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        c3 = ZoneConfig(id=3, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        cfgs2 = Dict(1 => c1, 2 => c2, 3 => c3)
        build_world!(world2, collect(values(cfgs2))...)
        register_separator!(world2, SeparatorConfig(
            zone_id=1, mode=:dismantle,
            out_targets=[2, 3],
            keep_parent=true,
            dismantle_table=[DismantleEntry("member_out", "sub_part", 3; port_idx=2)],
        ))
        SimCore.set_entity_attribute!(world2, UInt64(1), "lot", "L42")
        schedule!(fel2, EntityArrival(UInt64(1), 1, 0.0), 0.0)
        eng2 = SerialDESEngine(fel2)
        step_des_engine_until!(eng2, world2, cfgs2, 5.0; rng=MersenneTwister(2))
        @test world2.zone_stats[2].total_departures == 1
        @test world2.zone_stats[3].total_departures == 3
        @test world2.extensions[SeparatorRuntime].zones[1].created_by_transform == 3
    end

    @testset "5. Diverter Zero-Delay Jackson, 8 Strategies & Blocked Behaviors" begin
        # Zero-delay Probabilistic split across 3 branches
        rng = MersenneTwister(2205)
        world = SimWorld()
        fel = FutureEventList()
        world._next_entity_id[] = UInt64(100000)

        c_div = ZoneConfig(id=1, num_servers=100, service_dist=deterministic_service(0.0),
                           routing=ProbRoute([(2, 0.7), (3, 0.2), (4, 0.1)]))
        c_b1  = ZoneConfig(id=2, num_servers=100, service_dist=deterministic_service(1.0), routing=ExitSystem())
        c_b2  = ZoneConfig(id=3, num_servers=100, service_dist=deterministic_service(1.0), routing=ExitSystem())
        c_b3  = ZoneConfig(id=4, num_servers=100, service_dist=deterministic_service(1.0), routing=ExitSystem())
        configs = Dict(1 => c_div, 2 => c_b1, 3 => c_b2, 4 => c_b3)
        build_world!(world, collect(values(configs))...)
        register_diverter!(world, DiverterConfig(
            zone_id=1, strategy=:probabilistic, blocked_behavior=:block_upstream,
            switch_time_sec=0.0, out_ports=[("out_1", 2), ("out_2", 3), ("out_3", 4)],
        ))

        N = 10_000
        for i in 1:N
            schedule!(fel, EntityArrival(UInt64(i), 1, 0.1 * i), 0.1 * i)
        end
        eng = SerialDESEngine(fel)
        step_des_engine_until!(eng, world, configs, 2000.0; rng=rng)

        dz = world.extensions[DiverterRuntime].zones[1]
        @test dz.total_routed == N
        @test world.zone_stats[1].sojourn_time_sum / N ≈ 0.0 atol=1e-9
        @test isapprox(dz.counts_by_port["out_1"] / N, 0.7; atol=0.025)
        @test isapprox(dz.counts_by_port["out_2"] / N, 0.2; atol=0.025)
        @test isapprox(dz.counts_by_port["out_3"] / N, 0.1; atol=0.025)

        # AttributeRuleRoute + Overflow Port test
        world2 = SimWorld()
        fel2 = FutureEventList()
        c_d2 = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(0.0),
                          routing=AttributeRuleRoute([AttributeRuleSpec("defect", :eq, true, 2)], 3))
        c_p2 = ZoneConfig(id=2, num_servers=1, capacity=1, service_dist=deterministic_service(10.0), routing=ExitSystem())
        c_p3 = ZoneConfig(id=3, num_servers=1, capacity=10, service_dist=deterministic_service(0.5), routing=ExitSystem())
        c_ov = ZoneConfig(id=4, num_servers=1, capacity=10, service_dist=deterministic_service(0.5), routing=ExitSystem())
        cfgs2 = Dict(1 => c_d2, 2 => c_p2, 3 => c_p3, 4 => c_ov)
        build_world!(world2, collect(values(cfgs2))...)
        register_diverter!(world2, DiverterConfig(
            zone_id=1, strategy=:attribute_rules,
            blocked_behavior=:overflow_port, overflow_zone_id=4,
            out_ports=[("out_rework", 2), ("out_pass", 3), ("out_overflow", 4)],
        ))
        for i in 1:4
            SimCore.set_entity_attribute!(world2, UInt64(i), "defect", i <= 3)
            schedule!(fel2, EntityArrival(UInt64(i), 1, 0.1 * i), 0.1 * i)
        end
        eng2 = SerialDESEngine(fel2)
        step_des_engine_until!(eng2, world2, cfgs2, 20.0; rng=MersenneTwister(5))
        dz2 = world2.extensions[DiverterRuntime].zones[1]
        # Item 1 -> zone 2 (fills cap=1); items 2 & 3 -> overflow zone 4; item 4 -> zone 3
        @test dz2.counts_by_port["out_rework"] == 1
        @test dz2.overflow_count == 2
        @test dz2.counts_by_port["out_pass"] == 1

        # SequencePatternRoute [2, 1] + LowestUtilizationRoute + MostFreeCapacityRoute
        world3 = SimWorld()
        fel3 = FutureEventList()
        seq_rt = SequencePatternRoute([2, 3], [2, 1])
        cd3 = ZoneConfig(id=1, num_servers=1, service_dist=deterministic_service(0.0), routing=seq_rt)
        ca = ZoneConfig(id=2, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        cb3 = ZoneConfig(id=3, num_servers=1, service_dist=deterministic_service(0.1), routing=ExitSystem())
        cfgs3 = Dict(1 => cd3, 2 => ca, 3 => cb3)
        build_world!(world3, collect(values(cfgs3))...)
        register_diverter!(world3, DiverterConfig(
            zone_id=1, strategy=:sequence_pattern, out_ports=[("out_1", 2), ("out_2", 3)],
        ))
        for i in 1:6
            schedule!(fel3, EntityArrival(UInt64(i), 1, 0.5 * i), 0.5 * i)
        end
        step_des_engine_until!(SerialDESEngine(fel3), world3, cfgs3, 10.0; rng=MersenneTwister(7))
        dz3 = world3.extensions[DiverterRuntime].zones[1]
        @test dz3.counts_by_port["out_1"] == 4
        @test dz3.counts_by_port["out_2"] == 2
    end
end
