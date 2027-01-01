using Serialization

# ============================================================
# BUILD FACILITY-ASSET TABLES
# ============================================================

function _extract_hazard_probability_with_fallback(raster, longitude::Real, latitude::Real; max_distance_m::Real=100.0)
    max_distance_m >= 0 || throw(ArgumentError("Maximum fallback distance must be non-negative"))

    x, y = WGS84_TO_AU_ALBERS(Float64(longitude), Float64(latitude))
    gt = raster.geotransform
    values = raster.values
    nrows, ncols = size(values)

    (iszero(gt[3]) && iszero(gt[5])) || throw(ArgumentError("Rotated rasters are not supported by the fallback extraction"))

    # Calculate the raster cell containing the coordinate.
    col = floor(Int, (x - gt[1]) / gt[2]) + 1
    row = floor(Int, (y - gt[4]) / gt[6]) + 1

    # Check whether a cell contains a valid probability.
    is_valid(row, col) = checkbounds(Bool, values, row, col) && isfinite(values[row, col]) && (raster.nodata === nothing || !isequal(values[row, col], raster.nodata)) && 0.0 <= values[row, col] <= 1.0

    # Return the direct extraction when possible.
    if is_valid(row, col)
        return (probability=Float64(values[row, col]), used_fallback=false, distance_m=0.0)
    end

    # Search nearby cells for the nearest valid pixel.
    search_radius = ceil(Int, max_distance_m / min(abs(gt[2]), abs(gt[6]))) + 1
    best_distance = Inf
    best_probability = missing

    for candidate_row in max(1, row-search_radius):min(nrows, row+search_radius)
        for candidate_col in max(1, col-search_radius):min(ncols, col+search_radius)
            is_valid(candidate_row, candidate_col) || continue

            # Calculate the candidate pixel's geographic bounds.
            x1 = gt[1] + (candidate_col - 1) * gt[2]
            x2 = gt[1] + candidate_col * gt[2]
            y1 = gt[4] + (candidate_row - 1) * gt[6]
            y2 = gt[4] + candidate_row * gt[6]

            xmin, xmax = minmax(x1, x2)
            ymin, ymax = minmax(y1, y2)

            # Calculate distance from the facility to the pixel footprint.
            dx = max(xmin - x, 0.0, x - xmax)
            dy = max(ymin - y, 0.0, y - ymax)
            distance = hypot(dx, dy)

            if distance < best_distance
                best_distance = distance
                best_probability = Float64(values[candidate_row, candidate_col])
            end
        end
    end

    if best_distance <= max_distance_m
        return (probability=best_probability, used_fallback=true, distance_m=best_distance)
    end

    return (probability=missing, used_fallback=false, distance_m=missing)
end

"""
    add_hazard_probabilities!(df::DataFrame, rasters; state::AbstractString, longitude_col=:longitude, latitude_col=:latitude, fallback_distance_m::Real=100.0)

Add hazard probabilities to the given DataFrame `df` based on the provided `rasters` for each hazard.
"""
function add_hazard_probabilities!(df::DataFrame, rasters; state::AbstractString, longitude_col=:longitude, latitude_col=:latitude, fallback_distance_m::Real=100.0)
    state = uppercase(strip(state))
    haskey(STATE_HAZARDS, state) || throw(ArgumentError("No hazards configured for state '$state'"))

    required_columns = (longitude_col, latitude_col)
    missing_columns = filter(c -> !(c in propertynames(df)), required_columns)
    isempty(missing_columns) || throw(ArgumentError("Missing coordinate columns: $(collect(missing_columns))"))

    applicable_hazards = STATE_HAZARDS[state]

    for hazard in HAZARDS
        column = Symbol("$(hazard)_probability")

        if hazard in applicable_hazards
            haskey(rasters, hazard) || throw(ArgumentError("Missing $hazard raster for state $state"))

            raster = rasters[hazard]

            extractions = [
                ismissing(lon) || ismissing(lat) ?
                (probability=missing, used_fallback=false, distance_m=missing) :
                _extract_hazard_probability_with_fallback(raster, lon, lat; max_distance_m=fallback_distance_m)
                for (lon, lat) in zip(df[!, longitude_col], df[!, latitude_col])
            ]

            fallback_count = count(result -> result.used_fallback, extractions)
            zero_assigned_count = count(result -> ismissing(result.probability), extractions)

            df[!, column] = [ismissing(result.probability) ? 0.0 : result.probability for result in extractions]

            @info "Hazard probabilities extracted" state=state hazard=hazard total=nrow(df) valid=nrow(df) fallback=fallback_count zero_assigned=zero_assigned_count fallback_distance_m=fallback_distance_m
        else
            df[!, column] = fill(missing, nrow(df))
        end
    end

    return df
end

# ============================================================
# PSRLG EVENT-LEVEL EXPOSURE MATRICES
# ============================================================

"""
    _point_hit(raster, x, y) -> Bool

Check whether projected point `(x, y)` in EPSG:3577 hits a flooded/burned cell (`== 1`) in a binary event raster.
"""
function _point_hit(raster, x::Real, y::Real)
    gt = raster.geotransform
    col = floor(Int, (x - gt[1]) / gt[2]) + 1
    row = floor(Int, (y - gt[4]) / gt[6]) + 1
    values = raster.values
    checkbounds(Bool, values, row, col) || return false
    val = values[row, col]
    return val !== missing && val == 1
end

"""
    _segment_hit(raster, x1, y1, x2, y2) -> Bool

Sample points along projected segment `[(x1, y1), (x2, y2)]` (spaced at half the raster cell size)
and return `true` if any sample falls inside a burned/flooded cell (`== 1`).
"""
function _segment_hit(raster, x1::Real, y1::Real, x2::Real, y2::Real)
    step = min(abs(raster.geotransform[2]), abs(raster.geotransform[6])) * 0.5
    len = hypot(x2 - x1, y2 - y1)
    n_steps = max(1, ceil(Int, len / step))
    for k in 0:n_steps
        t = k / n_steps
        x = x1 + t * (x2 - x1)
        y = y1 + t * (y2 - y1)
        _point_hit(raster, x, y) && return true
    end
    return false
end

"""
    _event_raster_paths(state::AbstractString, hazard::AbstractString) -> Vector{Tuple{String, Union{String, Nothing}}}

Return `(event_id, path)` pairs for all events in the hazard record.
For `"fire"`, seasons without a `.tif` file in `OBSERVATION_START:OBSERVATION_END` are included with `path = nothing` (all zeros).
"""
function _event_raster_paths(state::AbstractString, hazard::AbstractString)
    s_low = lowercase(state)
    h_low = lowercase(hazard)
    events = Tuple{String,Union{String,Nothing}}[]

    if h_low == "fire"
        events_dir = joinpath(BUSHFIRE_DIR, "events", s_low)
        for year in OBSERVATION_START:OBSERVATION_END
            p = joinpath(events_dir, "season_$(year).tif")
            push!(events, ("$(state)_fire_$(year)", isfile(p) ? p : nothing))
        end
    elseif h_low == "flood" && uppercase(state) == "TAS"
        events_dir = joinpath("data", "flood_history", "events")
        isdir(events_dir) || error("Flood events directory not found: $events_dir")
        files = sort!(filter(f -> occursin(r"_250m\.tif$"i, basename(f)), readdir(events_dir; join=true)))
        for f in files
            eid = replace(basename(f), r"_250m\.tif$"i => "")
            push!(events, (eid, f))
        end
    end

    return events
end

"""
    build_psrlg_event_matrices(state, hazard, facilities, sites, substations, powerlines)

Build binary event-hit matrices `H_h^y(i)` (`n_entities × n_events`) for facilities, telecom sites,
substations, and powerline segments, plus the power co-exposure matrix `E_h_pwr[t, y] = max(H[t,y], H_sub[s(t),y], H_line[l(t),y])`.
Also exports `psrlg_events_<state>_<hazard>.csv` for reviewer R1.3.
"""
function build_psrlg_event_matrices(state::AbstractString, hazard::AbstractString, facilities::AbstractDataFrame, sites::AbstractDataFrame, substations::AbstractDataFrame, powerlines::AbstractDataFrame)
    events = _event_raster_paths(state, hazard)
    n_events = length(events)
    event_ids = [e[1] for e in events]

    n_fac = nrow(facilities)
    n_sites = nrow(sites)
    n_sub = nrow(substations)
    n_line = nrow(powerlines)

    fac_hits = falses(n_fac, n_events)
    site_hits = falses(n_sites, n_events)
    sub_hits = falses(n_sub, n_events)
    line_hits = falses(n_line, n_events)

    fac_xy = [_project_xy((r.longitude, r.latitude)) for r in eachrow(facilities)]
    site_xy = [_project_xy((r.longitude, r.latitude)) for r in eachrow(sites)]

    for (yi, (eid, path)) in enumerate(events)
        path === nothing && continue
        raster = load_hazard_raster(path)

        for i in 1:n_fac
            fac_hits[i, yi] = _point_hit(raster, fac_xy[i][1], fac_xy[i][2])
        end
        for i in 1:n_sites
            site_hits[i, yi] = _point_hit(raster, site_xy[i][1], site_xy[i][2])
        end
        for i in 1:n_sub
            sub_hits[i, yi] = _point_hit(raster, substations.x[i], substations.y[i])
        end
        for i in 1:n_line
            line_hits[i, yi] = _segment_hit(raster, powerlines.x1[i], powerlines.y1[i], powerlines.x2[i], powerlines.y2[i])
        end
    end

    # Compute power co-exposure indicator E_h_pwr[t, y]
    site_pwr_hits = falses(n_sites, n_events)
    for i in 1:n_sites
        si = sites.nearest_substation_idx[i]
        li = sites.nearest_powerline_seg_idx[i]
        for yi in 1:n_events
            site_pwr_hits[i, yi] = site_hits[i, yi] || sub_hits[si, yi] || line_hits[li, yi]
        end
    end

    # Export PSRLG event summary CSV (R1.3)
    psrlg_rows = NamedTuple[]
    for (yi, eid) in enumerate(event_ids)
        push!(psrlg_rows, (
            event_id=eid,
            state=state,
            hazard=hazard,
            n_facilities_hit=count(@view fac_hits[:, yi]),
            n_telecom_sites_hit=count(@view site_hits[:, yi]),
            n_telecom_sites_pwr_hit=count(@view site_pwr_hits[:, yi]),
            n_substations_hit=count(@view sub_hits[:, yi]),
            n_powerline_segments_hit=count(@view line_hits[:, yi]),
        ))
    end
    psrlg_csv = joinpath(OUTPUT_DIR, "psrlg_events_$(lowercase(state))_$(lowercase(hazard)).csv")
    CSV.write(psrlg_csv, DataFrame(psrlg_rows))
    @info "PSRLG event matrices built" state=state hazard=hazard events=n_events csv=psrlg_csv

    return (
        event_ids=event_ids,
        n_events=n_events,
        fac_hits=fac_hits,
        site_hits=site_hits,
        site_pwr_hits=site_pwr_hits,
        sub_hits=sub_hits,
        line_hits=line_hits,
    )
end

"""
    analyse_multi_hazard(facilities, sites, event_matrices; asset_conditional_failure_probabilities, facility_conditional_failure_probabilities, config=ModelConfig(), analysis_periods=ANALYSIS_PERIODS)

Run the multi-hazard PSRLG analysis for both `:telecom_only` and `:power_dependent` modes.
"""
function analyse_multi_hazard(facilities::AbstractDataFrame, sites::AbstractDataFrame, event_matrices::AbstractDict; asset_conditional_failure_probabilities::AbstractDict, facility_conditional_failure_probabilities::AbstractDict, config::ModelConfig=ModelConfig(), analysis_periods=ANALYSIS_PERIODS)
    available_states = unique(uppercase.(strip.(string.(facilities.state))))
    all_hazards = unique(h for state in available_states for h in STATE_HAZARDS[state])

    for hazard in all_hazards
        haskey(asset_conditional_failure_probabilities, hazard) || throw(ArgumentError("Missing conditional asset failure probability for '$hazard'"))
        haskey(facility_conditional_failure_probabilities, hazard) || throw(ArgumentError("Missing conditional facility failure probability for '$hazard'"))
        _validate_hazard_probability(asset_conditional_failure_probabilities[hazard], hazard, "Conditional asset failure probability")
        _validate_hazard_probability(facility_conditional_failure_probabilities[hazard], hazard, "Conditional facility failure probability")
    end

    scenarios = [
        (name, CoverageScenario(name, scenario.nominal_distance_m, scenario.pathloss_exponent, scenario.shadow_fading_std_db))
        for (name, scenario) in COVERAGE_SCENARIOS
    ]
    thresholds = [_coverage_distance_threshold(scenario, config) for (_, scenario) in scenarios]

    facility_xy = [_project_xy((r.longitude, r.latitude)) for r in eachrow(facilities)]
    site_xy = [_project_xy((r.longitude, r.latitude)) for r in eachrow(sites)]

    nearby_by_facility = [Tuple{Int,Float64}[] for _ in eachindex(facility_xy)]
    nearest_distance_by_facility = fill(Inf, length(facility_xy))

    for (fi, (fx, fy)) in enumerate(facility_xy), (si, (sx, sy)) in enumerate(site_xy)
        distance = hypot(fx - sx, fy - sy)
        nearest_distance_by_facility[fi] = min(nearest_distance_by_facility[fi], distance)
        distance <= maximum(thresholds) && push!(nearby_by_facility[fi], (si, distance))
    end

    # Map facility_id and site_id to their row index within each state's event matrix
    state_fac_idx = Dict{Tuple{String,String},Int}()
    state_site_idx = Dict{Tuple{String,String},Int}()
    for state in available_states
        sf = findall(r -> uppercase(strip(string(r))) == state, facilities.state)
        for (local_i, global_i) in enumerate(sf)
            state_fac_idx[(state, string(facilities.facility_id[global_i]))] = local_i
        end
        ss = findall(r -> uppercase(strip(string(r))) == state, sites.state)
        for (local_i, global_i) in enumerate(ss)
            state_site_idx[(state, string(sites.asset_id[global_i]))] = local_i
        end
    end

    results = NamedTuple[]

    for mode in (:telecom_only, :power_dependent)
        for ((scenario_name, scenario), threshold) in zip(scenarios, thresholds)
            for (fi, facility) in enumerate(eachrow(facilities))
                state = uppercase(strip(string(facility.state)))
                hazard_names = collect(STATE_HAZARDS[state])
                local_fi = state_fac_idx[(state, string(facility.facility_id))]

                nearby = NamedTuple[]
                for (si, distance) in nearby_by_facility[fi]
                    distance <= threshold || continue
                    site = sites[si, :]
                    site_state = uppercase(strip(string(site.state)))
                    site_state == state || continue

                    push!(nearby, (
                        facility_id=facility.facility_id,
                        asset_id=site.asset_id,
                        distance=distance,
                        state=site_state,
                    ))
                end

                assets = isempty(nearby) ?
                         DataFrame(
                    facility_id=eltype(facilities.facility_id)[],
                    asset_id=eltype(sites.asset_id)[],
                    distance=Float64[],
                    state=String[],
                ) : DataFrame(nearby)

                # Build per-hazard event-hit slices for this facility and its nearby assets
                facility_event_hits = Dict{String,BitVector}()
                asset_event_hits = Dict{String,BitMatrix}()
                for h in hazard_names
                    mat = event_matrices[(state, h)]
                    facility_event_hits[h] = mat.fac_hits[local_fi, :]
                    hit_mat = mode === :power_dependent ? mat.site_pwr_hits : mat.site_hits
                    if isempty(assets)
                        asset_event_hits[h] = falses(0, mat.n_events)
                    else
                        idxs = [state_site_idx[(state, string(row.asset_id))] for row in eachrow(assets)]
                        asset_event_hits[h] = hit_mat[idxs, :]
                    end
                end

                for N in analysis_periods
                    result = analyse_facility(
                        facility.facility_id,
                        assets,
                        asset_event_hits,
                        facility_event_hits,
                        scenario;
                        config=config,
                        analysis_period_years=N,
                        asset_conditional_failure_probabilities=asset_conditional_failure_probabilities,
                        facility_conditional_failure_probabilities=facility_conditional_failure_probabilities,
                    )

                    fire_occ = haskey(facility_event_hits, "fire") && !isempty(facility_event_hits["fire"]) ?
                               scale_to_n_years(mean(facility_event_hits["fire"]), N) : missing
                    flood_occ = haskey(facility_event_hits, "flood") && !isempty(facility_event_hits["flood"]) ?
                                scale_to_n_years(mean(facility_event_hits["flood"]), N) : missing

                    nearest_distance = nearest_distance_by_facility[fi]

                    push!(results, (
                        facility_id=result.facility_id,
                        state=state,
                        facility_name=String(facility.name),
                        scenario=result.scenario,
                        power_dependency=string(mode),
                        analysis_period_years=N,
                        hazards=join(hazard_names, ";"),
                        fire_occurrence_probability=fire_occ,
                        flood_occurrence_probability=flood_occ,
                        num_candidate_assets=result.num_candidate_assets,
                        nearest_asset_distance_m=nearest_distance,
                        within_range=nearest_distance <= threshold,
                        normal_coverage_probability=result.normal_coverage_probability,
                        no_coverage_probability=result.no_coverage_probability,
                        fire_continuity_probability=result.fire_continuity_probability,
                        flood_continuity_probability=result.flood_continuity_probability,
                        fire_cutoff_probability=result.fire_cutoff_probability,
                        flood_cutoff_probability=result.flood_cutoff_probability,
                        fire_facility_failure_probability=result.fire_facility_failure_probability,
                        flood_facility_failure_probability=result.flood_facility_failure_probability,
                        fire_asset_failure_probability=result.fire_asset_failure_probability,
                        flood_asset_failure_probability=result.flood_asset_failure_probability,
                        fire_effective_asset_count=result.fire_effective_asset_count,
                        flood_effective_asset_count=result.flood_effective_asset_count,
                        fire_redundancy_risk=result.fire_redundancy_risk,
                        flood_redundancy_risk=result.flood_redundancy_risk,
                        fire_joint_risk_probability=result.fire_joint_risk_probability,
                        flood_joint_risk_probability=result.flood_joint_risk_probability,
                        fire_redundancy_aware_risk_score=result.fire_redundancy_aware_risk_score,
                        flood_redundancy_aware_risk_score=result.flood_redundancy_aware_risk_score,
                    ))
                end
            end
        end
    end

    return isempty(results) ? DataFrame() : DataFrame(results)
end


"""
    plot_hazard_raster_facilities(raster, facilities, state, hazard, ...)
"""
function plot_hazard_raster_facilities(raster, facilities::AbstractDataFrame, state::AbstractString, hazard::AbstractString, longitude_col=:longitude, latitude_col=:latitude, probability_col=Symbol("$(hazard)_probability"), fallback_col=nothing)
    gt = raster.geotransform
    values = raster.values
    nrows, ncols = size(values)

    x_coords = [gt[1] + (j - 0.5) * gt[2] for j in 1:ncols]
    y_coords = [gt[4] + (i - 0.5) * gt[6] for i in 1:nrows]

    valid_mask = map(values) do value
        isfinite(value) && (raster.nodata === nothing || !isequal(value, raster.nodata)) && 0.0 <= value <= 1.0
    end

    raster_values = Float64.(values)
    raster_values[.!valid_mask] .= NaN
    raster_values = reverse(raster_values, dims=1)

    p = heatmap(x_coords, reverse(y_coords), raster_values; xlabel="Easting (m)", ylabel="Northing (m)", title="$state $hazard probability raster and facilities", colorbar_title="Hazard probability", aspect_ratio=:equal, legend=:outertopright, size=(1100, 850))

    facility_x = Float64[]
    facility_y = Float64[]
    facility_status = Symbol[]

    for row in eachrow(facilities)
        (ismissing(row[longitude_col]) || ismissing(row[latitude_col])) && continue
        x, y = WGS84_TO_AU_ALBERS(Float64(row[longitude_col]), Float64(row[latitude_col]))
        push!(facility_x, x)
        push!(facility_y, y)

        if fallback_col !== nothing && fallback_col in propertynames(facilities) && row[fallback_col] === true
            push!(facility_status, :fallback)
        elseif ismissing(row[probability_col])
            push!(facility_status, :missing)
        else
            push!(facility_status, :valid)
        end
    end

    for (status, colour, label) in (
        (:valid, :green, "Direct extraction"),
        (:fallback, :orange, "50 m fallback"),
        (:missing, :red, "Missing probability"),
    )
        indices = findall(==(status), facility_status)
        isempty(indices) && continue
        scatter!(p, facility_x[indices], facility_y[indices]; color=colour, markersize=4, markerstrokewidth=0, label="$label ($(length(indices)))")
    end

    output_path = joinpath(PLOT_PAPER_DIR, "$(lowercase(state))_$(lowercase(hazard))_raster_facilities.png")
    savefig(p, output_path)
    @info "Hazard raster facility plot saved" state=state hazard=hazard path=output_path
    return p
end

"""
    run_spatial_analysis(; asset_conditional_failure_probabilities, facility_conditional_failure_probabilities)
"""
function run_spatial_analysis(; asset_conditional_failure_probabilities::AbstractDict, facility_conditional_failure_probabilities::AbstractDict)
    psrlg_dir = joinpath(OUTPUT_DIR, "psrlg")

    @info "Loading pre-built power-mapped telecom sites"
    sites_path = joinpath(psrlg_dir, "sites_power_mapped.jls")
    isfile(sites_path) || error("Missing power-mapped sites: $sites_path. Run build_psrlg_matrices.jl first.")
    all_sites = deserialize(sites_path)

    sites = Dict(
        state => filter(row -> row.state == state, all_sites)
        for state in STATES
    )

    @info "Loading evacuation facilities"
    facilities = Dict(
        state => load_evacuation_facilities(EVACUATION_PATHS[Symbol(state)], state)
        for state in STATES
    )

    @info "Loading pre-built PSRLG event-hit matrices"
    event_matrices = Dict{Tuple{String,String},Any}()
    for state in STATES
        for hazard in STATE_HAZARDS[state]
            path = joinpath(psrlg_dir, "psrlg_$(lowercase(state))_$(lowercase(hazard)).jls")
            isfile(path) || error("Missing PSRLG matrix: $path. Run build_psrlg_matrices.jl first.")
            event_matrices[(state, hazard)] = deserialize(path)
        end
    end

    all_facilities = vcat((facilities[state] for state in STATES)...; cols=:union)
    all_sites_combined = vcat((sites[state] for state in STATES)...; cols=:union)

    @info "Running multi-hazard PSRLG analysis" facilities=nrow(all_facilities) sites=nrow(all_sites_combined)
    all_results = analyse_multi_hazard(
        all_facilities,
        all_sites_combined,
        event_matrices;
        config=MODEL_CONFIG,
        asset_conditional_failure_probabilities=asset_conditional_failure_probabilities,
        facility_conditional_failure_probabilities=facility_conditional_failure_probabilities,
    )

    CSV.write(joinpath(OUTPUT_DIR, "facility_coordinates.csv"), select(all_facilities, :facility_id, :latitude, :longitude))
    CSV.write(joinpath(OUTPUT_DIR, "telecom_asset_coordinates.csv"), select(all_sites_combined, :asset_id, :latitude, :longitude, :name, :state))
    CSV.write(joinpath(OUTPUT_DIR, "all_results.csv"), all_results)

    summary = combine(
        groupby(all_results, [:state, :scenario, :power_dependency, :analysis_period_years, :hazards]),
        nrow => :num_facilities,
        :normal_coverage_probability => mean => :mean_normal_coverage_probability,
        :no_coverage_probability => mean => :mean_no_coverage_probability,
        :fire_continuity_probability => x -> mean(skipmissing(x)) => :mean_fire_continuity_probability,
        :flood_continuity_probability => x -> mean(skipmissing(x)) => :mean_flood_continuity_probability,
        :fire_cutoff_probability => x -> mean(skipmissing(x)) => :mean_fire_cutoff_probability,
        :flood_cutoff_probability => x -> mean(skipmissing(x)) => :mean_flood_cutoff_probability,
        :fire_facility_failure_probability => x -> mean(skipmissing(x)) => :mean_fire_facility_failure_probability,
        :flood_facility_failure_probability => x -> mean(skipmissing(x)) => :mean_flood_facility_failure_probability,
        :fire_asset_failure_probability => x -> mean(skipmissing(x)) => :mean_fire_asset_failure_probability,
        :flood_asset_failure_probability => x -> mean(skipmissing(x)) => :mean_flood_asset_failure_probability,
        :fire_effective_asset_count => x -> mean(skipmissing(x)) => :mean_fire_effective_asset_count,
        :flood_effective_asset_count => x -> mean(skipmissing(x)) => :mean_flood_effective_asset_count,
        :fire_redundancy_risk => x -> mean(skipmissing(x)) => :mean_fire_redundancy_risk,
        :flood_redundancy_risk => x -> mean(skipmissing(x)) => :mean_flood_redundancy_risk,
        :fire_joint_risk_probability => x -> mean(skipmissing(x)) => :mean_fire_joint_risk_probability,
        :flood_joint_risk_probability => x -> mean(skipmissing(x)) => :mean_flood_joint_risk_probability,
        :fire_redundancy_aware_risk_score => x -> mean(skipmissing(x)) => :mean_fire_redundancy_aware_risk_score,
        :flood_redundancy_aware_risk_score => x -> mean(skipmissing(x)) => :mean_flood_redundancy_aware_risk_score,
    )
    CSV.write(joinpath(OUTPUT_DIR, "summary_by_state_scenario_hazards.csv"), summary)

    @info "Multi-hazard PSRLG spatial analysis complete" output_directory=OUTPUT_DIR rows=nrow(all_results)
    return (facilities=all_facilities, sites=all_sites_combined, all=all_results, summary=summary)
end