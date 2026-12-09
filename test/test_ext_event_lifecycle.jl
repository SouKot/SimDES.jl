using Test
using SimDES
using SimCore
using Random

@testset "External Event Arena Lifecycle in SimDES" begin
    baseline = SimCore.ext_event_live_count()

    @testset "sim_loop! >131,072 payload CustomUserEvents preserve far-future event & reclaim slots" begin
        world = SimWorld()
        fel = FutureEventList()
        cfg = ZoneConfig(id=1, num_servers=1)
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        rng = MersenneTwister(123)

        far_fired = Ref(false)
        far_payload = Ref{Any}(nothing)
        far_ev = CustomUserEvent(
            1, "long_horizon", :ShiftEnd, 50_000.0;
            payload = Dict("marker" => :shift_end_ok),
            callback = () -> begin
                far_fired[] = true
                far_payload[] = SimCore.current_ctx().event_payload
            end,
        )
        schedule!(fel, far_ev, 50_000.0)

        short_count = Ref(0)
        cb_short = () -> (short_count[] += 1)
        n_short = 140_000
        for i in 1:n_short
            # Spread events across t in [1.0, 14_000.0] well before far_ev at t=50_000.0
            t_i = 0.1 * i
            ev = CustomUserEvent(1, "sensor_$i", :Sample, t_i; payload=i, callback=cb_short)
            schedule!(fel, ev, t_i)
        end
        @test SimCore.ext_event_live_count() == baseline + n_short + 1

        try
            sim_loop!(world, fel, configs, SimClock(Inf), rng)
        finally
            empty!(fel)
        end
        @test short_count[] == n_short
        @test far_fired[] == true
        @test far_payload[] == Dict("marker" => :shift_end_ok)
        @test SimCore.ext_event_live_count() == baseline
    end

    @testset "step_sim!, cancel!, and empty!(fel) reclaim arena slots cleanly" begin
        world = SimWorld()
        fel = FutureEventList()
        cfg = ZoneConfig(id=1, num_servers=1)
        configs = Dict(1 => cfg)
        build_world!(world, cfg)
        rng = MersenneTwister(456)

        ev_step = CustomUserEvent(1, "step_el", :Inspect, 1.0; payload="payload_step")
        ev_cancel = CustomUserEvent(1, "cancel_el", :Drop, 2.0; payload="payload_cancel")
        ev_clear = CustomUserEvent(1, "clear_el", :Clear, 3.0; payload="payload_clear")

        schedule!(fel, ev_step, 1.0)
        cancel_id = schedule!(fel, ev_cancel, 2.0)
        schedule!(fel, ev_clear, 3.0)
        @test SimCore.ext_event_live_count() == baseline + 3

        info = step_sim!(world, fel, configs, rng)
        @test info !== nothing
        @test info.event === ev_step
        @test info.event.payload == "payload_step"
        @test SimCore.ext_event_live_count() == baseline + 2

        cancel!(fel, cancel_id)
        @test peek_time(fel) == 3.0
        @test SimCore.ext_event_live_count() == baseline + 1

        empty!(fel)
        @test SimCore.ext_event_live_count() == baseline
    end
end
