using Test
using Random
using SimCore
using SimDES

@testset "Comprehensive Subsystem & Edge-Case Verification" begin

    @testset "1. Multi-Port Intake Arbitration (src/port_intake.jl)" begin
        # Helper to construct a 3-feeder -> 1-sink topology with custom intake_mode
        function _setup_intake_world(imode::Symbol; dst_is_conv::Bool = false)
            world = SimWorld(seed = 101)
            c1 = ZoneConfig(id = 1, capacity = 4, num_servers = 1, service_dist = deterministic_service(1.0), routing = ExitSystem())
            c2 = ZoneConfig(id = 2, capacity = 10, num_servers = 1, service_dist = deterministic_service(1.0), routing = ExitSystem())
            c3 = ZoneConfig(id = 3, capacity = 2, num_servers = 1, service_dist = deterministic_service(1.0), routing = ExitSystem())
            c4 = ZoneConfig(id = 4, capacity = 10, num_servers = 1, service_dist = deterministic_service(1.0),
                            intake_mode = imode, is_conveyor = dst_is_conv, routing = ExitSystem())
            configs = Dict(1 => c1, 2 => c2, 3 => c3, 4 => c4)
            build_world!(world, c1, c2, c3, c4)
            fel = FutureEventList()

            h1 = SimCore.register_entity_handle!(world, "u1", :zone; zone_id = 1)
            h2 = SimCore.register_entity_handle!(world, "u2", :zone; zone_id = 2)
            h3 = SimCore.register_entity_handle!(world, "u3", :zone; zone_id = 3)
            h4 = SimCore.register_entity_handle!(world, "dst", :zone; zone_id = 4)
            SimCore.register_port_wire!(world, h1, :out_flow, h4, :in_flow)
            SimCore.register_port_wire!(world, h2, :out_flow, h4, :in_flow)
            SimCore.register_port_wire!(world, h3, :out_flow, h4, :in_flow)

            # Populate queues:
            # Zone 1 (cap 4): 2 queued (fill = 2/4 = 0.50)
            # Zone 2 (cap 10): 3 queued (fill = 3/10 = 0.30, longest queue)
            # Zone 3 (cap 2): 1 queued + 1 busy (fill = 2/2 = 1.00, highest fill)
            for (zid, uids) in ((1, (UInt64(101), UInt64(102))),
                                (2, (UInt64(201), UInt64(202), UInt64(203))),
                                (3, (UInt64(301),)))
                zs = world.zone_states[zid]
                for uid in uids
                    push!(zs.queue, uid)
                    SimCore.add_des_agent!(world, uid, SimCore.DESAgent(0.0, zid, 0, Inf))
                end
                zs.queue_length = length(zs.queue)
            end
            world.zone_states[3].busy_servers = 1

            return world, fel, configs, h4
        end

        function _trigger_release!(world, fel, configs, rng)
            ctx = SimCore.HookContext(world, UInt64(0), 4, "dst", 1.0; fel = fel, configs = configs)
            push!(ctx.commands, SimCore.HookCommand(SimCore.OP_SEIZE_CAPACITY; target_id = 4, int_arg = 1))
            apply_hook_commands!(world, fel, configs, rng, ctx)
            push!(ctx.commands, SimCore.HookCommand(SimCore.OP_RELEASE_CAPACITY; target_id = 4, int_arg = 1))
            apply_hook_commands!(world, fel, configs, rng, ctx)
        end

        rng = MersenneTwister(1)

        # :slot_order pulls 101 -> 102 -> 201 -> ... -> empty INVALID_HANDLE
        w_so, fel_so, cfg_so, h4_so = _setup_intake_world(:slot_order)
        @test SimDES._des_peer_zone_id(w_so, SimCore.EntityHandle(Int32(999), UInt8(1))) == 0
        @test SimDES._des_dequeue_zone_head!(w_so.zone_states[1], UInt64(999_999)) == SimCore.INVALID_HANDLE
        _trigger_release!(w_so, fel_so, cfg_so, rng)
        @test w_so.zone_states[4].busy_servers == 1
        @test haskey(w_so.des_agents, UInt64(101)) && w_so.des_agents[UInt64(101)].current_zone == 4
        @test w_so.zone_states[1].queue == [UInt64(102)]

        # Alternate in-port names (:flow_in / :in) and empty slots fallback
        w_alt = SimWorld()
        c_u = ZoneConfig(id = 1, routing = ExitSystem())
        c_d = ZoneConfig(id = 2, intake_mode = :slot_order, routing = ExitSystem())
        build_world!(w_alt, c_u, c_d)
        hu = SimCore.register_entity_handle!(w_alt, "u_alt", :zone; zone_id = 1)
        hd = SimCore.register_entity_handle!(w_alt, "d_alt", :zone; zone_id = 2)
        SimCore.register_port_wire!(w_alt, hu, :out, hd, :flow_in)
        push!(w_alt.zone_states[1].queue, UInt64(55))
        w_alt.zone_states[1].queue_length = 1
        pulled_alt = SimDES._des_pull_slot_order!(w_alt, hd, :in_flow)
        @test isvalid(pulled_alt) && UInt64(pulled_alt.id) == UInt64(55)
        @test !isvalid(SimDES._des_pull_slot_order!(w_alt, hd, :in_flow))

        # :round_robin cycles across slots 1 -> 2 -> 3
        w_rr, fel_rr, cfg_rr, h4_rr = _setup_intake_world(:round_robin)
        pulled_rr = UInt64[]
        for _ in 1:4
            h_p = SimDES._des_pull_round_robin!(w_rr, h4_rr, :in_flow)
            push!(pulled_rr, UInt64(h_p.id))
        end
        @test pulled_rr == UInt64[101, 201, 301, 102]
        @test UInt64(SimDES._des_pull_round_robin!(w_rr, h4_rr, :in_flow).id) == UInt64(202)
        @test UInt64(SimDES._des_pull_round_robin!(w_rr, h4_rr, :in_flow).id) == UInt64(203)
        @test !isvalid(SimDES._des_pull_round_robin!(w_rr, h4_rr, :in_flow))
        w_rr_empty = SimWorld()
        @test !isvalid(SimDES._des_pull_round_robin!(w_rr_empty, h4_rr, :in_flow))

        # :longest_queue pulls from zone 2 first (len 3 -> 2), ties go in order
        w_lq, fel_lq, cfg_lq, _ = _setup_intake_world(:longest_queue)
        _trigger_release!(w_lq, fel_lq, cfg_lq, rng)
        @test haskey(w_lq.des_agents, UInt64(201)) && w_lq.des_agents[UInt64(201)].current_zone == 4
        @test w_lq.zone_states[2].queue == [UInt64(202), UInt64(203)]

        # :highest_fill pulls from zone 3 first (1.0 fill vs 0.50 and 0.30)
        w_hf, fel_hf, cfg_hf, h4_hf = _setup_intake_world(:highest_fill)
        _trigger_release!(w_hf, fel_hf, cfg_hf, rng)
        @test haskey(w_hf.des_agents, UInt64(301)) && w_hf.des_agents[UInt64(301)].current_zone == 4
        # Infinite/non-positive capacity treated as 1.0 fill
        w_hf.zone_states[2].capacity = 0
        next_hf = SimDES._des_pull_highest_fill!(w_hf, h4_hf, :in_flow)
        @test isvalid(next_hf) && UInt64(next_hf.id) == UInt64(201)

        # :custom and conveyor destination must NOT auto-pull
        w_cu, fel_cu, cfg_cu, _ = _setup_intake_world(:custom)
        _trigger_release!(w_cu, fel_cu, cfg_cu, rng)
        @test w_cu.zone_states[4].busy_servers == 0
        w_cv, fel_cv, cfg_cv, _ = _setup_intake_world(:slot_order; dst_is_conv = true)
        _trigger_release!(w_cv, fel_cv, cfg_cv, rng)
        @test w_cv.zone_states[4].busy_servers == 0
    end

    @testset "2. Loading/Unloading & dispatch_packed! Paths" begin
        world = SimWorld(seed = 202)
        c1 = ZoneConfig(id = 1, capacity = 10, num_servers = 1, service_dist = deterministic_service(1.5), routing = ExitSystem())
        c2 = ZoneConfig(id = 2, capacity = 10, num_servers = 1, service_dist = deterministic_service(2.0), routing = ExitSystem())
        configs = Dict(1 => c1, 2 => c2)
        build_world!(world, c1, c2)
        fel = FutureEventList()
        rng = MersenneTwister(2)
        pipe = SimCore.StatsPipeline()

        carrier = UInt64(9001)
        item1 = UInt64(11)
        item2 = UInt64(12)
        item3 = UInt64(13)

        # Put item1 and item2 in station 1 queue, give item1 kinematics to verify cleanup on LoadingComplete
        push!(world.zone_states[1].queue, item1)
        push!(world.zone_states[1].queue, item2)
        world.zone_states[1].queue_length = 2
        SimCore.add_des_agent!(world, item1, DESAgent(0.0, 1, 0, Inf))
        SimCore.add_des_agent!(world, item2, DESAgent(0.1, 1, 0, Inf))
        world.entity_kinematics[item1] = SimCore.EntityKinematics(1, 5.0, 1.0, 0.0)

        # LoadingStart via dispatch_packed! with explicit duration=0.5 and existing agent/queue removal
        pe_ls = PackedEvent(SimCore.EV_LOADING_START, 0x00, 0x0000, Int32(1), Int32(0), UInt32(0), item1, carrier, 1.0, 0.5)
        SimDES.dispatch_packed!(world, fel, configs, rng, pe_ls, 1.0; pipeline = pipe)
        @test world.active_loading[carrier] == (item1, 1, 1.0)
        @test world.zone_states[1].busy_servers == 1
        @test world.zone_states[1].queue == [item2]

        # Advance step: LoadingComplete runs at t=1.5, frees server and immediately starts queued item2
        node_lc = SimDES.safe_dequeue_node!(fel)
        @test node_lc !== nothing && node_lc.event.packed.kind == SimCore.EV_LOADING_COMPLETE
        SimDES.dispatch_packed!(world, fel, configs, rng, node_lc.event.packed, 1.5; pipeline = pipe)
        @test !haskey(world.active_loading, carrier)
        @test world.cargo_carrier[item1] == carrier
        @test item1 in world.carrier_cargo[carrier]
        @test !haskey(world.entity_kinematics, item1)
        @test world.stats.total_departures == 1
        # item2 should now have started ProcessComplete
        @test !isempty(fel)

        # LoadingStart with duration < 0 using zone_service_override, config fallback, and unknown station fallback
        world.zone_service_override[(1, item3)] = 0.75
        dispatch!(world, fel, configs, rng, LoadingStart(carrier, item3, 1, 2.0, -1.0), 2.0)
        dispatch!(world, fel, configs, rng, LoadingStart(UInt64(9002), UInt64(14), 2, 2.0, -1.0), 2.0)
        dispatch!(world, fel, configs, rng, LoadingStart(UInt64(9003), UInt64(15), 99, 2.0, -1.0), 2.0) # unknown station -> 0.0

        # UnloadingStart -> UnloadingComplete detaches cargo and arrives at station 2
        dispatch!(world, fel, configs, rng, UnloadingStart(carrier, item1, 2, 3.0, -1.0), 3.0)
        @test haskey(world.active_loading, carrier)
        pe_ulc = PackedEvent(SimCore.EV_UNLOADING_COMPLETE, 0x00, 0x0000, Int32(2), Int32(0), UInt32(0), item1, carrier, 5.0, 0.0)
        SimDES.dispatch_packed!(world, fel, configs, rng, pe_ulc, 5.0)
        @test !haskey(world.active_loading, carrier)
        @test !haskey(world.cargo_carrier, item1)
        @test !(item1 in world.carrier_cargo[carrier])

        # dispatch_packed! coverage for EV_TRANSFER_OUT, EV_NULL, EV_SCHEDULED_CHANGE, EV_CUSTOM_USER, and fallback SimEvent
        SimDES.dispatch_packed!(world, fel, configs, rng,
            PackedEvent(SimCore.EV_TRANSFER_OUT, 0x00, 0x0000, Int32(2), Int32(0), UInt32(0), UInt64(701), UInt64(0), 6.0, 0.0), 6.0)
        @test SimDES.dispatch_packed!(world, fel, configs, rng,
            PackedEvent(SimCore.EV_NULL, 0x00, 0x0000, Int32(0), Int32(0), UInt32(0), UInt64(0), UInt64(0), 6.0, 0.0), 6.0) === nothing
        # Test EV_SCHEDULED_CHANGE for Repair (1), DetectorTrip (2), OpenDoor (3), StartFan (4), and custom symbol fallback (5)
        for sid in UInt32(1):UInt32(4)
            pe_sc = PackedEvent(SimCore.EV_SCHEDULED_CHANGE, 0x00, 0x0000, Int32(1), Int32(0), sid, UInt64(0), UInt64(0), 6.0, 0.0)
            SimDES.dispatch_packed!(world, fel, configs, rng, pe_sc, 6.0)
        end
        pe_sc5 = PackedEvent(SimCore.EV_SCHEDULED_CHANGE, 0x00, 0x0000, Int32(1), Int32(0), UInt32(5), UInt64(0), UInt64(0), 6.0, 0.0)
        @test_throws MethodError SimDES.dispatch_packed!(world, fel, configs, rng, pe_sc5, 6.0)

        fel_dp = FutureEventList()
        seen_custom = Ref(false)
        cust_ev = CustomUserEvent(1, "z1", :my_pulse, 6.0, :ok, 0.0, () -> (seen_custom[] = true))
        schedule!(fel_dp, cust_ev, 6.0)
        node_cust = SimDES.safe_dequeue_node!(fel_dp)
        @test node_cust !== nothing
        SimDES.dispatch_packed!(world, fel_dp, configs, rng, node_cust.event.packed, 6.0)
        @test seen_custom[]

        # EV_CUSTOM_USER inline path (flags=0x00)
        pe_inline = PackedEvent(SimCore.EV_CUSTOM_USER, 0x00, 0x0000, Int32(1), Int32(0), UInt32(1), UInt64(0), UInt64(0), 6.5, 0.0)
        @test SimDES.dispatch_packed!(world, fel_dp, configs, rng, pe_inline, 6.5) === nothing

        # Arbitrary SimEvent subtype fallback packed via schedule!
        schedule!(fel_dp, ScheduledChange{:CustomFallback}(1, 6.6), 6.6)
        node_ext = SimDES.safe_dequeue_node!(fel_dp)
        @test node_ext !== nothing
        @test_throws MethodError SimDES.dispatch_packed!(world, fel_dp, configs, rng, node_ext.event.packed, 6.6)
        SimCore.release_packed_event!(node_ext.event.packed)
    end

    @testset "3. BMS Control Network & Detector Interlocks" begin
        # Legacy fallback (no ControlNetwork attached)
        w1 = SimWorld(seed = 301)
        c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 10, service_dist = deterministic_service(4.0), routing = ExitSystem())
        cfgs1 = Dict(1 => c1)
        build_world!(w1, c1)
        SimCore.set_zone_attribute!(w1, 1, "_unlatched_capacity", 3)
        SimCore.set_zone_attribute!(w1, 1, "_emergency_service_time", 1.25)
        fel1 = FutureEventList()
        rng1 = MersenneTwister(3)

        schedule!(fel1, ScheduledChange{:DetectorTrip}(1, 1.0), 1.0)
        sim_loop!(w1, fel1, cfgs1, SimClock(Inf), rng1; t_end = 2.0)
        @test w1.zone_states[1].num_servers == 3
        @test SimCore.get_zone_attribute(w1, 1, "_gate_unlatched", false) == true
        @test SimCore.get_zone_attribute(w1, 1, "_active_service_time", 0.0) ≈ 1.25
        @test cfgs1[1].service_dist(rng1) ≈ 1.25

        # ControlNetwork path with TimeDelayNode + ControlTick + ActuatorBindings (stop_fan, start_fan default, open_door w/ and w/o fel, latch_gate)
        w2 = SimWorld(seed = 302)
        c2 = ZoneConfig(id = 1, num_servers = 1, capacity = 10, service_dist = deterministic_service(1.0), routing = ExitSystem())
        cfgs2 = Dict(1 => c2)
        build_world!(w2, c2)
        SimCore.set_zone_attribute!(w2, 1, "_unlatched_capacity", 4)
        SimCore.set_zone_attribute!(w2, 1, "_latched_capacity", 1)

        dnode = SimCore.TimeDelayNode(:delay_fan, :smoke_det, 0.5)
        b1 = SimCore.ActuatorBinding(:smoke_det, :Fan_1, :start_fan; float_arg = 0.0)
        b2 = SimCore.ActuatorBinding(:delay_fan, :Door_1, :open_door; delay_sec = 0.0)
        net = SimCore.ControlNetwork([dnode], [b1, b2])
        w2.control_network = net
        SimCore.set_control_input!(net, :smoke_det, true, 1.0)

        fel2 = FutureEventList()
        schedule!(fel2, ScheduledChange{:DetectorTrip}(1, 1.0), 1.0)
        sim_loop!(w2, fel2, cfgs2, SimClock(Inf), rng1; t_end = 2.0)
        @test length(w2.fluid_commands) == 2
        @test w2.fluid_commands[1].op == SimCore.OP_SET_VENT_FLOW
        @test w2.fluid_commands[1].float_arg == -1.0 # default for start_fan when float_arg <= 0
        @test w2.fluid_commands[2].op == SimCore.OP_OPEN_VENT
        @test w2.zone_states[1].num_servers == 4

        # Direct enqueue_control_bindings! with fel === nothing (immediate unlatch & latch + stop_fan)
        enqueue_control_bindings!(w2, [
            SimCore.ActuatorBinding(:ctrl, :Fan_1, :stop_fan; float_arg = 5.0),
            SimCore.ActuatorBinding(:ctrl, :Gate_1, :unlatch_gate),
        ], 3.0; fel = nothing, zone_id = 1)
        @test w2.fluid_commands[end].float_arg == 0.0
        @test SimCore.get_zone_attribute(w2, 1, "_gate_unlatched", false) == true

        enqueue_control_bindings!(w2, [
            SimCore.ActuatorBinding(:ctrl, :Gate_1, :latch_gate),
        ], 4.0; fel = nothing, zone_id = 1)
        @test w2.zone_states[1].num_servers == 1
        @test SimCore.get_zone_attribute(w2, 1, "_gate_unlatched", true) == false
    end

    @testset "4. Queue Disciplines (LIFO, EDD, SPT, Custom) & Zone Helpers" begin
        rng = MersenneTwister(4)

        # Symbol parsing in ZoneConfig constructor
        for (sym, enum_v) in ((:fifo, FIFO), (:priority, PRIORITY_HOL), (:lifo, LIFO), (:edd, EDD), (:spt, SPT))
            zc = ZoneConfig(id = 1, queue_discipline = sym)
            @test zc.queue_discipline == enum_v
        end
        @test_throws ArgumentError ZoneConfig(id = 1, queue_discipline = :invalid_disc)

        # Fallback helpers when zone_id is absent from world.zone_states
        w_fb = SimWorld(seed = 401)
        cfg_fb = ZoneConfig(id = 7, service_dist = deterministic_service(2.0), conveyor_mode = :accumulating, conveyor_pitch = 0.6, conveyor_gap = 0.4)
        w_fb.zone_service_override[(7, UInt64(1))] = 3.0
        w_fb.zone_setup_time[(7, UInt64(1))] = 0.5
        @test SimDES._compute_service_duration!(w_fb, rng, 7, UInt64(1), cfg_fb) ≈ 3.5
        @test SimDES._compute_service_duration!(w_fb, rng, 7, UInt64(2), cfg_fb) ≈ 2.0
        @test SimDES._conveyor_spacing(w_fb, 7, cfg_fb) ≈ 1.0

        # Order verification for EDD, SPT, LIFO, and custom comparator
        function _run_order(disc, setup_attrs!)
            w = SimWorld(seed = 402)
            order = UInt64[]
            rt = DynamicPolicyRoute([99], (world, id, ag, cands) -> (push!(order, id); nothing))
            cfg = if disc isa Function
                ZoneConfig(id = 1, num_servers = 1, service_dist = deterministic_service(1.0),
                           routing = rt, custom_discipline = disc)
            else
                ZoneConfig(id = 1, num_servers = 1, service_dist = deterministic_service(1.0),
                           routing = rt, queue_discipline = disc)
            end
            cfgs = Dict(1 => cfg)
            build_world!(w, cfg)
            fel = FutureEventList()

            # Entity 1 arrives at t=0 (occupies server until t=1.0), entities 2, 3, 4 arrive while busy
            setup_attrs!(w)
            for (uid, t_arr, prio) in ((UInt64(1), 0.0, 0), (UInt64(2), 0.1, 1), (UInt64(3), 0.2, 5), (UInt64(4), 0.3, 1))
                schedule!(fel, EntityArrival(uid, 1, t_arr, prio, false), t_arr)
            end
            sim_loop!(w, fel, cfgs, SimClock(Inf), rng; t_end = 5.0)
            return order
        end

        ord_edd = _run_order(EDD, w -> begin
            SimCore.set_entity_attribute!(w, UInt64(2), "due_date", 10.0)
            SimCore.set_entity_attribute!(w, UInt64(3), "due_date", 2.0)
            SimCore.set_entity_attribute!(w, UInt64(4), "due_date", 10.0)
        end)
        @test ord_edd == UInt64[1, 3, 2, 4] # 3 first (due 2.0), then 2 vs 4 tie-break by arrival (0.1 < 0.3)

        ord_spt = _run_order(SPT, w -> begin
            SimCore.set_entity_attribute!(w, UInt64(2), "estimated_service", 4.0)
            SimCore.set_entity_attribute!(w, UInt64(3), "service_time", 1.5) # fallback key
            SimCore.set_entity_attribute!(w, UInt64(4), "estimated_service", 4.0)
        end)
        @test ord_spt == UInt64[1, 3, 2, 4]

        ord_lifo = _run_order(LIFO, _ -> nothing)
        @test ord_lifo == UInt64[1, 4, 3, 2]

        ord_prio = _run_order(PRIORITY_HOL, _ -> nothing)
        @test ord_prio[1:2] == UInt64[1, 3] # priority 5 preempts queue order over prio 1

        ord_custom = _run_order((ea, eb) -> ea.arrival_time > eb.arrival_time, _ -> nothing) # reverse arrival order
        @test ord_custom == UInt64[1, 4, 3, 2]

        # Direct _sort_queue_by_discipline! for PRIORITY_HOL (when mutated mid-run)
        w_ph = SimWorld(seed = 403)
        c_ph = ZoneConfig(id = 1, queue_discipline = PRIORITY_HOL, routing = ExitSystem())
        build_world!(w_ph, c_ph)
        zs_ph = w_ph.zone_states[1]
        for (uid, t_arr, p) in ((UInt64(10), 0.1, 1), (UInt64(11), 0.2, 1), (UInt64(12), 0.3, 5))
            push!(zs_ph.queue, uid)
            SimCore.add_des_agent!(w_ph, uid, DESAgent(t_arr, 1, p, Inf))
        end
        SimDES._sort_queue_by_discipline!(w_ph, zs_ph, c_ph)
        @test zs_ph.queue == UInt64[12, 10, 11]
    end

    @testset "5. Routing Policies, Wire Delays & TransferOut" begin
        w = SimWorld(seed = 501)
        c1 = ZoneConfig(id = 1, routing = ExitSystem())
        c2 = ZoneConfig(id = 2, routing = DynamicPolicyRoute([3], (world, id, ag, cands) -> 3))
        c3 = ZoneConfig(id = 3, routing = ExitSystem())
        configs = Dict(1 => c1, 2 => c2, 3 => c3)
        build_world!(w, c1, c2, c3)
        fel = FutureEventList()
        rng = MersenneTwister(5)

        ag = DESAgent(0.0, 1, 0, 0.0)
        # Empty candidate lists -> :exit
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(1), ag, ZoneConfig(id = 1, routing = ShortestQueueRoute(Int[])), 1.0) === :exit
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(2), ag, ZoneConfig(id = 1, routing = RoundRobinRoute(Int[])), 1.0) === :exit
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(3), ag, ZoneConfig(id = 1, routing = DynamicPolicyRoute(Int[], (x...)->1)), 1.0) === :exit
        # DynamicPolicyRoute returning nothing -> :exit
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(4), ag, ZoneConfig(id = 1, routing = DynamicPolicyRoute([2], (x...)->nothing)), 1.0) === :exit
        # DynamicPolicyRoute returning valid zone + multi-target wire_delays dict
        zs2 = w.zone_states[2]
        zs2.wire_delays[3] = 0.25
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(5), ag, c2, 1.0, 0.1, c2.routing, zs2) === :routed
        @test peek_time(fel) ≈ 1.25
        # Attribute-based wire delay & pending_arrivals fallback when src/dest absent from zone_states
        SimCore.set_zone_attribute!(w, 99, "_wire_delay_to_3", 0.5)
        SimDES._schedule_routed_arrival!(w, fel, UInt64(6), 98, 0, 2.0, 99, nothing)
        @test UInt64(6) in SimCore.get_zone_attribute(w, 98, "_pending_arrivals", Set{UInt64}())
        SimDES._schedule_routed_arrival!(w, fel, UInt64(7), 3, 0, 2.0, 99, nothing)
        # Route override (-1 -> exit, positive -> routed)
        w.entity_route_overrides[UInt64(8)] = -1
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(8), ag, c2, 3.0) === :exit
        w.entity_route_overrides[UInt64(9)] = 3
        @test SimDES._route_entity!(w, fel, configs, rng, UInt64(9), ag, c1, 3.0) === :routed
        # TransferOut to valid vs unknown dest
        @test dispatch!(w, fel, configs, rng, TransferOut(UInt64(10), 2, 4.0), 4.0) !== nothing
        @test dispatch!(w, fel, configs, rng, TransferOut(UInt64(11), 999, 4.0), 4.0) === nothing
    end

    @testset "6. Full apply_hook_commands! & Conveyor Pause/Resume Physics" begin
        world = SimWorld(seed = 601)
        c1 = ZoneConfig(id = 1, capacity = 20, num_servers = 2, service_dist = deterministic_service(2.0), routing = FixedRoute(2), downstream = [2])
        c2 = ZoneConfig(id = 2, capacity = 20, num_servers = 10, is_conveyor = true, conveyor_mode = :free_flow,
                        path_length = 10.0, nominal_speed = 2.0, conveyor_pitch = 1.0, routing = ExitSystem())
        c3 = ZoneConfig(id = 3, capacity = 20, num_servers = 10, is_conveyor = true, conveyor_mode = :accumulating,
                        path_length = 6.0, nominal_speed = 1.0, conveyor_pitch = 1.0, conveyor_gap = 0.2, routing = ExitSystem())
        configs = Dict(1 => c1, 2 => c2, 3 => c3)
        build_world!(world, c1, c2, c3)
        fel = FutureEventList()
        rng = MersenneTwister(6)

        # Register port handles to cover all 4 fluid target_sym lookup branches
        h_z1 = SimCore.register_entity_handle!(world, "ZoneOne", :zone; zone_id = 1)
        h_extra = SimCore.EntityHandle(Int32(88), UInt8(1))
        world.port_directory.handle_to_name[h_extra] = "Fan88"
        h_c = SimCore.EntityHandle(Int32(89), UInt8(3))
        world.port_directory.handle_to_name[h_c] = "Container89"

        # Seed queued entities + kinematics
        zs1 = world.zone_states[1]
        for (uid, prio, t_arr) in ((UInt64(10), 1, 0.1), (UInt64(11), 2, 0.2))
            push!(zs1.queue, uid)
            SimCore.add_des_agent!(world, uid, DESAgent(t_arr, 1, prio, Inf))
        end
        zs1.queue_length = 2

        # 6A. Priority & route overrides + OP_SET_SERVICE_TIME / OP_ADD_SETUP_TIME
        ctx = SimCore.HookContext(world, UInt64(10), 1, "ZoneOne", 1.0; fel = fel, configs = configs)
        ctx.priority_override = 9
        ctx.route_override = :exit
        apply_hook_commands!(world, fel, configs, rng, ctx)
        @test world.des_agents[UInt64(10)].priority == 9
        @test world.entity_route_overrides[UInt64(10)] == -1
        ctx.priority_override = nothing
        ctx.route_override = 2
        apply_hook_commands!(world, fel, configs, rng, ctx)
        @test world.entity_route_overrides[UInt64(10)] == 2

        # Put entity 20 on free-flow conveyor 2 at t=0.0 (nominal_speed=2.0, path_length=10.0 => done at t=5.0)
        e20 = UInt64(20)
        SimCore.add_des_agent!(world, e20, DESAgent(0.0, 2, 0, 0.0))
        ev_k20 = schedule!(fel, ProcessComplete(e20, 2, 5.0), 5.0)
        world.entity_kinematics[e20] = SimCore.EntityKinematics(2, 10.0, 2.0, 0.0; exit_event_id = ev_k20)
        world.zone_states[2].busy_servers = 1

        # Verify pause_zone! / resume_zone! physics (catches EntityKinematics.last_update_time fix!)
        push!(ctx.commands, SimCore.HookCommand(SimCore.OP_PAUSE_CONVEYOR; target_id = 2))
        ctx_pause = SimCore.HookContext(world, UInt64(0), 2, "Conv2", 2.0; fel = fel, configs = configs)
        push!(ctx_pause.commands, SimCore.HookCommand(SimCore.OP_PAUSE_CONVEYOR; target_id = 2))
        apply_hook_commands!(world, fel, configs, rng, ctx_pause)
        @test world.zone_states[2].is_paused == true
        @test world.entity_kinematics[e20].base_distance ≈ 4.0   # 2.0s * 2.0m/s
        @test world.entity_kinematics[e20].last_update_time ≈ 2.0
        @test world.entity_kinematics[e20].current_speed == 0.0

        # Resume at t=3.5 -> remaining 6.0m at 2.0m/s => rescheduled completion at t = 3.5 + 3.0 = 6.5
        ctx_res = SimCore.HookContext(world, UInt64(0), 2, "Conv2", 3.5; fel = fel, configs = configs)
        push!(ctx_res.commands, SimCore.HookCommand(SimCore.OP_RESUME_CONVEYOR; target_id = 2))
        apply_hook_commands!(world, fel, configs, rng, ctx_res)
        @test world.zone_states[2].is_paused == false
        @test world.entity_kinematics[e20].current_speed ≈ 2.0
        @test world.entity_kinematics[e20].last_update_time ≈ 3.5

        # OP_SET_SPEED (zone-wide and entity-level), OP_SET_DISTANCE, OP_STEP_DISTANCE, OP_SET_CONVEYOR_MODE
        ctx_mv = SimCore.HookContext(world, UInt64(0), 2, "Conv2", 4.0; fel = fel, configs = configs)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_SPEED; target_id = 2, int_arg = 1, float_arg = 1.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_SPEED; target_id = Int64(e20), int_arg = 0, float_arg = 2.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_DISTANCE; target_id = Int64(e20), float_arg = 10.0))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test world.entity_kinematics[e20].base_distance ≈ 10.0
        world.entity_kinematics[e20].exit_event_id = UInt64(0)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_STEP_DISTANCE; target_id = 2))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test world.entity_kinematics[e20].exit_event_id != UInt64(0)

        # Accumulating conveyor OP_SET_CONVEYOR_MODE / OP_SET_SPEED / OP_SET_DISTANCE
        e30 = UInt64(30)
        SimCore.add_des_agent!(world, e30, DESAgent(4.0, 3, 0, 4.0))
        world.zone_states[3].busy_servers = 1
        world.entity_kinematics[e30] = SimCore.EntityKinematics(3, 6.0, 1.0, 4.0)
        SimCore.set_zone_attribute!(world, 3, "_conveyor_mode", :accumulating)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_CONVEYOR_MODE; target_id = 3, sym_arg = :accumulating))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_SPEED; target_id = 3, int_arg = 1, float_arg = 1.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_DISTANCE; target_id = Int64(e30), float_arg = 2.0))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test world.entity_kinematics[e30].base_distance ≈ 2.0

        # OP_SET_SERVICE_TIME (with kinematics exit_event_id update), OP_START_SERVICE, OP_COMPLETE_SERVICE
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_SERVICE_TIME; target_id = Int64(e20), int_arg = 2))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_START_SERVICE; target_id = Int64(UInt64(11)), int_arg = 1, float_arg = 1.5))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_COMPLETE_SERVICE; target_id = Int64(UInt64(11)), int_arg = 1))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test !isempty(world.zone_states[1].in_service)

        # OP_SCHEDULE_EVENT, OP_CANCEL_EVENT, OP_CANCEL_ALL_EVENTS
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SCHEDULE_EVENT; target_id = 1, float_arg = 0.5, float_arg2 = 0.0, sym_arg = :u_ev, str_arg = "z1", any_arg = (:p, nothing)))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        eid_u = first(world.active_user_events[1])
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_CANCEL_EVENT; target_id = Int64(eid_u)))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_CANCEL_ALL_EVENTS; target_id = 1))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test isempty(world.active_user_events[1])

        # OP_HOLD_ENTITY (from in_service + kinematics), OP_RELEASE_ENTITY (with kinematics), OP_PREEMPT_SERVER, OP_SEIZE/RELEASE_CAPACITY
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_HOLD_ENTITY; target_id = Int64(e20), int_arg = 2))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test haskey(world.held_entities, e20)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_RELEASE_ENTITY; target_id = Int64(e20), int_arg = 0)) # resume in-place w/ kinematics
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test !haskey(world.held_entities, e20)

        # Hold + release to destination zone, hold + release in-place without kinematics
        e40 = UInt64(40)
        SimCore.add_des_agent!(world, e40, DESAgent(4.0, 1, 3, 4.0))
        cev40 = schedule!(fel, ProcessComplete(e40, 1, 9.0), 9.0)
        push!(zs1.in_service, (e40, 9.0, cev40))
        zs1.busy_servers += 1
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_PREEMPT_SERVER; target_id = 1))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test !isempty(zs1.preempted)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_RELEASE_CAPACITY; target_id = 1, int_arg = 1))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test isempty(zs1.preempted)

        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_HOLD_ENTITY; target_id = Int64(e40), int_arg = 0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_RELEASE_ENTITY; target_id = Int64(e40), int_arg = 2))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)
        @test world.des_agents[e40].current_zone == 2

        e41 = UInt64(41)
        SimCore.add_des_agent!(world, e41, DESAgent(4.0, 1, 0, 4.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_HOLD_ENTITY; target_id = Int64(e41), int_arg = 1))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_RELEASE_ENTITY; target_id = Int64(e41), int_arg = 0))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)

        # OP_FORWARD_ENTITY (from queue and server), OP_SPAWN_TO_PORT, OP_DESTROY_ENTITY, OP_FLUSH_QUEUE, OP_TRIGGER_FAILURE/REPAIR
        e50 = UInt64(50)
        SimCore.add_des_agent!(world, e50, DESAgent(4.0, 1, 0, Inf))
        push!(zs1.queue, e50); zs1.queue_length = length(zs1.queue)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_FORWARD_ENTITY; target_id = Int64(e50), int_arg = 2, float_arg = 0.1))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_FORWARD_ENTITY; target_id = Int64(UInt64(10)), int_arg = 0, float_arg = 0.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SPAWN_TO_PORT; target_id = Int64(UInt64(51)), int_arg = 2))
        push!(zs1.queue, UInt64(52)); zs1.queue_length = length(zs1.queue)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_DESTROY_ENTITY; target_id = Int64(UInt64(52)), int_arg = 1))
        push!(zs1.queue, UInt64(53), UInt64(54)); zs1.queue_length = length(zs1.queue)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_FLUSH_QUEUE; target_id = 1, int_arg = 2))
        push!(zs1.queue, UInt64(55)); zs1.queue_length = length(zs1.queue)
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_FLUSH_QUEUE; target_id = 1, int_arg = 0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_TRIGGER_FAILURE; target_id = 1, float_arg = 0.5))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_TRIGGER_REPAIR; target_id = 1))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_LOAD_ITEM; target_id = 901, int_arg = 50, float_arg = 0.2, float_arg2 = 1.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_UNLOAD_ITEM; target_id = 901, int_arg = 50, float_arg = 0.2, float_arg2 = 2.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_DIVERT_ITEM; target_id = 50, int_arg = 3))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_EXIT_SYSTEM; target_id = 50))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_ROUTE_TO_ZONE; target_id = 50, int_arg = 2))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_NONE))
        # Fluid, crowd, visual FX, and unsupported opcodes
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SET_FIRE_HRR; target_id = Int64(h_extra.id), float_arg = 500.0))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_OPEN_VENT; target_id = 1)) # zone_to_handle path
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_CLOSE_VENT; target_id = Int64(h_c.id))) # container handle h3
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_ACTIVATE_SUPPRESSION; target_id = 777)) # fallback entity_777
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_TRIGGER_EVACUATION; target_id = 1))
        push!(ctx_mv.commands, SimCore.HookCommand(SimCore.OP_SIGNAL_PULSE; target_id = 1, float_arg = 1.0))
        push!(ctx_mv.commands, SimCore.HookCommand(reinterpret(SimCore.HookOpCode, UInt8(255)); target_id = 1))
        apply_hook_commands!(world, fel, configs, rng, ctx_mv)

        @test !haskey(world.des_agents, UInt64(52))
        @test world.entity_route_overrides[UInt64(50)] == 2
        @test any(fc -> fc.target_sym === :Fan88, world.fluid_commands)
        @test any(fc -> fc.target_sym === :ZoneOne, world.fluid_commands)
        @test any(fc -> fc.target_sym === :Container89, world.fluid_commands)
        @test any(fc -> fc.target_sym === :entity_777, world.fluid_commands)
        @test any(cc -> cc.op == SimCore.OP_TRIGGER_EVACUATION, world.crowd_commands)
        @test any(vc -> vc.op == SimCore.OP_SIGNAL_PULSE, world.visual_fx_commands)
        @test !isempty(world.hook_errors)
    end

    @testset "7. FEL ZoneSeqTable & safe_dequeue_node!" begin
        tbl = SimDES.ZoneSeqTable()
        for k in 1:80
            tbl[k] = k * 10
            @test haskey(tbl, k)
            @test tbl[k] == UInt64(k * 10)
        end
        tbl[-3] = 42
        @test haskey(tbl, -3)
        @test tbl[-3] == UInt64(42)
        @test length(tbl) == 81

        fel = FutureEventList()
        id1 = schedule!(fel, EntityArrival(UInt64(1), 1, 1.0, 0, true), 1.0)
        id2 = schedule!(fel, CustomUserEvent(1, "z1", :ext, 2.0, "payload", 0.0, nothing), 2.0)
        id3 = schedule!(fel, EntityArrival(UInt64(2), 1, 3.0, 0, true), 3.0)
        cancel!(fel, id1)
        cancel!(fel, id2)
        n = SimDES.safe_dequeue_node!(fel)
        @test n !== nothing && n.t ≈ 3.0
        @test SimDES.safe_dequeue_node!(fel) === nothing
    end

    @testset "8. Multi-Threaded PDES Metadata Sync, Adaptive EWMA, StatsPipeline & Cycle Guard" begin
        # 8A. add_submodel_dependency! tightening existing edge
        g = SubModelDependencyGraph(3)
        e12 = add_submodel_dependency!(g, 1, 2, 1.0)
        e12_tight = add_submodel_dependency!(g, 1, 2, 0.25)
        @test e12 === e12_tight
        @test e12.min_delay_ps == SimCore.to_picoseconds(0.25)

        # 8B. Two-phase on_sender_side! / on_target_side! metadata migration
        ws = SimWorld(seed = 801, use_zone_rngs = true, use_partitioned_entity_ids = true)
        wt = SimWorld(seed = 801, use_zone_rngs = true, use_partitioned_entity_ids = true)
        c1 = ZoneConfig(id = 1, routing = FixedRoute(2))
        c2 = ZoneConfig(id = 2, routing = ExitSystem())
        build_world!(ws, c1, c2)
        build_world!(wt, c1, c2)
        uid = UInt64(77)
        ws.entry_times[uid] = 0.5
        ws.des_agents[uid] = DESAgent(0.5, 1, 2, Inf)
        SimCore.set_entity_attribute!(ws, uid, "tag", "vip")
        SimCore.set_entity_visual!(ws, uid, :color, "red")
        ws.entity_route_overrides[uid] = 2
        ws.entity_kinematics[uid] = SimCore.EntityKinematics(1, 5.0, 1.0, 0.0)
        push!(ws.zone_states[2].pending_arrivals, uid)

        ev = EntityArrival(uid, 2, 1.0, 2, false)
        key = EventKey(SimCore.to_picoseconds(1.0), Int32(0), Int32(1), UInt64(1))
        sync_ev = on_sender_side!(ws, 1, 2, key, ev, 1.0)
        @test !haskey(ws.entity_kinematics, uid)
        @test !(uid in ws.zone_states[2].pending_arrivals)

        fel_t = FutureEventList(deterministic_mode = true)
        on_target_side!(sync_ev, wt, fel_t)
        @test wt.entry_times[uid] ≈ 0.5
        @test SimCore.get_entity_attribute(wt, uid, "tag", "") == "vip"
        @test SimCore.get_entity_visuals(wt, uid)["color"] == "red"
        @test wt.entity_route_overrides[uid] == 2
        @test uid in wt.zone_states[2].pending_arrivals

        # Attribute-based _pending_arrivals fallback when dest zone absent from ZoneState table
        ws_fb = SimWorld(seed = 802)
        wt_fb = SimWorld(seed = 802)
        SimCore.set_zone_attribute!(ws_fb, 99, "_pending_arrivals", Set([uid]))
        sev_fb = on_sender_side!(ws_fb, 1, 2, key, EntityArrival(uid, 99, 1.0, 0, false), 1.0)
        on_target_side!(sev_fb, wt_fb, fel_t)
        @test uid in SimCore.get_zone_attribute(wt_fb, 99, "_pending_arrivals", Set{UInt64}())

        # 8C. Multi-SubModel PDES with adaptive EWMA (force_parallel=false), StatsPipeline, attributes & negative priority zone_stats
        w_p = SimWorld(seed = 803, use_zone_rngs = true, use_partitioned_entity_ids = true)
        z1 = ZoneConfig(id = 1, num_servers = 2, arrival = PoissonArrival(4.0), service_dist = exponential_service(6.0), routing = FixedRoute(2), downstream = [2])
        z2 = ZoneConfig(id = 2, num_servers = 2, service_dist = exponential_service(6.0), routing = ExitSystem())
        cfgs_p = Dict(1 => z1, 2 => z2)
        build_world!(w_p, z1, z2)
        set_wire_delay!(w_p, 1, 2, 0.2)

        # Pre-seed an entity with attributes, visuals, kinematics and a priority-1 arrival for neg zone_stats coverage
        seed_uid = new_entity_id!(w_p, 1)
        w_p.des_agents[seed_uid] = DESAgent(0.0, 1, 1, Inf)
        w_p.entry_times[seed_uid] = 0.0
        SimCore.set_entity_attribute!(w_p, seed_uid, "kind", "parcel")
        SimCore.set_entity_visual!(w_p, seed_uid, :glyph, "box")
        w_p.entity_kinematics[seed_uid] = SimCore.EntityKinematics(1, 3.0, 1.0, 0.0)
        fel_p = FutureEventList(deterministic_mode = true)
        schedule!(fel_p, EntityArrival(seed_uid, 1, 0.05, 1, false), 0.05)

        eng_p = ConservativePDESEngine(w_p, cfgs_p, [[1], [2]]; initial_fel = fel_p, force_parallel = false, min_window_events = 2)
        pipe_p = SimCore.StatsPipeline(warmup = SimCore.WARMUP_NONE)
        step_des_engine_until!(eng_p, w_p, cfgs_p, 30.0; pipeline = pipe_p)
        sync_submodel_worlds_to_master!(eng_p, w_p)
        @test w_p.stats.total_departures > 0
        @test pipe_p.sojourn.n > 0

        # 8D. Zero-promise feedback cycle guard (win_events == 0 fallback advances cleanly without deadlock)
        w_cyc = SimWorld(seed = 804, use_zone_rngs = true, use_partitioned_entity_ids = true)
        zc1 = ZoneConfig(id = 1, num_servers = 1, arrival = NoArrival(), service_dist = deterministic_service(0.2), routing = FixedRoute(2), downstream = [2])
        zc2 = ZoneConfig(id = 2, num_servers = 1, arrival = NoArrival(), service_dist = deterministic_service(0.2), routing = ExitSystem())
        cfgs_c = Dict(1 => zc1, 2 => zc2)
        build_world!(w_cyc, zc1, zc2)
        fel_c = FutureEventList(deterministic_mode = true)
        schedule!(fel_c, EntityArrival(new_entity_id!(w_cyc, 1), 1, 0.1, 0, true), 0.1)
        g_cyc = SubModelDependencyGraph(2)
        add_submodel_dependency!(g_cyc, 1, 2, 0.0)
        add_submodel_dependency!(g_cyc, 2, 1, 0.0)
        eng_c = ConservativePDESEngine(w_cyc, cfgs_c, [[1], [2]]; initial_fel = fel_c, dep_graph = g_cyc, force_parallel = true)
        step_des_engine_until!(eng_c, w_cyc, cfgs_c, 2.0)
        sync_submodel_worlds_to_master!(eng_c, w_cyc)
        @test w_cyc.stats.total_departures >= 1
    end

    @testset "9. Push-Routing Station Queue Never Stolen by Downstream Pull or Diverter" begin
        w_no_steal = SimWorld(seed = 909)
        c_srv = ZoneConfig(id = 1, capacity = 50, num_servers = 1,
                           arrival = PoissonArrival(0.8),
                           service_dist = deterministic_service(1.0),
                           routing = FixedRoute(2))
        c_div = ZoneConfig(id = 2, capacity = typemax(Int), num_servers = 10,
                           service_dist = deterministic_service(0.0),
                           routing = ExitSystem())
        cfgs_ns = Dict(1 => c_srv, 2 => c_div)
        build_world!(w_no_steal, c_srv, c_div)
        SimDES.register_diverter!(w_no_steal, DiverterConfig(zone_id = 2, out_ports = [("out_1", 0)]))
        h_s = SimCore.register_entity_handle!(w_no_steal, "srv1", :zone; zone_id = 1)
        h_d = SimCore.register_entity_handle!(w_no_steal, "div2", :zone; zone_id = 2)
        SimCore.register_port_wire!(w_no_steal, h_s, :out_flow, h_d, :in_flow)
        fel_ns = FutureEventList(deterministic_mode = true)
        schedule!(fel_ns, EntityArrival(new_entity_id!(w_no_steal, 1), 1, 0.01, 0, true), 0.01)
        eng_ns = SerialDESEngine(fel_ns)
        step_des_engine_until!(eng_ns, w_no_steal, cfgs_ns, 120.0)
        @test w_no_steal.zone_stats[1].total_departures > 50
        @test w_no_steal.zone_stats[1].total_departures == w_no_steal.zone_stats[2].total_departures
        @test !isvalid(SimDES._des_pull_slot_order!(w_no_steal, h_d, :in_flow))
    end

end
