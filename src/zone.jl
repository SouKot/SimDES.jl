"""
    zone.jl — ZoneConfig: static zone parameters + routing policies + NHPP schedule

`ZoneConfig` holds the *immutable* configuration of a simulation zone (DES logical process).
It is read-only during a simulation run; all mutable state lives in `SimWorld.zone_states`.

Design ref: §7.5–7.6 (Zone as LP agent), §7.12 (Routing), DES-M-01..07 validation specs
"""

# ── Service distribution wrapper ───────────────────────────────────────────────

"""
    ServiceDist

A callable service-time distribution. `rand(rng, dist)` returns one
service-time sample in simulated seconds.

Wraps any `Distributions.jl` `ContinuousUnivariateDistribution`.

# Common configurations
```julia
ServiceDist(Exponential(1/μ))    # M/M/1 — memoryless service, mean = 1/μ
ServiceDist(Dirac(d))            # M/D/1 — deterministic service time d
ServiceDist(Erlang(k, 1/(k*μ))) # M/Ek/1 — Erlang-k, mean ≈ 1/μ
```
"""
struct ServiceDist{D <: UnivariateDistribution}
    dist :: D
end

"""
    (sd::ServiceDist)(rng) -> Float64

Sample one service time from the distribution.
"""
(sd::ServiceDist)(rng::AbstractRNG) = rand(rng, sd.dist)

# Convenience constructors
ServiceDist(μ::Float64) = ServiceDist(Exponential(1.0/μ))

"""
    exponential_service(μ::Float64) -> ServiceDist

Create an exponential service-time distribution with service rate `μ` (mean `1 / μ`).
"""
exponential_service(μ::Float64) = ServiceDist(Exponential(1.0/μ))

"""
    deterministic_service(d::Float64) -> ServiceDist

Create a constant (deterministic) service-time distribution of fixed duration `d` seconds.
"""
deterministic_service(d::Float64) = ServiceDist(Dirac(d))

"""
    erlang_service(k::Int, μ::Float64) -> ServiceDist

Create an Erlang-`k` service-time distribution with overall service rate `μ` (mean `1 / μ`,
squared coefficient of variation `1 / k`).
"""
erlang_service(k::Int, μ::Float64) = ServiceDist(Erlang(k, 1.0/(k*μ)))

# ── Routing policies ───────────────────────────────────────────────────────────

"""
    RoutingPolicy

Abstract supertype for entity routing policies applied after service completion.

Subtype and dispatch enable zero-overhead routing without if/elseif chains.
"""
abstract type RoutingPolicy end

"""
    ExitSystem()

Default routing: entity exits the simulation system after service.
Statistics are recorded and the entity is removed from the world.
"""
struct ExitSystem <: RoutingPolicy end

"""
    BlockAtOutlet()

Dead-end physical blocking policy: finished entities remain held at the station outlet
or belt end-stop (`k.path_length` for conveyors, `zone.parked` for servers/queues)
rather than silently vanishing when no downstream sink or station is connected.
"""
struct BlockAtOutlet <: RoutingPolicy end

"""
    FixedRoute(to::Int)

Route entity to a fixed downstream zone after service.
Used for tandem queues and series networks (DES-M-01).

# Example
```julia
# Node 1 routes all departures to zone 2
cfg = ZoneConfig(id=1, ..., routing=FixedRoute(2))
```
"""
struct FixedRoute <: RoutingPolicy
    to :: Int
end

"""
    ProbRoute(choices)

Probabilistic routing: entity is routed to one of several downstream zones
(or exits the system) with given probabilities. Implements Jackson network
routing matrices (DES-M-02).

# Arguments
- `choices`: `Vector{Tuple{Union{Int,Nothing}, Float64}}` — each `(dest, prob)` pair.
  `dest = nothing` means the entity exits the system. Probabilities must sum ≤ 1.0;
  any remaining probability mass routes to exit.

# Example
```julia
# 30% → zone 2, 40% → zone 3, 30% exit
cfg = ZoneConfig(id=1, ...,
    routing = ProbRoute([(2, 0.30), (3, 0.40)]))
```
"""
struct ProbRoute <: RoutingPolicy
    choices :: Vector{Tuple{Union{Int,Nothing}, Float64}}
end

"""
    sample_destination(route::ProbRoute, rng) -> Union{Int, Nothing}

Sample a destination from a `ProbRoute`. Returns a zone ID or `nothing` (= exit).
"""
function sample_destination(route::ProbRoute, rng::AbstractRNG)
    u = rand(rng)
    cum = 0.0
    for (dest, prob) in route.choices
        cum += prob
        u < cum && return dest
    end
    return nothing   # residual probability → exit
end

"""
    ShortestQueueRoute(candidates::Vector{Int})

Join-Shortest-Queue (JSQ) routing policy: routes departing entity to the downstream
candidate zone with the lowest normalized load (`queue_length + busy_servers / num_servers`),
preferring non-full zones.
"""
struct ShortestQueueRoute <: RoutingPolicy
    candidates :: Vector{Int}
end

"""
    RoundRobinRoute(candidates::Vector{Int})

Round-robin routing policy cycling evenly across downstream candidate zones.
"""
mutable struct RoundRobinRoute <: RoutingPolicy
    candidates :: Vector{Int}
    cursor     :: Int
    RoundRobinRoute(candidates::Vector{Int}) = new(candidates, 0)
end

"""
    DynamicPolicyRoute(candidates::Vector{Int}, policy_fn)

State-dependent routing policy evaluated at departure time:
`policy_fn(world, entity_id, agent, candidates, rng, t) -> Union{Int, Nothing}`.
"""
struct DynamicPolicyRoute{F} <: RoutingPolicy
    candidates :: Vector{Int}
    policy_fn  :: F
end

"""
    LowestUtilizationRoute(candidates::Vector{Int})

Route each entity to the candidate zone with the lowest instantaneous server utilization
`busy_servers / max(1, num_servers)`, tie-broken by shortest total WIP (`queue_length + busy_servers`).
"""
struct LowestUtilizationRoute <: RoutingPolicy
    candidates :: Vector{Int}
end

"""
    MostFreeCapacityRoute(candidates::Vector{Int})

Route each entity to the candidate zone with the largest remaining finite buffer capacity
`capacity - (queue_length + busy_servers)`, tie-broken by lowest WIP.
"""
struct MostFreeCapacityRoute <: RoutingPolicy
    candidates :: Vector{Int}
end

"""
    SequencePatternRoute(candidates::Vector{Int}, pattern::Vector{Int})

Weighted deterministic cycle routing across `candidates`, emitting `pattern[i]` consecutive
entities to `candidates[i]` before advancing to the next candidate.
"""
mutable struct SequencePatternRoute <: RoutingPolicy
    candidates :: Vector{Int}
    pattern    :: Vector{Int}
    cursor     :: Int
    step_count :: Int
end
SequencePatternRoute(candidates::Vector{Int}, pattern::Vector{Int}) =
    SequencePatternRoute(candidates, pattern, 1, 0)

"""
    AttributeRuleSpec(attr, op, value, target_zone)

Declarative predicate matching an entity's attribute (`attr`) against `value` using
`op ∈ (:eq, :ne, :lt, :le, :gt, :ge, :in, :contains)` to direct to `target_zone`.
"""
struct AttributeRuleSpec
    attr        :: String
    op          :: Symbol
    value       :: Any
    target_zone :: Int
end

"""
    AttributeRuleRoute(rules::Vector{AttributeRuleSpec}, default_zone::Int=0)

Evaluate ordered declarative attribute rules on an entity and route to the first matching
rule's `target_zone`, falling back to `default_zone` when no rule matches.
"""
struct AttributeRuleRoute <: RoutingPolicy
    rules        :: Vector{AttributeRuleSpec}
    default_zone :: Int
end
AttributeRuleRoute(rules::Vector{AttributeRuleSpec}) = AttributeRuleRoute(rules, 0)

"""
    PriorityBandRoute(min_priorities::Vector{Int}, candidates::Vector{Int}, default_zone::Int=0)

Route entities whose integer priority satisfies `priority >= min_priorities[i]` to
`candidates[i]` (checked in order), falling back to `default_zone`.
"""
struct PriorityBandRoute <: RoutingPolicy
    min_priorities :: Vector{Int}
    candidates     :: Vector{Int}
    default_zone   :: Int
end

# ── Non-Homogeneous Poisson Process schedule ───────────────────────────────────

"""
    ArrivalRateSchedule(breakpoints, rates)

A piecewise-constant arrival rate schedule for Non-Homogeneous Poisson Process (NHPP)
simulation via the thinning algorithm (Lewis & Shedler 1979).

# Fields
- `breakpoints::Vector{Float64}`: time breakpoints of length `n+1`, defining `n` intervals.
  The first breakpoint is the schedule start time (usually 0.0), the last is the end.
- `rates::Vector{Float64}`: arrival rate λ for each interval; length must equal `n`.
- `λ_max::Float64`: `maximum(rates)` — used as the dominating Poisson process for thinning.

# Example (24-hour call centre pattern)
```julia
sched = ArrivalRateSchedule(
    [0.0, 6.0, 8.0, 12.0, 14.0, 18.0, 22.0, 24.0],  # breakpoints (hours)
    [0.5,  2.0,  5.0,  3.0,   5.0,   2.0,   0.5])     # rates per hour
)
```
"""
struct ArrivalRateSchedule
    breakpoints :: Vector{Float64}
    rates       :: Vector{Float64}
    λ_max       :: Float64

    function ArrivalRateSchedule(bp::Vector{Float64}, rates::Vector{Float64})
        length(bp) == length(rates) + 1 ||
            throw(ArgumentError("length(breakpoints) must equal length(rates)+1"))
        all(r >= 0.0 for r in rates) ||
            throw(ArgumentError("all rates must be non-negative"))
        new(bp, rates, maximum(rates; init=0.0))
    end
end

"""
    rate_at(sched, t) -> Float64

Return the piecewise-constant arrival rate at simulated time `t`.
Returns 0.0 if `t` is beyond the schedule end.
"""
function rate_at(sched::ArrivalRateSchedule, t::Float64)
    for i in 1:length(sched.rates)
        if t < sched.breakpoints[i+1]
            return sched.rates[i]
        end
    end
    return 0.0
end

"""
    next_nhpp_arrival(sched, t_now, rng) -> Float64

Sample the next NHPP arrival time after `t_now` using the thinning algorithm.
Returns `Inf` if the schedule has ended and no more arrivals will occur.

# Algorithm (Lewis & Shedler 1979)
1. Draw candidate inter-arrival time from dominating homogeneous Poisson(λ_max)
2. Accept with probability λ(t_candidate) / λ_max; reject and repeat if not accepted
"""
function next_nhpp_arrival(sched::ArrivalRateSchedule, t_now::Float64,
                            rng::AbstractRNG)::Float64
    sched.λ_max <= 0.0 && return Inf
    t = t_now
    max_t = sched.breakpoints[end]
    while true
        Δt = rand(rng, Exponential(1.0 / sched.λ_max))
        t += Δt
        t >= max_t && return Inf   # schedule exhausted
        λ_t = rate_at(sched, t)
        # Accept with probability λ(t)/λ_max (thinning)
        rand(rng) < λ_t / sched.λ_max && return t
    end
end

# ── ForkJoin configuration ─────────────────────────────────────────────────────

"""
    ForkJoinConfig(sub_zones, final_zone)

Configuration for a fork-join station (DES-M-07).

When an entity arrives at a fork zone, it spawns `length(sub_zones)` parallel
sub-entities, one at each sub-zone. The entity's sojourn completes when ALL
sub-tasks finish. Validated by Baccelli-Makowski bound:
  `E[join_time] ≥ max(E[S₁], E[S₂], ..., E[Sₙ])`

# Fields
- `sub_zones::Vector{Int}`: IDs of parallel service zones
- `final_zone::Int`: zone to route the entity after join (0 = exit)
"""
struct ForkJoinConfig
    sub_zones  :: Vector{Int}
    final_zone :: Int
end

# ── Arrival process abstraction ───────────────────────────────────────────────

"""
    ArrivalProcess

Abstract type for entity arrival processes at a zone.

| Subtype | Meaning |
|---------|--------|
| `NoArrival` | No external arrivals — pure sink or downstream-only node |
| `PoissonArrival(rate)` | Homogeneous Poisson process with constant rate λ |
| `NHPPArrival(schedule)` | Non-Homogeneous Poisson Process (thinning algorithm) |

# Backward compatibility
The `ZoneConfig` keyword constructor still accepts `arrival_rate::Float64` and
`arrival_schedule` kwargs and converts them automatically:
- `arrival_schedule=sched` → `NHPPArrival(sched)` (takes priority)
- `arrival_rate=λ > 0` → `PoissonArrival(λ)`
- neither → `NoArrival()`
"""
abstract type ArrivalProcess end

""" No external arrivals — zone is fed only by routed entities from upstream. """
struct NoArrival <: ArrivalProcess end

"""
    PoissonArrival(rate)

Homogeneous Poisson arrival process with constant rate λ [entities/time unit].
"""
struct PoissonArrival <: ArrivalProcess
    rate :: Float64
end

"""
    NHPPArrival(schedule)

Non-Homogeneous Poisson Process arrivals driven by an `ArrivalRateSchedule`.
Implemented via the thinning algorithm (Lewis & Shedler 1979).
"""
struct NHPPArrival <: ArrivalProcess
    schedule :: ArrivalRateSchedule
end

"""Construct an `ArrivalProcess` from legacy `arrival_rate`/`arrival_schedule` kwargs."""
function _arrival_from_kwargs(arrival_rate::Float64, arrival_schedule)
    arrival_schedule !== nothing && return NHPPArrival(arrival_schedule)   # NHPP takes priority
    arrival_rate > 0.0           && return PoissonArrival(arrival_rate)
    return NoArrival()
end

# ── Failure model abstraction ──────────────────────────────────────────────────

"""
    FailureModel

Abstract type for machine failure and repair models.

| Subtype | Meaning |
|---------|--------|
| `NoFailure` | Machine never fails (default) |
| `BernoulliFailure(α, β)` | Exponential TTF (rate α) + exponential repair (rate β); A = β/(α+β) |

# Backward compatibility
The `ZoneConfig` keyword constructor accepts `failure_rate` and `repair_rate` kwargs:
- `failure_rate=α > 0, repair_rate=β` → `BernoulliFailure(α, β)`
- `failure_rate=0.0` (default) → `NoFailure()`
"""
abstract type FailureModel end

""" Machine never fails. Default for all zones. """
struct NoFailure <: FailureModel end

"""
    BernoulliFailure(α, β)

Machine failure model:
- Time-to-failure ~ Exponential(1/α); mean time between failures = 1/α
- Repair time ~ Exponential(1/β); mean repair time = 1/β
- Steady-state availability A = β/(α+β)
"""
struct BernoulliFailure <: FailureModel
    α :: Float64   # failure rate  [failures per time unit]
    β :: Float64   # repair rate   [repairs per time unit]
end

"""
    FailureDistSpec(kind, p1[, p2=0.0, p3=0.0])

Concrete, allocation-free statistical distribution descriptor for TTF, TTR, and setups.
Supported kinds: `:constant`, `:exponential`, `:weibull`, `:lognormal`, `:gamma`,
`:triangular`, `:uniform`, `:normal`.
"""
struct FailureDistSpec
    kind :: Symbol
    p1   :: Float64
    p2   :: Float64
    p3   :: Float64
end
FailureDistSpec(kind::Symbol, p1::Real) = FailureDistSpec(kind, Float64(p1), 0.0, 0.0)
FailureDistSpec(kind::Symbol, p1::Real, p2::Real) = FailureDistSpec(kind, Float64(p1), Float64(p2), 0.0)
FailureDistSpec(kind::Symbol, p1::Real, p2::Real, p3::Real) = FailureDistSpec(kind, Float64(p1), Float64(p2), Float64(p3))

"""
    FailureProfile(name, clock_mode, ttf, ttr; interruption_policy=INTERRUPT_PREEMPT_RESUME, pause_off_shift=true)

Single failure mode attached to a station or resource pool (`clock_mode` ∈
`:operating_time`, `:calendar_time`, `:cycle_count`).
"""
struct FailureProfile
    name                :: Symbol
    clock_mode          :: Symbol
    ttf                 :: FailureDistSpec
    ttr                 :: FailureDistSpec
    interruption_policy :: InterruptionPolicy
    pause_off_shift     :: Bool
end

FailureProfile(; name::Symbol=:breakdown,
                 clock_mode::Symbol=:operating_time,
                 ttf::FailureDistSpec=FailureDistSpec(:exponential, 3600.0),
                 ttr::FailureDistSpec=FailureDistSpec(:exponential, 120.0),
                 interruption_policy::InterruptionPolicy=INTERRUPT_PREEMPT_RESUME,
                 pause_off_shift::Bool=true) =
    FailureProfile(name, clock_mode, ttf, ttr, interruption_policy, pause_off_shift)

"""
    GeneralizedFailureModel(profiles::Vector{FailureProfile}) <: FailureModel

Multi-mode stochastic reliability model supporting operating-time, calendar-time,
and cycle-count failure clocks across Exponential, Weibull, Lognormal, Gamma,
Triangular, Uniform, Normal, and Constant TTF/TTR distributions.
"""
struct GeneralizedFailureModel <: FailureModel
    profiles :: Vector{FailureProfile}
end

"""
    SetupPolicy(; attribute_key=:sku, matrix=Dict(), default_changeover=nothing,
                  first_part_setup=false, interruption_policy=INTERRUPT_PREEMPT_RESUME)

Sequence-dependent changeover matrix specification keyed on an entity attribute.
"""
struct SetupPolicy
    attribute_key       :: Symbol
    matrix              :: Dict{Tuple{Symbol, Symbol}, FailureDistSpec}
    default_changeover  :: Union{Nothing, FailureDistSpec}
    first_part_setup    :: Bool
    interruption_policy :: InterruptionPolicy
end

SetupPolicy(; attribute_key::Symbol=:sku,
              matrix::Dict{Tuple{Symbol, Symbol}, FailureDistSpec}=Dict{Tuple{Symbol, Symbol}, FailureDistSpec}(),
              default_changeover::Union{Nothing, FailureDistSpec}=nothing,
              first_part_setup::Bool=false,
              interruption_policy::InterruptionPolicy=INTERRUPT_PREEMPT_RESUME) =
    SetupPolicy(attribute_key, matrix, default_changeover, first_part_setup, interruption_policy)

"""Construct a `FailureModel` from legacy `failure_rate`/`repair_rate` kwargs."""
_failure_from_kwargs(failure_rate::Float64, repair_rate::Float64) =
    failure_rate > 0.0 ? BernoulliFailure(failure_rate, repair_rate) : NoFailure()

# ── Queue discipline enum ──────────────────────────────────────────────────────

"""
    QueueDiscipline

Type-safe enum selecting how entities wait in a zone's queue.
Zero runtime cost — the integer representation is optimised away by the compiler.

| Value | Meaning |
|-------|--------|
| `FIFO` | First-in-first-out (default) |
| `PRIORITY_HOL` | Non-preemptive Head-Of-Line priority (higher `priority` field served first) |

# Backward compatibility
The `ZoneConfig` keyword constructor also accepts Symbols `:fifo` and `:priority`
and converts them transparently, so existing code continues to work.
"""
@enum QueueDiscipline begin
    FIFO         = 1
    PRIORITY_HOL = 2
    LIFO         = 3
    EDD          = 4
    SPT          = 5
end

"""Convert a Symbol queue discipline name to the `QueueDiscipline` enum."""
function _discipline_from_symbol(s::Symbol)
    s === :fifo     && return FIFO
    s === :priority && return PRIORITY_HOL
    s === :lifo     && return LIFO
    s === :edd      && return EDD
    s === :spt      && return SPT
    throw(ArgumentError("queue_discipline :$s unknown; use :fifo, :priority, :lifo, :edd, or :spt (or QueueDiscipline enum)"))
end

# ── ZoneConfig ─────────────────────────────────────────────────────────────────

"""
    ZoneConfig

Immutable configuration for a simulation zone (queue + server station or conveyor).
Pass to `build_world!` before starting a simulation.
"""
struct ZoneConfig
    id                      :: Int
    num_servers             :: Int
    capacity                :: Int
    service_dist            :: ServiceDist
    arrival                 :: ArrivalProcess        # replaces arrival_rate + arrival_schedule
    lookahead               :: Float64
    downstream              :: Vector{Int}
    routing                 :: RoutingPolicy
    queue_discipline        :: QueueDiscipline
    failures                :: FailureModel          # replaces failure_rate + repair_rate
    fork_join               :: Union{Nothing, ForkJoinConfig}
    custom_discipline       :: Union{Nothing, Function}
    intake_mode             :: Symbol                # :slot_order, :round_robin, :longest_queue, :highest_fill, :custom
    conveyor_mode           :: Symbol                # :free_flow, :accumulating, :indexing
    conveyor_pitch          :: Float64
    conveyor_index_interval :: Float64
    process_mode            :: Symbol                # :standard, :custom
    path_length             :: Float64
    nominal_speed           :: Float64
    is_conveyor             :: Bool
    conveyor_gap            :: Float64               # clear gap between products [m] (accumulating/indexing)
    setup_policy            :: Union{Nothing, SetupPolicy}
    shift_schedule_name     :: Symbol
    output_entity_type      :: String
end

# Backward-compatible 11-argument positional constructor
ZoneConfig(id::Int, num_servers::Int, capacity::Int, service_dist::ServiceDist,
           arrival::ArrivalProcess, lookahead::Float64, downstream::Vector{Int},
           routing::RoutingPolicy, queue_discipline::QueueDiscipline,
           failures::FailureModel, fork_join::Union{Nothing, ForkJoinConfig}) =
    ZoneConfig(id, num_servers, capacity, service_dist, arrival, lookahead, downstream,
               routing, queue_discipline, failures, fork_join,
               nothing, :slot_order, :free_flow, 0.5, 1.0, :standard, 5.0, 1.5, false, 0.0,
               nothing, Symbol(""), "")

# Backward-compatible 21-argument positional constructor
ZoneConfig(id::Int, num_servers::Int, capacity::Int, service_dist::ServiceDist,
           arrival::ArrivalProcess, lookahead::Float64, downstream::Vector{Int},
           routing::RoutingPolicy, queue_discipline::QueueDiscipline,
           failures::FailureModel, fork_join::Union{Nothing, ForkJoinConfig},
           custom_discipline::Union{Nothing, Function}, intake_mode::Symbol, conveyor_mode::Symbol,
           conveyor_pitch::Float64, conveyor_index_interval::Float64, process_mode::Symbol,
           path_length::Float64, nominal_speed::Float64, is_conveyor::Bool, conveyor_gap::Float64) =
    ZoneConfig(id, num_servers, capacity, service_dist, arrival, lookahead, downstream,
               routing, queue_discipline, failures, fork_join,
               custom_discipline, intake_mode, conveyor_mode, conveyor_pitch, conveyor_index_interval,
               process_mode, path_length, nominal_speed, is_conveyor, conveyor_gap,
               nothing, Symbol(""), "")

# Backward-compatible 23-argument positional constructor
ZoneConfig(id::Int, num_servers::Int, capacity::Int, service_dist::ServiceDist,
           arrival::ArrivalProcess, lookahead::Float64, downstream::Vector{Int},
           routing::RoutingPolicy, queue_discipline::QueueDiscipline,
           failures::FailureModel, fork_join::Union{Nothing, ForkJoinConfig},
           custom_discipline::Union{Nothing, Function}, intake_mode::Symbol, conveyor_mode::Symbol,
           conveyor_pitch::Float64, conveyor_index_interval::Float64, process_mode::Symbol,
           path_length::Float64, nominal_speed::Float64, is_conveyor::Bool, conveyor_gap::Float64,
           setup_policy::Union{Nothing, SetupPolicy}, shift_schedule_name::Symbol) =
    ZoneConfig(id, num_servers, capacity, service_dist, arrival, lookahead, downstream,
               routing, queue_discipline, failures, fork_join,
               custom_discipline, intake_mode, conveyor_mode, conveyor_pitch, conveyor_index_interval,
               process_mode, path_length, nominal_speed, is_conveyor, conveyor_gap,
               setup_policy, shift_schedule_name, "")

function ZoneConfig(;
        id::Int,
        num_servers::Int  = 1,
        capacity::Int     = typemax(Int),
        # ── Legacy backward-compat kwargs (auto-converted to typed args) ──
        service_dist::ServiceDist = deterministic_service(1.0),
        arrival_rate::Float64  = 0.0,
        arrival_schedule       = nothing,
        failure_rate::Float64  = 0.0,
        repair_rate::Float64   = 1.0,
        # ── Preferred typed kwargs ─────────────────────────────────────────
        arrival::ArrivalProcess = _arrival_from_kwargs(arrival_rate, arrival_schedule),
        failures::FailureModel  = _failure_from_kwargs(failure_rate, repair_rate),
        # ── Common kwargs ─────────────────────────────────────────────────
        lookahead::Float64      = 0.0,
        downstream::Vector{Int} = Int[],
        routing::RoutingPolicy  = ExitSystem(),
        queue_discipline        = FIFO,      # accepts QueueDiscipline enum or Symbol
        fork_join               = nothing,
        custom_discipline       = nothing,
        intake_mode::Symbol     = :slot_order,
        conveyor_mode::Symbol   = :free_flow,
        conveyor_pitch::Real    = 0.5,
        conveyor_index_interval::Real = 1.0,
        process_mode::Symbol    = :standard,
        path_length::Real       = 5.0,
        nominal_speed::Real     = 1.5,
        is_conveyor::Bool       = false,
        conveyor_gap::Real      = 0.0,
        setup_policy::Union{Nothing, SetupPolicy} = nothing,
        shift_schedule_name::Union{Symbol, AbstractString} = Symbol(""),
        output_entity_type::AbstractString = "")

    num_servers > 0     || throw(ArgumentError("num_servers must be ≥ 1"))
    capacity > 0        || throw(ArgumentError("capacity must be ≥ 1"))
    arrival_rate >= 0.0 || throw(ArgumentError("arrival_rate must be ≥ 0"))
    failure_rate >= 0.0 || throw(ArgumentError("failure_rate must be ≥ 0"))
    repair_rate > 0.0   || throw(ArgumentError("repair_rate must be > 0"))
    conveyor_gap >= 0   || throw(ArgumentError("conveyor_gap must be ≥ 0"))

    disc = queue_discipline isa Symbol ?
               _discipline_from_symbol(queue_discipline) :
               queue_discipline

    ZoneConfig(id, num_servers, capacity, service_dist, arrival,
               lookahead, downstream, routing, disc, failures, fork_join,
               custom_discipline, intake_mode, conveyor_mode,
               Float64(conveyor_pitch), Float64(conveyor_index_interval),
               process_mode, Float64(path_length), Float64(nominal_speed), is_conveyor,
               Float64(conveyor_gap), setup_policy,
               shift_schedule_name isa Symbol ? shift_schedule_name : Symbol(strip(shift_schedule_name)),
               String(strip(output_entity_type)))
end

function _apply_entity_type_template!(world::SimWorld, ent_id::UInt64, type_id::AbstractString; reset_visuals::Bool=true)
    tid = strip(String(type_id))
    isempty(tid) && return nothing
    SimCore.set_entity_attribute!(world, ent_id, "entity_type", tid)
    SimCore.set_entity_attribute!(world, ent_id, "type", tid)
    tpl = get(world.entity_type_templates, Symbol(tid), nothing)
    tpl === nothing && return nothing
    if reset_visuals
        haskey(tpl, "mesh") && SimCore.set_entity_visual!(world, ent_id, "mesh_type", string(tpl["mesh"]))
        haskey(tpl, "color") && SimCore.set_entity_visual!(world, ent_id, "color", tpl["color"])
        haskey(tpl, "dimensions") && SimCore.set_entity_visual!(world, ent_id, "dimensions", tpl["dimensions"])
        haskey(tpl, "material_style") && SimCore.set_entity_visual!(world, ent_id, "material_style", string(tpl["material_style"]))
        if haskey(tpl, "custom_mesh_path")
            cm = strip(string(tpl["custom_mesh_path"]))
            SimCore.set_entity_visual!(world, ent_id, "custom_mesh_path", cm)
        end
    end
    d_attrs = get(tpl, "default_attrs", nothing)
    if d_attrs isa AbstractDict && !isempty(d_attrs)
        bag = SimCore.get_entity_attributes(world, ent_id; create=true)
        for (k, v) in d_attrs
            haskey(bag, k) || (bag[k] = v)
        end
    end
    return nothing
end

function _bind_zone_config!(world::SimWorld, zone::ZoneState, cfg::ZoneConfig)
    zone.cached_config = cfg
    zone.config_capacity = cfg.capacity
    zone.is_conveyor = cfg.is_conveyor
    zone.conveyor_mode = cfg.conveyor_mode
    zone.process_mode = cfg.process_mode
    zone.intake_mode = cfg.intake_mode
    zone.path_length = cfg.path_length
    zone.nominal_speed = cfg.nominal_speed
    zone.conveyor_pitch = cfg.conveyor_pitch
    zone.conveyor_gap = cfg.conveyor_gap
    zone.conveyor_index_interval = cfg.conveyor_index_interval
    world.has_conveyor_zones |= (zone.is_conveyor || zone.conveyor_mode !== :free_flow)

    d = cfg.service_dist.dist
    if d isa Exponential{Float64}
        zone.service_kind = 0x01
        zone.service_param1 = d.θ
    elseif d isa Dirac{Float64}
        zone.service_kind = 0x02
        zone.service_param1 = d.value
    elseif d isa Erlang{Float64}
        zone.service_kind = 0x03
        zone.service_param1 = d.θ
        zone.service_param2 = Int(d.α)
    else
        zone.service_kind = 0x00
    end

    arr = cfg.arrival
    if arr isa NoArrival
        zone.arrival_kind = 0x00
        zone.arrival_rate_inv = 0.0
    elseif arr isa PoissonArrival
        zone.arrival_kind = 0x01
        zone.arrival_rate_inv = 1.0 / arr.rate
    else
        zone.arrival_kind = 0x02
        zone.arrival_rate_inv = 0.0
    end

    rt = cfg.routing
    if rt isa ExitSystem
        zone.routing_kind = 0x00
        zone.fixed_route_to = 0
    elseif rt isa FixedRoute
        zone.routing_kind = 0x01
        zone.fixed_route_to = rt.to
    elseif rt isa BlockAtOutlet
        zone.routing_kind = 0x03
        zone.fixed_route_to = 0
    else
        zone.routing_kind = 0x02
        zone.fixed_route_to = 0
    end

    zone.is_simple_station = (
        !cfg.is_conveyor &&
        cfg.conveyor_mode === :free_flow &&
        cfg.process_mode === :standard &&
        cfg.fork_join === nothing &&
        cfg.failures isa NoFailure &&
        cfg.setup_policy === nothing &&
        cfg.shift_schedule_name === Symbol("") &&
        cfg.queue_discipline == FIFO &&
        cfg.custom_discipline === nothing &&
        isempty(cfg.output_entity_type) &&
        (zone.routing_kind == 0x00 || zone.routing_kind == 0x01)
    )

    if !isempty(world.zone_attributes)
        bag = get(world.zone_attributes, cfg.id, nothing)
        if bag !== nothing
            for (k, v) in bag
                SimCore._sync_zone_state_attr!(world, cfg.id, k, v)
            end
        end
    end
    return zone
end

@inline function _compute_zone_fast_ready(zone::ZoneState)::Bool
    return zone.is_simple_station &&
           !zone.is_conveyor &&
           zone.conveyor_mode === :free_flow &&
           zone.process_mode === :standard &&
           !zone.is_paused &&
           !zone.off_shift &&
           !zone.off_shift_pending &&
           zone.shift_capacity_scale == 1.0 &&
           zone.num_servers == zone.nominal_servers &&
           isempty(zone.in_setup) &&
           isempty(zone.parked) &&
           isempty(zone.waiting_resource) &&
           isempty(zone.preempted) &&
           isempty(zone.preempted_setup)
end

@inline function _world_is_simple(world::SimWorld)::Bool
    return isempty(world.extensions) &&
           !world.has_conveyor_zones &&
           isempty(world.entity_route_overrides) &&
           isempty(world.entity_attributes) &&
           isempty(world.zone_setup_time) &&
           isempty(world.zone_service_override) &&
           isempty(world.sub_entity_map) &&
           world.total_parked_count == 0 &&
           isempty(world.port_directory.wires) &&
           isempty(world.entity_kinematics)
end

@noinline function _refresh_all_fast_flags!(world::SimWorld)
    world._fast_loop_ready = _world_is_simple(world)
    for (_, zone) in world.zone_states
        zone.fast_ready = _compute_zone_fast_ready(zone)
    end
    return nothing
end

function _sync_world_configs!(world::SimWorld, configs::Dict{Int, ZoneConfig})
    for (zid, zone) in world.zone_states
        cfg = get(configs, zid, nothing)
        if cfg !== nothing && zone.cached_config !== cfg
            _bind_zone_config!(world, zone, cfg)
        end
        zone.fast_ready = _compute_zone_fast_ready(zone)
    end
    world._configs_synced_ref = configs
    world._fast_loop_ready = _world_is_simple(world)
    return nothing
end

"""
    build_world!(world, configs...) -> world

Register all zones defined by `ZoneConfig` into a `SimWorld`.
Sets up `ZoneState` for each zone with the correct capacity and server count,
populates dense zone vectors, and binds cached `ZoneConfig` fast-path metadata.
Also registers per-zone `SimStats` in `world.zone_stats` for multi-zone tracking.
"""
function build_world!(world::SimWorld, configs::ZoneConfig...)
    for cfg in configs
        add_zone!(world, cfg.id;
                  capacity    = cfg.capacity,
                  num_servers = cfg.num_servers)
        # Register per-zone stats for multi-zone scenarios (both Dict and dense vector)
        zs = SimStats()
        world.zone_stats[cfg.id] = zs
        if cfg.id > 0
            SimCore._ensure_zone_vec_capacity!(world, cfg.id)
            @inbounds world.zone_stats_vec[cfg.id] = zs
        end
        _bind_zone_config!(world, get_zone(world, cfg.id), cfg)
    end
    return world
end

