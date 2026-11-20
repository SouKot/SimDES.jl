using Test
using SimDES
const E = SimDES.ERS

# Phase 1A: SimDES.ERS bindings against the real libers-engine.so.
# Skipped when the ERS library is absent or HERMES_SKIP_ERS=1 (e.g. CI without a license).
# ERS writes its license store to ~/.LicenseSpring, so the process needs write access there.

struct ToteData
    serial    :: UInt64
    born_at   :: Float64
    weight_kg :: Float32
end

if get(ENV, "HERMES_SKIP_ERS", "0") == "1" || !E.ers_available()
    @info "Skipping SimDES.ERS tests (library not found or HERMES_SKIP_ERS=1)"
else
@testset "SimDES.ERS bindings (Phase 1A)" begin

    lic = E.initialize!(log_level = :warning, max_workers = 4)

    @testset "engine, version and license" begin
        @test E.is_loaded() && E.is_initialized()
        @test E.version() == v"0.8.1"
        @test lic.valid
        @test !isempty(lic.edition)
        @test lic.max_job_cores >= 1
        @test lic.max_components >= 1
        @info "ERS license" lic.edition lic.max_job_cores lic.max_components
    end

    @testset "worker budget from the planner (performance.maxworkercount)" begin
        @test E.requested_worker_count() == 4
        @test E.effective_worker_count() == min(4, lic.max_job_cores)
    end

    tote_cid = E.register_component!(ToteData)
    @test tote_cid > 0

    @testset "single simulator: Poisson source with Julia local events" begin
        mc = E.create_container(precision = 1_000_000, seed = 7)
        sim = E.add_simulator!(mc, "source")
        P = E.precision(mc)
        λ = 2.0                      # arrivals per second
        count = Threads.Atomic{Int}(0)

        arrive = Ref{UInt64}(0)
        arrive[] = E.register_handler!() do sm, arg
            Threads.atomic_add!(count, 1)
            dt = E.rand_negexp(sm, 1.0 / λ)
            E.schedule_local!(arrive[], arg + 1; delay = E.to_ticks(dt, P))
        end

        E.with_submodel(sim) do sm
            e = E.create_entity(sm, "Source")
            E.set_position!(sm, e, 1.0, 2.0, 0.5)
            @test E.get_position(sm, e) == (1.0f0, 2.0f0, 0.5f0)
            E.schedule_local!(arrive[], 0; delay = 0)
        end

        T = 3600.0
        E.update!(mc, E.to_ticks(T, P))
        @test E.from_ticks(E.current_time(mc), P) ≈ T
        n = count[]
        # Poisson count: mean λT = 7200, sd ≈ 85 → ±5 sd
        @test abs(n - λ * T) < 5 * sqrt(λ * T)
        @info "local-event source" arrivals = n expected = λ * T
        close(mc)
    end

    @testset "two simulators: entity move by sync event with promise" begin
        mc = E.create_container(precision = 1_000, seed = 11)
        P = E.precision(mc)
        src = E.add_simulator!(mc, "line")
        dst = E.add_simulator!(mc, "sink")
        E.add_dependency!(mc, src, dst)
        dst_id = E.simulator_id(dst)
        transit = E.to_ticks(5.0, P)
        E.with_submodel(sm -> E.set_promise!(dst_id, transit), src)

        received = Threads.Atomic{Int}(0)
        data_ok  = Threads.Atomic{Int}(0)
        last_serial = Threads.Atomic{Int}(0)

        # Sender side: detach the entity from the line submodel, return its in-flight id.
        on_send = E.register_handler!() do sm, ent, _
            E.send_entity!(sm, E.current_sync_target(), ent)
        end
        # Target side: materialize the entity in the sink and check its payload survived.
        on_recv = E.register_handler!() do sm, inflight, serial
            e = E.receive_entity!(sm, E.current_sync_sender(), inflight)
            d = E.get_component(sm, e, ToteData)
            if d !== nothing && d.serial == serial && d.weight_kg == 12.5f0
                Threads.atomic_add!(data_ok, 1)
            end
            Threads.atomic_max!(last_serial, Int(serial))
            Threads.atomic_add!(received, 1)
            E.destroy_entity!(sm, e)
        end
        generate = Ref{UInt64}(0)
        generate[] = E.register_handler!() do sm, serial
            e = E.create_entity(sm)
            now_s = E.from_ticks(E.simulator_time(E.Simulator(E.ERS_SubModel_GetSimulator(sm))), P)
            E.add_component!(sm, e, ToteData(serial, now_s, 12.5f0))
            E.schedule_sync!(dst_id, on_send, on_recv, e, serial; delay = transit)
            E.schedule_local!(generate[], serial + 1; delay = E.to_ticks(1.0, P))
        end
        E.with_submodel(sm -> E.schedule_local!(generate[], 1; delay = E.to_ticks(1.0, P)), src)

        # Step in 1 s frames, as the hybrid runtime would.
        for _ in 1:100
            E.update!(mc, E.to_ticks(1.0, P))
        end
        # Totes created at t = 1..100 s arrive at t + 5 s. ERS `update!(dt)` executes events
        # strictly before the frame end, so the arrival at exactly t = 100 s (tote 95) is
        # executed at the start of the next frame.
        @test received[] == 94
        @test last_serial[] == 94
        E.update!(mc, 1)                  # one tick past the boundary
        @test received[] == 95
        @test data_ok[] == received[]
        @test last_serial[] == 95
        @info "sync-event transfer" received = received[] payload_ok = data_ok[]
        close(mc)
    end

    @testset "handler errors surface in update!" begin
        mc = E.create_container(precision = 1_000)
        sim = E.add_simulator!(mc, "faulty")
        bad = E.register_handler!((sm, arg) -> error("boom from ERS handler"))
        E.with_submodel(sm -> E.schedule_local!(bad, 0; delay = 10), sim)
        @test_throws ErrorException E.update!(mc, 1_000)
        @test occursin("boom", something(E.last_callback_error(), ""))
        E.clear_callback_error!()
        close(mc)
    end

    @testset "TypeRegistry and TypeInfo reflection (Phase 1C)" begin
        struct ErsPhase1CReflectTest
            capacity      :: Int64
            belt_speed    :: Float32
            accumulating  :: Bool
        end
        ti = E.register_type_info!(
            ErsPhase1CReflectTest;
            name = "ers_phase1c_reflect_test",
            read_only_fields = Set([:capacity]),
        )
        @test ti != C_NULL
        info = E.reflect_type_info("ers_phase1c_reflect_test")
        @test info !== nothing
        @test info.name == "ers_phase1c_reflect_test"
        @test length(info.fields) == 3
        @test info.fields[1].name == "capacity"
        @test info.fields[1].read_only == true
        @test info.fields[2].name == "belt_speed"
        @test info.fields[2].read_only == false
        @test info.fields[3].name == "accumulating"
        @test E.reflect_type_info("nonexistent_ers_type_xyz") === nothing
    end
end
end
