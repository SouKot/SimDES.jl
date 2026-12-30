module SimDESMakieExt

using SimCore
using SimDES
using Makie

import SimDES: simplot, plot_station_states, plot_bottlenecks, plot_queue_history,
               plot_gantt, plot_replications, plot_scenario_comparison, plot_welch,
               plot_rack_heatmap, plot_path_network, plot_dashboard, animate_sim

# ── Theme & Palette System ────────────────────────────────────────────────────

const _PALETTES = Dict{Symbol, NamedTuple}(
    :hermes_light => (
        bg         = RGBf(0.985, 0.988, 0.994),
        panel_bg   = RGBf(1.0, 1.0, 1.0),
        text       = RGBf(0.11, 0.14, 0.19),
        subtext    = RGBf(0.38, 0.43, 0.50),
        grid       = RGBAf(0.15, 0.20, 0.28, 0.10),
        spine      = RGBf(0.75, 0.79, 0.85),
        border     = RGBf(0.72, 0.77, 0.84),
        edge       = RGBf(0.42, 0.47, 0.55),
        source     = RGBf(0.16, 0.62, 0.36),
        queue      = RGBf(0.18, 0.53, 0.82),
        server     = RGBf(0.22, 0.42, 0.78),
        conveyor   = RGBf(0.88, 0.52, 0.14),
        combiner   = RGBf(0.10, 0.58, 0.58),
        separator  = RGBf(0.20, 0.60, 0.72),
        diverter   = RGBf(0.88, 0.42, 0.18),
        rack       = RGBf(0.36, 0.38, 0.76),
        sink       = RGBf(0.56, 0.30, 0.66),
        accent     = RGBf(0.16, 0.44, 0.82),
        danger     = RGBf(0.84, 0.23, 0.23),
        empty_slot = RGBf(0.92, 0.94, 0.97),
        starved    = RGBf(0.76, 0.80, 0.85),
        off_shift  = RGBf(0.46, 0.51, 0.58),
        card_text  = :white,
    ),
    :hermes_dark => (
        bg         = RGBf(0.08, 0.09, 0.12),
        panel_bg   = RGBf(0.11, 0.13, 0.17),
        text       = RGBf(0.94, 0.95, 0.98),
        subtext    = RGBf(0.65, 0.70, 0.78),
        grid       = RGBAf(0.85, 0.90, 0.98, 0.10),
        spine      = RGBf(0.30, 0.35, 0.43),
        border     = RGBf(0.26, 0.31, 0.39),
        edge       = RGBf(0.62, 0.68, 0.76),
        source     = RGBf(0.22, 0.68, 0.40),
        queue      = RGBf(0.24, 0.58, 0.88),
        server     = RGBf(0.29, 0.50, 0.88),
        conveyor   = RGBf(0.95, 0.58, 0.18),
        combiner   = RGBf(0.16, 0.66, 0.64),
        separator  = RGBf(0.26, 0.68, 0.80),
        diverter   = RGBf(0.94, 0.48, 0.22),
        rack       = RGBf(0.46, 0.48, 0.88),
        sink       = RGBf(0.66, 0.38, 0.78),
        accent     = RGBf(0.34, 0.64, 0.96),
        danger     = RGBf(0.92, 0.34, 0.34),
        empty_slot = RGBf(0.17, 0.20, 0.26),
        starved    = RGBf(0.35, 0.40, 0.48),
        off_shift  = RGBf(0.24, 0.28, 0.35),
        card_text  = :white,
    ),
    :nord => (
        bg         = RGBf(0.18, 0.20, 0.25),
        panel_bg   = RGBf(0.21, 0.24, 0.30),
        text       = RGBf(0.93, 0.94, 0.96),
        subtext    = RGBf(0.75, 0.79, 0.86),
        grid       = RGBAf(0.85, 0.87, 0.91, 0.10),
        spine      = RGBf(0.34, 0.38, 0.46),
        border     = RGBf(0.30, 0.34, 0.42),
        edge       = RGBf(0.68, 0.73, 0.81),
        source     = RGBf(0.64, 0.75, 0.55),
        queue      = RGBf(0.53, 0.75, 0.82),
        server     = RGBf(0.51, 0.63, 0.76),
        conveyor   = RGBf(0.82, 0.53, 0.44),
        combiner   = RGBf(0.56, 0.74, 0.73),
        separator  = RGBf(0.53, 0.75, 0.82),
        diverter   = RGBf(0.82, 0.53, 0.44),
        rack       = RGBf(0.49, 0.58, 0.75),
        sink       = RGBf(0.71, 0.56, 0.68),
        accent     = RGBf(0.53, 0.75, 0.82),
        danger     = RGBf(0.75, 0.38, 0.42),
        empty_slot = RGBf(0.25, 0.29, 0.36),
        starved    = RGBf(0.40, 0.45, 0.54),
        off_shift  = RGBf(0.29, 0.33, 0.41),
        card_text  = RGBf(0.12, 0.14, 0.18),
    ),
)

const _SERIES_COLORS = RGBf[
    RGBf(0.16, 0.45, 0.82),
    RGBf(0.88, 0.44, 0.16),
    RGBf(0.16, 0.64, 0.38),
    RGBf(0.58, 0.32, 0.72),
    RGBf(0.84, 0.24, 0.30),
    RGBf(0.12, 0.60, 0.62),
    RGBf(0.76, 0.58, 0.12),
    RGBf(0.45, 0.48, 0.56),
]

const _STATE_ORDER = Symbol[
    :working, :setup, :waiting_resource, :blocked, :failed, :starved, :off_shift, :paused
]

const _STATE_LABELS = Dict{Symbol, String}(
    :working          => "Working",
    :setup            => "Setup",
    :waiting_resource => "Waiting Res.",
    :blocked          => "Blocked",
    :failed           => "Failed",
    :starved          => "Starved",
    :off_shift        => "Off-Shift",
    :paused           => "Paused",
)

@inline function _palette(theme::Symbol)
    return get(_PALETTES, theme, _PALETTES[:hermes_light])
end

@inline function _state_color(st::Symbol, pal)
    (st === :working || st === :busy) && return RGBf(0.18, 0.64, 0.36)
    st === :setup                     && return RGBf(0.36, 0.44, 0.78)
    st === :waiting_resource          && return RGBf(0.90, 0.66, 0.12)
    st === :blocked                   && return RGBf(0.91, 0.44, 0.17)
    st === :failed                    && return RGBf(0.84, 0.23, 0.23)
    (st === :starved || st === :idle) && return pal.starved
    st === :off_shift                 && return pal.off_shift
    st === :paused                    && return RGBf(0.56, 0.49, 0.76)
    return RGBf(0.55, 0.58, 0.64)
end

@inline function _normalize_state(st::Symbol)::Symbol
    st === :busy && return :working
    st === :idle && return :starved
    return st
end

@inline function _util_heat_color(u::Float64)
    c = clamp(u, 0.0, 1.0)
    if c < 0.65
        t = c / 0.65
        return RGBf(0.18 + 0.06 * t, 0.62 - 0.04 * t, 0.38 + 0.32 * t)
    elseif c < 0.85
        t = (c - 0.65) / 0.20
        return RGBf(0.24 + 0.66 * t, 0.58 + 0.04 * t, 0.70 - 0.56 * t)
    else
        t = (c - 0.85) / 0.15
        return RGBf(0.90 - 0.06 * t, 0.62 - 0.39 * t, 0.14 + 0.09 * t)
    end
end

# Makie 0.21–0.24 compatible 2D arrow helper
function _render_arrow2d!(ax, sx, sy, dx, dy; color = :gray50, linewidth = 1.8, tipsize = 11.0)
    if isdefined(Makie, :arrows2d!)
        Makie.arrows2d!(ax, sx, sy, dx, dy;
                        color = color, shaftwidth = linewidth,
                        tipwidth = tipsize, tiplength = tipsize)
    else
        Makie.arrows!(ax, sx, sy, dx, dy;
                      color = color, linewidth = linewidth,
                      arrowsize = tipsize)
    end
end

function _style_axis!(ax, pal; hide_top_right::Bool = true)
    ax.backgroundcolor = pal.panel_bg
    ax.titlecolor      = pal.text
    ax.xlabelcolor     = pal.text
    ax.ylabelcolor     = pal.text
    ax.xticklabelcolor = pal.subtext
    ax.yticklabelcolor = pal.subtext
    ax.xtickcolor      = pal.spine
    ax.ytickcolor      = pal.spine
    ax.xgridcolor      = pal.grid
    ax.ygridcolor      = pal.grid
    ax.leftspinecolor  = pal.spine
    ax.bottomspinecolor = pal.spine
    if hide_top_right
        ax.topspinevisible   = false
        ax.rightspinevisible = false
    else
        ax.topspinecolor   = pal.spine
        ax.rightspinecolor = pal.spine
    end
    return ax
end

function _normalize_configs(configs)::Vector{ZoneConfig}
    if configs isa AbstractVector{ZoneConfig}
        return collect(configs)
    elseif configs isa AbstractDict
        keys_sorted = sort(collect(keys(configs)))
        return ZoneConfig[configs[k] for k in keys_sorted]
    else
        return collect(ZoneConfig, configs)
    end
end

function _zone_label(zid::Int, names::AbstractDict)
    if haskey(names, zid)
        return string(names[zid])
    elseif haskey(names, string(zid))
        return string(names[string(zid)])
    elseif haskey(names, Symbol("zone_", zid))
        return string(names[Symbol("zone_", zid)])
    end
    return "Zone $zid"
end

function _extract_edges(configs::Vector{ZoneConfig}, world::Union{Nothing, SimWorld})
    n = length(configs)
    id_to_idx = Dict{Int, Int}(configs[i].id => i for i in 1:n)
    edges = Tuple{Int, Int, String}[] # (src_idx, dst_idx, label)
    seen = Set{Tuple{Int, Int}}()

    function add_edge!(src_i::Int, dst_id::Int, lbl::String)
        haskey(id_to_idx, dst_id) || return
        dst_i = id_to_idx[dst_id]
        dst_i == src_i && return
        if !((src_i, dst_i) in seen)
            push!(seen, (src_i, dst_i))
            push!(edges, (src_i, dst_i, lbl))
        end
    end

    div_ext = world === nothing ? nothing : SimCore.get_extension(world, DiverterRuntime)
    sep_ext = world === nothing ? nothing : SimCore.get_extension(world, SeparatorRuntime)

    for i in 1:n
        zc = configs[i]
        # Runtime diverter ports (carry port labels)
        if div_ext !== nothing && haskey(div_ext.zones, zc.id)
            dz = div_ext.zones[zc.id]
            for (pid, dst) in dz.config.out_ports
                dst > 0 && add_edge!(i, dst, pid)
            end
            if dz.config.overflow_zone_id > 0
                add_edge!(i, dz.config.overflow_zone_id, "overflow")
            end
        end
        # Runtime separator outputs
        if sep_ext !== nothing && haskey(sep_ext.zones, zc.id)
            sz = sep_ext.zones[zc.id]
            for (k, dst) in enumerate(sz.config.out_targets)
                lbl = k <= length(sz.config.out_port_ids) ? sz.config.out_port_ids[k] : "out_$k"
                dst > 0 && add_edge!(i, dst, lbl)
            end
        end

        for d in zc.downstream
            add_edge!(i, d, "")
        end

        r = zc.routing
        if r isa FixedRoute
            add_edge!(i, r.to, "")
        elseif r isa ProbRoute
            for (dest, p) in r.choices
                dest !== nothing && add_edge!(i, dest, "$(round(Int, 100 * p))%")
            end
        elseif r isa ShortestQueueRoute || r isa RoundRobinRoute ||
               r isa LowestUtilizationRoute || r isa MostFreeCapacityRoute
            for dest in r.targets
                add_edge!(i, dest, "")
            end
        elseif r isa SequencePatternRoute
            for dest in unique(r.sequence)
                add_edge!(i, dest, "")
            end
        elseif r isa AttributeRuleRoute
            for rule in r.rules
                add_edge!(i, rule.dest, "$(rule.attr)")
            end
            r.default_dest > 0 && add_edge!(i, r.default_dest, "default")
        elseif r isa PriorityBandRoute
            for (_, dest) in r.bands
                add_edge!(i, dest, "")
            end
            r.default_dest > 0 && add_edge!(i, r.default_dest, "default")
        end
    end
    return edges
end

function _detect_zone_role(zc::ZoneConfig, world::Union{Nothing, SimWorld})::Tuple{Symbol, String}
    if world !== nothing
        comb = SimCore.get_extension(world, CombinerRuntime)
        comb !== nothing && haskey(comb.zones, zc.id) && return (:combiner, "COMB")
        sep  = SimCore.get_extension(world, SeparatorRuntime)
        sep  !== nothing && haskey(sep.zones, zc.id) && return (:separator, "SEP")
        div  = SimCore.get_extension(world, DiverterRuntime)
        div  !== nothing && haskey(div.zones, zc.id) && return (:diverter, "DIV")
        rk   = SimCore.get_extension(world, SimDES.StorageRackExtension)
        rk   !== nothing && haskey(rk.racks_by_zone, zc.id) && return (:rack, "RACK")
    end
    if zc.is_conveyor || zc.conveyor_mode !== :free_flow
        return (:conveyor, "CONV")
    elseif !(zc.arrival isa NoArrival) && (zc.routing isa ExitSystem)
        return (:server, "SRV")
    elseif !(zc.arrival isa NoArrival)
        return (:source, "SRC")
    elseif zc.routing isa ExitSystem
        return (:sink, "SINK")
    else
        return (:server, "SRV")
    end
end

function _compute_dag_coords(n::Int, edges::Vector{Tuple{Int, Int, String}}, layout::Symbol)
    xs = zeros(Float64, n)
    ys = zeros(Float64, n)
    n == 0 && return xs, ys

    if layout === :horizontal
        for i in 1:n
            xs[i] = (i - 1) * 3.6
            ys[i] = 0.0
        end
        return xs, ys
    elseif layout === :grid
        cols = max(1, ceil(Int, sqrt(n)))
        for i in 1:n
            r = div(i - 1, cols)
            c = mod(i - 1, cols)
            xs[i] = c * 3.8
            ys[i] = -r * 2.4
        end
        return xs, ys
    end

    # Layered topological DAG layout (cycle-safe)
    adj = [Int[] for _ in 1:n]
    indeg = zeros(Int, n)
    for (u, v, _) in edges
        push!(adj[u], v)
        indeg[v] += 1
    end

    layer = zeros(Int, n)
    placed = falses(n)
    q = Int[i for i in 1:n if indeg[i] == 0]
    order = Int[]

    while length(order) < n
        if isempty(q)
            # Cycle fallback: pick unplaced node with smallest remaining indegree
            best = 0
            best_deg = typemax(Int)
            for i in 1:n
                if !placed[i] && indeg[i] < best_deg
                    best_deg = indeg[i]
                    best = i
                end
            end
            best == 0 && break
            push!(q, best)
        end
        u = popfirst!(q)
        placed[u] && continue
        placed[u] = true
        push!(order, u)
        for v in adj[u]
            if !placed[v]
                layer[v] = max(layer[v], layer[u] + 1)
                indeg[v] -= 1
                indeg[v] <= 0 && push!(q, v)
            end
        end
    end

    groups = Dict{Int, Vector{Int}}()
    for i in order
        push!(get!(groups, layer[i], Int[]), i)
    end
    for l in sort(collect(keys(groups)))
        nodes = groups[l]
        m = length(nodes)
        for (k, idx) in enumerate(nodes)
            xs[idx] = l * 3.9
            ys[idx] = ((m - 1) / 2.0 - (k - 1)) * 2.2
        end
    end
    return xs, ys
end

# ── 1. simplot ────────────────────────────────────────────────────────────────

function _draw_simplot!(ax, configs::Vector{ZoneConfig};
                        world::Union{Nothing, SimWorld} = nothing,
                        layout::Symbol = :dag,
                        names::AbstractDict = Dict{Int, String}(),
                        theme::Symbol = :hermes_light)
    pal = _palette(theme)
    _style_axis!(ax, pal; hide_top_right = false)
    hidedecorations!(ax)
    hidespines!(ax)

    n = length(configs)
    if n == 0
        text!(ax, 0.0, 0.0; text = "No zones configured", align = (:center, :center),
              color = pal.subtext, fontsize = 13)
        limits!(ax, -2, 2, -1, 1)
        return ax
    end

    edges = _extract_edges(configs, world)
    xs, ys = _compute_dag_coords(n, edges, layout)
    bn_scores = world === nothing ? Dict{Int, Float64}() : compute_bottleneck_scores(world)

    box_w = 2.35
    box_h = 1.20

    # Draw edges (straight for adjacent forward hops; gentle arc for feedback/skip hops)
    for (u, v, lbl) in edges
        x1, y1 = xs[u], ys[u]
        x2, y2 = xs[v], ys[v]
        is_back = x2 <= x1
        is_skip = (x2 - x1) > 4.2 && abs(y2 - y1) < 0.25
        if is_back || is_skip
            mid_x = 0.5 * (x1 + x2)
            bow   = is_back ? -1.45 : 1.25
            mid_y = 0.5 * (y1 + y2) + bow
            ts = range(0.0, 1.0; length = 24)
            sx0 = x1 + (is_back ? 0.0 : box_w * 0.5)
            sy0 = y1 + (is_back ? -box_h * 0.5 : 0.0)
            ex0 = x2 + (is_back ? 0.0 : -box_w * 0.5)
            ey0 = y2 + (is_back ? -box_h * 0.5 : 0.0)
            bx = [(1 - t)^2 * sx0 + 2 * (1 - t) * t * mid_x + t^2 * ex0 for t in ts]
            by = [(1 - t)^2 * sy0 + 2 * (1 - t) * t * mid_y + t^2 * ey0 for t in ts]
            lines!(ax, bx, by; color = pal.edge, linewidth = 1.8, linestyle = is_back ? :dash : :solid)
            _render_arrow2d!(ax, [bx[end-1]], [by[end-1]], [bx[end] - bx[end-1]], [by[end] - by[end-1]];
                             color = pal.edge, linewidth = 1.8, tipsize = 10.0)
            if !isempty(lbl)
                text!(ax, mid_x, mid_y + (is_back ? -0.18 : 0.16); text = lbl,
                      align = (:center, :center), color = pal.subtext, fontsize = 9)
            end
        else
            dx = x2 - x1
            dy = y2 - y1
            dist = hypot(dx, dy)
            if dist > 0.1
                # Intersect rectangle boundary cleanly
                t_u = min((box_w / 2) / max(abs(dx), 1e-6), (box_h / 2) / max(abs(dy), 1e-6))
                sx = x1 + dx * t_u
                sy = y1 + dy * t_u
                ex = x2 - dx * t_u
                ey = y2 - dy * t_u
                _render_arrow2d!(ax, [sx], [sy], [ex - sx], [ey - sy];
                                 color = pal.edge, linewidth = 1.8, tipsize = 11.0)
                if !isempty(lbl)
                    mx = 0.5 * (sx + ex)
                    my = 0.5 * (sy + ey) + 0.18
                    text!(ax, mx, my; text = lbl, align = (:center, :center),
                          color = pal.subtext, fontsize = 9, font = :bold)
                end
            end
        end
    end

    # Draw node cards
    for i in 1:n
        zc = configs[i]
        cx, cy = xs[i], ys[i]
        role, badge = _detect_zone_role(zc, world)
        role_color = getproperty(pal, role)

        # Card body + colored top header band
        util_val = NaN
        bn_val   = get(bn_scores, zc.id, NaN)
        if world !== nothing
            zs = get_zone_stats_fast(world, zc.id)
            if zs !== nothing && zs.residency.elapsed_time > 0.0
                util_val = scheduled_utilization(zs.residency)
            end
        end
        pressure = isnan(util_val) ? NaN : max(util_val, isnan(bn_val) ? 0.0 : bn_val / 100.0)
        header_color = isnan(pressure) ? role_color : _util_heat_color(pressure)

        # Main card rectangle
        poly!(ax, Rect2f(cx - box_w / 2, cy - box_h / 2, box_w, box_h);
              color = pal.panel_bg, strokecolor = header_color, strokewidth = 2.0)
        # Top stripe
        stripe_h = 0.34
        poly!(ax, Rect2f(cx - box_w / 2, cy + box_h / 2 - stripe_h, box_w, stripe_h);
              color = header_color, strokewidth = 0.0)

        # Role tag in top stripe
        top_txt = isnan(util_val) ? "$badge  ·  #$(zc.id)" : "$badge  ·  $(round(Int, 100 * util_val))% util"
        text!(ax, cx, cy + box_h / 2 - stripe_h / 2; text = top_txt,
              align = (:center, :center), color = pal.card_text, fontsize = 9, font = :bold)

        # Station name
        nm = _zone_label(zc.id, names)
        if length(nm) > 18
            nm = first(nm, 17) * "…"
        end
        text!(ax, cx, cy + 0.02; text = nm,
              align = (:center, :center), color = pal.text, fontsize = 11, font = :bold)

        # Subtitle: capacity/servers or bottleneck score
        sub_txt = if !isnan(bn_val)
            "c=$(zc.num_servers)  ·  BN $(round(bn_val; digits=1))%"
        else
            cap_str = zc.capacity < 99_999 ? "K=$(zc.capacity)" : "K=∞"
            "c=$(zc.num_servers)  ·  $cap_str"
        end
        text!(ax, cx, cy - 0.34; text = sub_txt,
              align = (:center, :center), color = pal.subtext, fontsize = 9)
    end

    xmin, xmax = extrema(xs)
    ymin, ymax = extrema(ys)
    pad_x = box_w * 0.85
    pad_y = box_h * 1.15
    limits!(ax, xmin - pad_x, xmax + pad_x, ymin - pad_y - 0.6, ymax + pad_y + 0.4)
    return ax
end

function SimDES.simplot(configs;
                        world::Union{Nothing, SimWorld} = nothing,
                        layout::Symbol = :dag,
                        names::AbstractDict = Dict{Int, String}(),
                        resolution::Tuple{Int, Int} = (960, 480),
                        title::AbstractString = "Discrete-Event Network Schematic",
                        theme::Symbol = :hermes_light)
    cfgs = _normalize_configs(configs)
    pal  = _palette(theme)
    fig  = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax   = Axis(fig[1, 1]; title = String(title), titlesize = 15, aspect = DataAspect())
    _draw_simplot!(ax, cfgs; world = world, layout = layout, names = names, theme = theme)
    return fig
end

SimDES.simplot(configs::ZoneConfig...; kwargs...) =
    SimDES.simplot(collect(configs); kwargs...)

# ── 2. plot_station_states / plot_bottlenecks ─────────────────────────────────

function _draw_station_states!(ax, world::SimWorld;
                               zone_ids::AbstractVector{<:Integer} = Int[],
                               names::AbstractDict = Dict{Int, String}(),
                               sort_by::Symbol = :bottleneck,
                               show_scores::Bool = true,
                               theme::Symbol = :hermes_light)
    pal = _palette(theme)
    _style_axis!(ax, pal)
    ax.xlabel = "Share of Total Time (%)"
    ax.ygridvisible = false

    zids = isempty(zone_ids) ?
        sort(Int[z for z in keys(world.zone_stats) if z > 0]) :
        Int[Int(z) for z in zone_ids if haskey(world.zone_stats, Int(z))]

    if isempty(zids)
        text!(ax, 50.0, 0.5; text = "No station residency statistics recorded",
              align = (:center, :center), color = pal.subtext, fontsize = 12)
        limits!(ax, 0, 100, 0, 1)
        return Symbol[]
    end

    bn_scores = compute_bottleneck_scores(world)
    rows = NamedTuple[]
    for zid in zids
        r = world.zone_stats[zid].residency
        sp = state_percentages(r)
        bn = get(bn_scores, zid, 0.0)
        push!(rows, (
            zid = zid,
            label = _zone_label(zid, names),
            bn = bn,
            util = scheduled_utilization(r),
            pcts = Dict{Symbol, Float64}(
                :working          => sp.working_pct,
                :setup            => sp.setup_pct,
                :waiting_resource => sp.waiting_resource_pct,
                :blocked          => sp.blocked_pct,
                :failed           => sp.failed_pct,
                :starved          => sp.starved_pct,
                :off_shift        => sp.off_shift_pct,
                :paused           => sp.paused_pct,
            ),
        ))
    end

    if sort_by === :bottleneck
        sort!(rows; by = r -> (r.bn, r.util, -r.zid))
    elseif sort_by === :utilization
        sort!(rows; by = r -> (r.util, r.bn, -r.zid))
    else
        sort!(rows; by = r -> -r.zid)
    end

    active_states = Symbol[]
    bar_h = 0.60
    max_bn = maximum(r.bn for r in rows)

    for (yi, row) in enumerate(rows)
        x_cur = 0.0
        for st in _STATE_ORDER
            w = row.pcts[st]
            w <= 1e-4 && continue
            !(st in active_states) && push!(active_states, st)
            c = _state_color(st, pal)
            poly!(ax, Rect2f(x_cur, yi - bar_h / 2, w, bar_h);
                  color = c, strokecolor = pal.panel_bg, strokewidth = 0.8)
            if w >= 9.0
                txt_col = (st === :starved || st === :waiting_resource) ? RGBf(0.10, 0.12, 0.16) : :white
                text!(ax, x_cur + w / 2, Float64(yi); text = "$(round(Int, w))%",
                      align = (:center, :center), color = txt_col, fontsize = 9, font = :bold)
            end
            x_cur += w
        end
        if show_scores
            is_top = row.bn >= max_bn - 1e-6 && max_bn > 0.0
            bn_col = is_top ? pal.danger : pal.subtext
            bn_txt = is_top ? "★ $(round(row.bn; digits=1))%" : "$(round(row.bn; digits=1))%"
            text!(ax, 101.8, Float64(yi); text = bn_txt,
                  align = (:left, :center), color = bn_col,
                  fontsize = 10, font = is_top ? :bold : :regular)
        end
    end

    ax.yticks = (collect(1.0:length(rows)), [r.label for r in rows])
    xlims!(ax, 0.0, show_scores ? 118.0 : 102.0)
    ylims!(ax, 0.35, length(rows) + 0.65)
    return active_states
end

function SimDES.plot_station_states(world::SimWorld;
                                    zone_ids::AbstractVector{<:Integer} = Int[],
                                    names::AbstractDict = Dict{Int, String}(),
                                    sort_by::Symbol = :bottleneck,
                                    show_scores::Bool = true,
                                    resolution::Tuple{Int, Int} = (920, 460),
                                    title::AbstractString = "Station 7-State Residency & Bottlenecks",
                                    theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15)
    present = _draw_station_states!(ax, world; zone_ids = zone_ids, names = names,
                                    sort_by = sort_by, show_scores = show_scores, theme = theme)
    legend_states = isempty(present) ? [:working, :setup, :blocked, :starved] :
                    [s for s in _STATE_ORDER if s in present]
    elems  = [PolyElement(color = _state_color(s, pal), strokecolor = pal.border, strokewidth = 0.6)
              for s in legend_states]
    labels = [_STATE_LABELS[s] for s in legend_states]
    Legend(fig[2, 1], elems, labels;
           orientation = :horizontal, framevisible = false,
           labelcolor = pal.text, labelsize = 10, nbanks = 1)
    return fig
end

SimDES.plot_bottlenecks(world::SimWorld; kwargs...) =
    SimDES.plot_station_states(world; sort_by = :bottleneck, show_scores = true, kwargs...)

# ── 3. plot_queue_history ─────────────────────────────────────────────────────

function _draw_queue_history!(ax, trace::SimTrace;
                              zone_ids::AbstractVector{<:Integer} = Int[],
                              names::AbstractDict = Dict{Int, String}(),
                              show_wip::Bool = false,
                              after_warmup::Bool = false,
                              theory_mean::Union{Nothing, Real} = nothing,
                              theme::Symbol = :hermes_light)
    pal = _palette(theme)
    _style_axis!(ax, pal)
    ax.xlabel = "Simulated Time (s)"
    ax.ylabel = show_wip ? "Total Zone WIP N(t)" : "Queue Length Q(t)"

    zids = isempty(zone_ids) ? sort(collect(keys(trace.queue_times))) :
           Int[Int(z) for z in zone_ids if haskey(trace.queue_times, Int(z))]

    if isempty(zids)
        text!(ax, 0.5, 0.5; text = "No queue series recorded in SimTrace",
              align = (:center, :center), color = pal.subtext, fontsize = 12)
        return false
    end

    t_lo = (after_warmup && isfinite(trace.warmup_time)) ? trace.warmup_time : trace.t_start
    t_hi = max(trace.t_end, maximum(isempty(trace.queue_times[z]) ? 0.0 : trace.queue_times[z][end] for z in zids))

    for (k, zid) in enumerate(zids)
        ts, vals = show_wip ? wip_series(trace, zid) : queue_series(trace, zid)
        isempty(ts) && continue
        col = _SERIES_COLORS[mod1(k, length(_SERIES_COLORS))]
        lbl_base = _zone_label(zid, names)
        twm = time_weighted_mean(ts, vals; t_start = t_lo, t_end = t_hi)

        # Extend plotting vector to t_hi cleanly
        pts_t = ts[end] < t_hi ? vcat(ts, t_hi) : ts
        pts_v = ts[end] < t_hi ? vcat(vals, vals[end]) : vals

        stairs!(ax, pts_t, pts_v; step = :post, color = col, linewidth = 1.9,
                label = "$(lbl_base) (mean = $(round(twm; digits=2)))")
        if length(zids) == 1
            hlines!(ax, [twm]; color = pal.danger, linestyle = :dash, linewidth = 1.6,
                    label = "Time-weighted mean = $(round(twm; digits=2))")
        end
    end

    if isfinite(trace.warmup_time) && trace.warmup_time > trace.t_start && trace.warmup_time < t_hi
        vlines!(ax, [trace.warmup_time]; color = pal.subtext, linestyle = :dot, linewidth = 1.5,
                label = "Warmup (t = $(round(trace.warmup_time; digits=1))s)")
    end
    if theory_mean !== nothing
        hlines!(ax, [Float64(theory_mean)]; color = RGBf(0.16, 0.62, 0.36),
                linestyle = :dashdot, linewidth = 1.8,
                label = "Theory = $(round(Float64(theory_mean); digits=2))")
    end
    return true
end

function SimDES.plot_queue_history(trace::SimTrace;
                                   zone_ids::AbstractVector{<:Integer} = Int[],
                                   names::AbstractDict = Dict{Int, String}(),
                                   show_wip::Bool = false,
                                   after_warmup::Bool = false,
                                   theory_mean::Union{Nothing, Real} = nothing,
                                   resolution::Tuple{Int, Int} = (880, 420),
                                   title::AbstractString = show_wip ? "Zone WIP Trajectory N(t)" : "Queue Occupancy Q(t)",
                                   theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15)
    has_data = _draw_queue_history!(ax, trace; zone_ids = zone_ids, names = names,
                                    show_wip = show_wip, after_warmup = after_warmup,
                                    theory_mean = theory_mean, theme = theme)
    if has_data
        axislegend(ax; position = :rt, framecolor = pal.border,
                   backgroundcolor = (pal.panel_bg, 0.90), labelcolor = pal.text, labelsize = 10)
    end
    return fig
end

function SimDES.plot_queue_history(times::AbstractVector{<:Real},
                                   queue_lengths::AbstractVector{<:Real};
                                   t_end::Real = isempty(times) ? 0.0 : last(times),
                                   theory_mean::Union{Nothing, Real} = nothing,
                                   title::AbstractString = "Queue Occupancy Q(t)",
                                   resolution::Tuple{Int, Int} = (850, 400),
                                   label::AbstractString = "Q(t)",
                                   theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15,
               xlabel = "Simulated Time (s)", ylabel = "Queue Length (items)")
    _style_axis!(ax, pal)

    if !isempty(times) && !isempty(queue_lengths)
        tf = Float64.(times)
        qf = Float64.(queue_lengths)
        te = max(Float64(t_end), tf[end])
        pts_t = tf[end] < te ? vcat(tf, te) : tf
        pts_q = tf[end] < te ? vcat(qf, qf[end]) : qf
        stairs!(ax, pts_t, pts_q; step = :post, color = pal.accent, linewidth = 2.0, label = String(label))

        mean_q = time_weighted_mean(tf, qf; t_end = te)
        hlines!(ax, [mean_q]; color = pal.danger, linestyle = :dash, linewidth = 1.7,
                label = "Time-weighted mean = $(round(mean_q; digits=2))")
        if theory_mean !== nothing
            hlines!(ax, [Float64(theory_mean)]; color = RGBf(0.16, 0.62, 0.36),
                    linestyle = :dashdot, linewidth = 1.8,
                    label = "Theory = $(round(Float64(theory_mean); digits=2))")
        end
        axislegend(ax; position = :rt, framecolor = pal.border,
                   backgroundcolor = (pal.panel_bg, 0.90), labelcolor = pal.text, labelsize = 10)
    end
    return fig
end

# ── 4. plot_gantt ─────────────────────────────────────────────────────────────

function _draw_gantt!(ax, records::AbstractVector{<:NamedTuple};
                      names::AbstractDict = Dict{Int, String}(),
                      t_range::Union{Nothing, Tuple{Real, Real}} = nothing,
                      theme::Symbol = :hermes_light)
    pal = _palette(theme)
    _style_axis!(ax, pal)
    ax.xlabel = "Simulated Time (s)"
    ax.ygridvisible = false

    # Support both :zone_id (SimTrace) and :server_id (legacy records)
    ids = Int[]
    for r in records
        id_val = haskey(r, :zone_id) ? Int(r.zone_id) : (haskey(r, :server_id) ? Int(r.server_id) : 0)
        id_val > 0 && !(id_val in ids) && push!(ids, id_val)
    end
    sort!(ids; rev = true) # Zone 1 at top of chart

    if isempty(ids)
        text!(ax, 0.5, 0.5; text = "No state intervals recorded",
              align = (:center, :center), color = pal.subtext, fontsize = 12)
        return Symbol[]
    end

    id_to_y = Dict{Int, Float64}(id => Float64(i) for (i, id) in enumerate(ids))
    lo_clip = t_range === nothing ? -Inf : Float64(t_range[1])
    hi_clip = t_range === nothing ?  Inf : Float64(t_range[2])
    present = Symbol[]
    bar_h = 0.56

    for r in records
        id_val = haskey(r, :zone_id) ? Int(r.zone_id) : (haskey(r, :server_id) ? Int(r.server_id) : 0)
        haskey(id_to_y, id_val) || continue
        t0 = max(Float64(r.t_start), lo_clip)
        t1 = min(Float64(r.t_end), hi_clip)
        t1 <= t0 && continue

        st = _normalize_state(get(r, :state, :working))
        !(st in present) && push!(present, st)
        c = _state_color(st, pal)
        y = id_to_y[id_val]
        poly!(ax, Rect2f(t0, y - bar_h / 2, t1 - t0, bar_h);
              color = c, strokecolor = pal.panel_bg, strokewidth = 0.35)
    end

    ax.yticks = (collect(1.0:length(ids)), [_zone_label(id, names) for id in ids])
    if t_range !== nothing
        xlims!(ax, Float64(t_range[1]), Float64(t_range[2]))
    end
    ylims!(ax, 0.35, length(ids) + 0.65)
    return present
end

function SimDES.plot_gantt(records::AbstractVector{<:NamedTuple};
                           names::AbstractDict = Dict{Int, String}(),
                           t_range::Union{Nothing, Tuple{Real, Real}} = nothing,
                           title::AbstractString = "Station 7-State Timeline (Gantt)",
                           resolution::Tuple{Int, Int} = (940, 440),
                           theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15)
    present = _draw_gantt!(ax, records; names = names, t_range = t_range, theme = theme)
    legend_states = isempty(present) ? [:working, :starved, :blocked, :failed] :
                    [s for s in _STATE_ORDER if s in present]
    elems  = [PolyElement(color = _state_color(s, pal), strokecolor = pal.border, strokewidth = 0.6)
              for s in legend_states]
    labels = [_STATE_LABELS[s] for s in legend_states]
    Legend(fig[2, 1], elems, labels;
           orientation = :horizontal, framevisible = false,
           labelcolor = pal.text, labelsize = 10, nbanks = 1)
    return fig
end

function SimDES.plot_gantt(trace::SimTrace;
                           zone_ids::AbstractVector{<:Integer} = Int[],
                           names::AbstractDict = Dict{Int, String}(),
                           t_range::Union{Nothing, Tuple{Real, Real}} = nothing,
                           title::AbstractString = "Station 7-State Timeline (Gantt)",
                           resolution::Tuple{Int, Int} = (940, 440),
                           theme::Symbol = :hermes_light)
    recs = zone_gantt_records(trace; zone_ids = zone_ids)
    return SimDES.plot_gantt(recs; names = names, t_range = t_range,
                             title = title, resolution = resolution, theme = theme)
end

# ── 5. plot_replications ──────────────────────────────────────────────────────

function SimDES.plot_replications(rep::NamedTuple;
                                  metrics::Union{Nothing, AbstractVector{Symbol}} = nothing,
                                  theory::AbstractDict = Dict{Symbol, Float64}(),
                                  title::AbstractString = "Multi-Seed Replication Summary (95% CI)",
                                  resolution::Tuple{Int, Int} = (980, 420),
                                  theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)

    chosen = Symbol[]
    cand = metrics === nothing ? collect(keys(rep)) : collect(metrics)
    for k in cand
        haskey(rep, k) || continue
        v = getproperty(rep, k)
        if v isa NamedTuple && haskey(v, :mean) && haskey(v, :ci_lo) && haskey(v, :ci_hi) && isfinite(v.mean)
            push!(chosen, k)
        end
    end

    if isempty(chosen)
        Label(fig[0, 1], String(title); color = pal.text, fontsize = 16, font = :bold, tellwidth = false)
        ax = Axis(fig[1, 1])
        _style_axis!(ax, pal)
        text!(ax, 0.5, 0.5; text = "No finite CI metrics found in replication result",
              align = (:center, :center), color = pal.subtext, fontsize = 12)
        return fig
    end

    n = length(chosen)
    ncols = n <= 5 ? n : min(n, 4)
    Label(fig[0, 1:ncols], String(title); color = pal.text, fontsize = 16, font = :bold, tellwidth = false)
    has_theory = false

    for (idx, m) in enumerate(chosen)
        r = div(idx - 1, ncols) + 1
        c = mod(idx - 1, ncols) + 1
        stat = getproperty(rep, m)
        μ  = Float64(stat.mean)
        hw = max(0.0, Float64(stat.ci_hi) - μ)
        col = _SERIES_COLORS[mod1(idx, length(_SERIES_COLORS))]

        ax = Axis(fig[r, c]; title = string(m), titlesize = 13)
        _style_axis!(ax, pal)
        ax.xgridvisible = false
        ax.xticksvisible = false
        ax.xticklabelsvisible = false

        barplot!(ax, [1.0], [μ]; color = (col, 0.78), width = 0.45,
                 strokecolor = col, strokewidth = 1.4)
        errorbars!(ax, [1.0], [μ], [hw]; color = pal.text, linewidth = 2.2, whiskerwidth = 14)

        y_top = μ + hw
        if haskey(theory, m)
            tv = Float64(theory[m])
            scatter!(ax, [1.0], [tv]; color = pal.danger, marker = :diamond,
                     markersize = 13, strokecolor = :white, strokewidth = 1.0)
            y_top = max(y_top, tv)
            has_theory = true
        end

        y_span = max(abs(y_top), 1e-6)
        label_str = hw > 0.0 ? "$(round(μ; sigdigits=4))\n± $(round(hw; sigdigits=2))" : "$(round(μ; sigdigits=4))"
        text!(ax, 1.0, y_top + 0.06 * y_span; text = label_str,
              align = (:center, :bottom), color = pal.text, fontsize = 10, font = :bold)

        xlims!(ax, 0.35, 1.65)
        y_lo = min(0.0, Float64(stat.ci_lo) - 0.1 * y_span)
        ylims!(ax, y_lo, y_top + 0.30 * y_span)
    end

    if has_theory
        elems = [
            PolyElement(color = (_SERIES_COLORS[1], 0.78), strokecolor = _SERIES_COLORS[1]),
            LineElement(color = pal.text, linewidth = 2.2),
            MarkerElement(color = pal.danger, marker = :diamond, markersize = 12),
        ]
        nrows = ceil(Int, n / ncols)
        Legend(fig[nrows + 1, 1:ncols], elems, ["Simulated Mean", "95% Student-t CI", "Analytical Theory"];
               orientation = :horizontal, framevisible = false, labelcolor = pal.text, labelsize = 10)
    end
    return fig
end

# ── 6. plot_scenario_comparison ───────────────────────────────────────────────

function SimDES.plot_scenario_comparison(
    scenarios::AbstractVector{<:Pair{<:AbstractString, <:NamedTuple}};
    metric::Symbol = :W,
    ylabel::AbstractString = string(metric),
    title::AbstractString = "Scenario Comparison (95% CI)",
    resolution::Tuple{Int, Int} = (860, 420),
    theme::Symbol = :hermes_light,
)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15, ylabel = String(ylabel))
    _style_axis!(ax, pal)
    ax.xgridvisible = false

    if isempty(scenarios)
        text!(ax, 0.5, 0.5; text = "No scenarios provided",
              align = (:center, :center), color = pal.subtext, fontsize = 12)
        return fig
    end

    labels = String[]
    means  = Float64[]
    hws    = Float64[]
    colors = RGBf[]

    for (i, (lbl, rep)) in enumerate(scenarios)
        haskey(rep, metric) || throw(KeyError("Metric :$metric not found in scenario \"$lbl\""))
        st = getproperty(rep, metric)
        μ  = Float64(st.mean)
        hw = max(0.0, Float64(st.ci_hi) - μ)
        push!(labels, String(lbl))
        push!(means, μ)
        push!(hws, hw)
        push!(colors, _SERIES_COLORS[mod1(i, length(_SERIES_COLORS))])
    end

    xs = collect(1.0:length(labels))
    barplot!(ax, xs, means; color = [(c, 0.80) for c in colors],
             strokecolor = colors, strokewidth = 1.4, width = 0.52)
    errorbars!(ax, xs, means, hws; color = pal.text, linewidth = 2.2, whiskerwidth = 14)

    y_max = maximum(means .+ hws)
    y_min = min(0.0, minimum(means .- hws))
    y_span = max(y_max - y_min, 1e-6)
    for i in eachindex(xs)
        txt = "$(round(means[i]; sigdigits=4)) ± $(round(hws[i]; sigdigits=2))"
        text!(ax, xs[i], means[i] + hws[i] + 0.03 * y_span; text = txt,
              align = (:center, :bottom), color = pal.text, fontsize = 10, font = :bold)
    end

    ax.xticks = (xs, labels)
    ylims!(ax, y_min, y_max + 0.18 * y_span)
    return fig
end

# ── 7. plot_welch ─────────────────────────────────────────────────────────────

function SimDES.plot_welch(traces;
                           window::Int = 5,
                           warmup_index::Union{Nothing, Int} = nothing,
                           title::AbstractString = "Welch Warmup Diagnostic",
                           xlabel::AbstractString = "Observation Index",
                           ylabel::AbstractString = "Metric",
                           resolution::Tuple{Int, Int} = (880, 420),
                           theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15,
               xlabel = String(xlabel), ylabel = String(ylabel))
    _style_axis!(ax, pal)

    # Normalize input into Vector{Vector{Float64}}
    reps = Vector{Vector{Float64}}()
    if traces isa AbstractMatrix
        for r in axes(traces, 1)
            push!(reps, Float64.(vec(traces[r, :])))
        end
    elseif traces isa AbstractVector{<:Real}
        push!(reps, Float64.(traces))
    else
        for tr in traces
            push!(reps, Float64.(tr))
        end
    end

    isempty(reps) && return fig
    m = minimum(length.(reps))
    m == 0 && return fig
    xs = collect(1:m)

    # Individual replications (translucent)
    for r in reps
        lines!(ax, xs, r[1:m]; color = (pal.accent, 0.22), linewidth = 1.0)
    end

    # Cross-replication ensemble mean
    ens = [sum(r[i] for r in reps) / length(reps) for i in 1:m]
    lines!(ax, xs, ens; color = (pal.subtext, 0.55), linewidth = 1.3, label = "Ensemble mean")

    # Welch symmetric moving average Ȳ_i(w)
    w = max(0, window)
    smoothed = Vector{Float64}(undef, m)
    for i in 1:m
        span = min(w, i - 1, m - i)
        lo = i - span
        hi = i + span
        s = 0.0
        for j in lo:hi
            s += ens[j]
        end
        smoothed[i] = s / (hi - lo + 1)
    end
    lines!(ax, xs, smoothed; color = pal.accent, linewidth = 2.6,
           label = "Welch moving avg (w = $w)")

    if warmup_index !== nothing && 1 <= warmup_index <= m
        vlines!(ax, [Float64(warmup_index)]; color = pal.danger, linestyle = :dash,
                linewidth = 2.0, label = "Warmup cutoff (i = $warmup_index)")
    end

    axislegend(ax; position = :rt, framecolor = pal.border,
               backgroundcolor = (pal.panel_bg, 0.90), labelcolor = pal.text, labelsize = 10)
    return fig
end

# ── 8. plot_rack_heatmap ──────────────────────────────────────────────────────

function SimDES.plot_rack_heatmap(rack::StorageRackRuntime;
                                  mode::Symbol = :occupancy,
                                  title::AbstractString = "",
                                  resolution::Tuple{Int, Int} = (920, 460),
                                  theme::Symbol = :hermes_light)
    pal = _palette(theme)
    cfg = rack.cfg
    occ = rack_occupancy(rack)
    cap = rack_capacity(rack)
    pct = cap > 0 ? round(100.0 * occ / cap; digits = 1) : 0.0
    hdr = isempty(title) ?
        "Storage Rack (Zone $(cfg.zone_id)) — $occ / $cap slots ($pct% full)" :
        String(title)

    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    Label(fig[0, 1:cfg.depth], hdr; color = pal.text, fontsize = 15, font = :bold, tellwidth = false)

    # Collect SKU palette or dwell bounds
    skus = sort(unique(String[s.sku for s in rack.slots if s.entity_id != UInt64(0) && !isempty(s.sku)]))
    sku_color = Dict{String, RGBf}(
        sk => _SERIES_COLORS[mod1(i, length(_SERIES_COLORS))] for (i, sk) in enumerate(skus)
    )
    max_t = maximum((s.stored_at for s in rack.slots if s.entity_id != UInt64(0) && s.stored_at >= 0.0);
                    init = 0.0)
    dwells = Float64[max(0.0, max_t - s.stored_at) for s in rack.slots if s.entity_id != UInt64(0) && s.stored_at >= 0.0]
    max_dwell = isempty(dwells) ? 1.0 : max(1.0, maximum(dwells))

    for d in 1:cfg.depth
        sub_title = cfg.depth == 1 ? "" : (d == 1 ? "Depth 1 (Front)" : "Depth $d")
        ax = Axis(fig[1, d]; title = sub_title, titlesize = 12,
                  xlabel = "Bay", ylabel = d == 1 ? "Level" : "")
        _style_axis!(ax, pal; hide_top_right = false)
        ax.xgridvisible = false
        ax.ygridvisible = false

        gap = 0.08
        show_text = cfg.bays <= 12 && cfg.levels <= 8

        for b in 1:cfg.bays, l in 1:cfg.levels
            slot = rack_slot_at(rack, b, l, d)
            occupied = slot !== nothing && slot.entity_id != UInt64(0)
            cell_col = pal.empty_slot
            lbl_txt  = ""
            txt_col  = pal.subtext

            if occupied
                if mode === :sku
                    cell_col = get(sku_color, slot.sku, pal.accent)
                    lbl_txt  = isempty(slot.sku) ? "#$(slot.entity_id)" : slot.sku
                    txt_col  = :white
                elseif mode === :dwell
                    dw = slot.stored_at >= 0.0 ? max(0.0, max_t - slot.stored_at) : 0.0
                    f  = clamp(dw / max_dwell, 0.0, 1.0)
                    cell_col = RGBf(0.18 + 0.72 * f, 0.62 - 0.36 * f, 0.80 - 0.62 * f)
                    lbl_txt  = "$(round(dw; digits=0))s"
                    txt_col  = f > 0.45 ? :white : RGBf(0.10, 0.12, 0.16)
                else
                    cell_col = pal.rack
                    lbl_txt  = isempty(slot.sku) ? "OCC" : slot.sku
                    txt_col  = :white
                end
            end

            poly!(ax, Rect2f(b - 0.5 + gap, l - 0.5 + gap, 1.0 - 2 * gap, 1.0 - 2 * gap);
                  color = cell_col, strokecolor = pal.border, strokewidth = 1.0)
            if show_text && !isempty(lbl_txt)
                short_lbl = length(lbl_txt) > 8 ? first(lbl_txt, 7) * "…" : lbl_txt
                text!(ax, Float64(b), Float64(l); text = short_lbl,
                      align = (:center, :center), color = txt_col, fontsize = 9, font = :bold)
            end
        end

        ax.xticks = (collect(1.0:cfg.bays), ["B$b" for b in 1:cfg.bays])
        ax.yticks = (collect(1.0:cfg.levels), ["L$l" for l in 1:cfg.levels])
        xlims!(ax, 0.45, cfg.bays + 0.55)
        ylims!(ax, 0.45, cfg.levels + 0.55)
        colsize!(fig.layout, d, Relative(1.0 / cfg.depth))
    end

    # Legend
    if mode === :sku && !isempty(skus)
        elems = [PolyElement(color = sku_color[s], strokecolor = pal.border) for s in skus]
        push!(elems, PolyElement(color = pal.empty_slot, strokecolor = pal.border))
        Legend(fig[2, :], elems, vcat(skus, ["Empty"]);
               orientation = :horizontal, framevisible = false, labelcolor = pal.text, labelsize = 10)
    elseif mode === :dwell
        elems = [
            PolyElement(color = RGBf(0.18, 0.62, 0.80), strokecolor = pal.border),
            PolyElement(color = RGBf(0.54, 0.44, 0.49), strokecolor = pal.border),
            PolyElement(color = RGBf(0.90, 0.26, 0.18), strokecolor = pal.border),
            PolyElement(color = pal.empty_slot, strokecolor = pal.border),
        ]
        Legend(fig[2, :], elems, ["Fresh (0s)", "Mid Dwell", "Oldest ($(round(Int, max_dwell))s)", "Empty"];
               orientation = :horizontal, framevisible = false, labelcolor = pal.text, labelsize = 10)
    else
        elems = [
            PolyElement(color = pal.rack, strokecolor = pal.border),
            PolyElement(color = pal.empty_slot, strokecolor = pal.border),
        ]
        Legend(fig[2, :], elems, ["Occupied", "Open Slot"];
               orientation = :horizontal, framevisible = false, labelcolor = pal.text, labelsize = 10)
    end
    return fig
end

# ── 9. plot_path_network ──────────────────────────────────────────────────────

function SimDES.plot_path_network(net::PathNetworkRuntime;
                                  fleet = nothing,
                                  pools = nothing,
                                  show_labels::Bool = true,
                                  title::AbstractString = "Material Handling Path Network ($(net.id))",
                                  resolution::Tuple{Int, Int} = (920, 560),
                                  theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    ax  = Axis(fig[1, 1]; title = String(title), titlesize = 15,
               xlabel = "X (m)", ylabel = "Y (m)", aspect = DataAspect())
    _style_axis!(ax, pal; hide_top_right = false)

    if isempty(net.nodes)
        text!(ax, 0.0, 0.0; text = "Empty path network", align = (:center, :center),
              color = pal.subtext, fontsize = 12)
        return fig
    end

    xs = Float64[nd.pos[1] for nd in net.nodes]
    ys = Float64[nd.pos[2] for nd in net.nodes]
    span = max(1.0, hypot(maximum(xs) - minimum(xs), maximum(ys) - minimum(ys)))
    tick_len = 0.045 * span

    # Draw edges
    has_1w = false
    has_2w = false
    has_blk = false
    for e in net.edges
        u = net.nodes[e.from_idx]
        v = net.nodes[e.to_idx]
        x1, y1 = u.pos[1], u.pos[2]
        x2, y2 = v.pos[1], v.pos[2]
        if e.blocked
            has_blk = true
            lines!(ax, [x1, x2], [y1, y2]; color = pal.danger, linewidth = 2.6, linestyle = :dash)
            scatter!(ax, [0.5 * (x1 + x2)], [0.5 * (y1 + y2)];
                     color = pal.danger, marker = :xcross, markersize = 12)
        elseif e.bidirectional
            has_2w = true
            lines!(ax, [x1, x2], [y1, y2]; color = pal.edge, linewidth = 2.4)
        else
            has_1w = true
            dx = x2 - x1; dy = y2 - y1
            d = hypot(dx, dy)
            if d > 1e-6
                sx = x1 + 0.10 * dx; sy = y1 + 0.10 * dy
                ex = x2 - 0.14 * dx; ey = y2 - 0.14 * dy
                _render_arrow2d!(ax, [sx], [sy], [ex - sx], [ey - sy];
                                 color = pal.combiner, linewidth = 2.2, tipsize = 11.0)
            end
        end
    end

    # Draw nodes by role
    role_style = Dict{Symbol, Tuple{Symbol, RGBf}}(
        :dock           => (:rect, pal.accent),
        :charge_station => (:diamond, RGBf(0.18, 0.66, 0.38)),
        :home_park      => (:utriangle, pal.sink),
        :control_point  => (:hexagon, pal.diverter),
        :waypoint       => (:circle, pal.subtext),
    )

    below_label_pts = Tuple{Float64, Float64}[]
    for nd in net.nodes
        mk, col = get(role_style, nd.role, (:circle, pal.subtext))
        scol = nd.blocked ? pal.danger : pal.panel_bg
        sw   = nd.blocked ? 2.5 : 1.2
        msz  = nd.role === :waypoint ? 10 : 14
        scatter!(ax, [nd.pos[1]], [nd.pos[2]]; color = col, marker = mk,
                 markersize = msz, strokecolor = scol, strokewidth = sw)

        # Dock approach orientation tick
        if isfinite(nd.approach_yaw_rad)
            tx = nd.pos[1] + tick_len * cos(nd.approach_yaw_rad)
            ty = nd.pos[2] + tick_len * sin(nd.approach_yaw_rad)
            lines!(ax, [nd.pos[1], tx], [nd.pos[2], ty]; color = col, linewidth = 2.0)
        end

        if show_labels
            has_up_edge = false
            has_dn_edge = false
            for e in net.edges
                other = e.from_idx == nd.idx ? net.nodes[e.to_idx] :
                        e.to_idx == nd.idx ? net.nodes[e.from_idx] : nothing
                other === nothing && continue
                dx_e = abs(other.pos[1] - nd.pos[1])
                dy_e = other.pos[2] - nd.pos[2]
                if dy_e > 0.05 * span && dx_e < 0.35 * abs(dy_e)
                    has_up_edge = true
                elseif dy_e < -0.05 * span && dx_e < 0.35 * abs(dy_e)
                    has_dn_edge = true
                end
            end
            place_below = has_up_edge && !has_dn_edge && !(isfinite(nd.approach_yaw_rad) && sin(nd.approach_yaw_rad) < -0.5)
            if place_below
                push!(below_label_pts, (Float64(nd.pos[1]), Float64(nd.pos[2])))
                text!(ax, nd.pos[1], nd.pos[2] - 0.045 * span; text = nd.id,
                      align = (:center, :top), color = pal.text, fontsize = 9, font = :bold)
            else
                lbl_dy = (isfinite(nd.approach_yaw_rad) && sin(nd.approach_yaw_rad) > 0.5) ? 0.068 * span : 0.042 * span
                text!(ax, nd.pos[1], nd.pos[2] + lbl_dy; text = nd.id,
                      align = (:center, :bottom), color = pal.text, fontsize = 9, font = :bold)
            end
        end
    end

    # Overlay transporter fleets
    fleets_vec = fleet === nothing ? TransporterRuntime[] :
                 (fleet isa TransporterRuntime ? [fleet] : collect(fleet))
    has_vehicles = false
    y_mid = 0.5 * (minimum(ys) + maximum(ys))
    for fl in fleets_vec
        for v in fl.vehicles
            has_vehicles = true
            vcol = v.state === :charging ? RGBf(0.18, 0.66, 0.38) :
                   v.state === :traveling_loaded ? pal.diverter :
                   v.state === :waiting_driver ? RGBf(0.90, 0.66, 0.12) : pal.accent
            scatter!(ax, [v.pos[1]], [v.pos[2]]; color = vcol, marker = :rect,
                     markersize = 17, strokecolor = :white, strokewidth = 1.6)
            lbl = fl.battery_enabled ? "$(v.vehicle_id) ($(round(Int, v.battery_pct))%)" : v.vehicle_id
            near_below = any(p -> hypot(v.pos[1] - p[1], v.pos[2] - p[2]) < 0.08 * span, below_label_pts)
            dy_off = near_below ? 0.095 * span : 0.045 * span
            dx_off = v.pos[2] > y_mid ? 0.035 * span : 0.0
            halign = v.pos[2] > y_mid ? :left : :center
            text!(ax, v.pos[1] + dx_off, v.pos[2] - dy_off; text = lbl,
                  align = (halign, :top), color = vcol, fontsize = 9, font = :bold)
        end
    end

    # Overlay walking resource pools
    pools_vec = pools === nothing ? ResourcePoolRuntime[] :
                (pools isa ResourcePoolRuntime ? [pools] : collect(pools))
    has_ops = false
    for p in pools_vec
        for u in p.units
            has_ops = true
            scatter!(ax, [u.pos[1]], [u.pos[2]]; color = RGBf(0.18, 0.66, 0.38),
                     marker = :star5, markersize = 16, strokecolor = :white, strokewidth = 1.2)
            dx_off = u.pos[2] > y_mid ? -0.035 * span : 0.0
            halign = u.pos[2] > y_mid ? :right : :center
            text!(ax, u.pos[1] + dx_off, u.pos[2] - 0.045 * span; text = u.unit_id,
                  align = (halign, :top), color = RGBf(0.18, 0.66, 0.38), fontsize = 9, font = :bold)
        end
    end

    # Legend
    elems = Any[]
    lbls  = String[]
    if has_2w
        push!(elems, LineElement(color = pal.edge, linewidth = 2.4)); push!(lbls, "2-Way Edge")
    end
    if has_1w
        push!(elems, LineElement(color = pal.combiner, linewidth = 2.2)); push!(lbls, "1-Way Edge")
    end
    if has_blk
        push!(elems, LineElement(color = pal.danger, linewidth = 2.4, linestyle = :dash)); push!(lbls, "Blocked Aisle")
    end
    push!(elems, MarkerElement(color = pal.accent, marker = :rect, markersize = 11)); push!(lbls, "Station Dock")
    push!(elems, MarkerElement(color = RGBf(0.18, 0.66, 0.38), marker = :diamond, markersize = 11)); push!(lbls, "Charge Pad")
    if has_vehicles
        push!(elems, MarkerElement(color = pal.diverter, marker = :rect, markersize = 13, strokecolor = :white)); push!(lbls, "Vehicle")
    end
    if has_ops
        push!(elems, MarkerElement(color = RGBf(0.18, 0.66, 0.38), marker = :star5, markersize = 13)); push!(lbls, "Operator")
    end
    Legend(fig[2, 1], elems, lbls; orientation = :horizontal, framevisible = false,
           labelcolor = pal.text, labelsize = 10, nbanks = 1)

    xmin, xmax = extrema(xs)
    ymin, ymax = extrema(ys)
    pad = max(1.2, 0.16 * span)
    limits!(ax, xmin - pad, xmax + pad, ymin - pad, ymax + pad)
    return fig
end

# ── 10. plot_dashboard ────────────────────────────────────────────────────────

function SimDES.plot_dashboard(world::SimWorld, configs;
                               trace::Union{Nothing, SimTrace} = nothing,
                               names::AbstractDict = Dict{Int, String}(),
                               title::AbstractString = "SimDES Simulation Dashboard",
                               resolution::Tuple{Int, Int} = (1340, 840),
                               theme::Symbol = :hermes_light)
    cfgs = _normalize_configs(configs)
    pal  = _palette(theme)
    fig  = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 20)
    Label(fig[0, 1:2], String(title); color = pal.text, fontsize = 18, font = :bold, tellwidth = false)

    # Top-Left: Utilization-colored network DAG
    ax_net = Axis(fig[1, 1]; title = "Network Topology & Live Utilization", titlesize = 13, aspect = DataAspect())
    _draw_simplot!(ax_net, cfgs; world = world, layout = :dag, names = names, theme = theme)

    # Top-Right: 7-State Residency & Bottlenecks
    ax_bn = Axis(fig[1, 2]; title = "7-State Station Breakdown & Bottlenecks", titlesize = 13)
    present_bn = _draw_station_states!(ax_bn, world; names = names, sort_by = :bottleneck,
                                       show_scores = true, theme = theme)

    # Bottom-Left: Queue History (if traced) or KPI Scorecard
    if trace !== nothing && !isempty(trace.queue_times)
        ax_q = Axis(fig[2, 1]; title = "Queue Occupancy Q(t)", titlesize = 13)
        has_q = _draw_queue_history!(ax_q, trace; names = names, theme = theme)
        has_q && axislegend(ax_q; position = :rt, framecolor = pal.border,
                            backgroundcolor = (pal.panel_bg, 0.90), labelcolor = pal.text, labelsize = 9)
    else
        ax_kpi = Axis(fig[2, 1]; title = "System KPI Summary", titlesize = 13)
        _style_axis!(ax_kpi, pal; hide_top_right = false)
        hidedecorations!(ax_kpi)
        sys_zs = get_system_zone_stats_fast(world)
        use_sys = sys_zs !== nothing && sys_zs.total_departures > 0
        sm = sim_summary(use_sys ? sys_zs : world.stats)
        tp = haskey(sm, :throughput) ? Float64(sm.throughput) :
             (world.time > 0.0 ? sm.total_departures / world.time : 0.0)
        L_sys = use_sys ? sum(mean_queue_length(zs) for (z, zs) in world.zone_stats if z > 0; init = sm.L) : sm.L
        ok_ll, err_ll = check_littles_law((L = L_sys, W = sm.W, throughput = tp))
        bn = compute_bottleneck_scores(world)
        top_str = isempty(bn) ? "N/A" : begin
            top_id = argmax(bn)
            "$(_zone_label(top_id, names)) ($(round(bn[top_id]; digits=1))%)"
        end
        ll_str = isnan(err_ll) ? "N/A" : "$(ok_ll ? "PASS" : "Transient") ($(round(100 * err_ll; digits=1))% diff)"
        kpi_lines = [
            "Sim Horizon:      $(round(world.time; digits=2)) s",
            "System Exits:     $(sm.total_departures)",
            "Throughput λ:     $(round(tp; sigdigits=4)) / s",
            "Mean WIP (L):     $(round(L_sys; sigdigits=4))",
            "Mean Sojourn (W): $(round(sm.W; sigdigits=4)) s",
            "Little's Law:     $ll_str",
            "Top Bottleneck:   $top_str",
        ]
        text!(ax_kpi, 0.06, 0.88; text = join(kpi_lines, "\n"),
              align = (:left, :top), color = pal.text, fontsize = 12, font = :regular)
        limits!(ax_kpi, 0, 1, 0, 1)
    end

    # Bottom-Right: 7-State Gantt (if traced) or Bottleneck Legend / Throughput Bars
    present_g = Symbol[]
    if trace !== nothing && !isempty(zone_gantt_records(trace))
        ax_g = Axis(fig[2, 2]; title = "7-State Station Timeline (Gantt)", titlesize = 13)
        present_g = _draw_gantt!(ax_g, zone_gantt_records(trace); names = names, theme = theme)
    else
        ax_tp = Axis(fig[2, 2]; title = "Station Departures", titlesize = 13, ylabel = "Completed Items")
        _style_axis!(ax_tp, pal)
        ax_tp.xgridvisible = false
        zids = sort(Int[z for z in keys(world.zone_stats) if z > 0])
        if !isempty(zids)
            deps = Float64[world.zone_stats[z].total_departures for z in zids]
            xs = collect(1.0:length(zids))
            barplot!(ax_tp, xs, deps; color = (pal.accent, 0.80), strokecolor = pal.accent, width = 0.55)
            ax_tp.xticks = (xs, [_zone_label(z, names) for z in zids])
        end
    end

    # Shared compact bottom legend for 7-state colors
    all_states = [s for s in _STATE_ORDER if (s in present_bn || s in present_g)]
    if !isempty(all_states)
        elems  = [PolyElement(color = _state_color(s, pal), strokecolor = pal.border, strokewidth = 0.6)
                  for s in all_states]
        labels = [_STATE_LABELS[s] for s in all_states]
        Legend(fig[3, 1:2], elems, labels; orientation = :horizontal, framevisible = false,
               labelcolor = pal.text, labelsize = 10, nbanks = 1)
    end

    return fig
end

# ── 11. animate_sim ───────────────────────────────────────────────────────────

function SimDES.animate_sim(trajectory_snapshots::AbstractVector{<:NamedTuple};
                            resolution::Tuple{Int, Int} = (800, 500),
                            title::AbstractString = "Simulation Flow Animation",
                            theme::Symbol = :hermes_light)
    pal = _palette(theme)
    fig = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    step_idx = Observable(1)

    t_title = lift(step_idx) do idx
        if isempty(trajectory_snapshots) || idx < 1 || idx > length(trajectory_snapshots)
            return String(title)
        end
        snap = trajectory_snapshots[idx]
        t_val = haskey(snap, :t) ? round(Float64(snap.t); digits = 2) : 0.0
        return "$(title)  (t = $(t_val) s)"
    end

    ax = Axis(fig[1, 1]; title = t_title, titlesize = 14,
              xlabel = "X (m)", ylabel = "Y (m)", aspect = DataAspect())
    _style_axis!(ax, pal; hide_top_right = false)

    points = lift(step_idx) do idx
        if isempty(trajectory_snapshots) || idx < 1 || idx > length(trajectory_snapshots)
            return Point2f[]
        end
        snap = trajectory_snapshots[idx]
        if haskey(snap, :items)
            return Point2f[Point2f(Float32(it.x), Float32(it.y)) for it in snap.items]
        end
        return Point2f[]
    end

    scatter!(ax, points; color = pal.accent, markersize = 14, strokecolor = :white, strokewidth = 1.0)
    return (fig, step_idx)
end

function SimDES.animate_sim(trace::SimTrace, configs;
                            names::AbstractDict = Dict{Int, String}(),
                            resolution::Tuple{Int, Int} = (920, 480),
                            title::AbstractString = "SimDES Live Flow Replay",
                            theme::Symbol = :hermes_light)
    cfgs = _normalize_configs(configs)
    pal  = _palette(theme)
    fig  = Figure(size = resolution, backgroundcolor = pal.bg, figure_padding = 18)
    step_idx = Observable(1)

    t_title = lift(step_idx) do idx
        if isempty(trace.snapshots) || idx < 1 || idx > length(trace.snapshots)
            return String(title)
        end
        snap = trace.snapshots[idx]
        return "$(title)  (t = $(round(snap.t; digits=2)) s)"
    end

    ax = Axis(fig[1, 1]; title = t_title, titlesize = 14, aspect = DataAspect())
    _draw_simplot!(ax, cfgs; layout = :dag, names = names, theme = theme)

    edges = _extract_edges(cfgs, nothing)
    xs, ys = _compute_dag_coords(length(cfgs), edges, :dag)
    id_to_xy = Dict{Int, Tuple{Float64, Float64}}(cfgs[i].id => (xs[i], ys[i]) for i in eachindex(cfgs))

    # Live WIP badge positions & texts overlaid on each station
    badge_pts = Point2f[Point2f(Float32(xs[i]), Float32(ys[i] - 0.85)) for i in eachindex(cfgs)]
    badge_txts = lift(step_idx) do idx
        if isempty(trace.snapshots) || idx < 1 || idx > length(trace.snapshots)
            return ["WIP: 0" for _ in cfgs]
        end
        zc = trace.snapshots[idx].zone_counts
        return ["WIP: $(get(zc, c.id, 0))" for c in cfgs]
    end
    text!(ax, badge_pts; text = badge_txts, align = (:center, :top),
          color = pal.accent, fontsize = 10, font = :bold)

    # Active conveyor / entity dots mapped along their zone's card span
    item_pts = lift(step_idx) do idx
        if isempty(trace.snapshots) || idx < 1 || idx > length(trace.snapshots)
            return Point2f[]
        end
        pts = Point2f[]
        for it in trace.snapshots[idx].items
            haskey(id_to_xy, it.zone_id) || continue
            cx, cy = id_to_xy[it.zone_id]
            px = cx - 0.95 + 1.90 * clamp(it.progress, 0.0, 1.0)
            push!(pts, Point2f(Float32(px), Float32(cy - 0.14)))
        end
        return pts
    end
    scatter!(ax, item_pts; color = pal.diverter, marker = :rect,
             markersize = 10, strokecolor = :white, strokewidth = 0.8)

    return (fig, step_idx)
end

end # module SimDESMakieExt
