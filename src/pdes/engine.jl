"""
    engine.jl — Unified AbstractDESEngine, SerialDESEngine, & ConservativePDESEngine

Provides a swappable execution layer for `SimDES`:
- `SerialDESEngine`: Single-heap execution using `FlatBinaryMinHeap` + `EventKey`.
- `ConservativePDESEngine`: Shared-memory multi-threaded Conservative PDES engine
  combining Chandy–Misra–Bryant `SubModel` / `Promise` / two-phase `SyncEvent` semantics
  with cache-isolated worker partitions and an adaptive event-density gate.
"""

"""
    AbstractDESEngine

Abstract supertype for swappable discrete-event execution backends
([`SerialDESEngine`](@ref) and [`ConservativePDESEngine`](@ref)).
"""
abstract type AbstractDESEngine end

"""
    wants_detector_hazard_zones(engine::AbstractDESEngine) -> Bool

Return `true` when `engine` expects an external coupled coordinator to supply nearby
spatial hazard zone IDs on virtual detector trip (`on_detector_trip!`).
"""
wants_detector_hazard_zones(::AbstractDESEngine)::Bool = false

"""
    on_detector_trip!(engine::AbstractDESEngine, world::SimWorld, hazard_zids::Set{Int}, t::Float64)

Optional backend hook invoked when one or more virtual fire/smoke detectors trip at time `t`.
Default implementation is a no-op; external coupled engine backends may override it to bypass hazard-adjacent lanes.
"""
on_detector_trip!(::AbstractDESEngine, ::SimWorld, ::Set{Int}, ::Float64) = Dict{Int, RoutingPolicy}()

"""
    set_wire_delay!(world::SimWorld, from_zone::Int, to_zone::Int, delay_s::Real)

Configure a physical transport delay `delay_s` (in seconds) on the directed wire `from_zone -> to_zone`.
"""
function set_wire_delay!(world::SimWorld, from_zone::Int, to_zone::Int, delay_s::Real)
    delay = max(0.0, Float64(delay_s))
    SimCore.set_zone_attribute!(world, from_zone, "_wire_delay_to_$(to_zone)", delay)
    return delay
end

"""
    get_wire_delay(world::SimWorld, from_zone::Int, to_zone::Int) -> Float64

Retrieve the configured wire delay (in seconds) on `from_zone -> to_zone`, or `0.0` if none.
"""
@inline function get_wire_delay(world::SimWorld, from_zone::Int, to_zone::Int)::Float64
    z = get_zone_or_nothing(world, from_zone)
    if z !== nothing
        isempty(z.wire_delays) && return 0.0
        z.single_wire_to == to_zone && return z.single_wire_delay
        return max(0.0, get(z.wire_delays, to_zone, 0.0))
    end
    isempty(world.zone_attributes) && return 0.0
    return max(0.0, Float64(SimCore.get_zone_attribute(world, from_zone, "_wire_delay_to_$(to_zone)", 0.0)))
end

"""
    SerialDESEngine <: AbstractDESEngine

Single-threaded DES engine wrapping `FutureEventList` (`FlatBinaryMinHeap`).
When `deterministic_mode == true`, populates full 4-tuple `EventKey`s and enables
per-zone `Xoshiro` RNGs and partitioned entity IDs so execution is bit-for-bit
identical to `ConservativePDESEngine`.
"""
mutable struct SerialDESEngine <: AbstractDESEngine
    fel                :: FutureEventList
    deterministic_mode :: Bool
    total_events       :: Int64
end

function SerialDESEngine(fel::FutureEventList = FutureEventList(); deterministic_mode::Bool = false)
    if deterministic_mode
        fel.deterministic_mode = true
    end
    return SerialDESEngine(fel, deterministic_mode, Int64(0))
end

"""
    SubModelPartition

Cache-line isolated execution state for one `SubModel` (cluster of tightly-coupled DES zones).
Owns its own shard `local_world::SimWorld`, `fel::FutureEventList`, and incoming `inbox::LockFreeMPSCQueue`
so worker threads never contend on shared `Dict` or `SimStats` memory during parallel windows.
"""
mutable struct SubModelPartition
    submodel_id      :: Int
    zone_ids         :: Vector{Int}
    zone_set         :: Set{Int}
    local_world      :: SimWorld
    fel              :: FutureEventList
    inbox            :: LockFreeMPSCQueue
    rng              :: Xoshiro
    local_next_ps    :: Int64
    safe_horizon_ps  :: Int64
    events_in_window :: Int
    total_executed   :: Int64
    pos_stat_count   :: Int
    # 64-byte padding fields to prevent false sharing across CPU cores
    _pad1            :: Int64
    _pad2            :: Int64
    _pad3            :: Int64
    _pad4            :: Int64
end

function _build_submodel_world(master_world::SimWorld, zone_ids::Vector{Int})::SimWorld
    sm_world = SimWorld(
        seed = master_world.master_seed,
        use_zone_rngs = true,
        use_partitioned_entity_ids = master_world.use_partitioned_entity_ids,
    )
    sm_world.time = master_world.time
    sm_world._next_entity_id = master_world._next_entity_id
    sm_world._shared_entity_ids = true
    sm_world.stats.warmup_complete = master_world.stats.warmup_complete
    if haskey(master_world.zone_stats, 0)
        z0 = SimStats()
        z0.warmup_complete = master_world.zone_stats[0].warmup_complete
        sm_world.zone_stats[0] = z0
        sm_world.system_zone_stats = z0
    end

    zone_set = Set{Int}(zone_ids)
    for zid in zone_ids
        if zid > 0
            SimCore._ensure_zone_vec_capacity!(sm_world, zid)
        end
        mz = get_zone_or_nothing(master_world, zid)
        if mz !== nothing
            sm_world.zone_states[zid] = mz
            zid > 0 && (@inbounds sm_world.zone_states_vec[zid] = mz)
            sm_world.has_conveyor_zones |= (mz.is_conveyor || mz.conveyor_mode !== :free_flow)
            sm_world.total_parked_count += length(mz.parked)
        end
        mzs = get_zone_stats_fast(master_world, zid)
        if mzs !== nothing
            sm_world.zone_stats[zid] = mzs
            zid > 0 && (@inbounds sm_world.zone_stats_vec[zid] = mzs)
        end
        rng = get_zone_rng(master_world, zid)
        sm_world.zone_rngs[zid] = rng
        zid > 0 && (@inbounds sm_world.zone_rngs_vec[zid] = rng)
        ev_seq = zid > 0 && zid <= length(master_world.zone_event_seqs_vec) ?
                 (@inbounds master_world.zone_event_seqs_vec[zid]) :
                 get(master_world.zone_event_seqs, zid, UInt64(0))
        ent_seq = zid > 0 && zid <= length(master_world.zone_entity_seqs_vec) ?
                  (@inbounds master_world.zone_entity_seqs_vec[zid]) :
                  get(master_world.zone_entity_seqs, zid, UInt64(0))
        sm_world.zone_event_seqs[zid] = ev_seq
        sm_world.zone_entity_seqs[zid] = ent_seq
        if zid > 0
            @inbounds sm_world.zone_event_seqs_vec[zid] = ev_seq
            @inbounds sm_world.zone_entity_seqs_vec[zid] = ent_seq
        end
        if haskey(master_world.zone_attributes, zid)
            sm_world.zone_attributes[zid] = copy(master_world.zone_attributes[zid])
        end
    end

    # Copy read-only shift calendars and entity archetype templates
    if !isempty(master_world.shift_schedules)
        merge!(sm_world.shift_schedules, master_world.shift_schedules)
    end
    if !isempty(master_world.entity_type_templates)
        merge!(sm_world.entity_type_templates, master_world.entity_type_templates)
    end

    # Partition / bind zone-local AbstractWorldExtensions so every SubModel has full feature parity
    if !isempty(master_world.extensions)
        m_drt = SimCore.get_extension(master_world, DiverterRuntime)
        if m_drt !== nothing
            sm_drt = DiverterRuntime()
            for zid in zone_ids
                haskey(m_drt.zones, zid) && (sm_drt.zones[zid] = m_drt.zones[zid])
            end
            !isempty(sm_drt.zones) && (sm_world.extensions[DiverterRuntime] = sm_drt)
        end

        m_srt = SimCore.get_extension(master_world, SeparatorRuntime)
        if m_srt !== nothing
            sm_srt = SeparatorRuntime()
            for zid in zone_ids
                haskey(m_srt.zones, zid) && (sm_srt.zones[zid] = m_srt.zones[zid])
            end
            !isempty(sm_srt.zones) && (sm_world.extensions[SeparatorRuntime] = sm_srt)
        end

        m_crt = SimCore.get_extension(master_world, CombinerRuntime)
        if m_crt !== nothing
            sm_crt = CombinerRuntime()
            for zid in zone_ids
                haskey(m_crt.zones, zid) && (sm_crt.zones[zid] = m_crt.zones[zid])
            end
            !isempty(sm_crt.zones) && (sm_world.extensions[CombinerRuntime] = sm_crt)
        end

        m_frt = SimCore.get_extension(master_world, FailureRuntime)
        if m_frt !== nothing
            sm_frt = FailureRuntime()
            for zid in zone_ids
                haskey(m_frt.clocks, zid) && (sm_frt.clocks[zid] = m_frt.clocks[zid])
                haskey(m_frt.repairing_queue, zid) && (sm_frt.repairing_queue[zid] = m_frt.repairing_queue[zid])
                haskey(m_frt.deferred_failures, zid) && (sm_frt.deferred_failures[zid] = m_frt.deferred_failures[zid])
            end
            sm_world.extensions[FailureRuntime] = sm_frt
        end

        m_set = SimCore.get_extension(master_world, SetupRuntime)
        if m_set !== nothing
            sm_set = SetupRuntime()
            for ((zid, eid), fam) in m_set.pending_families
                (zid in zone_set) && (sm_set.pending_families[(zid, eid)] = fam)
            end
            !isempty(sm_set.pending_families) && (sm_world.extensions[SetupRuntime] = sm_set)
        end

        m_sre = SimCore.get_extension(master_world, StorageRackExtension)
        if m_sre !== nothing
            sm_sre = StorageRackExtension()
            for zid in zone_ids
                haskey(m_sre.racks_by_zone, zid) && (sm_sre.racks_by_zone[zid] = m_sre.racks_by_zone[zid])
            end
            !isempty(sm_sre.racks_by_zone) && (sm_world.extensions[StorageRackExtension] = sm_sre)
        end

        m_ste = SimCore.get_extension(master_world, ServiceTimeRuleExtension)
        if m_ste !== nothing && !isempty(m_ste.by_zone)
            has_any_rule = false
            max_z = 0
            for zid in zone_ids
                if zid > 0 && zid <= length(m_ste.by_zone) && m_ste.by_zone[zid] !== nothing
                    has_any_rule = true
                    zid > max_z && (max_z = zid)
                end
            end
            if has_any_rule
                sm_ste = ServiceTimeRuleExtension(
                    Vector{Union{Nothing, ZoneServiceRules}}(nothing, max_z),
                    copy(m_ste.str_to_sym),
                )
                for zid in zone_ids
                    if zid > 0 && zid <= length(m_ste.by_zone) && m_ste.by_zone[zid] !== nothing
                        sm_ste.by_zone[zid] = m_ste.by_zone[zid]
                    end
                end
                sm_world.extensions[ServiceTimeRuleExtension] = sm_ste
            end
        end

        m_rse = SimCore.get_extension(master_world, RoutingSequenceExtension)
        if m_rse !== nothing
            sm_rse = RoutingSequenceExtension(
                m_rse.sequences,
                m_rse.type_to_seq,
                Dict{UInt64, Tuple{Symbol, Int}}(),
                copy(m_rse.str_to_sym),
            )
            sm_world.extensions[RoutingSequenceExtension] = sm_rse
        end

        m_ese = SimCore.get_extension(master_world, EntityTypeExitStatsExtension)
        if m_ese !== nothing
            sm_ese = EntityTypeExitStatsExtension(
                Dict{Symbol, OnlineSojournBucket}(),
                Dict{Int, OnlineSojournBucket}(),
                copy(m_ese.sink_names),
                copy(m_ese.str_to_sym),
            )
            sm_world.extensions[EntityTypeExitStatsExtension] = sm_ese
        end

        # Attach island-local PathNetwork / ResourcePool / Transporter runtimes if owned by this SubModel
        m_pne = SimCore.get_extension(master_world, PathNetworkExtension)
        m_rpe = SimCore.get_extension(master_world, ResourcePoolExtension)
        m_tre = SimCore.get_extension(master_world, TransporterExtension)
        if m_rpe !== nothing
            touches_rp = any(zid -> haskey(m_rpe.station_requirements, zid), zone_ids)
            if touches_rp
                sm_world.extensions[ResourcePoolExtension] = m_rpe
                m_pne !== nothing && (sm_world.extensions[PathNetworkExtension] = m_pne)
            end
        end
        if m_tre !== nothing
            touches_tr = any(k -> (k[1] in zone_set) || (k[2] in zone_set), keys(m_tre.wire_transports)) ||
                         any(zid -> haskey(m_tre.station_docks, zid), zone_ids)
            if touches_tr
                sm_world.extensions[TransporterExtension] = m_tre
                m_pne !== nothing && (sm_world.extensions[PathNetworkExtension] = m_pne)
                m_rpe !== nothing && (sm_world.extensions[ResourcePoolExtension] = m_rpe)
            end
        end
    end

    m_rse_init = _get_routing_seq_ext(master_world)
    sm_rse_init = _get_routing_seq_ext(sm_world)
    for (uid, ag) in master_world.des_agents
        if ag.current_zone in zone_set
            sm_world.des_agents[uid] = ag
            if haskey(master_world.entry_times, uid)
                sm_world.entry_times[uid] = master_world.entry_times[uid]
            end
            if haskey(master_world.entity_attributes, uid)
                sm_world.entity_attributes[uid] = copy(master_world.entity_attributes[uid])
            end
            if haskey(master_world.entity_visuals, uid)
                sm_world.entity_visuals[uid] = copy(master_world.entity_visuals[uid])
            end
            if haskey(master_world.entity_kinematics, uid)
                sm_world.entity_kinematics[uid] = master_world.entity_kinematics[uid]
            end
            if m_rse_init !== nothing && sm_rse_init !== nothing && haskey(m_rse_init.entity_progress, uid)
                sm_rse_init.entity_progress[uid] = m_rse_init.entity_progress[uid]
            end
        end
    end

    return sm_world
end

"""
    ConservativePDESEngine <: AbstractDESEngine

Multi-SubModel Conservative Parallel DES engine with per-dependency promise horizons,
two-phase `CrossSubModelSyncEvent` handoffs, and adaptive EWMA event-density gating.
"""
mutable struct ConservativePDESEngine <: AbstractDESEngine
    submodels            :: Vector{SubModelPartition}
    zone_to_submodel     :: Dict{Int, Int}
    zone_to_submodel_vec :: Vector{Int}
    master_pos_stats     :: Int
    dep_graph            :: SubModelDependencyGraph
    n_workers            :: Int
    min_window_events    :: Int
    use_parallel_mode    :: Bool
    force_parallel       :: Bool
    ewma_events_per_win  :: Float64
    total_windows        :: Int64
    total_events         :: Int64
    parallel_windows     :: Int64
    serial_windows       :: Int64
    mode_switches        :: Int64
    active_workers_last  :: Int
    local_next_buf       :: Vector{Int64}
    active_sm_buf        :: Vector{Int}
    submodel_pipelines   :: Vector{StatsPipeline}
    submodel_sync_bufs   :: Vector{HybridSyncBuffers}
end

"""
    ConservativePDESEngine(
        world::SimWorld,
        configs::Dict{Int, ZoneConfig},
        submodel_zones::Vector{Vector{Int}};
        initial_fel::Union{Nothing, FutureEventList} = nothing,
        dep_graph::Union{Nothing, SubModelDependencyGraph} = nothing,
        n_workers::Int = Threads.nthreads(),
        min_window_events::Int = 32,
        force_parallel::Bool = false,
        seed::Integer = world.master_seed,
    ) -> ConservativePDESEngine

Construct a `ConservativePDESEngine` over `submodel_zones`.
Automatically enables per-zone `Xoshiro` RNGs and partitioned entity IDs on `world`,
routes any events from `initial_fel` into their owning `SubModelPartition`, and
infers `SubModelDependencyGraph` wire promises from `configs` and `world` if `dep_graph === nothing`.
"""
function ConservativePDESEngine(
    world::SimWorld,
    configs::Dict{Int, ZoneConfig},
    submodel_zones::Vector{Vector{Int}} = [sort!(collect(keys(configs)))];
    initial_fel::Union{Nothing, FutureEventList} = nothing,
    dep_graph::Union{Nothing, SubModelDependencyGraph} = nothing,
    n_workers::Int = Threads.nthreads(),
    min_window_events::Int = 32,
    force_parallel::Bool = false,
    seed::Integer = world.master_seed,
)
    K = length(submodel_zones)
    K >= 1 || throw(ArgumentError("submodel_zones must contain at least 1 SubModel"))

    if !world.use_zone_rngs || !world.use_partitioned_entity_ids
        enable_zone_rngs!(world; seed = seed, partitioned_entity_ids = true)
    end

    zone_to_sm = Dict{Int, Int}()
    max_zid = 0
    for (sm_id, zids) in enumerate(submodel_zones)
        for zid in zids
            zone_to_sm[zid] = sm_id
            zid > max_zid && (max_zid = zid)
        end
    end
    zone_to_sm_vec = zeros(Int, max_zid)
    for (zid, sm_id) in zone_to_sm
        zid > 0 && (@inbounds zone_to_sm_vec[zid] = sm_id)
    end

    # Build or validate SubModelDependencyGraph
    graph = if dep_graph !== nothing
        dep_graph
    else
        g = SubModelDependencyGraph(K)
        if K > 1
            for (zid, cfg) in configs
                src_sm = get(zone_to_sm, zid, 0)
                src_sm == 0 && continue
                raw_dests, _ = _routing_dests(cfg.routing)
                dests = Int[d for d in raw_dests]
                for d in cfg.downstream
                    d in dests || push!(dests, d)
                end
                sz_sep = _get_separator_state(world, zid)
                if sz_sep !== nothing
                    for d in sz_sep.config.out_targets
                        (d > 0 && !(d in dests)) && push!(dests, d)
                    end
                end
                dz_div = _get_diverter_state(world, zid)
                if dz_div !== nothing
                    for (_, d) in dz_div.config.out_ports
                        (d > 0 && !(d in dests)) && push!(dests, d)
                    end
                    ov = dz_div.config.overflow_zone_id
                    (ov > 0 && !(ov in dests)) && push!(dests, ov)
                end
                for dst_zid in dests
                    dst_sm = get(zone_to_sm, dst_zid, 0)
                    (dst_sm == 0 || dst_sm == src_sm) && continue
                    w_delay = get_wire_delay(world, zid, dst_zid)
                    if w_delay == 0.0 && haskey(configs, dst_zid)
                        w_delay = max(0.0, configs[dst_zid].lookahead)
                    end
                    add_submodel_dependency!(g, src_sm, dst_sm, w_delay)
                end
            end
            rse_dep = _get_routing_seq_ext(world)
            if rse_dep !== nothing
                for steps in values(rse_dep.sequences)
                    for i in 1:(length(steps) - 1)
                        u = steps[i].zone_id
                        v = steps[i + 1].zone_id
                        (u > 0 && v > 0 && haskey(configs, u)) || continue
                        ru = configs[u].routing
                        (ru isa SequenceTableRoute && isempty(ru.candidate_zones)) || continue
                        src_sm = get(zone_to_sm, u, 0)
                        dst_sm = get(zone_to_sm, v, 0)
                        (src_sm == 0 || dst_sm == 0 || src_sm == dst_sm) && continue
                        w_delay = get_wire_delay(world, u, v)
                        if w_delay == 0.0 && haskey(configs, v)
                            w_delay = max(0.0, configs[v].lookahead)
                        end
                        add_submodel_dependency!(g, src_sm, dst_sm, w_delay)
                    end
                end
            end
        end
        g
    end

    submodels = Vector{SubModelPartition}(undef, K)
    for sm_id in 1:K
        zids = submodel_zones[sm_id]
        zset = Set{Int}(zids)
        sm_world = K == 1 ? world : _build_submodel_world(world, zids)
        owned = K == 1 ? nothing : zset
        sm_fel = FutureEventList(deterministic_mode = true, owned_zones = owned)
        sm_rng = Xoshiro(hash(world.master_seed, UInt64(0x9E3779B97F4A7C15) ⊻ UInt64(sm_id)))
        pos_cnt = count(zk -> zk > 0, keys(sm_world.zone_stats))
        submodels[sm_id] = SubModelPartition(
            sm_id,
            zids,
            zset,
            sm_world,
            sm_fel,
            LockFreeMPSCQueue(),
            sm_rng,
            typemax(Int64),
            Int64(0),
            0,
            Int64(0),
            pos_cnt,
            0, 0, 0, 0,
        )
    end

    if K > 1 && world.time > 0.0
        _add_simstats!(submodels[1].local_world.stats, world.stats)
        if haskey(world.zone_stats, 0) && haskey(submodels[1].local_world.zone_stats, 0)
            _add_simstats!(submodels[1].local_world.zone_stats[0], world.zone_stats[0])
        end
        m_ese0 = SimCore.get_extension(world, EntityTypeExitStatsExtension)
        sm_ese0 = SimCore.get_extension(submodels[1].local_world, EntityTypeExitStatsExtension)
        if m_ese0 !== nothing && sm_ese0 !== nothing
            for (et, b) in m_ese0.by_entity_type
                _merge_bucket!(get!(sm_ese0.by_entity_type, et) do; OnlineSojournBucket(); end, b)
            end
            for (szid, b) in m_ese0.by_sink_zone
                _merge_bucket!(get!(sm_ese0.by_sink_zone, szid) do; OnlineSojournBucket(); end, b)
            end
        end
    end

    # Route any pre-scheduled initial events into their owning SubModel
    if initial_fel !== nothing
        m_rse_fel = _get_routing_seq_ext(world)
        if initial_fel.deterministic_mode && world.time > 0.0
            for sm in submodels
                for (zk, zv) in initial_fel.zone_seqs
                    sm.fel.zone_seqs[zk] = zv
                end
            end
        end
        # Sort initial nodes by their timestamp/id so per-zone sequence assignment is deterministic
        init_nodes = copy(initial_fel.queue.nodes)
        sort!(init_nodes, by = n -> n.key)
        for n in init_nodes
            n.event.id in initial_fel.cancelled && continue
            pe = n.event.packed
            tz = _event_target_zone(pe)
            sm_id = get(zone_to_sm, tz, 1)
            sm = submodels[sm_id]
            uid = _event_entity_id(pe)
            if uid > UInt64(0) && K > 1
                if haskey(world.entry_times, uid)
                    sm.local_world.entry_times[uid] = world.entry_times[uid]
                end
                if haskey(world.des_agents, uid)
                    sm.local_world.des_agents[uid] = world.des_agents[uid]
                end
                if haskey(world.entity_attributes, uid)
                    sm.local_world.entity_attributes[uid] = copy(world.entity_attributes[uid])
                end
                if haskey(world.entity_visuals, uid)
                    sm.local_world.entity_visuals[uid] = copy(world.entity_visuals[uid])
                end
                if m_rse_fel !== nothing && haskey(m_rse_fel.entity_progress, uid)
                    sm_rse_f = _get_routing_seq_ext(sm.local_world)
                    sm_rse_f !== nothing && (sm_rse_f.entity_progress[uid] = m_rse_fel.entity_progress[uid])
                end
            end
            if initial_fel.deterministic_mode && world.time > 0.0
                push_node!(sm.fel.queue, n.key, n.event, n.t)
            else
                sm.fel.active_origin_zone = Int32(tz)
                schedule_packed!(sm.fel, pe, n.t)
                sm.fel.active_origin_zone = Int32(0)
            end
        end
    end

    use_par = force_parallel || (n_workers > 1 && K > 1)
    init_workers = use_par ? min(max(1, n_workers), K) : 1
    master_pos = count(zk -> zk > 0, keys(world.zone_stats))
    return ConservativePDESEngine(
        submodels,
        zone_to_sm,
        zone_to_sm_vec,
        master_pos,
        graph,
        max(1, n_workers),
        max(1, min_window_events),
        use_par,
        force_parallel,
        Float64(min_window_events),
        Int64(0),
        Int64(0),
        Int64(0),
        Int64(0),
        Int64(0),
        init_workers,
        Vector{Int64}(undef, K),
        Vector{Int}(undef, K),
        [StatsPipeline(warmup = WARMUP_NONE) for _ in 1:K],
        HybridSyncBuffers[HybridSyncBuffers(1) for _ in 1:K],
    )
end

@inline function _reset_simstats!(s::SimStats, warmup_complete::Bool)
    s.total_events          = 0
    s.total_arrivals        = 0
    s.total_departures      = 0
    s.blocked_count         = 0
    s.wait_time_sum         = 0.0
    s.wait_time_samples     = 0
    s.sojourn_time_sum      = 0.0
    s.sojourn_time_samples  = 0
    s.queue_length_sum      = 0.0
    s.queue_length_samples  = 0
    s.elapsed_sim_time      = 0.0
    s.busy_time             = 0.0
    s.uptime                = 0.0
    s.warmup_complete       = warmup_complete
    s.recent_sample_cursor  = 0
    SimCore.reset_residency!(s.residency)
    return s
end

@inline function _add_simstats!(dst::SimStats, src::SimStats)
    dst.total_events          += src.total_events
    dst.total_arrivals        += src.total_arrivals
    dst.total_departures      += src.total_departures
    dst.blocked_count         += src.blocked_count
    dst.wait_time_sum         += src.wait_time_sum
    dst.wait_time_samples     += src.wait_time_samples
    dst.sojourn_time_sum      += src.sojourn_time_sum
    dst.sojourn_time_samples  += src.sojourn_time_samples
    dst.queue_length_sum      += src.queue_length_sum
    dst.queue_length_samples  += src.queue_length_samples
    dst.elapsed_sim_time      += src.elapsed_sim_time
    dst.busy_time             += src.busy_time
    dst.uptime                += src.uptime
    dst.residency.off_shift_time        += src.residency.off_shift_time
    dst.residency.failed_time           += src.residency.failed_time
    dst.residency.paused_time           += src.residency.paused_time
    dst.residency.blocked_time          += src.residency.blocked_time
    dst.residency.setup_time            += src.residency.setup_time
    dst.residency.working_time          += src.residency.working_time
    dst.residency.waiting_resource_time += src.residency.waiting_resource_time
    dst.residency.starved_time          += src.residency.starved_time
    dst.residency.elapsed_time          += src.residency.elapsed_time
    dst.residency.active_time           += src.residency.active_time
    dst.residency.bottleneck_time       += src.residency.bottleneck_time
    dst.residency.longest_active_streak = max(dst.residency.longest_active_streak, src.residency.longest_active_streak)
    dst.residency.max_queue_len         = max(dst.residency.max_queue_len, src.residency.max_queue_len)
    dst.residency.scrapped_count       += src.residency.scrapped_count
    return dst
end

"""
    sync_submodel_worlds_to_master!(engine::ConservativePDESEngine, master_world::SimWorld)

Idempotently synchronize per-SubModel shard states (`stats`, `zone_stats[0]`, active
`des_agents`, `entry_times`, `entity_attributes`, `entity_kinematics`) back to `master_world`.
"""
function sync_submodel_worlds_to_master!(engine::ConservativePDESEngine, master_world::SimWorld)
    length(engine.submodels) == 1 && return master_world

    _reset_simstats!(master_world.stats, master_world.stats.warmup_complete)
    has_z0 = haskey(master_world.zone_stats, 0)
    if has_z0
        _reset_simstats!(master_world.zone_stats[0], master_world.zone_stats[0].warmup_complete)
    end
    m_nonneg = engine.master_pos_stats + (has_z0 ? 1 : 0) + (master_world.prio0_zone_stats !== nothing ? 1 : 0)
    if length(master_world.zone_stats) > m_nonneg
        for (zk, zs) in master_world.zone_stats
            if zk < 0
                _reset_simstats!(zs, zs.warmup_complete)
            end
        end
    else
        p0 = master_world.prio0_zone_stats
        p0 !== nothing && _reset_simstats!(p0, p0.warmup_complete)
    end

    empty!(master_world.des_agents)
    empty!(master_world.entry_times)
    empty!(master_world.entity_attributes)
    empty!(master_world.entity_visuals)
    empty!(master_world.entity_kinematics)

    m_ese = isempty(master_world.extensions) ? nothing : SimCore.get_extension(master_world, EntityTypeExitStatsExtension)
    if m_ese !== nothing
        reset_exit_stats!(master_world)
    end
    m_rse = isempty(master_world.extensions) ? nothing : SimCore.get_extension(master_world, RoutingSequenceExtension)
    if m_rse !== nothing
        empty!(m_rse.entity_progress)
    end
    m_frt = isempty(master_world.extensions) ? nothing : SimCore.get_extension(master_world, FailureRuntime)
    m_set = isempty(master_world.extensions) ? nothing : SimCore.get_extension(master_world, SetupRuntime)
    if m_set !== nothing
        empty!(m_set.pending_families)
    end

    for sm in engine.submodels
        lw = sm.local_world
        _add_simstats!(master_world.stats, lw.stats)
        if has_z0 && haskey(lw.zone_stats, 0)
            _add_simstats!(master_world.zone_stats[0], lw.zone_stats[0])
        end
        sm_expected_nonneg = sm.pos_stat_count + (has_z0 && haskey(lw.zone_stats, 0) ? 1 : 0) +
                             (lw.prio0_zone_stats !== nothing ? 1 : 0)
        if length(lw.zone_stats) <= sm_expected_nonneg
            sp0 = lw.prio0_zone_stats
            if sp0 !== nothing
                mp0 = master_world.prio0_zone_stats
                if mp0 === nothing
                    mp0 = get!(master_world.zone_stats, -100) do
                        s = SimStats()
                        s.warmup_complete = sp0.warmup_complete
                        s
                    end
                    master_world.prio0_zone_stats = mp0
                end
                _add_simstats!(mp0, sp0)
            end
        else
            for (zk, zs) in lw.zone_stats
                if zk < 0
                    dst_zs = get!(master_world.zone_stats, zk) do
                        s = SimStats()
                        s.warmup_complete = zs.warmup_complete
                        s
                    end
                    zk == -100 && master_world.prio0_zone_stats === nothing && (master_world.prio0_zone_stats = dst_zs)
                    _add_simstats!(dst_zs, zs)
                end
            end
        end
        for (uid, ag) in lw.des_agents
            master_world.des_agents[uid] = ag
        end
        for (uid, et) in lw.entry_times
            master_world.entry_times[uid] = et
        end
        if !isempty(lw.entity_attributes)
            for (uid, attrs) in lw.entity_attributes
                master_world.entity_attributes[uid] = attrs
            end
        end
        if !isempty(lw.entity_visuals)
            for (uid, vis) in lw.entity_visuals
                master_world.entity_visuals[uid] = vis
            end
        end
        if !isempty(lw.entity_kinematics)
            for (uid, k) in lw.entity_kinematics
                master_world.entity_kinematics[uid] = k
            end
        end
        if !isempty(lw.extensions)
            if m_ese !== nothing
                sm_ese = SimCore.get_extension(lw, EntityTypeExitStatsExtension)
                if sm_ese !== nothing
                    for (et, b) in sm_ese.by_entity_type
                        _merge_bucket!(get!(m_ese.by_entity_type, et) do; OnlineSojournBucket(); end, b)
                    end
                    for (szid, b) in sm_ese.by_sink_zone
                        _merge_bucket!(get!(m_ese.by_sink_zone, szid) do; OnlineSojournBucket(); end, b)
                    end
                end
            end
            if m_rse !== nothing
                sm_rse = SimCore.get_extension(lw, RoutingSequenceExtension)
                if sm_rse !== nothing
                    for (uid, prog) in sm_rse.entity_progress
                        m_rse.entity_progress[uid] = prog
                    end
                end
            end
            sm_frt = SimCore.get_extension(lw, FailureRuntime)
            if sm_frt !== nothing
                if m_frt === nothing
                    m_frt = _get_failure_runtime(master_world)
                end
                for (zid, clks) in sm_frt.clocks
                    m_frt.clocks[zid] = clks
                end
                for (zid, rq) in sm_frt.repairing_queue
                    m_frt.repairing_queue[zid] = rq
                end
                for (zid, dq) in sm_frt.deferred_failures
                    m_frt.deferred_failures[zid] = dq
                end
            end
            sm_set = SimCore.get_extension(lw, SetupRuntime)
            if sm_set !== nothing && !isempty(sm_set.pending_families)
                if m_set === nothing
                    m_set = _get_setup_runtime(master_world)
                end
                for (k_pf, v_pf) in sm_set.pending_families
                    m_set.pending_families[k_pf] = v_pf
                end
            end
        end
        for zid in sm.zone_ids
            ent_seq = zid > 0 && zid <= length(lw.zone_entity_seqs_vec) ?
                      (@inbounds lw.zone_entity_seqs_vec[zid]) :
                      get(lw.zone_entity_seqs, zid, UInt64(0))
            master_world.zone_entity_seqs[zid] = ent_seq
            if zid > 0
                SimCore._ensure_zone_vec_capacity!(master_world, zid)
                @inbounds master_world.zone_entity_seqs_vec[zid] = ent_seq
            end
        end
    end

    return master_world
end

@inline function _flush_staged_outbox!(engine::ConservativePDESEngine, sm::SubModelPartition)::Int
    isempty(sm.fel.staged_outbox) && return 0
    z2sm = engine.zone_to_submodel_vec
    z2sm_len = length(z2sm)
    sent = 0
    for out_node in sm.fel.staged_outbox
        pe = out_node.event.packed
        tz = _event_target_zone(pe)
        target_sm = (tz > 0 && tz <= z2sm_len) ? (@inbounds z2sm[tz]) : get(engine.zone_to_submodel, tz, 0)
        if target_sm == 0 || target_sm == sm.submodel_id
            push_node!(sm.fel.queue, out_node.key, out_node.event, out_node.t)
            continue
        end

        if engine.dep_graph.strict_check
            for edge in @inbounds engine.dep_graph.outgoing[sm.submodel_id]
                if edge.target_sm == target_sm
                    if out_node.key.t_ps < edge.promised_ps[]
                        throw(AssertionError(
                            "PDES Promise Violation on SubModel $(sm.submodel_id) -> $target_sm (zone $tz): " *
                            "emitted event at t_ps=$(out_node.key.t_ps) ($(out_node.t)s) < promised_ps=$(edge.promised_ps[])"
                        ))
                    end
                    break
                end
            end
        end

        sync_ev = on_sender_side!(
            sm.local_world,
            sm.submodel_id,
            target_sm,
            out_node.key,
            pe,
            out_node.t,
        )
        push_sync_event!(engine.submodels[target_sm].inbox, sync_ev)
        sent += 1
    end
    empty!(sm.fel.staged_outbox)
    return sent
end

const _PDES_MAX_OUTBOX_PER_WINDOW = 512

@inline function _execute_submodel_window!(
    engine::ConservativePDESEngine,
    sm::SubModelPartition,
    configs::Dict{Int, ZoneConfig};
    pipeline::Union{Nothing, StatsPipeline} = nothing,
    sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
)
    sm.events_in_window = 0
    horizon_ps = sm.safe_horizon_ps
    has_outgoing = !isempty(@inbounds engine.dep_graph.outgoing[sm.submodel_id])
    outbox_sent = 0
    fel = sm.fel
    q = fel.queue
    cancelled = fel.cancelled
    lw = sm.local_world
    srng = sm.rng
    while true
        node = if Base.isempty(cancelled)
            Base.isempty(q) && break
            peek_node(q).key.t_ps <= horizon_ps || break
            pop_node!(q)
        else
            k = peek_key(fel)
            (k === nothing || k.t_ps > horizon_ps) && break
            n = safe_dequeue_node!(fel)
            n === nothing && break
            n
        end
        pe = node.event.packed
        t = node.t
        lw.time = t
        fel.active_origin_zone = default_event_zone(pe)
        _dispatch_packed_pos!(lw, fel, configs, srng, pe, t, pipeline, sync_bufs)
        SimCore.release_packed_event!(pe)
        fel.active_origin_zone = Int32(0)
        if !isempty(fel.staged_outbox)
            outbox_sent += _flush_staged_outbox!(engine, sm)
        end
        sm.events_in_window += 1
        if has_outgoing && outbox_sent >= _PDES_MAX_OUTBOX_PER_WINDOW
            break
        end
    end
    sm.total_executed += sm.events_in_window
    return nothing
end

"""
    step_des_engine_until!(
        engine::AbstractDESEngine,
        world::SimWorld,
        configs::Dict{Int, ZoneConfig},
        t_target::Float64;
        rng::AbstractRNG = default_rng(),
        pipeline::Union{Nothing, StatsPipeline} = nothing,
        sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
    ) -> Int64

Advance `engine` (`SerialDESEngine` or `ConservativePDESEngine`) up to `t_target`
(quantized to integer picoseconds `to_picoseconds(t_target)`), returning the number
of events executed during this step.
"""
function step_des_engine_until!(
    engine::SerialDESEngine,
    world::SimWorld,
    configs::Dict{Int, ZoneConfig},
    t_target::Float64;
    rng::AbstractRNG = default_rng(),
    pipeline::Union{Nothing, StatsPipeline} = nothing,
    sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
)::Int64
    ceiling_ps = to_picoseconds(t_target)
    n_exec = Int64(0)
    fel = engine.fel
    q = fel.queue
    cancelled = fel.cancelled
    det_mode = fel.deterministic_mode
    prev_cfg_ref = world._configs_synced_ref
    prev_fast = world._fast_loop_ready
    _sync_world_configs!(world, configs)
    try
        while true
            node = if Base.isempty(cancelled)
                Base.isempty(q) && break
                peek_node(q).key.t_ps <= ceiling_ps || break
                pop_node!(q)
            else
                k = peek_key(fel)
                (k === nothing || k.t_ps > ceiling_ps) && break
                n = safe_dequeue_node!(fel)
                n === nothing && break
                n
            end
            pe = node.event.packed
            t = node.t
            world.time = t
            if det_mode
                fel.active_origin_zone = default_event_zone(pe)
            end
            _dispatch_packed_pos!(world, fel, configs, rng, pe, t, pipeline, sync_bufs)
            SimCore.release_packed_event!(pe)
            if det_mode
                fel.active_origin_zone = Int32(0)
            end
            n_exec += 1
        end
    finally
        world._configs_synced_ref = prev_cfg_ref
        world._fast_loop_ready = prev_fast
    end
    world.time = t_target
    engine.total_events += n_exec
    return n_exec
end

@inline _pdes_cpu_pause() = ccall(:jl_cpu_pause, Cvoid, ())

"""
    PDESWorkerSlot

Per-worker synchronization slot in `PersistentPDESWorkerPool`, cache-line padded to
avoid false sharing between worker threads on `cmd_gen` / `done_gen` / `is_parked`.
"""
mutable struct PDESWorkerSlot
    worker_id   :: Int
    thread_id   :: Int
    cmd_gen     :: Threads.Atomic{Int64}
    done_gen    :: Threads.Atomic{Int64}
    is_parked   :: Threads.Atomic{Int64}
    windows_run :: Int64
    wake_event  :: Threads.Event
    task        :: Union{Nothing, Task}
    last_error  :: Any
    _pad1       :: Int64
    _pad2       :: Int64
    _pad3       :: Int64
    _pad4       :: Int64
    _pad5       :: Int64
    _pad6       :: Int64
end

"""
    PersistentPDESWorkerPool

Long-lived worker pool pinned to threads `2..Threads.nthreads()` using per-slot
atomic generation barriers (`cmd_gen` / `done_gen`) so `ConservativePDESEngine`
parallel windows dispatch with zero per-window heap allocations and sub-microsecond
synchronization. Workers automatically park on `Threads.Event` after a short idle
spin (`2048` iterations) when outside `step_des_engine_until!` so idle CPU is 0%.
"""
mutable struct PersistentPDESWorkerPool
    slots            :: Vector{PDESWorkerSlot}
    next_task_idx    :: Threads.Atomic{Int64}
    step_state       :: Threads.Atomic{Int64}   # 0 = idle/park, 1 = active_step, 2 = shutdown
    parked_workers   :: Threads.Atomic{Int64}
    n_active_sm      :: Int
    eff_workers      :: Int
    active_workers   :: Int
    active_engine        :: Union{Nothing, ConservativePDESEngine}
    active_configs       :: Union{Nothing, Dict{Int, ZoneConfig}}
    active_use_pipeline  :: Bool
    active_use_sync_bufs :: Bool
    lock                 :: Threads.SpinLock
end

const _GLOBAL_PDES_WORKER_POOL = PersistentPDESWorkerPool(
    PDESWorkerSlot[],
    Threads.Atomic{Int64}(0),
    Threads.Atomic{Int64}(0),
    Threads.Atomic{Int64}(0),
    0,
    1,
    0,
    nothing,
    nothing,
    false,
    false,
    Threads.SpinLock(),
)

"""
    get_pdes_worker_pool() -> PersistentPDESWorkerPool

Return the global persistent atomic spin-barrier worker pool used by `ConservativePDESEngine`.
"""
@inline get_pdes_worker_pool()::PersistentPDESWorkerPool = _GLOBAL_PDES_WORKER_POOL

@inline function _wake_pdes_pool!(pool::PersistentPDESWorkerPool, n_helpers::Int)
    if pool.parked_workers[] > Int64(0)
        slots = pool.slots
        lim = min(n_helpers, length(slots))
        @inbounds for i in 1:lim
            s = slots[i]
            s.is_parked[] != Int64(0) && notify(s.wake_event)
        end
    end
    return nothing
end

@inline function _run_pdes_worker_share!(
    pool::PersistentPDESWorkerPool,
    engine::ConservativePDESEngine,
    configs::Dict{Int, ZoneConfig},
    use_pipeline::Bool,
    use_sync_bufs::Bool,
    w_idx::Int,
    eff_workers::Int,
    n_active::Int,
)
    if w_idx <= n_active
        sm_idx = @inbounds engine.active_sm_buf[w_idx]
        part = @inbounds engine.submodels[sm_idx]
        sm_pipe = use_pipeline ? (@inbounds engine.submodel_pipelines[sm_idx]) : nothing
        sm_sync = use_sync_bufs ? (@inbounds engine.submodel_sync_bufs[sm_idx]) : nothing
        _execute_submodel_window!(engine, part, configs; pipeline = sm_pipe, sync_bufs = sm_sync)
    end
    if n_active > eff_workers
        while true
            a_idx = Int(Threads.atomic_add!(pool.next_task_idx, Int64(1)))
            a_idx > n_active && break
            sm_idx2 = @inbounds engine.active_sm_buf[a_idx]
            part2 = @inbounds engine.submodels[sm_idx2]
            sm_pipe2 = use_pipeline ? (@inbounds engine.submodel_pipelines[sm_idx2]) : nothing
            sm_sync2 = use_sync_bufs ? (@inbounds engine.submodel_sync_bufs[sm_idx2]) : nothing
            _execute_submodel_window!(engine, part2, configs; pipeline = sm_pipe2, sync_bufs = sm_sync2)
        end
    end
    return nothing
end

function _ensure_pdes_pool_workers!(pool::PersistentPDESWorkerPool, target_helpers::Int)
    cur = length(pool.slots)
    clamped_target = min(target_helpers, Threads.nthreads() - 1)
    clamped_target <= cur && return nothing
    for w_id in (cur + 1):clamped_target
        tid = w_id + 1
        ev = Threads.Event(true)
        slot = PDESWorkerSlot(
            w_id, tid,
            Threads.Atomic{Int64}(0),
            Threads.Atomic{Int64}(0),
            Threads.Atomic{Int64}(0),
            Int64(0),
            ev,
            nothing,
            nothing,
            0, 0, 0, 0, 0, 0,
        )
        t = Task() do
            local_gen = Int64(0)
            while true
                st = pool.step_state[]
                st == Int64(2) && break
                cg = slot.cmd_gen[]
                if cg > local_gen
                    local_gen = cg
                    slot.last_error = nothing
                    try
                        eng = pool.active_engine
                        cfgs = pool.active_configs
                        if eng !== nothing && cfgs !== nothing
                            _run_pdes_worker_share!(
                                pool, eng, cfgs, pool.active_use_pipeline, pool.active_use_sync_bufs,
                                slot.worker_id + 1, pool.eff_workers, pool.n_active_sm,
                            )
                        end
                    catch err
                        slot.last_error = CapturedException(err, catch_backtrace())
                    finally
                        slot.windows_run += 1
                        slot.done_gen[] = local_gen
                    end
                elseif st == Int64(1)
                    _pdes_cpu_pause()
                    GC.safepoint()
                else
                    spun = 0
                    while pool.step_state[] == Int64(0) && slot.cmd_gen[] == local_gen && spun < 2048
                        _pdes_cpu_pause()
                        GC.safepoint()
                        spun += 1
                    end
                    if pool.step_state[] == Int64(0) && slot.cmd_gen[] == local_gen
                        Threads.atomic_add!(pool.parked_workers, Int64(1))
                        slot.is_parked[] = Int64(1)
                        if pool.step_state[] == Int64(0) && slot.cmd_gen[] == local_gen
                            wait(ev)
                        end
                        slot.is_parked[] = Int64(0)
                        Threads.atomic_sub!(pool.parked_workers, Int64(1))
                    end
                end
            end
        end
        t.sticky = true
        ccall(:jl_set_task_tid, Cvoid, (Any, Cint), t, Cint(tid - 1))
        slot.task = t
        push!(pool.slots, slot)
        schedule(t)
    end
    return nothing
end

@inline function _merge_sync_buffers!(dst::HybridSyncBuffers, src::HybridSyncBuffers)
    for id in src.pending_departures
        if !(id in dst.pending_departures)
            push!(dst.pending_departures, convert(eltype(dst.pending_departures), id))
        end
    end
    return dst
end

@inline function _prepare_pdes_window_buffers!(
    engine::ConservativePDESEngine,
    pipeline::Union{Nothing, StatsPipeline},
    sync_bufs::Union{Nothing, HybridSyncBuffers},
)
    K = length(engine.submodels)
    if pipeline !== nothing
        w_done = pipeline.warmup.complete
        @inbounds for sm_id in 1:K
            sm_p = engine.submodel_pipelines[sm_id]
            reset_delta!(sm_p)
            sm_p.warmup.complete = w_done
            sm_p.warmup_queue.complete = w_done
        end
    end
    if sync_bufs !== nothing
        n_agents = length(sync_bufs.d_agent_in_service)
        @inbounds for sm_id in 1:K
            sm_sb = engine.submodel_sync_bufs[sm_id]
            if length(sm_sb.d_agent_in_service) != n_agents
                sm_sb = HybridSyncBuffers(max(1, n_agents))
                engine.submodel_sync_bufs[sm_id] = sm_sb
            end
            if n_agents > 0
                copyto!(sm_sb.d_agent_in_service, sync_bufs.d_agent_in_service)
            end
            empty!(sm_sb.pending_departures)
        end
    end
    return nothing
end

@inline function _reduce_pdes_window_buffers!(
    engine::ConservativePDESEngine,
    pipeline::Union{Nothing, StatsPipeline},
    sync_bufs::Union{Nothing, HybridSyncBuffers},
)
    K = length(engine.submodels)
    if pipeline !== nothing
        @inbounds for sm_id in 1:K
            merge!(pipeline, engine.submodel_pipelines[sm_id])
        end
        if !pipeline.warmup.complete && pipeline.warmup.mode == WARMUP_FIXED &&
           pipeline._total_departures_raw >= pipeline.warmup.warmup_n
            pipeline.warmup.complete = true
        end
    end
    if sync_bufs !== nothing
        @inbounds for sm_id in 1:K
            _merge_sync_buffers!(sync_bufs, engine.submodel_sync_bufs[sm_id])
        end
    end
    return nothing
end

@inline function _dispatch_pdes_window_spin!(
    pool::PersistentPDESWorkerPool,
    engine::ConservativePDESEngine,
    configs::Dict{Int, ZoneConfig},
    use_pipeline::Bool,
    use_sync_bufs::Bool,
    eff_workers::Int,
    n_active::Int,
)
    n_helpers = min(eff_workers - 1, length(pool.slots))
    pool.active_engine = engine
    pool.active_configs = configs
    pool.active_use_pipeline = use_pipeline
    pool.active_use_sync_bufs = use_sync_bufs
    pool.eff_workers = n_helpers + 1
    pool.n_active_sm = n_active
    pool.active_workers = n_helpers
    pool.next_task_idx[] = Int64(n_helpers + 2)

    slots = pool.slots
    @inbounds for i in 1:n_helpers
        s = slots[i]
        g = s.cmd_gen[] + Int64(1)
        s.cmd_gen[] = g
    end
    _wake_pdes_pool!(pool, n_helpers)

    _run_pdes_worker_share!(pool, engine, configs, use_pipeline, use_sync_bufs, 1, n_helpers + 1, n_active)

    @inbounds for i in 1:n_helpers
        s = slots[i]
        target_g = s.cmd_gen[]
        while s.done_gen[] < target_g
            _pdes_cpu_pause()
            GC.safepoint()
        end
        if s.last_error !== nothing
            err = s.last_error
            s.last_error = nothing
            throw(err)
        end
    end
    return nothing
end

function step_des_engine_until!(
    engine::ConservativePDESEngine,
    world::SimWorld,
    configs::Dict{Int, ZoneConfig},
    t_target::Float64;
    rng::AbstractRNG = default_rng(),
    pipeline::Union{Nothing, StatsPipeline} = nothing,
    sync_bufs::Union{Nothing, HybridSyncBuffers} = nothing,
)::Int64
    ceiling_ps = to_picoseconds(t_target)
    K = length(engine.submodels)

    # Fast path for single SubModel (K == 1): zero barrier overhead, identical to SerialDESEngine
    if K == 1
        sm = engine.submodels[1]
        sm.safe_horizon_ps = ceiling_ps
        prev_cfg_ref = sm.local_world._configs_synced_ref
        prev_fast = sm.local_world._fast_loop_ready
        _sync_world_configs!(sm.local_world, configs)
        try
            _execute_submodel_window!(engine, sm, configs; pipeline = pipeline, sync_bufs = sync_bufs)
        finally
            sm.local_world._configs_synced_ref = prev_cfg_ref
            sm.local_world._fast_loop_ready = prev_fast
        end
        world.time = t_target
        engine.total_windows += 1
        engine.serial_windows += 1
        engine.active_workers_last = 1
        engine.total_events += sm.events_in_window
        return Int64(sm.events_in_window)
    end

    step_events = Int64(0)
    local_next_vec = engine.local_next_buf
    active_sm_vec = engine.active_sm_buf
    pool::Union{Nothing, PersistentPDESWorkerPool} = nothing
    spin_pool_entered = false
    can_use_spin = Threads.threadid() == 1 && Threads.nthreads() > 1 && engine.n_workers > 1

    for sm in engine.submodels
        _sync_world_configs!(sm.local_world, configs)
    end
    try
        while true
            # Phase 1a: Drain cross-SubModel inboxes & update local_next_ps
            global_min_ps = typemax(Int64)
            for sm in engine.submodels
                drain_sync_events!(sm.inbox, sm.local_world, sm.fel)
                k = peek_key(sm.fel)
                sm.local_next_ps = k === nothing ? typemax(Int64) : k.t_ps
                if sm.local_next_ps < global_min_ps
                    global_min_ps = sm.local_next_ps
                end
            end

            # If no SubModel has any event at or before ceiling_ps, we are done!
            global_min_ps > ceiling_ps && break

            # Phase 1b: Transitive promise propagation across SubModelDependencyGraph
            for idx in 1:K
                @inbounds local_next_vec[idx] = engine.submodels[idx].local_next_ps
            end
            propagate_promises!(engine.dep_graph, local_next_vec)

            # Phase 1c: Compute each SubModel's conservative safe execution horizon T_safe(B)
            # and collect active SubModels (with local_next_ps <= safe_horizon_ps) without allocation
            n_active_sm = 0
            for idx in 1:K
                local sm = @inbounds engine.submodels[idx]
                h_ps = safe_horizon_ps(engine.dep_graph, sm.submodel_id, ceiling_ps)
                sm.safe_horizon_ps = h_ps
                if sm.local_next_ps <= h_ps
                    n_active_sm += 1
                    @inbounds active_sm_vec[n_active_sm] = idx
                else
                    sm.events_in_window = 0
                end
            end

            # Phase 2: Execute safe windows across active SubModels (parallel or adaptive serial fallback)
            # Note: Only wake multiple worker threads when >= 2 SubModels actually have ready events!
            use_pipeline = pipeline !== nothing
            use_sync_bufs = sync_bufs !== nothing
            _prepare_pdes_window_buffers!(engine, pipeline, sync_bufs)

            if (engine.force_parallel || engine.use_parallel_mode) && engine.n_workers > 1 && n_active_sm >= 2
                engine.parallel_windows += 1
                eff_workers = min(engine.n_workers, n_active_sm, Threads.nthreads())
                engine.active_workers_last = eff_workers
                if can_use_spin && !spin_pool_entered
                    p = get_pdes_worker_pool()
                    if trylock(p.lock)
                        pool = p
                        max_h = min(engine.n_workers, K, Threads.nthreads()) - 1
                        _ensure_pdes_pool_workers!(p, max_h)
                        p.step_state[] = Int64(1)
                        _wake_pdes_pool!(p, max_h)
                        spin_pool_entered = true
                    end
                end
                if spin_pool_entered && pool !== nothing && eff_workers >= 2
                    _dispatch_pdes_window_spin!(pool, engine, configs, use_pipeline, use_sync_bufs, eff_workers, n_active_sm)
                else
                    Threads.@threads :static for a_idx in 1:n_active_sm
                        local sm_idx = @inbounds active_sm_vec[a_idx]
                        local part = @inbounds engine.submodels[sm_idx]
                        local sm_pipe = use_pipeline ? (@inbounds engine.submodel_pipelines[sm_idx]) : nothing
                        local sm_sync = use_sync_bufs ? (@inbounds engine.submodel_sync_bufs[sm_idx]) : nothing
                        _execute_submodel_window!(engine, part, configs; pipeline = sm_pipe, sync_bufs = sm_sync)
                    end
                end
            else
                engine.serial_windows += 1
                engine.active_workers_last = 1
                for a_idx in 1:n_active_sm
                    local sm_idx = @inbounds active_sm_vec[a_idx]
                    local part = @inbounds engine.submodels[sm_idx]
                    local sm_pipe = use_pipeline ? (@inbounds engine.submodel_pipelines[sm_idx]) : nothing
                    local sm_sync = use_sync_bufs ? (@inbounds engine.submodel_sync_bufs[sm_idx]) : nothing
                    _execute_submodel_window!(engine, part, configs; pipeline = sm_pipe, sync_bufs = sm_sync)
                end
            end

            _reduce_pdes_window_buffers!(engine, pipeline, sync_bufs)

            win_events = 0
            for sm in engine.submodels
                win_events += sm.events_in_window
            end
            step_events += win_events
            engine.total_windows += 1
            engine.total_events += win_events

            # Update adaptive EWMA density gate (O(1) register arithmetic, 0 bytes allocated)
            if !engine.force_parallel
                prev_mode = engine.use_parallel_mode
                engine.ewma_events_per_win = 0.85 * engine.ewma_events_per_win + 0.15 * Float64(win_events)
                new_mode = (engine.ewma_events_per_win >= Float64(engine.min_window_events)) && (engine.n_workers > 1)
                if new_mode != prev_mode
                    engine.mode_switches += 1
                end
                engine.use_parallel_mode = new_mode
            end

            # Safety guard against zero-promise cycles (if caller bypassed Union-Find contraction)
            if win_events == 0
                # Advance the single globally earliest event serially to guarantee forward progress
                best_sm = 1
                for idx in 2:K
                    if engine.submodels[idx].local_next_ps < engine.submodels[best_sm].local_next_ps
                        best_sm = idx
                    end
                end
                sm = engine.submodels[best_sm]
                sm.safe_horizon_ps = sm.local_next_ps
                _prepare_pdes_window_buffers!(engine, pipeline, sync_bufs)
                sm_pipe = use_pipeline ? (@inbounds engine.submodel_pipelines[best_sm]) : nothing
                sm_sync = use_sync_bufs ? (@inbounds engine.submodel_sync_bufs[best_sm]) : nothing
                _execute_submodel_window!(engine, sm, configs; pipeline = sm_pipe, sync_bufs = sm_sync)
                _reduce_pdes_window_buffers!(engine, pipeline, sync_bufs)
                step_events += sm.events_in_window
                engine.total_events += sm.events_in_window
            end
        end
    finally
        for sm in engine.submodels
            sm.local_world._configs_synced_ref = nothing
            sm.local_world._fast_loop_ready = false
        end
        if spin_pool_entered && pool !== nothing
            pool.step_state[] = Int64(0)
            pool.active_workers = 0
            pool.active_engine = nothing
            pool.active_configs = nothing
            pool.active_use_pipeline = false
            pool.active_use_sync_bufs = false
            unlock(pool.lock)
        end
    end

    for sm in engine.submodels
        sm.local_world.time = t_target
    end
    world.time = t_target
    sync_submodel_worlds_to_master!(engine, world)
    return step_events
end

"""
    consolidate_to_serial_fel!(
        engine::ConservativePDESEngine,
        master_world::SimWorld,
        target_fel::FutureEventList,
    ) -> FutureEventList

Losslessly consolidate all pending events and per-zone sequence counters from a running
`ConservativePDESEngine` back into `target_fel` and `master_world`, allowing mid-run
switching from `:pdes` to `:serial` at any simulated timestamp `t > 0`.
"""
function consolidate_to_serial_fel!(
    engine::ConservativePDESEngine,
    master_world::SimWorld,
    target_fel::FutureEventList,
)::FutureEventList
    for sm in engine.submodels
        drain_sync_events!(sm.inbox, sm.local_world, sm.fel)
    end
    sync_submodel_worlds_to_master!(engine, master_world)

    empty!(target_fel.queue)
    empty!(target_fel.cancelled)
    empty!(target_fel.staged_outbox)
    target_fel.deterministic_mode = true
    target_fel.owned_zones = nothing
    _rebuild_owned_zones_mask!(target_fel)

    for sm in engine.submodels
        for (zid, zseq) in sm.fel.zone_seqs
            target_fel.zone_seqs[zid] = max(get(target_fel.zone_seqs, zid, UInt64(0)), zseq)
        end
        for n in sm.fel.queue.nodes
            n.event.id in sm.fel.cancelled && continue
            push_node!(target_fel.queue, n.key, n.event, n.t)
        end
    end
    return target_fel
end
