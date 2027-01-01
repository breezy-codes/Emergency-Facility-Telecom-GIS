using Serialization, CSV, DataFrames

default(
    fontfamily="Computer Modern",
    markersize=4,
    titlefontsize=15,
    guidefontsize=11,
    tickfontsize=11,
    legendfontsize=9,
    legendtitlefontsize=10,
    framestyle=:box,
    dpi=300,
)

Plots.scalefontsizes(1.8)

function export_psrlg_datasets(; psrlg_dir=joinpath(OUTPUT_DIR, "psrlg"), out_dir=joinpath(OUTPUT_DIR, "psrlg_dataset"))
    mkpath(out_dir)
    all_sites = deserialize(joinpath(psrlg_dir, "sites_power_mapped.jls"))

    for state in STATES
        facilities = load_evacuation_facilities(EVACUATION_PATHS[Symbol(state)], state)
        sites = filter(r -> r.state == state, all_sites)

        for hazard in STATE_HAZARDS[state]
            mat = deserialize(joinpath(psrlg_dir, "psrlg_$(lowercase(state))_$(lowercase(hazard)).jls"))
            π_y = 1.0 / mat.n_events

            # 1. Event-level PSRLG list (only events that hit at least one facility or site)
            event_rows = NamedTuple[]
            for (yi, eid) in enumerate(mat.event_ids)
                fac_idx = findall(@view mat.fac_hits[:, yi])
                site_idx = findall(@view mat.site_hits[:, yi])
                pwr_idx = findall(@view mat.site_pwr_hits[:, yi])
                (isempty(fac_idx) && isempty(site_idx) && isempty(pwr_idx)) && continue

                push!(event_rows, (
                    event_id=eid,
                    state=state,
                    hazard=hazard,
                    event_probability=π_y,
                    n_facilities_hit=length(fac_idx),
                    n_sites_hit=length(site_idx),
                    n_sites_pwr_hit=length(pwr_idx),
                    facility_ids=join(facilities.facility_id[fac_idx], ";"),
                    telecom_site_ids=join(sites.asset_id[site_idx], ";"),
                    telecom_site_pwr_ids=join(sites.asset_id[pwr_idx], ";"),
                ))
            end
            CSV.write(joinpath(out_dir, "psrlg_list_$(lowercase(state))_$(lowercase(hazard)).csv"), DataFrame(event_rows))

            # 2. Pairwise co-occurrence counts (facility × site pairs hit together at least once)
            pair_rows = NamedTuple[]
            for fi in 1:nrow(facilities)
                f_hits = @view mat.fac_hits[fi, :]
                nf = count(f_hits)
                nf == 0 && continue
                for si in 1:nrow(sites)
                    s_hits = @view mat.site_hits[si, :]
                    sp_hits = @view mat.site_pwr_hits[si, :]
                    both = count(f_hits .& s_hits)
                    both_pwr = count(f_hits .& sp_hits)
                    (both == 0 && both_pwr == 0) && continue

                    push!(pair_rows, (
                        state=state,
                        hazard=hazard,
                        facility_id=facilities.facility_id[fi],
                        asset_id=sites.asset_id[si],
                        n_events=mat.n_events,
                        n_facility_hits=nf,
                        n_site_hits=count(s_hits),
                        n_co_hits=both,
                        n_co_hits_pwr=both_pwr,
                    ))
                end
            end
            CSV.write(joinpath(out_dir, "psrlg_cooccurrence_$(lowercase(state))_$(lowercase(hazard)).csv"), DataFrame(pair_rows))

            @info "Exported PSRLG dataset" state=state hazard=hazard events=length(event_rows) pairs=length(pair_rows)
        end
    end
end


function save_psrlg_combined_figure(; in_dir=joinpath(OUTPUT_DIR, "psrlg_dataset"), psrlg_dir=joinpath(OUTPUT_DIR, "psrlg"))
    all_sites = deserialize(joinpath(psrlg_dir, "sites_power_mapped.jls"))
    combos = [(s, h) for s in STATES for h in STATE_HAZARDS[s]]

    labels = String[]
    n_events_active = Int[]
    n_events_co = Int[]
    pair_tel = Int[]
    pair_pwr = Int[]
    counts = Matrix{Int}(undef, 0, 4)

    for (s, h) in combos
        ev_path = joinpath(in_dir, "psrlg_list_$(lowercase(s))_$(lowercase(h)).csv")
        pr_path = joinpath(in_dir, "psrlg_cooccurrence_$(lowercase(s))_$(lowercase(h)).csv")
        mat_path = joinpath(psrlg_dir, "psrlg_$(lowercase(s))_$(lowercase(h)).jls")
        (isfile(ev_path) && isfile(pr_path) && isfile(mat_path)) || continue

        ev = CSV.read(ev_path, DataFrame)
        pr = CSV.read(pr_path, DataFrame)
        mat = deserialize(mat_path)
        sites = filter(r -> r.state == s, all_sites)

        c_direct = 0
        c_sub = 0
        c_line = 0
        c_both = 0
        for yi in 1:mat.n_events
            fac_hit_idx = findall(@view mat.fac_hits[:, yi])
            isempty(fac_hit_idx) && continue
            n_f = length(fac_hit_idx)
            for si in 1:nrow(sites)
                sub_i = sites.nearest_substation_idx[si]
                line_i = sites.nearest_powerline_seg_idx[si]
                hit_site = mat.site_hits[si, yi]
                hit_sub = mat.sub_hits[sub_i, yi]
                hit_line = mat.line_hits[line_i, yi]
                if hit_site
                    c_direct += n_f
                elseif hit_sub && hit_line
                    c_both += n_f
                elseif hit_sub
                    c_sub += n_f
                elseif hit_line
                    c_line += n_f
                end
            end
        end

        push!(labels, "$(s) $(uppercasefirst(lowercase(h)))")
        push!(n_events_active, nrow(ev))
        push!(n_events_co, count(r -> r.n_facilities_hit > 0 && r.n_sites_hit > 0, eachrow(ev)))
        push!(pair_tel, isempty(pr) ? 0 : sum(pr.n_co_hits))
        push!(pair_pwr, isempty(pr) ? 0 : sum(pr.n_co_hits_pwr))
        counts = vcat(counts, [c_direct c_sub c_line c_both])
    end

    isempty(labels) && (@warn "No PSRLG data found"; return nothing)

    fmt_int(x::Integer) = replace(string(x), r"(?<=\d)(?=(\d{3})+$)" => ",")
    y = collect(eachindex(labels))
    max_ev = 52
    max_pr = 11000.0
    pr_ticks = 0:2000:10000

    # Panel 1: Active PSRLG events
    p_ev = groupedbar(
        y, hcat(n_events_active, n_events_co);
        orientation=:horizontal, bar_position=:dodge,
        yticks=(y, labels), ylims=(0.45, length(labels) + 0.55), xlims=(0, max_ev),
        xlabel="Hazard events",
        label=["Any hit" "Co-hit"],
        color=["#79B8A9" "#DD82B9"], linecolor=:black, linewidth=0.8,
        legend=:outertop, legend_columns=2, grid=:x,
        fontfamily="Computer Modern", guidefontsize=13, tickfontsize=11, legendfontsize=10,
        left_margin=3Plots.mm, right_margin=-3Plots.mm, top_margin=0Plots.mm, bottom_margin=11Plots.mm,
    )
    for (i, (a, c)) in enumerate(zip(n_events_active, n_events_co))
        co_pct = a > 0 ? round(100.0 * c / a; digits=1) : 0.0
        annotate!(p_ev, a + max_ev * 0.015, y[i] - 0.2, text("$(fmt_int(a))", font(10, "Computer Modern", :black), :left))
        annotate!(p_ev, c + max_ev * 0.015, y[i] + 0.2, text("$(fmt_int(c)) ($(co_pct)%)", font(10, "Computer Modern", :black), :left))
    end

    # Panel 2: Pairwise co-occurrences
    p_pr = groupedbar(
        y, hcat(pair_tel, pair_pwr);
        orientation=:horizontal, bar_position=:dodge,
        yticks=(y, fill("", length(labels))), xticks=(pr_ticks, fmt_int.(pr_ticks)),
        ylims=(0.45, length(labels) + 0.55), xlims=(0, max_pr),
        xlabel="Pairwise co-hit counts",
        label=["Telecom only" "Power-dependent"],
        color=["#A07ECC" "#FFC107"], linecolor=:black, linewidth=0.8,
        legend=:outertop, legend_columns=2, grid=:x,
        fontfamily="Computer Modern", guidefontsize=13, tickfontsize=11, legendfontsize=10,
        left_margin=-3Plots.mm, right_margin=-3Plots.mm, top_margin=0Plots.mm, bottom_margin=11Plots.mm,
    )
    for (i, (t, p)) in enumerate(zip(pair_tel, pair_pwr))
        mult = t > 0 ? round(p / t; digits=1) : 0.0
        pwr_lbl = t > 0 ? "$(fmt_int(p)) (×$(mult))" : "$(fmt_int(p))"
        if t > 8000
            annotate!(p_pr, t - max_pr * 0.015, y[i] - 0.2, text("$(fmt_int(t))", font(10, "Computer Modern", :black), :right))
        else
            annotate!(p_pr, t + max_pr * 0.015, y[i] - 0.2, text("$(fmt_int(t))", font(10, "Computer Modern", :black), :left))
        end
        if p > 8000
            annotate!(p_pr, p - max_pr * 0.015, y[i] + 0.2, text(pwr_lbl, font(10, "Computer Modern", :black), :right))
        else
            annotate!(p_pr, p + max_pr * 0.015, y[i] + 0.2, text(pwr_lbl, font(10, "Computer Modern", :black), :left))
        end
    end

    # Panel 3: Co-exposure pathway breakdown
    totals = max.(1, vec(sum(counts; dims=2)))
    pcts = 100.0 .* counts ./ totals
    cat_labels = ["Fac+Tower" "Fac+Sub" "Fac+Line" "Fac+Sub+Line"]
    cat_colors = ["#9F7DCC", "#DD81B9", "#7AB5A6", "#FFC107"]

    p_br = plot(;
        xlabel="Share of co-exposed event-hits (%)",
        yticks=(y, fill("", length(labels))), xticks=0:20:100,
        xlims=(0, 100), ylims=(0.45, length(labels) + 0.55),
        legend=:outertop, legend_columns=4, grid=:x,
        fontfamily="Computer Modern", guidefontsize=13, tickfontsize=11, legendfontsize=10,
        left_margin=-3Plots.mm, right_margin=2Plots.mm, top_margin=0Plots.mm, bottom_margin=11Plots.mm,
    )
    ann = Tuple{Float64,Float64,Plots.PlotText}[]
    for j in 1:4
        left = j == 1 ? zeros(Float64, length(labels)) : vec(sum(pcts[:, 1:(j-1)]; dims=2))
        right = left .+ pcts[:, j]
        labeled = false
        for i in eachindex(labels)
            w = right[i] - left[i]
            w <= 0 && continue
            plot!(p_br, [left[i], right[i], right[i], left[i]], [i - 0.34, i - 0.34, i + 0.34, i + 0.34];
                seriestype=:shape, fillcolor=cat_colors[j], linecolor=:black, linewidth=0.8,
                label=(!labeled ? cat_labels[j] : ""))
            labeled = true
            cx = left[i] + w / 2
            fsize = w < 8.0 ? 10 : 11
            lbl = "$(round(w; digits=1))%\n(n=$(fmt_int(counts[i, j])))"
            push!(ann, (cx, Float64(i), text(lbl, font(fsize, "Computer Modern", :black), :center)))
        end
    end
    annotate!(p_br, ann)

    p_all = plot(p_ev, p_pr, p_br; layout=grid(1, 3; widths=[0.22, 0.24, 0.54]), link=:y, size=(1600, 400), margin=0Plots.mm, bottom_margin=11Plots.mm)

    out_path = joinpath(OUTPUT_DIR, "psrlg_dataset", "psrlg_combined_summary.png")
    savefig(p_all, out_path)
    @info "Saved combined PSRLG figure" out_path=out_path
    return p_all
end


export_psrlg_datasets()
save_psrlg_combined_figure()