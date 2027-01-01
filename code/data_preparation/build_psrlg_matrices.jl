using ArchGDAL
using CSV
using DataFrames
using JSON3
using Proj
using Serialization
using Statistics

include("../config.jl")
include("../analysis/helper_functions.jl")
include("../analysis/probability_model.jl")
include("../analysis/spatial_analysis.jl")

const PSRLG_DIR = joinpath(OUTPUT_DIR, "psrlg")
mkpath(PSRLG_DIR)

@info "Loading telecom sites"
all_sites = load_telco_sites()

@info "Loading filtered bulk power infrastructure (>= 66 kV)"
substations = load_substations(joinpath(INFRASTRUCTURE_DIR, "Substations_study_states.geojson"))
powerlines = load_powerlines(joinpath(INFRASTRUCTURE_DIR, "Power_Lines_study_states.geojson"))
map_sites_to_power!(all_sites, substations, powerlines)

sites = Dict(
    state => filter(row -> row.state == state, all_sites)
    for state in STATES
)

@info "Loading evacuation facilities"
facilities = Dict(
    state => load_evacuation_facilities(EVACUATION_PATHS[Symbol(state)], state)
    for state in STATES
)

# Save the power-mapped sites once so main.jl doesn't have to re-run map_sites_to_power!
serialize(joinpath(PSRLG_DIR, "sites_power_mapped.jls"), all_sites)

for state in STATES
    for hazard in STATE_HAZARDS[state]
        @info "Building PSRLG matrix" state=state hazard=hazard
        mat = build_psrlg_event_matrices(
            state, hazard, facilities[state], sites[state], substations, powerlines
        )

        out_path = joinpath(PSRLG_DIR, "psrlg_$(lowercase(state))_$(lowercase(hazard)).jls")
        serialize(out_path, mat)
        @info "Saved PSRLG matrix" path=out_path events=mat.n_events
    end
end

@info "All PSRLG matrices built and saved" dir=PSRLG_DIR