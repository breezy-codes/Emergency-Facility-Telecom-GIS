using JSON3
using DataFrames
using Proj

include("../config.jl")
include("../analysis/helper_functions.jl")

"""
    filter_geojson_by_states(input_path, output_path; states=STATES)

Filter a GeoJSON FeatureCollection to only features whose `properties.state`
matches one of `states` (using `_state_code`), preserving `name` and `crs`.
"""
function filter_geojson_by_states(
    input_path::AbstractString,
    output_path::AbstractString;
    states=STATES,
)
    isfile(input_path) || error("GeoJSON file not found: $input_path")
    data = _json(input_path)
    hasproperty(data, :features) || error("Expected a GeoJSON FeatureCollection in $input_path")

    allowed = Set(uppercase.(strip.(string.(states))))

    kept = filter(data.features) do feature
        props = _get(feature, :properties, nothing)
        props === nothing && return false
        raw_state = _get(props, :state, nothing)
        raw_state === nothing && return false
        return _state_code(raw_state) in allowed
    end

    out = Dict{String,Any}(
        "type" => "FeatureCollection",
        "features" => kept,
    )
    hasproperty(data, :name) && (out["name"] = data.name)
    hasproperty(data, :crs) && (out["crs"] = data.crs)

    mkpath(dirname(output_path))
    open(output_path, "w") do io
        JSON3.write(io, out)
    end

    @info "Filtered GeoJSON by states" input=input_path output=output_path total=length(data.features) kept=length(kept)
    return output_path
end

filter_geojson_by_states(
    joinpath(RAW_DIR, "infrastructure", "Power_Lines.geojson"),
    joinpath(INFRASTRUCTURE_DIR, "Power_Lines_study_states.geojson"),
)

filter_geojson_by_states(
    joinpath(RAW_DIR, "infrastructure", "Substations.geojson"),
    joinpath(INFRASTRUCTURE_DIR, "Substations_study_states.geojson"),
)