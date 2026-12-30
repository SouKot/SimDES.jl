# [Analytical Queueing Theory Reference](@id Queueing-Theory)

## Verification Matrix

Every queueing model in `SimDES.jl` is audited continuously against closed-form analytical equations in `test/runtests.jl`:

| Model | Formula / Invariant | Analytical Reference | Runner |
| :--- | :--- | :--- | :--- |
| **$M/M/1$** | $L = \frac{\rho}{1-\rho}, \quad W = \frac{1}{\mu(1-\rho)}$ | Kleinrock (1975) Vol. 1 | `run_mm1!` |
| **$M/M/c$** | $W_q = \frac{C(c, a)}{c\mu - \lambda}, \quad a = \lambda/\mu$ | Erlang-C Formula | `run_mmc!` |
| **$M/M/1/K$** | $\pi_K = \frac{(1-\rho)\rho^K}{1-\rho^{K+1}}$ | Erlang-B Blocking | `run_mm1k!` |
| **$M/D/1$** | $W_q = \frac{\rho \cdot d}{2(1-\rho)}$ | Pollaczek–Khinchine ($c_s^2 = 0$) | `run_md1!` |
| **$M/G/1$** | $W_q = \frac{\lambda E[S^2]}{2(1-\rho)}$ | Pollaczek–Khinchine Formula | `run_mg1!` |
| **Jackson Network** | $\lambda_i = \gamma_i + \sum_j \lambda_j P_{ji}$ | Jackson's Theorem (1957) | `run_jackson!` |
| **Priority Queue** | $W_{q,1} = \frac{R}{1-\rho_1}, \quad W_{q,2} = \frac{R}{(1-\rho_1)(1-\rho_1-\rho_2)}$ | Cobham (1954) | `run_priority!` |
| **Machine Failures** | $A = \frac{\beta}{\alpha + \beta}$ | Markov Availability Model | `run_with_failures!` |
| **NHPP** | $E[N(T)] = \int_0^T \lambda(t)\,dt$ | Lewis–Shedler Thinning (1979) | `run_nhpp!` |
| **Fork–Join** | $E[W_{\text{join}}] \ge \max(E[S_1], \dots, E[S_k])$ | Baccelli–Makowski Bound (1989) | `run_forkjoin!` |

---

## Live Pollaczek–Khinchine & Erlang-C Audit

For general independent service times with mean $E[S] = 1/\mu$ and squared coefficient of variation $c_s^2 = \operatorname{Var}(S) / E[S]^2$:

$$W_q = \frac{\rho}{1 - \rho} \cdot \frac{1 + c_s^2}{2} \cdot E[S]$$

- **$M/M/1$** ($c_s^2 = 1$): $W_q = \frac{\rho}{\mu(1-\rho)}$
- **$M/G/1$ Erlang-$k$** ($c_s^2 = 1/k$): $W_q = \frac{\rho(k+1)}{2k\mu(1-\rho)}$
- **$M/D/1$** ($c_s^2 = 0$): $W_q = \frac{\rho}{2\mu(1-\rho)}$ (exact 50% wait reduction!)

```@example qt_live
using SimCore, SimDES, CairoMakie

λ, μ = 0.75, 1.0
ρ = λ / μ

rep_mm1 = replicate(8; seed_offset = 10) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 400)
    run_mm1!(λ, μ; n_arrivals = 3_500, seed = s, pipeline = p)
    sim_summary(p)
end

rep_mg1 = replicate(8; seed_offset = 20) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 400)
    run_mg1!(λ, μ, 2; n_arrivals = 3_500, seed = s, pipeline = p)
    sim_summary(p)
end

rep_md1 = replicate(8; seed_offset = 30) do s
    p = StatsPipeline(warmup = WARMUP_FIXED, warmup_n = 400)
    run_md1!(λ, 1.0 / μ; n_arrivals = 3_500, seed = s, pipeline = p)
    sim_summary(p)
end

println("Model         | Sim Wq (mean ± 95% CI) | Exact P-K Wq")
println("--------------+------------------------+-------------")
for (name, rep, wq_th) in [
    ("M/M/1 (c²=1)",   rep_mm1, ρ / (μ * (1 - ρ))),
    ("M/E2/1 (c²=½)",  rep_mg1, ρ * 1.5 / (2 * μ * (1 - ρ))),
    ("M/D/1 (c²=0)",   rep_md1, ρ / (2 * μ * (1 - ρ))),
]
    hw = rep.Wq.ci_hi - rep.Wq.mean
    println(rpad(name, 13), " | ", lpad(round(rep.Wq.mean; digits = 3), 8),
            " ± ", rpad(round(hw; digits = 3), 11), " | ", round(wq_th; digits = 3))
end

fig = plot_replications(
    rep_mm1;
    metrics = [:L, :Lq, :W, :Wq, :utilization],
    theory = Dict(:L => ρ / (1 - ρ), :Lq => ρ^2 / (1 - ρ),
                  :W => 1 / (μ * (1 - ρ)), :Wq => ρ / (μ * (1 - ρ)), :utilization => ρ),
    title = "M/M/1 (ρ = 0.75): 8 Replications vs. Exact Analytical Theory",
)
save("qt_replications.png", fig)
nothing # hide
```

![M/M/1 Replications vs Analytical Theory](qt_replications.png)

---

## Open Jackson Networks

In an open network of $M$ exponential stations with external Poisson arrival vector $\gamma$ and routing matrix $P$, effective arrival rates satisfy $\lambda = (I - P^\top)^{-1} \gamma$. Whenever $\rho_i = \lambda_i / \mu_i < 1$ for all $i$, Jackson's Theorem guarantees the joint steady-state distribution factors into independent $M/M/1$ marginals:

$$\pi(n_1, \dots, n_M) = \prod_{i=1}^M (1 - \rho_i)\rho_i^{n_i}$$

```@example qt_live
# Built-in 4-node open Jackson network:
# γ₁ = 1.0, γ₂ = 0.5; μ = [3.0, 2.0, 4.0, 2.5]; λ = [1.0, 0.8, 0.8, 0.4]
res = run_jackson!(; n_arrivals = 10_000, seed = 42)
println("Station | Theory ρ | Sim ρ  | Sim Wq | Sim W")
println("--------+----------+--------+--------+------")
for i in 1:4
    println("Node $i  | ", lpad(round(res.theory_utils[i]; digits = 3), 8), " | ",
            lpad(round(res.utils[i]; digits = 3), 6), " | ",
            lpad(round(res.Wqs[i]; digits = 3), 6), " | ",
            round(res.Ws[i]; digits = 3))
end
```

See also standalone scripts `examples/01_mm1_analytical_audit.jl`, `examples/02_jackson_open_network.jl`, and `examples/04_nhpp_call_center.jl`.
