# 07_bottlenecks_failures_changeovers_shifts.jl — 7-State Bottlenecks, Reliability, Changeovers & Shifts
#
# Demonstrates:
#   - `GeneralizedFailureModel` with `:operating_time` Weibull wear clock (pauses when starved/off-shift)
#   - Sequence-dependent `SetupPolicy` SKU changeover matrix (accrues strictly into `STATE_SETUP`)
#   - Cyclic `ShiftSchedule` with off-shift break and `INTERRUPT_PREEMPT_RESUME`
#   - Mutually-exclusive 7-state `state_percentages` and Roser `compute_bottleneck_scores`
#   - Opt-in `SimTrace` recording exact 7-state Gantt intervals & time-weighted queue averages

using SimCore
using SimDES
using Random

println("=== SimDES Example 7: 7-State Bottlenecks, Failures, Changeovers & Shifts ===")

world = SimWorld()
fel   = FutureEventList()

# 1. Define a repeating 60-minute shift cycle (50 min work + 10 min scheduled break)
wins = [
    ShiftWindow(0.0,    3000.0; capacity_scale = 1.0, kind = :work,  label = "Production"),
    ShiftWindow(3000.0, 3600.0; capacity_scale = 0.0, kind = :break, label = "Break"),
]
world.shift_schedules[:shift_60m] = ShiftSchedule(:shift_60m, 3600.0, wins;
                                                  interruption_policy = INTERRUPT_PREEMPT_RESUME)

# 2. Sequence-dependent SKU changeover matrix on CNC Mill (Zone 2)
setup_mat = Dict{Tuple{Symbol, Symbol}, FailureDistSpec}(
    (:A, :B) => FailureDistSpec(:constant, 45.0),
    (:B, :A) => FailureDistSpec(:constant, 30.0),
    (:*, :C) => FailureDistSpec(:constant, 60.0),
)
cnc_setup = SetupPolicy(; attribute_key = :sku, matrix = setup_mat, first_part_setup = false)

# 3. Operating-time Weibull spindle breakdown + Lognormal repair on CNC Mill
spindle_wear = FailureProfile(;
    name = :spindle_wear,
    clock_mode = :operating_time,
    ttf = FailureDistSpec(:weibull, 2.2, 1200.0, 0.0),
    ttr = FailureDistSpec(:lognormal, 180.0, 45.0),
    interruption_policy = INTERRUPT_PREEMPT_RESUME,
)

# 4. Build 3-stage line: Prep (1) -> CNC Mill (2, bottleneck) -> Inspection (3)
c1 = ZoneConfig(id = 1, num_servers = 1, capacity = 50,
                service_dist = deterministic_service(20.0),
                arrival = NoArrival(), routing = FixedRoute(2))
c2 = ZoneConfig(id = 2, num_servers = 1, capacity = 40,
                service_dist = erlang_service(3, 1.0 / 32.0),
                arrival = NoArrival(), routing = FixedRoute(3),
                failures = GeneralizedFailureModel([spindle_wear]),
                setup_policy = cnc_setup,
                shift_schedule_name = :shift_60m)
c3 = ZoneConfig(id = 3, num_servers = 1, capacity = 3,
                service_dist = deterministic_service(24.0),
                arrival = NoArrival(), routing = ExitSystem())
configs = Dict(1 => c1, 2 => c2, 3 => c3)
build_world!(world, c1, c2, c3)
world.stats.warmup_complete = true
for z in 1:3; world.zone_stats[z].warmup_complete = true; end

rng = MersenneTwister(2026)
init_shift_schedules!(world, fel, configs, 0.0; rng = rng)
init_failure_clocks!(world, fel, configs, rng, 0.0)

# Seed 180 mixed-SKU jobs arriving every ~45 seconds across a 3-hour horizon
skus = ("A", "A", "B", "B", "C")
for k in 1:180
    eid = new_entity_id!(world)
    set_entity_attribute!(world, eid, "sku", skus[mod1(k, length(skus))])
    t_arr = 45.0 * (k - 1)
    schedule!(fel, EntityArrival(eid, 1, t_arr), t_arr)
end

trace = SimTrace()
sim_loop!(world, fel, configs, SimClock(Inf), rng; t_end = 10_800.0, trace = trace)

# 5. Print 7-State SEMI E10 Breakdown & Roser Bottleneck Scores
names = Dict(1 => "Prep", 2 => "CNC Mill", 3 => "Inspection")
bn = compute_bottleneck_scores(world)
println("\nStation      | Work% | Setup% | Fail% | Blk% | Strv% | Off% | Bottleneck%")
println("-------------+-------+--------+-------+------+-------+------+------------")
for zid in 1:3
    sp = state_percentages(world.zone_stats[zid].residency)
    tot = sp.working_pct + sp.setup_pct + sp.failed_pct + sp.blocked_pct +
          sp.waiting_resource_pct + sp.starved_pct + sp.off_shift_pct + sp.paused_pct
    @assert isapprox(tot, 100.0; atol = 1e-6)
    println(rpad(names[zid], 12), " | ",
            lpad(round(sp.working_pct;   digits = 1), 5), " | ",
            lpad(round(sp.setup_pct;     digits = 1), 6), " | ",
            lpad(round(sp.failed_pct;    digits = 1), 5), " | ",
            lpad(round(sp.blocked_pct;   digits = 1), 4), " | ",
            lpad(round(sp.starved_pct;   digits = 1), 5), " | ",
            lpad(round(sp.off_shift_pct; digits = 1), 4), " | ",
            lpad(round(bn[zid];          digits = 1), 10), "%")
end

t_q, q_cnc = queue_series(trace, 2)
mean_q_cnc = time_weighted_mean(t_q, q_cnc; t_end = trace.t_end)
println("\nCNC Mill time-weighted mean queue Q(t) = ", round(mean_q_cnc; digits = 2), " parts")
println("Identified primary bottleneck: ", names[argmax(bn)], " (", round(maximum(values(bn)); digits = 1), "%)")

@assert argmax(bn) == 2
@assert world.zone_stats[2].residency.setup_time > 0.0
@assert world.zone_stats[2].residency.off_shift_time > 0.0
@assert world.zone_stats[2].residency.failed_time > 0.0
println("All 7-state bottleneck & reliability assertions passed.")
