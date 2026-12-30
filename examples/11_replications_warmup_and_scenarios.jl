# 11_replications_warmup_and_scenarios.jl — Multi-Seed Replications & Scenario Comparison
#
# Demonstrates:
#   - Running multi-threaded independent replications via `replicate_parallel`
#   - Exact 95% Student-t confidence intervals compared against analytical M/M/1 & M/M/2 theory
#   - Comparing 3 competing capacity designs side-by-side (`1 Slow Server`, `1 Fast Server`, `2 Servers`)

using SimCore
using SimDES

println("=== SimDES Example 11: Multi-Seed Replications & Scenario Comparison ===")

λ = 0.80   # arrival rate = 0.80 jobs/s
n_reps = 10

# Scenario A: Single baseline server (μ = 1.0 -> ρ = 0.80, exact W = 5.0 s)
rep_base = replicate_parallel(n_reps; seed_offset = 100) do seed
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 400)
    run_mm1!(λ, 1.0; n_arrivals = 4_000, seed = seed, pipeline = p)
    sim_summary(p)
end

# Scenario B: Upgrade to 1 faster server (μ = 1.25 -> ρ = 0.64, exact W = 2.222 s)
rep_fast = replicate_parallel(n_reps; seed_offset = 200) do seed
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 400)
    run_mm1!(λ, 1.25; n_arrivals = 4_000, seed = seed, pipeline = p)
    sim_summary(p)
end

# Scenario C: Add a second parallel baseline server (c = 2, μ = 1.0 -> ρ = 0.40, exact W = 1.190 s)
rep_2srv = replicate_parallel(n_reps; seed_offset = 300) do seed
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 400)
    run_mmc!(λ, 1.0, 2; n_arrivals = 4_000, seed = seed, pipeline = p)
    sim_summary(p)
end

println("\nScenario             | Mean W (95% CI)      | Theory W | Mean L (95% CI)      | Util")
println("---------------------+----------------------+----------+----------------------+-------")
for (lbl, rep, w_th) in [
    ("A: 1 Server (μ=1.0)",  rep_base, 1.0 / (1.0 - λ)),
    ("B: 1 Fast (μ=1.25)",   rep_fast, 1.0 / (1.25 - λ)),
    ("C: 2 Servers (μ=1.0)", rep_2srv, 1.0 / (1.0 * (1.0 - 0.4^2))),
]
    # Exact M/M/2 sojourn time: W = 1/μ + P_wait / (c*μ - λ) = 1 / (μ * (1 - ρ²)) for c = 2
    hw_w = rep.W.ci_hi - rep.W.mean
    hw_l = rep.L.ci_hi - rep.L.mean
    println(rpad(lbl, 20), " | ",
            lpad(round(rep.W.mean; digits = 3), 6), " ± ", rpad(round(hw_w; digits = 3), 10), " | ",
            lpad(round(w_th; digits = 3), 8), " | ",
            lpad(round(rep.L.mean; digits = 3), 6), " ± ", rpad(round(hw_l; digits = 3), 10), " | ",
            round(100 * rep.utilization.mean; digits = 1), "%")
end

# Verify strict ordering: 2 Servers < 1 Fast Server < 1 Baseline Server (non-overlapping 95% CIs!)
@assert rep_2srv.W.ci_hi < rep_fast.W.ci_lo
@assert rep_fast.W.ci_hi < rep_base.W.ci_lo
println("\nAll multi-seed replication & scenario separation assertions passed.")
