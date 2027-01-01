using Distributions
using DataFrames
using Proj
using GeoInterface
using LibSpatialIndex
using LibGEOS
using JSON3
using CSV
using Statistics
using Plots
using StatsPlots
using Measures
using ArchGDAL

include("config.jl")
include("analysis/helper_functions.jl")

include("analysis/probability_model.jl")
include("analysis/spatial_analysis.jl")

# The following 2 lines prevent it from showing popup windows for each plot.
ENV["GKSwstype"] = "nul"  # Use the GR backend for plotting
gr()  # Set the GR backend for plotting


"""
    analyse_facility(facility_id, assets::AbstractDataFrame, asset_event_hits::AbstractDict, facility_event_hits::AbstractDict, scenario::CoverageScenario; config::ModelConfig=ModelConfig(), analysis_period_years::Integer=1, asset_conditional_failure_probabilities::AbstractDict, facility_conditional_failure_probabilities::AbstractDict)

Analyse the PSRLG event-level risk for a single facility given its associated assets, binary event-hit matrices, and a telecommunications coverage scenario.
Evaluates all metrics conditionally within each hazard event `y`, averages to single-year (`N = 1`) values, and scales probabilities to `analysis_period_years`.
"""
function analyse_facility(facility_id, assets::AbstractDataFrame, asset_event_hits::AbstractDict, facility_event_hits::AbstractDict, scenario::CoverageScenario; config::ModelConfig=ModelConfig(), analysis_period_years::Integer=1, asset_conditional_failure_probabilities::AbstractDict, facility_conditional_failure_probabilities::AbstractDict)
    analysis_period_years > 0 || throw(ArgumentError("Analysis period must be positive"))

    candidates = get_candidate_assets(assets, scenario; config=config)
    p_cov = normal_coverage_probability(candidates, scenario)
    p_no_cov = facility_no_coverage_probability(candidates, scenario)

    # Identify row indices of candidate assets inside `assets` so we can slice `asset_event_hits`
    candidate_mask = [coverage_probability(d, scenario) >= config.minimum_coverage_probability for d in assets.distance]
    p_et = candidates.coverage_probability
    n_cand = nrow(candidates)

    p_cont = Dict{String,Union{Missing,Float64}}()
    cutoff_probabilities = Dict{String,Union{Missing,Float64}}()
    facility_failures = Dict{String,Union{Missing,Float64}}()
    asset_failure_means = Dict{String,Union{Missing,Float64}}()
    effective_asset_counts = Dict{String,Union{Missing,Float64}}()
    redundancy_risks = Dict{String,Union{Missing,Float64}}()
    joint_risks = Dict{String,Union{Missing,Float64}}()
    redundancy_aware_risks = Dict{String,Union{Missing,Float64}}()

    for (hazard_raw, fac_hits) in facility_event_hits
        hazard = lowercase(strip(string(hazard_raw)))
        q_th = asset_conditional_failure_probabilities[hazard]
        a_eh = facility_conditional_failure_probabilities[hazard]
        n_events = length(fac_hits)

        n_events == 0 && continue

        # Slice binary hit matrix to candidate assets only: (n_cand × n_events)
        cand_hits = asset_event_hits[hazard_raw][candidate_mask, :]

        # Event-level vectors
        p_cut_y = Vector{Float64}(undef, n_events)
        a_eh_y = Vector{Float64}(undef, n_events)
        p_comb_y = Vector{Float64}(undef, n_events)
        n_eff_y = Vector{Float64}(undef, n_events)
        r_red_y = Vector{Float64}(undef, n_events)
        r_red_aware_y = Vector{Float64}(undef, n_events)
        q_mean_y = Vector{Float64}(undef, n_events)

        for y in 1:n_events
            a_y = event_facility_failure_probability(a_eh, fac_hits[y])
            a_eh_y[y] = a_y

            if n_cand == 0
                cut_y = 1.0
                p_cut_y[y] = cut_y
                p_comb_y[y] = a_y * cut_y
                n_eff_y[y] = 0.0
                r_red_y[y] = 1.0
                r_red_aware_y[y] = 1.0
                q_mean_y[y] = 0.0
            else
                prod_fail = 1.0
                sum_eff = 0.0
                sum_q = 0.0
                for t in 1:n_cand
                    q_y = event_asset_failure_probability(q_th, cand_hits[t, y])
                    u_y = usable_coverage_probability(p_et[t], q_y)
                    prod_fail *= (1.0 - u_y)
                    sum_eff += u_y
                    sum_q += q_y
                end
                cut_y = prod_fail
                red_y = max(0.0, 1.0 - sum_eff / 3.0)

                p_cut_y[y] = cut_y
                p_comb_y[y] = a_y * cut_y
                n_eff_y[y] = sum_eff
                r_red_y[y] = red_y
                r_red_aware_y[y] = 1.0 - (1.0 - a_y) * (1.0 - red_y)
                q_mean_y[y] = sum_q / n_cand
            end
        end

        # Aggregate across events to single-year (N = 1) values
        a_eh_1 = mean(a_eh_y)
        p_cut_1 = mean(p_cut_y)
        p_comb_1 = mean(p_comb_y)
        q_th_1 = mean(q_mean_y)

        # Scale probabilities to N years ONLY after event aggregation
        facility_failures[hazard] = scale_to_n_years(a_eh_1, analysis_period_years)
        cutoff_probabilities[hazard] = scale_to_n_years(p_cut_1, analysis_period_years)
        p_cont[hazard] = 1.0 - cutoff_probabilities[hazard]
        joint_risks[hazard] = scale_to_n_years(p_comb_1, analysis_period_years)

        if n_cand == 0
            asset_failure_means[hazard] = missing
            effective_asset_counts[hazard] = missing
            redundancy_risks[hazard] = missing
            redundancy_aware_risks[hazard] = missing
        else
            asset_failure_means[hazard] = scale_to_n_years(q_th_1, analysis_period_years)
            effective_asset_counts[hazard] = mean(n_eff_y)
            redundancy_risks[hazard] = mean(r_red_y)
            redundancy_aware_risks[hazard] = mean(r_red_aware_y)
        end
    end

    return (
        facility_id=facility_id,
        scenario=scenario.name,
        analysis_period_years=analysis_period_years,
        num_candidate_assets=n_cand,
        normal_coverage_probability=p_cov,
        no_coverage_probability=p_no_cov,
        fire_continuity_probability=get(p_cont, "fire", missing),
        flood_continuity_probability=get(p_cont, "flood", missing),
        fire_cutoff_probability=get(cutoff_probabilities, "fire", missing),
        flood_cutoff_probability=get(cutoff_probabilities, "flood", missing),
        fire_facility_failure_probability=get(facility_failures, "fire", missing),
        flood_facility_failure_probability=get(facility_failures, "flood", missing),
        fire_asset_failure_probability=get(asset_failure_means, "fire", missing),
        flood_asset_failure_probability=get(asset_failure_means, "flood", missing),
        fire_effective_asset_count=get(effective_asset_counts, "fire", missing),
        flood_effective_asset_count=get(effective_asset_counts, "flood", missing),
        fire_redundancy_risk=get(redundancy_risks, "fire", missing),
        flood_redundancy_risk=get(redundancy_risks, "flood", missing),
        fire_joint_risk_probability=get(joint_risks, "fire", missing),
        flood_joint_risk_probability=get(joint_risks, "flood", missing),
        fire_redundancy_aware_risk_score=get(redundancy_aware_risks, "fire", missing),
        flood_redundancy_aware_risk_score=get(redundancy_aware_risks, "flood", missing),
    )
end

analysis = run_spatial_analysis(
    asset_conditional_failure_probabilities=ASSET_FAILURE_PROBABILITIES,
    facility_conditional_failure_probabilities=FACILITY_FAILURE_PROBABILITIES,
)

include("analysis/paper_results.jl")