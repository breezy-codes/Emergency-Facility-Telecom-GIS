using Serialization

const RESULTS_PATH = joinpath(ANALYSIS_DIR, "all_results.csv")

const METRICS = [
    (:normal_coverage_probability, "Normal coverage probability"),
    (:no_coverage_probability, "No coverage probability"),
    (:fire_continuity_probability, "Fire continuity probability"),
    (:flood_continuity_probability, "Flood continuity probability"),
    (:fire_cutoff_probability, "Fire cutoff probability"),
    (:flood_cutoff_probability, "Flood cutoff probability"),
    (:fire_facility_failure_probability, "Fire facility failure probability"),
    (:flood_facility_failure_probability, "Flood facility failure probability"),
    (:fire_asset_failure_probability, "Fire asset failure probability"),
    (:flood_asset_failure_probability, "Flood asset failure probability"),
    (:fire_joint_risk_probability, "Fire joint risk probability"),
    (:flood_joint_risk_probability, "Flood joint risk probability"),
    (:fire_redundancy_aware_risk_score, "Fire redundancy-aware risk score"),
    (:flood_redundancy_aware_risk_score, "Flood redundancy-aware risk score"),
]

mkpath(PLOT_PAPER_DIR)
default(
    fontfamily="Computer Modern",
    markersize=4,
    titlefontsize=15,
    guidefontsize=11,
    tickfontsize=11,
    legendfontsize=9,
    legendtitlefontsize=10,
    grid=true,
    framestyle=:box,
    dpi=300,
)

Plots.scalefontsizes(1.8)

facility_coordinates = joinpath(ANALYSIS_DIR, "facility_coordinates.csv")
telecom_asset_coordinates = joinpath(ANALYSIS_DIR, "telecom_asset_coordinates.csv")
facility_coordinates = CSV.read(facility_coordinates, DataFrame)
telecom_asset_coordinates = CSV.read(telecom_asset_coordinates, DataFrame)

function load_results(; power_dependency="telecom_only")
    combined_path = joinpath(ANALYSIS_DIR, "all_results.csv")
    isfile(combined_path) || error("Results CSV not found: $combined_path")

    df = CSV.read(combined_path, DataFrame)

    # Validate required columns.
    required = [
        :facility_id, :state, :facility_name, :scenario,
        :power_dependency, :analysis_period_years, :hazards,
        :fire_occurrence_probability, :flood_occurrence_probability,
        :normal_coverage_probability, :no_coverage_probability,
        :fire_continuity_probability, :flood_continuity_probability,
        :fire_cutoff_probability, :flood_cutoff_probability,
        :fire_facility_failure_probability, :flood_facility_failure_probability,
        :fire_asset_failure_probability, :flood_asset_failure_probability,
        :fire_effective_asset_count, :flood_effective_asset_count,
        :fire_redundancy_risk, :flood_redundancy_risk,
        :fire_joint_risk_probability, :flood_joint_risk_probability,
        :fire_redundancy_aware_risk_score, :flood_redundancy_aware_risk_score
    ]

    missing_columns = setdiff(required, Symbol.(names(df)))
    isempty(missing_columns) || error("Results CSV missing columns: $(join(missing_columns, ", "))")

    # Normalise categorical columns.
    df.scenario = titlecase.(strip.(string.(df.scenario)))
    df.state = uppercase.(strip.(string.(df.state)))
    df.power_dependency = lowercase.(strip.(string.(df.power_dependency)))
    df.hazards = [join(sort(strip.(split(string(h), ";"))), ";") for h in df.hazards]

    # Filter to requested power dependency mode (pass `nothing` to keep both).
    if power_dependency !== nothing
        mode = lowercase(strip(string(power_dependency)))
        df = filter(row -> row.power_dependency == mode, df)
    end

    # Convert analysis periods to integers.
    df.analysis_period_years = [ismissing(x) ? throw(ArgumentError("Missing analysis period in results")) : x isa Integer ? Int(x) : something(tryparse(Int, strip(string(x))), throw(ArgumentError("Invalid analysis period: $x"))) for x in df.analysis_period_years]

    # Convert configured metrics and probability columns to Float64.
    probability_metrics = [
        :fire_occurrence_probability, :flood_occurrence_probability,
        :normal_coverage_probability, :no_coverage_probability,
        :fire_continuity_probability, :flood_continuity_probability,
        :fire_cutoff_probability, :flood_cutoff_probability,
        :fire_facility_failure_probability, :flood_facility_failure_probability,
        :fire_asset_failure_probability, :flood_asset_failure_probability,
        :fire_redundancy_risk, :flood_redundancy_risk,
        :fire_joint_risk_probability, :flood_joint_risk_probability,
        :fire_redundancy_aware_risk_score, :flood_redundancy_aware_risk_score
    ]

    count_metrics = [
        :fire_effective_asset_count, :flood_effective_asset_count
    ]

    configured_metrics = collect(first.(METRICS))
    numeric_metrics = unique(vcat(configured_metrics, probability_metrics, count_metrics))

    for metric in numeric_metrics
        if metric in propertynames(df)
            df[!, metric] = [ismissing(x) ? NaN : x isa Real ? Float64(x) : something(tryparse(Float64, strip(string(x))), NaN) for x in df[!, metric]]
        elseif metric in configured_metrics
            error("Results CSV missing metric column: $metric")
        end
    end

    # Validate probability and risk score ranges.
    for metric in probability_metrics
        metric in propertynames(df) || continue
        all(x -> isnan(x) || (isfinite(x) && 0 <= x <= 1), df[!, metric]) || throw(ArgumentError("Invalid probabilities or risk scores in column: $metric"))
    end

    # Validate effective asset counts.
    for metric in count_metrics
        all(x -> isnan(x) || (isfinite(x) && x >= 0), df[!, metric]) || throw(ArgumentError("Invalid effective asset counts in column: $metric"))
    end

    # Validate state configuration.
    invalid_states = setdiff(unique(df.state), collect(keys(STATE_HAZARDS)))
    isempty(invalid_states) || error("Results contain states not configured in STATE_HAZARDS: $(join(invalid_states, ", "))")

    # Validate hazard configuration against result rows.
    for row in eachrow(df)
        expected_hazards = join(sort(collect(STATE_HAZARDS[row.state])), ";")
        actual_hazards = row.hazards
        actual_hazards == expected_hazards || @warn "Result hazards differ from STATE_HAZARDS" state=row.state actual=actual_hazards expected=expected_hazards
    end

    # Detect duplicate facility/scenario/power_dependency/period combinations.
    key = [:facility_id, :scenario, :power_dependency, :analysis_period_years]
    duplicate_count = nrow(df) - nrow(unique(df, key))
    duplicate_count > 0 && @warn "Duplicate facility/scenario/power_dependency/period rows found" duplicate_count

    @info "Loaded facility results" path=combined_path rows=nrow(df) facilities=length(unique(df.facility_id)) periods=sort(unique(df.analysis_period_years)) power_dependency=power_dependency

    return df
end

"""
    save_accessibility_latex_table(results::AbstractDataFrame)

Saves a LaTeX table comparing the physical accessibility of evacuation facilities to telecommunications assets, and the percentage of facilities within coverage range by state and scenario.
Used within the paper to present the results of the accessibility analysis.
"""
function save_accessibility_latex_table(results::AbstractDataFrame)
    output_file = joinpath(PLOT_PAPER_DIR, "state_accessibility_comparison.tex")
    required = [:state, :facility_id, :scenario, :nearest_asset_distance_m, :within_range]
    missing_cols = setdiff(required, Symbol.(names(results)))
    isempty(missing_cols) || error("Missing columns: $(join(string.(missing_cols), ", ")).")
    all(state -> haskey(STATE_HAZARDS, state), STATES) || error("STATE_HAZARDS must define every state in STATES.")

    d = select(results, required)
    d.state = uppercase.(strip.(string.(d.state)))
    d.scenario = titlecase.(strip.(string.(d.scenario)))
    d.nearest_asset_distance_m = [ismissing(x) || isnothing(x) ? NaN : x isa Real ? Float64(x) : something(tryparse(Float64, strip(string(x))), NaN) for x in d.nearest_asset_distance_m]
    d = filter(r -> r.state in STATES && r.scenario in titlecase.(string.(SCENARIO_ORDER)) && isfinite(r.nearest_asset_distance_m) && !ismissing(r.within_range), d)
    unique!(d, [:state, :facility_id, :scenario])

    physical = combine(groupby(d, :state), :facility_id => (x -> length(unique(x))) => :num_facilities, :nearest_asset_distance_m => median => :median_distance_m)
    coverage = combine(groupby(d, [:state, :scenario]), :within_range => (x -> 100 * mean(Bool.(x))) => :within_range_pct)
    coverage_wide = unstack(coverage, :state, :scenario, :within_range_pct)

    open(output_file, "w") do io
        println(io, raw"\begin{table}[ht]")
        println(io, raw"\centering")
        println(io, raw"\small")
        println(io, raw"\caption{Physical accessibility of evacuation facilities to telecommunications assets.}")
        println(io, raw"\label{tab:physical_accessibility}")
        println(io, raw"\begin{tabular}{lrr}")
        println(io, raw"\hline")
        println(io, raw"\textbf{State} & \textbf{Facilities} & \textbf{Median nearest-asset distance (m)} \\\\")
        println(io, raw"\hline")

        for state in STATES
            rows = filter(:state => ==(state), physical)
            isempty(rows) && continue
            r = first(rows)
            println(io, "$(state) & $(r.num_facilities) & $(round(r.median_distance_m; digits=1)) \\\\")
        end

        println(io, raw"\hline")
        println(io, raw"\end{tabular}")
        println(io, raw"\end{table}")
        println(io, "")
        println(io, raw"\begin{table}[ht]")
        println(io, raw"\centering")
        println(io, raw"\caption{Percentage of evacuation facilities within telecommunications coverage range by state and scenario.}")
        println(io, raw"\label{tab:scenario_coverage}")
        println(io, raw"\begin{tabular*}{\textwidth}{@{\extracolsep{\fill}}l" * repeat("r", length(SCENARIO_ORDER)) * "}")
        println(io, raw"\hline")

        print(io, raw"\textbf{State}")
        for scenario in SCENARIO_ORDER
            print(io, " & \\textbf{", titlecase(string(scenario)), "}")
        end
        println(io, raw" \\\\")
        println(io, raw"\hline")

        for state in STATES
            rows = filter(:state => ==(state), coverage_wide)
            isempty(rows) && continue
            r = first(rows)

            print(io, state)

            for scenario in SCENARIO_ORDER
                col = Symbol(titlecase(string(scenario)))
                value = col in propertynames(coverage_wide) ? r[col] : missing

                if ismissing(value)
                    print(io, " & --")
                else
                    colour = value < 45 ? "coverageLow" :
                             value < 75 ? "coverageModerate" :
                             value < 90 ? "coverageGood" :
                             "coverageExcellent"

                    formatted = "$(round(value; digits=2))\\%"
                    print(io, " & \\coverage{", colour, "}{", formatted, "}")
                end
            end

            println(io, raw" \\\\")
        end

        println(io, raw"\hline")
        println(io, raw"\end{tabular*}")
        println(io, raw"\vspace{5pt}")

        # Coverage classification legend
        println(io, raw"\noindent\makebox[\textwidth][c]{%")
        println(io, raw"\scriptsize")
        println(io, raw"\tikz[baseline=-0.5ex]\node[fill=coverageLow, minimum width=0.25cm, minimum height=0.18cm, inner sep=0pt] {};%")
        println(io, raw"\hspace{3pt}Low (<45\%)%")
        println(io, raw"\hspace{18pt}%")
        println(io, raw"\tikz[baseline=-0.5ex]\node[fill=coverageModerate, minimum width=0.25cm, minimum height=0.18cm, inner sep=0pt] {};%")
        println(io, raw"\hspace{3pt}Moderate (45--74.99\%)%")
        println(io, raw"\hspace{18pt}%")
        println(io, raw"\tikz[baseline=-0.5ex]\node[fill=coverageGood, minimum width=0.25cm, minimum height=0.18cm, inner sep=0pt] {};%")
        println(io, raw"\hspace{3pt}Good (75--89.99\%)%")
        println(io, raw"\hspace{18pt}%")
        println(io, raw"\tikz[baseline=-0.5ex]\node[fill=coverageExcellent, minimum width=0.25cm, minimum height=0.18cm, inner sep=0pt] {};%")
        println(io, raw"\hspace{3pt}Excellent ($\geq$90\%)%")
        println(io, raw"}")
        println(io, raw"\end{table}")
    end
    @info "Saved accessibility LaTeX tables" output_file
    return nothing
end

function prepare_results(df::AbstractDataFrame; required::Vector{Symbol}=Symbol[], period::Union{Nothing,Int}=nothing, prob_cols::Vector{Symbol}=Symbol[], unique_cols::Vector{Symbol}=Symbol[], min_candidates::Bool=false)
    all_req = unique(vcat([:state, :scenario, :analysis_period_years], required))
    missing_cols = setdiff(all_req, propertynames(df))
    isempty(missing_cols) || error("Missing required columns: $(join(string.(missing_cols), ", "))")

    d = DataFrame(df)
    d.state = uppercase.(strip.(string.(d.state)))
    d.scenario = titlecase.(strip.(string.(d.scenario)))
    d.analysis_period_years = Int.(d.analysis_period_years)

    !isnothing(period) && filter!(r -> r.analysis_period_years == period, d)
    min_candidates && (:num_candidate_assets in propertynames(d)) && filter!(r -> r.num_candidate_assets > 0, d)

    to_float(x) = ismissing(x) || isnothing(x) ? NaN : x isa Real ? Float64(x) : something(tryparse(Float64, strip(string(x))), NaN)
    for col in prob_cols
        d[!, col] = to_float.(d[!, col])
        filter!(r -> isfinite(r[col]) && 0 <= r[col] <= 1, d)
    end

    !isempty(unique_cols) && unique!(d, unique_cols)
    return d
end

"""
    save_baseline_coverage_figures(df::AbstractDataFrame=load_results())

Saves figures comparing the baseline coverage probabilities of evacuation facilities by state and scenario, and the distributions of facility-level coverage probabilities.
Used within the paper to present the results of the baseline coverage analysis.
"""
function save_baseline_coverage_figures(df::AbstractDataFrame=load_results())
    d = prepare_results(df; required=[:facility_id, :normal_coverage_probability], period=1, prob_cols=[:normal_coverage_probability], unique_cols=[:facility_id, :scenario, :state])
    isempty(d) && error("No valid one-year coverage probabilities available for plotting.")

    # Shared scenario, state, and summary statistics across both figures.
    scenarios = titlecase.(string.(SCENARIO_ORDER))
    scenario_labels = [replace(uppercasefirst(lowercase(string(s))), r"^([45])g" => x -> uppercase(x)) for s in SCENARIO_ORDER]
    active_states = [st for st in STATES if st in d.state]
    state_colours = ["#9F7DCC", "#DD81B9", "#7AB5A6", "#FFC107"]
    state_color_map = Dict(st => state_colours[mod1(j, length(state_colours))] for (j, st) in enumerate(active_states))
    state_labels = ["$(st) (n=$(length(unique(d[d.state .== st, :facility_id]))))" for st in active_states]
    tier_thresholds = [0.45, 0.75, 0.90]

    pooled_stats = Dict(sc => begin vals = filter(isfinite, d[d.scenario .== sc, :normal_coverage_probability]); (q25=quantile(vals, 0.25), q50=median(vals), q75=quantile(vals, 0.75), mean=mean(vals)) end for sc in scenarios if any(d.scenario .== sc))
    state_means = [begin vals = filter(isfinite, d[(d.scenario .== sc) .& (d.state .== st), :normal_coverage_probability]); isempty(vals) ? NaN : mean(vals) end for sc in scenarios, st in active_states]

    # Figure 1: Two-panel (4G vs. 5G) line plot of state mean coverage probability with pooled IQR, median, and mean.
    function geographic_line_panel(generation_scenarios, generation)
        idxs = [findfirst(==(s), scenarios) for s in generation_scenarios]
        p = plot(; xlabel="", ylabel=generation == "4G" ? "Mean facility coverage probability" : "", title="$(generation) deployment scenarios", xlims=(0.75, length(generation_scenarios) + 0.25), ylims=(0, 1.02), xticks=(1:length(generation_scenarios), scenario_labels[idxs]), yticks=0:0.2:1.0, xrotation=15, legend=generation == "4G" ? :bottomright : false, grid=:y, size=(750, 650), left_margin=1Plots.mm, bottom_margin=0Plots.mm, right_margin=2Plots.mm, top_margin=2Plots.mm)
        hline!(p, tier_thresholds; color=:grey75, linestyle=:dot, linewidth=1.0, label="")

        valid_pos = [i for (i, sc) in enumerate(generation_scenarios) if haskey(pooled_stats, sc)]
        valid_scs = [generation_scenarios[i] for i in valid_pos]
        if !isempty(valid_pos)
            plot!(p, valid_pos, [pooled_stats[sc].q75 for sc in valid_scs]; fillrange=[pooled_stats[sc].q25 for sc in valid_scs], fillalpha=0.12, fillcolor=:grey60, linealpha=0, label="Pooled IQR (25th–75th pct)")
            plot!(p, valid_pos, [pooled_stats[sc].q50 for sc in valid_scs]; label="Pooled median", color=:grey45, linestyle=:dashdot, linewidth=1.5)
            plot!(p, valid_pos, [pooled_stats[sc].mean for sc in valid_scs]; label="Pooled mean", color=:grey20, linestyle=:dash, linewidth=1.8)
        end

        for (j, st) in enumerate(active_states)
            ys = state_means[idxs, j]
            mask = isfinite.(ys)
            any(mask) && plot!(p, (1:length(generation_scenarios))[mask], ys[mask]; label=state_labels[j], color=state_color_map[st], marker=:circle, markersize=5.5, linewidth=2.2)
        end
        return p
    end

    p4g = geographic_line_panel(filter(s -> occursin("4G", s), scenarios), "4G")
    p5g = geographic_line_panel(filter(s -> occursin("5G", s), scenarios), "5G")
    p_geographic = plot(p4g, p5g; layout=grid(1, 2), size=(1850, 620), left_margin=9Plots.mm, bottom_margin=8Plots.mm, right_margin=0Plots.mm, top_margin=3Plots.mm)
    xlabel_panel = plot(; framestyle=:none, grid=false, xaxis=false, yaxis=false, xlims=(0, 1), ylims=(0, 1), bottom_margin=2Plots.mm, top_margin=2Plots.mm, annotations=[(0.5, 0.2, text("Deployment scenario", font(19, "Computer Modern"), :center))])
    p_geographic = plot(p_geographic, xlabel_panel; layout=grid(2, 1, heights=[0.93, 0.07]), size=(1850, 620))
    savefig(p_geographic, joinpath(PLOT_PAPER_DIR, "baseline_geographic_comparison.png"))

    # Figure 2: Grouped bar chart of state mean coverage probability with background pooled IQR band and pooled mean line.
    bar_offsets = length(active_states) == 1 ? [0.0] : collect(range(-0.3, 0.3; length=length(active_states)))
    bar_ann = [(i + bar_offsets[j], state_means[i, j] + 0.015, text("$(round(state_means[i, j]; digits=2))", font(14, "Computer Modern", :black), :center, :bottom)) for i in eachindex(scenarios), j in eachindex(active_states) if isfinite(state_means[i, j])]
    bar_colours = reshape([state_color_map[st] for st in active_states], 1, length(active_states))

    p_geographic_bar = plot(1:length(scenarios), [pooled_stats[sc].q75 for sc in scenarios]; fillrange=[pooled_stats[sc].q25 for sc in scenarios], fillalpha=0.14, fillcolor=:grey60, linealpha=0, label="Pooled IQR", xticks=(1:length(scenarios), scenario_labels), xrotation=10, ylabel="Mean facility coverage probability", xlabel="Deployment scenario", xlims=(0.45, length(scenarios) + 0.55), ylims=(0, 1.08), yticks=0:0.2:1.0, legend=:outertop, legend_columns=-1, legendfontsize=12, grid=:y, size=(1850, 550), left_margin=10Plots.mm, bottom_margin=20Plots.mm, right_margin=4Plots.mm, top_margin=2Plots.mm)
    hline!(p_geographic_bar, tier_thresholds; color=:grey75, linestyle=:dot, linewidth=1.0, label="")
    groupedbar!(p_geographic_bar, 1:length(scenarios), state_means; bar_position=:dodge, label="", color=bar_colours, annotations=bar_ann)
    scatter!(p_geographic_bar, fill(NaN, 1, length(active_states)), fill(NaN, 1, length(active_states)); marker=:square, markersize=9, markerstrokecolor=:black, color=bar_colours, label=reshape(state_labels, 1, length(active_states)))
    plot!(p_geographic_bar, 1:length(scenarios), [pooled_stats[sc].mean for sc in scenarios]; color=:black, linestyle=:dash, linewidth=1.8, marker=:diamond, markersize=5, markercolor=:white, markerstrokecolor=:black, label="Pooled mean")
    savefig(p_geographic_bar, joinpath(PLOT_PAPER_DIR, "baseline_geographic_comparison_bar.png"))

    @info "Saved one-year baseline coverage figures" PLOT_PAPER_DIR facilities=length(unique(d.facility_id)) scenarios=length(unique(d.scenario))

    return (geographic=p_geographic, geographic_bar=p_geographic_bar)
end


"""
    save_hazard_failure_figures(results=load_results(include_telco=true))
Saves figures comparing the distributions of facility-level and telecommunications asset-level hazard failure probabilities by state and scenario.
Used within the paper to present the results of the hazard failure analysis.
"""
function save_hazard_failure_figures(results=load_results(include_telco=true))
    facility_df = results isa NamedTuple ? results.facilities : results
    telco_df = results isa NamedTuple ? results.telco_assets : nothing

    state_colours = Dict("NSW" => :dodgerblue, "VIC" => :orangered, "SA" => :seagreen, "TAS" => :mediumpurple)
    periods = [1, 5, 10]
    distributions = Dict{String,Plots.Plot}()
    telco_distributions = Dict{String,Plots.Plot}()

    function create_observations(df, probability_columns, asset_column)
        observations = DataFrame(asset_id=eltype(df[!, asset_column])[], state=String[], analysis_period_years=Int[], hazard=String[], probability=Float64[])

        for (hazard, column) in probability_columns
            for row in eachrow(df)
                probability = row[column]
                ismissing(probability) && continue
                probability = try Float64(probability) catch; continue end
                isfinite(probability) && 0 <= probability <= 1 || continue
                push!(observations, (row[asset_column], uppercase(strip(string(row.state))), Int(row.analysis_period_years), hazard, probability))
            end
        end

        return observations
    end

    function plot_hazard_distributions(observations, filename_prefix, xlabel; combined=false)
        figures = Dict{String,Plots.Plot}()

        if combined
            series_list = [
                ("NSW", "fire", "NSW Fire", :dodgerblue, :solid),
                ("VIC", "fire", "VIC Fire", :orangered, :solid),
                ("SA", "fire", "SA Fire", :seagreen, :solid),
                ("TAS", "fire", "TAS Fire", :mediumpurple, :solid),
                ("TAS", "flood", "TAS Flood", :black, :dash),
            ]
            panels = Plots.Plot[]
            for period in periods
                period_data = filter(row -> row.analysis_period_years == period, observations)
                p = plot(; title="$period year$(period == 1 ? "" : "s")", xlabel="", ylabel=period == first(periods) ? "Cumulative proportion" : "", xlims=(0, 1), ylims=(0, 1), legend=:bottomright, grid=true)

                if isempty(period_data)
                    annotate!(p, 0.5, 0.5, text("No data available", 10))
                else
                    for (state, hazard, lbl_prefix, col, ls) in series_list
                        state_data = filter(row -> row.state == state && row.hazard == hazard, period_data)
                        isempty(state_data) && continue
                        all_values = filter(isfinite, state_data.probability)
                        isempty(all_values) && continue
                        zero_fraction = 100 * mean(all_values .== 0.0)
                        values = sort(filter(x -> x > 0, all_values))

                        if isempty(values)
                            plot!(p, Float64[], Float64[]; label="$lbl_prefix ($(round(zero_fraction, digits=1))% zero)", color=col, linestyle=ls, linewidth=2)
                            continue
                        end

                        ecdf_y = collect(1:length(values)) ./ length(values)
                        plot!(p, values, ecdf_y; seriestype=:steppost, linewidth=2, label="$lbl_prefix ($(round(zero_fraction, digits=1))% zero)", color=col, linestyle=ls)
                    end
                end
                push!(panels, p)
            end

            p3 = plot(panels...; layout=grid(1, 3), size=(2000, 600), left_margin=12Plots.mm, right_margin=3Plots.mm, bottom_margin=4Plots.mm, top_margin=10Plots.mm, plot_title="")
            xlabel_panel = plot(; framestyle=:none, grid=false, xaxis=false, yaxis=false, bottom_margin=0Plots.mm, top_margin=0Plots.mm, annotations=[(0.5, 0.5, text(xlabel, font(22, "Computer Modern"), :center))])
            figure = plot(p3, xlabel_panel; layout=grid(2, 1, heights=[0.95, 0.05]), size=(2000, 600))
            savefig(figure, joinpath(PLOT_PAPER_DIR, "$(filename_prefix)_combined_failure_probability_ecdfs.png"))
            figures["combined"] = figure
            return figures
        end

        for hazard in HAZARDS
            panels = Plots.Plot[]

            for period in periods
                hazard_data = filter(row -> row.hazard == hazard && row.analysis_period_years == period, observations)
                p = plot(; title="$period year$(period == 1 ? "" : "s")", xlabel="", ylabel=period == first(periods) ? "Cumulative proportion" : "", xlims=(0, 1), ylims=(0, 1), legend=:bottomright, grid=true)

                if isempty(hazard_data)
                    annotate!(p, 0.5, 0.5, text("No data available", 10))
                else
                    for state in STATES
                        state_data = filter(:state => ==(state), hazard_data)
                        isempty(state_data) && continue
                        all_values = filter(isfinite, state_data.probability)
                        isempty(all_values) && continue
                        zero_fraction = 100 * mean(all_values .== 0.0)
                        values = sort(filter(x -> x > 0, all_values))

                        if isempty(values)
                            plot!(p, Float64[], Float64[]; label="$state ($(round(zero_fraction, digits=1))% zero)", color=get(state_colours, state, :gray), linewidth=2)
                            continue
                        end

                        ecdf_y = collect(1:length(values)) ./ length(values)
                        plot!(p, values, ecdf_y; seriestype=:steppost, linewidth=2, label="$state ($(round(zero_fraction, digits=1))% zero)", color=get(state_colours, state, :gray))
                    end
                end

                push!(panels, p)
            end

            p3 = plot(panels...; layout=grid(1, 3), size=(2000, 600), left_margin=12Plots.mm, right_margin=3Plots.mm, bottom_margin=4Plots.mm, top_margin=10Plots.mm, plot_title="")
            xlabel_panel = plot(; framestyle=:none, grid=false, xaxis=false, yaxis=false, bottom_margin=0Plots.mm, top_margin=0Plots.mm, annotations=[(0.5, 0.5, text(xlabel, font(22, "Computer Modern"), :center))])
            figure = plot(p3, xlabel_panel; layout=grid(2, 1, heights=[0.95, 0.05]), size=(2000, 600))
            savefig(figure, joinpath(PLOT_PAPER_DIR, "$(filename_prefix)_$(hazard)_failure_probability_ecdfs.png"))
            figures[hazard] = figure
        end

        return figures
    end

    # Facility-level asset failure probabilities.
    facility_required = [:facility_id, :state, :analysis_period_years, :fire_asset_failure_probability, :flood_asset_failure_probability]
    missing_cols = setdiff(facility_required, Symbol.(names(facility_df)))
    isempty(missing_cols) || error("Facility results missing columns: $(join(missing_cols, ", "))")

    facility_observations = create_observations(facility_df, Dict("fire" => :fire_asset_failure_probability, "flood" => :flood_asset_failure_probability), :facility_id)
    isempty(facility_observations) && @warn "No facility-level hazard failure probabilities available for plotting."
    !isempty(facility_observations) && merge!(distributions, plot_hazard_distributions(facility_observations, "facility", "Facility failure probability (non-zero observations)"))

    # Individual telecommunications asset failure probabilities.
    if !isnothing(telco_df)
        telco_required = [:asset_id, :state, :hazard, :analysis_period_years, :failure_probability]
        missing_telco_cols = setdiff(telco_required, Symbol.(names(telco_df)))
        isempty(missing_telco_cols) || error("Telecommunications asset results missing columns: $(join(missing_telco_cols, ", "))")

        telco_observations = DataFrame(
            asset_id=telco_df.asset_id,
            state=uppercase.(strip.(string.(telco_df.state))),
            analysis_period_years=Int.(telco_df.analysis_period_years),
            hazard=lowercase.(strip.(string.(telco_df.hazard))),
            probability=[ismissing(v) ? NaN : Float64(v) for v in telco_df.failure_probability],
        )
        filter!(r -> isfinite(r.probability) && 0 <= r.probability <= 1, telco_observations)
        isempty(telco_observations) && @warn "No individual telecommunications asset failure probabilities available for plotting."
        !isempty(telco_observations) && merge!(telco_distributions, plot_hazard_distributions(telco_observations, "telco_asset", "Individual asset failure probability (non-zero observations)"; combined=true))
    else
        telco_observations = DataFrame()
        @warn "No telecommunications asset DataFrame supplied; only facility-level figures were generated."
    end

    @info "Saved hazard failure probability figures" PLOT_PAPER_DIR facility_observations=nrow(facility_observations) telco_observations=nrow(telco_observations)

    return (facility_observations=facility_observations, telco_observations=telco_observations, facility_distributions=distributions, telco_distributions=telco_distributions)
end

"""
    save_continuity_cutoff_figures(df::AbstractDataFrame)
Saves figures comparing the continuity and cutoff probabilities of evacuation facilities by hazard and analysis period.
Used within the paper to present the results of the continuity and cutoff probability analysis.
"""
function save_continuity_cutoff_figures(df::AbstractDataFrame; power_dependency::Union{Nothing,AbstractString}=nothing)
    modes = if !isnothing(power_dependency)
        [lowercase(strip(string(power_dependency)))]
    elseif :power_dependency in propertynames(df)
        sort(unique(lowercase.(strip.(string.(df.power_dependency)))))
    else
        ["telecom_only"]
    end

    hazards = ("fire", "flood")
    hazard_labels = Dict("fire" => "Fire", "flood" => "Flood")
    hazard_colours = Dict("fire" => :dodgerblue, "flood" => :orangered)
    outcome_colours = ["#66BB6A", "#FFC107", "#EF5350"]

    function build_stacked_outcome_panel(scenarios, counts, outcome_order; title="", xlabel="", ylabel="", show_yticks=true, show_legend=false, show_callout_counts=false, xlims=(-9.5, 109.5), callout_box_w=5.4, callout_fontsize=13, size=(1750, 500), left_margin=10Plots.mm, right_margin=4Plots.mm, top_margin=0Plots.mm, bottom_margin=12Plots.mm)
        pcts = 100.0 .* counts ./ max.(1, vec(sum(counts; dims=2)))
        ytick_labels = show_yticks ? [replace(uppercasefirst(lowercase(s)), r"^([45])g" => x -> uppercase(x)) for s in scenarios] : fill("", length(scenarios))
        p = plot(; title=title, xlabel=xlabel, ylabel=ylabel, yticks=(1:length(scenarios), ytick_labels), xticks=0:10:100, ylims=(0.45, length(scenarios) + 0.55), xlims=xlims, legend=show_legend ? :outertop : false, legend_columns=3, legendfontsize=13, grid=:x, size=size, left_margin=left_margin, bottom_margin=bottom_margin, right_margin=right_margin, top_margin=top_margin)
        ann = Tuple{Float64,Float64,Plots.PlotText}[]

        for (j, outcome) in enumerate(outcome_order)
            left = j == 1 ? zeros(Float64, length(scenarios)) : vec(sum(pcts[:, 1:(j-1)]; dims=2))
            right = left .+ pcts[:, j]
            labeled = false

            for i in eachindex(scenarios)
                seg_width = right[i] - left[i]
                seg_width <= 0 && continue
                plot!(p, [left[i], right[i], right[i], left[i]], [i - 0.34, i - 0.34, i + 0.34, i + 0.34]; seriestype=:shape, fillcolor=outcome_colours[j], linecolor=:black, linewidth=1, label=(show_legend && !labeled) ? outcome : "")
                labeled = true

                mid_x = left[i] + seg_width / 2
                if seg_width >= 16.0
                    push!(ann, (mid_x, Float64(i), text(latexstring("\\mathbf{$(round(seg_width; digits=1))\\%\\ ($(counts[i, j]))}"), font(13, :black), :center)))
                elseif seg_width >= 8.0
                    push!(ann, (mid_x, Float64(i), text(latexstring("\\mathbf{$(round(seg_width; digits=1))\\%\\ ($(counts[i, j]))}"), font(13, :black), :center)))
                else
                    go_left = mid_x < 50.0
                    box_w, box_h, head_w, head_h = callout_box_w, 0.24, 0.85, 0.085
                    box_r = go_left ? -2.2 : 102.2 + box_w
                    box_l = box_r - box_w
                    tip_x = go_left ? box_r : box_l
                    base_x = go_left ? box_r + head_w : box_l - head_w
                    plot!(p, [mid_x, base_x], [Float64(i), Float64(i)]; color=:black, linewidth=1.0, label="")
                    plot!(p, [tip_x, base_x, base_x], [Float64(i), i - head_h, i + head_h]; seriestype=:shape, fillcolor=:black, linecolor=:black, linewidth=0.5, label="")
                    plot!(p, [box_l, box_r, box_r, box_l], [i - box_h, i - box_h, i + box_h, i + box_h]; seriestype=:shape, fillcolor=outcome_colours[j], linecolor=:black, linewidth=1, label="")
                    callout_lbl = show_callout_counts ? latexstring("\\mathbf{$(round(seg_width; digits=1))\\%\\ ($(counts[i, j]))}") : latexstring("\\mathbf{$(round(seg_width; digits=1))\\%}")
                    push!(ann, ((box_l + box_r) / 2, Float64(i), text(callout_lbl, font(callout_fontsize, :black), :center)))
                end
            end
        end

        annotate!(p, ann)
        return p
    end

    for mode in modes
        sub_df = :power_dependency in propertynames(df) ?
                 filter(r -> lowercase(strip(string(r.power_dependency))) == mode, df) :
                 df
        d = prepare_results(sub_df; required=[:facility_id, :normal_coverage_probability, :fire_continuity_probability, :flood_continuity_probability], prob_cols=[:normal_coverage_probability], unique_cols=[:facility_id, :state, :scenario, :analysis_period_years])
        if isempty(d)
            @warn "No valid continuity and cutoff probabilities available." power_dependency=mode
            continue
        end

        suffix = mode == "telecom_only" ? "" : "_$(mode)"

        # Figure 1: Baseline coverage versus continuity, separated by hazard and analysis period.
        for N in sort(unique(d.analysis_period_years))
            period_data = filter(:analysis_period_years => ==(N), d)
            p1 = plot(; xlabel="Baseline coverage", ylabel="Continuity probability", xlims=(0, 1), ylims=(0, 1), legend=:topleft, size=(750, 750), aspect_ratio=:equal, left_margin=0Plots.mm, right_margin=3Plots.mm, top_margin=0Plots.mm, bottom_margin=0Plots.mm, framestyle=:box, dpi=300)
            plot!(p1, [0, 1], [0, 1]; color=:black, linestyle=:dash, linewidth=1.5, label="No reduction from baseline")
            for hazard in hazards
                col = Symbol("$(hazard)_continuity_probability")
                rows = filter(r -> !ismissing(r[col]) && isfinite(r[col]) && 0 <= r[col] <= 1, period_data)
                !isempty(rows) && scatter!(p1, rows.normal_coverage_probability, rows[!, col]; label=hazard_labels[hazard], color=hazard_colours[hazard], markersize=3, alpha=0.45, markerstrokewidth=0)
            end
            savefig(p1, joinpath(PLOT_PAPER_DIR, "continuity_vs_baseline_coverage_$(N)_years$(suffix).png"))
        end

        period_1yr = filter(:analysis_period_years => ==(1), d)
        if isempty(period_1yr)
            @warn "No results available for the 1-year analysis period." power_dependency=mode
            continue
        end
        shared_scenarios = [s for s in reverse(SCENARIO_ORDER) if s in period_1yr.scenario]

        function outcome_counts(sub, order, classify_fn)
            u = unique(sub, [:facility_id, :state, :scenario])
            labels = [classify_fn(r) for r in eachrow(u)]
            return [count((u.scenario .== s) .& (labels .== o)) for s in shared_scenarios, o in order]
        end

        # Figure 2: Facility continuity outcomes by deployment scenario across all states (1 year).
        continuity_order = ["Full continuity", "Partial continuity", "Complete cutoff"]
        hazard_panels = Plots.Plot[]
        for (idx, hazard) in enumerate(hazards)
            col = Symbol("$(hazard)_continuity_probability")
            hdata = filter(r -> !ismissing(r[col]) && isfinite(r[col]) && 0 <= r[col] <= 1, period_1yr)
            if isempty(hdata)
                push!(hazard_panels, plot(; title=uppercasefirst(hazard), framestyle=:none, grid=false, annotations=[(0.5, 0.5, text("No data available", 12))]))
                continue
            end
            counts = outcome_counts(hdata, continuity_order, r -> r[col] <= 1e-10 && r.normal_coverage_probability > 1e-10 ? "Complete cutoff" : r[col] < r.normal_coverage_probability - 1e-10 ? "Partial continuity" : "Full continuity")
            push!(hazard_panels, build_stacked_outcome_panel(shared_scenarios, counts, continuity_order; title=uppercasefirst(hazard), ylabel=idx == 1 ? "Deployment scenario (n = $(sum(counts[1, :])))" : "", show_yticks=idx == 1, show_callout_counts=true, xlims=(-16.5, 116.5), callout_box_w=12.5, callout_fontsize=11, left_margin=idx == 1 ? 8Plots.mm : 0Plots.mm, right_margin=2Plots.mm, top_margin=2Plots.mm, bottom_margin=2Plots.mm))
        end

        legend_panel = plot(; framestyle=:none, grid=false, xaxis=false, yaxis=false, xlims=(0, 1), ylims=(0, 1), legend=:top, legend_columns=3, legendfontsize=13, margin=0Plots.mm)
        foreach(j -> plot!(legend_panel, [NaN], [NaN]; seriestype=:shape, fillcolor=outcome_colours[j], linecolor=:black, linewidth=1, label=continuity_order[j]), eachindex(continuity_order))
        xlabel_panel = plot(; framestyle=:none, grid=false, xaxis=false, yaxis=false, margin=0Plots.mm, annotations=[(0.5, 0.5, text("Percentage of facilities across all states (%)", font(17, "Computer Modern"), :center))])
        p_continuity = plot(legend_panel, plot(hazard_panels...; layout=grid(1, 2), margin=0Plots.mm), xlabel_panel; layout=grid(3, 1; heights=[0.11, 0.82, 0.07]), size=(2550, 560), margin=0Plots.mm)
        savefig(p_continuity, joinpath(PLOT_PAPER_DIR, "fire_flood_continuity_outcomes_all_states_1_year$(suffix).png"))

        # Figure 3: Baseline coverage outcomes across all states by deployment scenario (1 year).
        coverage_order = ["Full coverage", "Partial coverage", "No coverage"]
        cov_counts = outcome_counts(period_1yr, coverage_order, r -> r.normal_coverage_probability >= 1.0 - 1e-10 ? "Full coverage" : r.normal_coverage_probability <= 1e-10 ? "No coverage" : "Partial coverage")
        p_baseline = build_stacked_outcome_panel(shared_scenarios, cov_counts, coverage_order; xlabel="Percentage of facilities across all states (%)", ylabel="Deployment scenario (n = $(sum(cov_counts[1, :])))", show_yticks=true, show_legend=true, show_callout_counts=true, xlims=(-11.5, 111.5), callout_box_w=9.5, callout_fontsize=11)
        savefig(p_baseline, joinpath(PLOT_PAPER_DIR, "baseline_coverage_outcomes_all_states_1_year$(suffix).png"))

        @info "Saved continuity and cutoff figures" power_dependency=mode PLOT_PAPER_DIR
    end
end

"""
    save_state_risk_comparison_plots(df::AbstractDataFrame)
Saves plots comparing the joint risk probabilities, redundancy-aware risk scores, and no-coverage probabilities by state and hazard for the 1-year analysis period.
Used within the paper to present the results of the state-level risk comparison analysis.
"""
function save_state_risk_comparison_plots(df::AbstractDataFrame; power_dependency::Union{Nothing,AbstractString}=nothing)
    required = [:state, :scenario, :analysis_period_years, :fire_joint_risk_probability, :fire_redundancy_aware_risk_score, :flood_joint_risk_probability, :flood_redundancy_aware_risk_score, :no_coverage_probability]
    missing_cols = setdiff(required, propertynames(df))
    isempty(missing_cols) || error("Missing required columns: $(join(string.(missing_cols), ", "))")

    state_names = Dict(v => titlecase(k) for (k, v) in STATE_CODES)
    valid_prob(v) = !ismissing(v) && isfinite(v) && 0 <= v <= 1

    modes = if !isnothing(power_dependency)
        [lowercase(strip(string(power_dependency)))]
    elseif :power_dependency in propertynames(df)
        sort(unique(lowercase.(strip.(string.(df.power_dependency)))))
    else
        ["telecom_only"]
    end

    for mode in modes
        sub_df = :power_dependency in propertynames(df) ?
                 filter(r -> lowercase(strip(string(r.power_dependency))) == mode, df) :
                 df

        d = DataFrame(sub_df)
        d.state = uppercase.(strip.(string.(d.state)))
        d.scenario = titlecase.(strip.(string.(d.scenario)))
        d.analysis_period_years = Int.(d.analysis_period_years)
        filter!(r -> r.analysis_period_years == 1, d)

        if isempty(d)
            @warn "No results available for the 1-year analysis period." power_dependency=mode
            continue
        end

        suffix = mode == "telecom_only" ? "" : "_$(mode)"

        combinations = [(state, hazard) for (state, hazards) in STATE_HAZARDS for hazard in hazards]
        panels = Plots.Plot[]

        for (panel_idx, (state, hazard)) in enumerate(combinations)
            joint_col = Symbol("$(hazard)_joint_risk_probability")
            redundancy_col = Symbol("$(hazard)_redundancy_aware_risk_score")
            no_cover_col = :no_coverage_probability

            sub = filter(r -> r.state == state, d)

            state_label = get(state_names, state, state)
            hazard_label = titlecase(hazard)
            p = plot(; title="$(state_label) $(hazard_label)", titlelocation=:center, xlabel="", ylabel="", xlims=(0, 1.08), xticks=0.0:0.1:1.0, legend=false, left_margin=0Plots.mm, right_margin=0Plots.mm, top_margin=4Plots.mm, margin=0Plots.mm, grid=:x)

            if !isempty(sub)
                # Compute each metric's mean independently so missing redundancy doesn't drop no-coverage facilities
                safe_mean(vals) = (v=filter(valid_prob, vals); isempty(v) ? NaN : mean(v))
                summary = combine(groupby(sub, :scenario), joint_col => safe_mean => :joint, redundancy_col => safe_mean => :redundancy_aware, no_cover_col => safe_mean => :no_cover)

                scenarios = reverse(filter(s -> s in summary.scenario, SCENARIO_ORDER))
                joint_values = [summary[summary.scenario .== s, :joint][1] for s in scenarios]
                redundancy_values = [summary[summary.scenario .== s, :redundancy_aware][1] for s in scenarios]
                no_cover_values = [summary[summary.scenario .== s, :no_cover][1] for s in scenarios]

                y = collect(eachindex(scenarios))
                show_scenario_labels = panel_idx in (1, 4)
                scenario_ticks = show_scenario_labels ? scenarios : fill("", length(scenarios))

                groupedbar!(p, y, hcat(joint_values, redundancy_values, no_cover_values); bar_position=:dodge, orientation=:horizontal, ylims=(0.5, length(scenarios) + 0.5), yticks=(y, scenario_ticks), label=["Joint risk probability" "Redundancy-aware risk score" "No-cover probability"], color=["#DD82B9" "#A07ECC" "#79B8A9"])

                for (i, (v1, v2, v3)) in enumerate(zip(joint_values, redundancy_values, no_cover_values))
                    isfinite(v1) && annotate!(p, min(v1 + 0.01, 1.04), y[i] - 0.27, text(round(v1, digits=2), 12, :left))
                    isfinite(v2) && annotate!(p, min(v2 + 0.01, 1.04), y[i], text(round(v2, digits=2), 12, :left))
                    isfinite(v3) && annotate!(p, min(v3 + 0.01, 1.04), y[i] + 0.27, text(round(v3, digits=2), 12, :left))
                end
            else
                plot!(p; ylims=(0, 1), yticks=false)
                annotate!(p, 0.5, 0.5, text("No data", 12))
            end

            push!(panels, p)
        end

        # Legend-only sixth panel
        p_legend = plot(; framestyle=:none, grid=false, xaxis=false, yaxis=false, legend=(0.15, 0.45), legendfontsize=22, background_color=:white)
        scatter!(p_legend, [NaN], [NaN]; label="No-cover probability", markershape=:rect, markersize=14, markercolor="#79B8A9", markerstrokecolor="#79B8A9")
        scatter!(p_legend, [NaN], [NaN]; label="Redundancy-aware risk score", markershape=:rect, markersize=14, markercolor="#A07ECC", markerstrokecolor="#A07ECC")
        scatter!(p_legend, [NaN], [NaN]; label="Joint risk probability", markershape=:rect, markersize=14, markercolor="#DD82B9", markerstrokecolor="#DD82B9")

        push!(panels, p_legend)

        # Arrange six panels in 3 columns and 2 rows
        p_all = plot(panels...; layout=grid(2, 3), size=(2200, 1100), bottom_margin=4mm, margin=0mm)

        # Left margins
        plot!(p_all; left_margin=0mm, subplot=1)
        plot!(p_all; left_margin=-8mm, subplot=2)
        plot!(p_all; left_margin=-12mm, subplot=3)
        plot!(p_all; left_margin=0mm, subplot=4)
        plot!(p_all; left_margin=-8mm, subplot=5)
        plot!(p_all; left_margin=-12mm, subplot=6)

        # Right margins
        plot!(p_all; right_margin=0mm, subplot=1)
        plot!(p_all; right_margin=-10mm, subplot=2)
        plot!(p_all; right_margin=0mm, subplot=3)
        plot!(p_all; right_margin=0mm, subplot=4)
        plot!(p_all; right_margin=-10mm, subplot=5)
        plot!(p_all; right_margin=0mm, subplot=6)

        # Vertical spacing
        for i in 1:3
            plot!(p_all; bottom_margin=3mm, subplot=i)
            plot!(p_all; top_margin=4mm, subplot=i+3)
        end

        filename = "fire_flood_risk_comparison_by_state_1_year$(suffix).png"
        savefig(p_all, joinpath(PLOT_PAPER_DIR, filename))

        @info "Saved combined fire and flood risk comparison plot" power_dependency=mode PLOT_PAPER_DIR filename=filename
    end

    return nothing
end

"""
    save_geographic_risk_comparison_maps(results::AbstractDataFrame; facilities=facility_coordinates)
Saves geographic maps comparing the combined risk probability and coverage-aware risk probability for each deployment scenario in the results DataFrame. 
It compares side by side for each metric.
Used within the paper to present the results of the geographic risk comparison analysis.
"""
function save_geographic_risk_comparison_maps(df::AbstractDataFrame; facilities=facility_coordinates)
    state = "NSW"
    analysis_period_years = 1

    required = [:facility_id, :state, :scenario, :analysis_period_years, :fire_joint_risk_probability, :fire_redundancy_aware_risk_score, :flood_joint_risk_probability, :flood_redundancy_aware_risk_score, :no_coverage_probability]
    missing_cols = setdiff(required, propertynames(df))
    isempty(missing_cols) || error("Missing required columns: $(join(string.(missing_cols), ", "))")

    uppercase(state) in keys(STATE_HAZARDS) || error("No hazards configured for state $state.")

    d = DataFrame(df)
    d.state = uppercase.(strip.(string.(d.state)))
    d.scenario = strip.(string.(d.scenario))
    d.analysis_period_years = Int.(d.analysis_period_years)
    filter!(r -> r.analysis_period_years == analysis_period_years, d)

    if isempty(d)
        @warn "No results available for the $(analysis_period_years)-year analysis period."
        return nothing
    end

    state = uppercase(state)
    state_data = filter(:state => ==(state), d)

    if isempty(state_data)
        @warn "No results available for state $state."
        return nothing
    end

    scenarios = [s for s in SCENARIO_ORDER if s in state_data.scenario]
    isempty(scenarios) && error("No coverage scenarios available for $state.")

    hazards = STATE_HAZARDS[state]

    if !(:latitude in propertynames(state_data) && :longitude in propertynames(state_data))
        coord_cols = [:facility_id, :latitude, :longitude]
        coords = unique(select(facilities, coord_cols), :facility_id)
        state_data = leftjoin(state_data, coords; on=:facility_id)
    end

    :latitude in propertynames(state_data) || error("Missing latitude column.")
    :longitude in propertynames(state_data) || error("Missing longitude column.")

    to_float(x) = ismissing(x) || isnothing(x) ? NaN : x isa Real ? Float64(x) : something(tryparse(Float64, strip(string(x))), NaN)
    foreach(col -> state_data[!, col] = to_float.(state_data[!, col]), (:latitude, :longitude))
    filter!(r -> isfinite(r.latitude) && isfinite(r.longitude) && -90 <= r.latitude <= 90 && -180 <= r.longitude <= 180, state_data)

    if isempty(state_data)
        @warn "No valid facility coordinates available for $state."
        return nothing
    end

    boundary = load_state_boundary(Symbol(state))
    boundary === nothing && error("No state boundary configured for $state.")

    for hazard in hazards
        metrics = [
            (Symbol("$(hazard)_joint_risk_probability"), "Joint risk probability"),
            (Symbol("$(hazard)_redundancy_aware_risk_score"), "Redundancy-aware risk score"),
            (:no_coverage_probability, "No coverage probability")
        ]

        for scenario in scenarios
            sub = filter(:scenario => ==(scenario), state_data)
            isempty(sub) && continue

            d_scenario = unique(select(sub, vcat([:facility_id, :latitude, :longitude], first.(metrics))), :facility_id)
            foreach(col -> d_scenario[!, col] = to_float.(d_scenario[!, col]), first.(metrics))

            xmin, xmax = extrema(d_scenario.longitude)
            ymin, ymax = extrema(d_scenario.latitude)
            xpad, ypad = max((xmax - xmin) * 0.05, 0.05), max((ymax - ymin) * 0.05, 0.05)
            xmin, xmax, ymin, ymax = xmin - xpad, xmax + xpad, ymin - ypad, ymax + ypad

            panels = Plots.Plot[]

            for (i, (metric, label)) in enumerate(metrics)
                dm = filter(r -> isfinite(r[metric]) && 0 <= r[metric] <= 1, d_scenario)

                p = plot(; xlabel=i == 2 ? "Longitude (°)" : "", ylabel=i == 1 ? "Latitude (°)" : "", yticks=i == 1 ? :auto : false, title=label, title_location=:center, xlims=(xmin, xmax), ylims=(ymin, ymax), aspect_ratio=:equal, legend=false, grid=true, framestyle=:box, margin=0Plots.mm)

                add_geojson_boundary!(p, boundary; color=:grey50, linewidth=0.8, fill_color=:lightgrey, fill_alpha=0.25)

                if !isempty(dm)
                    scatter!(p, dm.longitude, dm.latitude; marker_z=dm[!, metric], color=:viridis, clims=(0, 1), markersize=5, markerstrokewidth=0.3, markerstrokecolor=:black, colorbar=false, label=false)
                else
                    annotate!(p, 0.5, 0.5, text("No valid data", 12))
                end

                push!(panels, p)
            end

            # Shared colorbar panel
            cb = plot([0.0], [0.0]; seriestype=:scatter, marker_z=[0.0], color=:viridis, clims=(0, 1), markersize=0, markeralpha=0, colorbar=true, colorbar_title="Probability", xlims=(0, 1), ylims=(0, 1), xticks=false, yticks=false, framestyle=:none, grid=false, legend=false, margin=0Plots.mm)

            colorbar_width = 0.11
            map_width = (1 - colorbar_width) / 3
            p_all = plot(panels..., cb; layout=Plots.grid(1, 4; widths=[map_width, map_width, map_width, colorbar_width]), size=(2800, 800), bottom_margin=4Plots.mm, left_margin=50Plots.mm)

            # modify the margins of each subplot to reduce whitespace and improve alignment
            # Left margins
            plot!(p_all; left_margin=20Plots.mm, subplot=1)
            plot!(p_all; left_margin=-1Plots.mm, subplot=2)
            plot!(p_all; left_margin=-1Plots.mm, subplot=3)
            plot!(p_all; left_margin=-1Plots.mm, subplot=4)

            # Right margins
            plot!(p_all; right_margin=0Plots.mm, subplot=1)
            plot!(p_all; right_margin=0Plots.mm, subplot=2)
            plot!(p_all; right_margin=-10Plots.mm, subplot=3)
            plot!(p_all; right_margin=-10Plots.mm, subplot=4)

            for i in 1:4
                plot!(p_all; bottom_margin=3Plots.mm, subplot=i)
                plot!(p_all; top_margin=0Plots.mm, subplot=i)
            end

            filename = "$(lowercase(state))_$(lowercase(hazard))_$(replace(scenario, " " => "_"))_$(analysis_period_years)_year_geographic_risk_comparison.png"
            savefig(p_all, joinpath(PLOT_PAPER_DIR, filename))

            @info "Saved geographic risk comparison map" state hazard scenario analysis_period_years filename
        end
    end

    @info "Saved geographic risk comparison maps" state scenarios hazards analysis_period_years
    return nothing
end

"""
    save_redundancy_analysis_plots(df::AbstractDataFrame)
Saves plots comparing the mean effective asset count and the proportion of facilities achieving at least three effective assets by deployment scenario and hazard for the 1-year analysis period.
"""
function save_redundancy_analysis_plots(df::AbstractDataFrame; power_dependency::Union{Nothing,AbstractString}=nothing)
    required = [:state, :scenario, :analysis_period_years, :num_candidate_assets, :fire_effective_asset_count, :flood_effective_asset_count, :fire_redundancy_risk, :flood_redundancy_risk]
    missing_cols = setdiff(required, propertynames(df))
    isempty(missing_cols) || error("Missing required columns: $(join(string.(missing_cols), ", "))")

    modes = if !isnothing(power_dependency)
        [lowercase(strip(string(power_dependency)))]
    elseif :power_dependency in propertynames(df)
        sort(unique(lowercase.(strip.(string.(df.power_dependency)))))
    else
        ["telecom_only"]
    end

    hazards = ("fire", "flood")
    hazard_colours = ["#DD82B9", "#A07ECC"]
    hazard_labels = ["Fire", "Flood"]
    count_cols = [:fire_effective_asset_count, :flood_effective_asset_count]
    risk_cols = [:fire_redundancy_risk, :flood_redundancy_risk]
    threshold = 3.0
    all_figures = Dict{String,Dict{String,Plots.Plot}}()

    for mode in modes
        sub_df = :power_dependency in propertynames(df) ?
                 filter(r -> lowercase(strip(string(r.power_dependency))) == mode, df) :
                 df

        d = DataFrame(sub_df)
        d.state = uppercase.(strip.(string.(d.state)))
        d.scenario = titlecase.(strip.(string.(d.scenario)))
        d.analysis_period_years = Int.(d.analysis_period_years)
        filter!(r -> r.analysis_period_years == 1 && r.num_candidate_assets > 0, d)

        if isempty(d)
            @warn "No facilities with candidate assets available for redundancy analysis." power_dependency=mode
            continue
        end

        suffix = mode == "telecom_only" ? "" : "_$(mode)"
        scenarios = [s for s in SCENARIO_ORDER if s in d.scenario]
        figures = Dict{String,Plots.Plot}()

        # Violin + Boxplot distribution of redundancy risk with mean labels and ≥3 threshold achievement
        mean_xs = Float64[]
        mean_ys = Float64[]
        ann = Tuple{Float64,Float64,Plots.PlotText}[]

        p = plot(; xlabel="Deployment scenario", ylabel="Redundancy risk score", guidefontsize=23, xticks=(1:length(scenarios), scenarios), xlims=(0.5, length(scenarios) + 0.5), ylims=(-0.12, 1.04), yticks=0.0:0.25:1.0, legend=:outertop, legend_columns=5, grid=:y, size=(1900, 650), top_margin=6Plots.mm, bottom_margin=12Plots.mm, left_margin=10Plots.mm)

        hline!(p, [0.5]; color=:gray40, linestyle=:dot, linewidth=1.2, label="Moderate risk (0.50)")
        hline!(p, [0.75]; color=:firebrick, linestyle=:dash, linewidth=1.2, label="High risk (0.75)")

        for (j, hazard) in enumerate(hazards)
            r_col = risk_cols[j]
            c_col = count_cols[j]

            for (i, scenario) in enumerate(scenarios)
                sub = d[d.scenario .== scenario, :]
                r_vals = filter(isfinite, Float64.(collect(skipmissing(sub[:, r_col]))))
                c_vals = filter(isfinite, Float64.(collect(skipmissing(sub[:, c_col]))))
                isempty(r_vals) && continue

                x_pos = i + (j == 1 ? -0.18 : 0.18)
                violin!(p, fill(x_pos, length(r_vals)), r_vals; bar_width=0.32, color=hazard_colours[j], fillalpha=0.25, linewidth=0, label="")
                boxplot!(p, fill(x_pos, length(r_vals)), r_vals; bar_width=0.20, color=hazard_colours[j], label=(i == 1 ? hazard_labels[j] : ""), outliers=true)

                mu = mean(r_vals)
                push!(mean_xs, x_pos)
                push!(mean_ys, mu)

                # Mean + ≥3% cleanly stacked below y=0 (no overlap with boxes/lines)
                pct_str = if !isempty(c_vals)
                    pct_met = 100.0 * count(>=(threshold), c_vals) / length(c_vals)
                    "≥3: $(round(pct_met; digits=1))%"
                else
                    ""
                end
                push!(ann, (x_pos, -0.06, text("μ=$(round(mu; digits=2))\n$(pct_str)", font(14, "Computer Modern", :black), :center, :center)))
            end
        end

        scatter!(p, mean_xs, mean_ys; marker=:diamond, markersize=5, color=:white, markerstrokecolor=:black, markerstrokewidth=1.2, label="Mean")
        annotate!(p, ann)

        savefig(p, joinpath(PLOT_PAPER_DIR, "redundancy_risk_distributions_1_year$(suffix).png"))
        figures["redundancy_risk_distribution"] = p

        all_figures[mode] = figures
        @info "Saved combined redundancy risk distribution figure" power_dependency=mode PLOT_PAPER_DIR num_facilities=nrow(d) scenarios=scenarios
    end

    return all_figures
end

"""
    save_distance_coverage_plot(; max_distance_m=12500.0, step_m=5.0)
Saves a plot of coverage probability versus distance from the evacuation facility to the telecom asset for each deployment scenario, with vertical lines indicating the nominal distance for each scenario.
"""
function save_distance_coverage_plot(; max_distance_m=12500.0, step_m=5.0)
    distances = collect(0.0:step_m:max_distance_m)

    p = plot(; xlabel="Distance from evacuation facility to telecom asset (m)", ylabel="Coverage probability", title="Distance versus coverage probability", xlims=(0, max_distance_m), xticks=0:2500:max_distance_m, xformatter=:plain, ylims=(0, 1), legend=:topright, size=(1800, 800), margin=10Plots.mm)

    hline!(p, [MIN_COVERAGE_PROBABILITY]; label="Minimum candidate coverage probability", linestyle=:dot, color=:black, linewidth=1.5)

    for (scenario, scenario_config) in COVERAGE_SCENARIOS
        config = CoverageScenario(scenario, scenario_config.nominal_distance_m, scenario_config.pathloss_exponent, scenario_config.shadow_fading_std_db)
        nominal = config.nominal_distance_m
        probabilities = coverage_probability.(distances, Ref(config))
        plot!(p, distances, probabilities; label=scenario, linewidth=2.75)
        nominal <= max_distance_m && vline!(p, [nominal]; label="$(scenario) nominal distance", linestyle=:dash, alpha=0.65, linewidth=1.5)
    end

    savefig(p, joinpath(PLOT_PAPER_DIR, "distance_vs_coverage_probability.png"))
    return p
end

"""
    save_power_dependency_comparison_plot(; period=1, tol=1e-12)

Generate a two-panel sensitivity plot comparing `telecom_only` vs `power_dependent`
failure, cutoff, and joint risk probabilities (for the paper's bulk-power section).
"""
function save_power_dependency_comparison_plot(; period::Union{Nothing,Int}=1, tol::Float64=1e-12)
    df = load_results(power_dependency=nothing)
    !isnothing(period) && filter!(r -> r.analysis_period_years == period, df)

    metrics = [
        (:fire_asset_failure_probability, "Fire: asset failure"),
        (:flood_asset_failure_probability, "Flood: asset failure"),
        (:fire_cutoff_probability, "Fire: cutoff"),
        (:flood_cutoff_probability, "Flood: cutoff"),
        (:fire_joint_risk_probability, "Fire: joint risk"),
        (:flood_joint_risk_probability, "Flood: joint risk"),
    ]

    key = [:facility_id, :state, :scenario, :analysis_period_years]
    tel = select(filter(r -> r.power_dependency == "telecom_only", df), vcat(key, first.(metrics)))
    pwr = select(filter(r -> r.power_dependency == "power_dependent", df), vcat(key, first.(metrics)))
    joined = innerjoin(tel, pwr; on=key, renamecols="_tel" => "_pwr")

    labels = String[]
    pct_changed = Float64[]
    n_labels = String[]
    mean_diffs = Float64[]
    max_diffs = Float64[]
    bar_colors = String[]

    for (m, label) in reverse(metrics) # reverse so fire asset failure sits at the top
        c_tel = Symbol("$(m)_tel")
        c_pwr = Symbol("$(m)_pwr")
        diffs = [b - a for (a, b) in zip(joined[!, c_tel], joined[!, c_pwr]) if isfinite(a) && isfinite(b)]
        isempty(diffs) && continue

        n_chg = count(d -> abs(d) > tol, diffs)
        push!(labels, label)
        push!(pct_changed, 100.0 * n_chg / length(diffs))
        push!(n_labels, "$(round(100.0 * n_chg / length(diffs); digits=1))% ($(n_chg)/$(length(diffs)))")
        push!(mean_diffs, mean(diffs))
        push!(max_diffs, maximum(diffs))
        push!(bar_colors, startswith(String(m), "fire") ? "#DD82B9" : "#A07ECC")
    end

    y = collect(eachindex(labels))
    max_pct = max(38.0, maximum(pct_changed) * 1.38)
    max_dp = max(0.17, maximum(max_diffs) * 1.25)
    fmt_mean(v) = v > 0 && v < 1e-4 ? "<0.0001" : "$(round(v; digits=4))"

    # Panel 1: Percentage of observations increased by bulk-power dependencies
    p_pct = bar(y, pct_changed; orientation=:horizontal, yticks=(y, labels), ylims=(0.4, length(labels) + 0.6), xlims=(0, max_pct), xlabel="Observations increased (%)", title="Share of observations affected", color=bar_colors, linecolor=:black, linewidth=0.8, legend=false, grid=:x)
    for (yi, val, lbl) in zip(y, pct_changed, n_labels)
        annotate!(p_pct, val + max_pct * 0.015, yi, text(lbl, font(12, "Computer Modern", :black), :left))
    end

    # Panel 2: Mean vs maximum probability increase (power_dependent - telecom_only)
    p_mag = groupedbar(y, hcat(mean_diffs, max_diffs); orientation=:horizontal, bar_position=:dodge, yticks=(y, fill("", length(labels))), ylims=(0.4, length(labels) + 0.6), xlims=(0, max_dp), xlabel="Probability increase (power − telecom)", title="Magnitude of increase (mean vs. max)", label=["Mean increase" "Max increase"], color=["#79B8A9" "#EF5350"], linecolor=:black, linewidth=0.8, legend=:topright, grid=:x)
    for (i, (mu, mx)) in enumerate(zip(mean_diffs, max_diffs))
        annotate!(p_mag, mu + max_dp * 0.015, y[i] - 0.2, text(fmt_mean(mu), font(11, "Computer Modern", :black), :left))
        annotate!(p_mag, mx + max_dp * 0.015, y[i] + 0.2, text("$(round(mx; digits=3))", font(11, "Computer Modern", :black), :left))
    end

    p_all = plot(p_pct, p_mag; layout=grid(1, 2; widths=[0.52, 0.48]), size=(1950, 680), left_margin=10Plots.mm, right_margin=6Plots.mm, bottom_margin=12Plots.mm, top_margin=8Plots.mm)

    period_tag = isnothing(period) ? "all_periods" : "$(period)_year"
    out_path = joinpath(PLOT_PAPER_DIR, "power_dependency_comparison_$(period_tag).png")
    savefig(p_all, out_path)
    @info "Saved power dependency comparison plot" out_path period=period
    return p_all
end

"""
    load_telco_failure_df(; power_dependency="telecom_only")
Loads the telecom asset failure probabilities for each state and hazard from the PSRLG results, returning a DataFrame.
"""
function load_telco_failure_df(; power_dependency="telecom_only")
    psrlg_dir = joinpath(OUTPUT_DIR, "psrlg")
    sites = deserialize(joinpath(psrlg_dir, "sites_power_mapped.jls"))
    mode = lowercase(strip(string(power_dependency)))
    rows = NamedTuple[]

    for state in STATES
        state_sites = filter(r -> uppercase(strip(string(r.state))) == state, sites)
        for hazard in STATE_HAZARDS[state]
            mat = deserialize(joinpath(psrlg_dir, "psrlg_$(lowercase(state))_$(lowercase(hazard)).jls"))
            hits = mode == "power_dependent" ? mat.site_pwr_hits : mat.site_hits
            q_th = ASSET_FAILURE_PROBABILITIES[hazard]

            for (i, row) in enumerate(eachrow(state_sites))
                p_occ = mean(@view hits[i, :])
                p_fail_1 = p_occ * q_th
                for N in ANALYSIS_PERIODS
                    push!(rows, (
                        asset_id=row.asset_id,
                        state=state,
                        hazard=hazard,
                        analysis_period_years=N,
                        annual_occurrence_probability=p_occ,
                        conditional_failure_probability=q_th,
                        failure_probability=scale_to_n_years(p_fail_1, N),
                    ))
                end
            end
        end
    end
    return DataFrame(rows)
end


"""
    compare_power_dependency(; period=1, tol=1e-12)

Compare `telecom_only` vs `power_dependent` failure and cutoff probabilities
from `all_results.csv` to check whether (and by how much) they differ.
"""
function compare_power_dependency(; period::Union{Nothing,Int}=1, tol::Float64=1e-12)
    df = load_results(power_dependency=nothing)
    !isnothing(period) && filter!(r -> r.analysis_period_years == period, df)

    metrics = [
        :fire_asset_failure_probability,
        :flood_asset_failure_probability,
        :fire_cutoff_probability,
        :flood_cutoff_probability,
        :fire_joint_risk_probability,
        :flood_joint_risk_probability,
    ]

    key = [:facility_id, :state, :scenario, :analysis_period_years]
    tel = select(filter(r -> r.power_dependency == "telecom_only", df), vcat(key, metrics))
    pwr = select(filter(r -> r.power_dependency == "power_dependent", df), vcat(key, metrics))

    joined = innerjoin(tel, pwr; on=key, renamecols="_tel" => "_pwr")

    rows = NamedTuple[]
    for m in metrics
        c_tel = Symbol("$(m)_tel")
        c_pwr = Symbol("$(m)_pwr")

        diffs = Float64[]
        for (a, b) in zip(joined[!, c_tel], joined[!, c_pwr])
            (isfinite(a) && isfinite(b)) || continue
            push!(diffs, b - a) # power_dependent - telecom_only
        end

        isempty(diffs) && continue
        n_changed = count(d -> abs(d) > tol, diffs)

        push!(rows, (metric=String(m), n=length(diffs), n_changed=n_changed, pct_changed=round(100 * n_changed / length(diffs); digits=2), mean_diff=mean(diffs), max_diff=maximum(diffs)))
    end

    summary = DataFrame(rows)
    @info "Power dependency comparison (power_dependent - telecom_only)" period=period
    show(summary; allrows=true, allcols=true)
    println()
    return summary
end

function run_latex()
    df = load_results(power_dependency=nothing)
    save_continuity_cutoff_figures(df)
    save_state_risk_comparison_plots(df)
    save_geographic_risk_comparison_maps(df)
    save_accessibility_latex_table(df)
    save_distance_coverage_plot()
    save_baseline_coverage_figures(df)
    save_redundancy_analysis_plots(df)
    save_power_dependency_comparison_plot()              # 1-year window
    save_power_dependency_comparison_plot(period=nothing) # all periods
    telco_df = load_telco_failure_df(power_dependency="telecom_only")
    save_hazard_failure_figures((facilities=df, telco_assets=telco_df))
end

run_latex()