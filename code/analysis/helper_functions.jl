using ArchGDAL
using Base.Threads

struct PolygonSpatialIndex{T,P}
    tree::T
    polygons::P
end

struct EarthquakeContour
    geometry
    pga::Float64
end

struct LineSpatialIndex
    contours::Vector{EarthquakeContour}
end

# ============================================================
# GENERIC HELPERS
# ============================================================

# GeoJSON coordinates are assumed to be longitude/latitude in WGS84 (EPSG:4326).
# All projected spatial calculations use GDA94 / Australian Albers (EPSG:3577).
const TARGET_CRS = "EPSG:3577"
const WGS84_TO_AU_ALBERS = Proj.Transformation("EPSG:4326", TARGET_CRS; always_xy=true)

_json(path::AbstractString) = JSON3.read(read(path, String))

_get(obj, key::Symbol, default=nothing) = hasproperty(obj, key) ? getproperty(obj, key) : default
_get_or(obj, key::Symbol, default) = something(_get(obj, key), default)

_number_or_nothing(::Nothing) = nothing
_number_or_nothing(x) = (v=tryparse(Float64, strip(string(x))); v !== nothing && isfinite(v) ? v : nothing)

_carrier_string(value) = string(value)
_carrier_string(value::AbstractVector) = join(_carrier_string.(value), ';')

_records(raw) = hasproperty(raw, :features) ? raw.features : raw
_properties(site) = _get(site, :properties, site)

_source_id(feature, props, i) = string(_get_or(feature, :id, _get_or(props, :fid, i)))
_facility_name(props, id) = string(_get_or(props, :title, _get_or(props, :lrr, _get_or(props, :name, "Facility $id"))))

_valid_coordinates(coords) = coords !== nothing && length(coords) >= 2 && all(x -> _number_or_nothing(x) !== nothing, coords[1:2])

# ============================================================
# LOAD FACILITY AND SITE DATA
# ============================================================

function _site_coordinates(site, props)
    coords = _get(site, :geometry) === nothing ? nothing : site.geometry.coordinates

    _valid_coordinates(coords) || (coords = nothing)

    lon = something(_number_or_nothing(_get(props, :longitude, nothing)), coords === nothing ? nothing : Float64(coords[1]))
    lat = something(_number_or_nothing(_get(props, :latitude, nothing)), coords === nothing ? nothing : Float64(coords[2]))

    return lat, lon
end

"""
    load_telco_sites(path::AbstractString=TELCO_SITES_PATH)

Load telecom site data from a JSON file and return a DataFrame with the relevant information.
"""
function load_telco_sites(path::AbstractString=TELCO_SITES_PATH)
    isfile(path) || error("Telecom sites file not found: $path")
    records = _records(_json(path))
    rows = NamedTuple[]
    sizehint!(rows, length(records))

    for (i, site) in enumerate(records)
        props = _properties(site)
        lat, lon = _site_coordinates(site, props)
        (lat === nothing || lon === nothing) && continue

        id = string(_get_or(props, :site_id, _get_or(site, :id, i)))

        push!(rows, (
            asset_id=id,
            latitude=lat,
            longitude=lon,
            name=string(_get(props, :name, "")),
            state=_state_code(_get(props, :state, "")),
            carriers=_carrier_string(_get(props, :carrier, nothing)),
        ))
    end

    isempty(rows) && error("No telecom sites with valid coordinates were loaded from $path")

    df = DataFrame(rows)
    unique!(df, :asset_id)

    for state in STATES
        any(==(state), df.state) || error("No telecom sites found for state $state in $path")
    end
    return df
end

"""
    load_evacuation_facilities(path::AbstractString, state_code::AbstractString)

Load evacuation facility data from a GeoJSON file and return a DataFrame with the relevant information.
"""
function load_evacuation_facilities(path::AbstractString, state_code::AbstractString)
    isfile(path) || error("Evacuation facility file not found: $path")
    data = _json(path)
    hasproperty(data, :features) || error("Expected a GeoJSON FeatureCollection in $path")

    state = _state_code(state_code)
    rows = NamedTuple[]
    sizehint!(rows, length(data.features))

    for (i, feature) in enumerate(data.features)
        coords = feature.geometry.coordinates
        _valid_coordinates(coords) || continue

        lon, lat = Float64(coords[1]), Float64(coords[2])
        props = feature.properties
        source_id = _source_id(feature, props, i)

        push!(rows, (
            facility_id="$(state)-$(source_id)",
            source_id=source_id,
            name=_facility_name(props, source_id),
            state=state,
            latitude=lat,
            longitude=lon,
        ))
    end

    isempty(rows) && error("No $state evacuation facilities with valid coordinates loaded from $path")

    df = DataFrame(rows)
    unique!(df, :facility_id)
    return df
end

# ============================================================
# BOUNDARY POLYGONS
# ============================================================
_project_xy(coord) = WGS84_TO_AU_ALBERS(Float64(coord[1]), Float64(coord[2]))
_geometry_type(geom) = Symbol(string(geom.type))
_boundary_polygons(geometry) = _boundary_polygons(Val(_geometry_type(geometry)), geometry.coordinates)
_boundary_polygons(::Val{:Polygon}, coords) = (coords,)
_boundary_polygons(::Val{:MultiPolygon}, coords) = coords

_ring_coordinates(ring) = ([Float64(point[1]) for point in ring], [Float64(point[2]) for point in ring])

function _plot_boundary_polygon!(p, polygon; color=:grey30, linewidth=0.8, fill_color=:lightgrey, fill_alpha=0.25)
    isempty(polygon) && return p
    exterior = first(polygon)
    length(exterior) < 5000 && return p

    lon, lat = _ring_coordinates(exterior)
    plot!(p, Shape(lon, lat); fillcolor=fill_color, fillalpha=fill_alpha, linecolor=color, linewidth=linewidth, label=false)

    for ring in Iterators.drop(polygon, 1)
        isempty(ring) && continue
        ring_lon, ring_lat = _ring_coordinates(ring)
        plot!(p, ring_lon, ring_lat; color=color, linewidth=linewidth, label=false)
    end

    return p
end

"""
    add_geojson_boundary!(p, geojson; color=:grey30, linewidth=0.8, fill_color=:lightgrey, fill_alpha=0.25)

Add the boundary polygons from a GeoJSON object to the given plot `p`. The function iterates over the features in the GeoJSON, extracts the polygon geometries, and plots them with the specified styling options. The `color`, `linewidth`, `fill_color`, and `fill_alpha` parameters control the appearance of the boundary lines and filled areas. The function returns the modified plot `p`.
"""
function add_geojson_boundary!(p, geojson; color=:grey30, linewidth=0.8, fill_color=:lightgrey, fill_alpha=0.25)
    for feature in geojson.features
        geometry = feature.geometry
        geometry === nothing && continue

        for polygon in _boundary_polygons(geometry)
            _plot_boundary_polygon!(p, polygon; color=color, linewidth=linewidth, fill_color=fill_color, fill_alpha=fill_alpha)
        end
    end

    return p
end

# ============================================================
# HAZARD RASTER LOADING
# ============================================================

function load_hazard_raster(path::AbstractString)
    isfile(path) || error("Hazard raster not found: $path")

    return ArchGDAL.read(path) do dataset
        ArchGDAL.nraster(dataset) == 1 || error("Expected a single-band raster: $path")

        band = ArchGDAL.getband(dataset, 1)
        values = permutedims(ArchGDAL.read(band))

        @info "Raster dimensions" array_size=size(values) width=ArchGDAL.width(dataset) height=ArchGDAL.height(dataset)

        size(values) == (ArchGDAL.height(dataset), ArchGDAL.width(dataset)) ||
            error("Unexpected raster array dimensions: $(size(values))")

        (
            values=values,
            geotransform=ArchGDAL.getgeotransform(dataset),
            projection=ArchGDAL.getproj(dataset),
            nodata=ArchGDAL.getnodatavalue(band),
        )
    end
end

function load_hazard_rasters(state::AbstractString)
    rasters = Dict{String,Any}()

    config = Dict(
        "fire" => (
            path=joinpath(BUSHFIRE_DIR, "$(lowercase(state))_annual_fire_probability_250m.tif"),
            threshold=nothing,
        ),
        "flood" => (
            path=state == "TAS" ? joinpath(FLOOD_PATH, "tas_flood_event_frequency_250m.tif") : nothing,
            threshold=1.0,
        ),
    )

    for (hazard, settings) in config
        settings.path === nothing && continue
        isfile(settings.path) || error("Required $hazard raster not found: $(settings.path)")

        rasters[hazard] = load_hazard_raster(settings.path)
        @info "Hazard raster loaded" hazard=hazard state=state
    end

    return rasters
end

# ============================================================
# HAZARD PROBABILITY EXTRACTION
# ============================================================

"""
    extract_hazard_probability(raster, longitude, latitude)

Extract the hazard probability at a geographic coordinate.

Returns `missing` if the coordinate falls outside the raster,
corresponds to a NoData cell, or contains an invalid value.
"""
function extract_hazard_probability(raster, longitude::Real, latitude::Real)
    x, y = WGS84_TO_AU_ALBERS(Float64(longitude), Float64(latitude))

    gt = raster.geotransform
    dx, dy = x - gt[1], y - gt[4]

    determinant = gt[2] * gt[6] - gt[3] * gt[5]
    iszero(determinant) && error("Invalid raster geotransform")

    col = floor(Int, (gt[6] * dx - gt[3] * dy) / determinant) + 1
    row = floor(Int, (-gt[5] * dx + gt[2] * dy) / determinant) + 1

    values = raster.values
    checkbounds(Bool, values, row, col) || return missing

    value = values[row, col]

    (value === missing || !isfinite(value)) && return missing
    raster.nodata !== nothing && isequal(value, raster.nodata) && return missing

    return 0.0 <= value <= 1.0 ? Float64(value) : missing
end


# ============================================================
# LOAD POWER INFRASTRUCTURE (SUBSTATIONS & >= 66 kV LINES)
# ============================================================

"""
    load_substations(path::AbstractString=joinpath(INFRASTRUCTURE_DIR, "Substations_study_states.geojson"))

Load electricity substation point features from a GeoJSON file.
Returns a DataFrame with `substation_id`, `name`, `state`, `latitude`, `longitude`, `x`, `y`.
"""
function load_substations(path::AbstractString=joinpath(INFRASTRUCTURE_DIR, "Substations_study_states.geojson"))
    isfile(path) || error("Substations file not found: $path")
    data = _json(path)
    hasproperty(data, :features) || error("Expected a GeoJSON FeatureCollection in $path")

    rows = NamedTuple[]
    counter = 0

    for feature in data.features
        geom = _get(feature, :geometry, nothing)
        geom === nothing && continue
        _geometry_type(geom) === :Point || continue
        coords = geom.coordinates
        _valid_coordinates(coords) || continue

        counter += 1
        lon, lat = Float64(coords[1]), Float64(coords[2])
        x, y = WGS84_TO_AU_ALBERS(lon, lat)
        props = _get(feature, :properties, NamedTuple())
        sid = string(_get_or(feature, :id, _get_or(props, :OBJECTID, _get_or(props, :fid, counter))))

        push!(rows, (
            substation_id=sid,
            name=string(_get_or(props, :NAME, _get_or(props, :name, "Substation $sid"))),
            state=string(_get_or(props, :STATE, _get_or(props, :state, ""))),
            latitude=lat,
            longitude=lon,
            x=x,
            y=y,
        ))
    end

    isempty(rows) && error("No substation Point features loaded from $path")
    df = DataFrame(rows)
    unique!(df, :substation_id)
    @info "Substations loaded" count=nrow(df) path=path
    return df
end

"""
    _extract_line_strings(geometry)

Yield vectors of `[lon, lat]` coordinate pairs from LineString or MultiLineString GeoJSON geometries.
"""
function _extract_line_strings(geometry)
    gtype = _geometry_type(geometry)
    if gtype === :LineString
        return (geometry.coordinates,)
    elseif gtype === :MultiLineString
        return geometry.coordinates
    else
        return ()
    end
end

"""
    load_powerlines(path::AbstractString=joinpath(INFRASTRUCTURE_DIR, "Power_Lines_study_states.geojson"))

Load >= 66 kV power line features from a GeoJSON file as projected line segments in EPSG:3577.
Returns a DataFrame with `segment_id`, `line_id`, `name`, `state`, `x1`, `y1`, `x2`, `y2`.
"""
function load_powerlines(path::AbstractString=joinpath(INFRASTRUCTURE_DIR, "Power_Lines_study_states.geojson"))
    isfile(path) || error("Power lines file not found: $path")
    data = _json(path)
    hasproperty(data, :features) || error("Expected a GeoJSON FeatureCollection in $path")

    rows = NamedTuple[]
    line_counter = 0
    seg_counter = 0

    for feature in data.features
        geom = _get(feature, :geometry, nothing)
        geom === nothing && continue

        line_counter += 1
        props = _get(feature, :properties, NamedTuple())
        lid = string(_get_or(feature, :id, _get_or(props, :OBJECTID, _get_or(props, :fid, line_counter))))
        name = string(_get_or(props, :NAME, _get_or(props, :name, "Line $lid")))
        state = string(_get_or(props, :STATE, _get_or(props, :state, "")))

        for coords in _extract_line_strings(geom)
            length(coords) < 2 && continue
            for i in 1:(length(coords)-1)
                p1, p2 = coords[i], coords[i+1]
                (_valid_coordinates(p1) && _valid_coordinates(p2)) || continue
                x1, y1 = WGS84_TO_AU_ALBERS(Float64(p1[1]), Float64(p1[2]))
                x2, y2 = WGS84_TO_AU_ALBERS(Float64(p2[1]), Float64(p2[2]))
                seg_counter += 1
                push!(rows, (
                    segment_id=seg_counter,
                    line_id=lid,
                    name=name,
                    state=state,
                    x1=x1, y1=y1,
                    x2=x2, y2=y2,
                ))
            end
        end
    end

    isempty(rows) && error("No powerline LineString/MultiLineString segments loaded from $path")
    df = DataFrame(rows)
    @info "Powerline segments loaded" segments=nrow(df) lines=line_counter path=path
    return df
end


"""
    _point_to_segment_distance(px, py, x1, y1, x2, y2)

Euclidean distance from point `(px, py)` to segment `[(x1, y1), (x2, y2)]`.
"""
function _point_to_segment_distance(px::Real, py::Real, x1::Real, y1::Real, x2::Real, y2::Real)
    dx = x2 - x1
    dy = y2 - y1
    len_sq = dx * dx + dy * dy
    if len_sq == 0.0
        return hypot(px - x1, py - y1)
    end
    t = clamp(((px - x1) * dx + (py - y1) * dy) / len_sq, 0.0, 1.0)
    proj_x = x1 + t * dx
    proj_y = y1 + t * dy
    return hypot(px - proj_x, py - proj_y)
end


"""
    map_sites_to_power!(sites::DataFrame, substations::DataFrame, powerlines::DataFrame)

Map each telecom site to its nearest substation `s(t)` and nearest >= 66 kV powerline segment `l(t)` in EPSG:3577.
using Base.Threads  # or just use Threads.@threads directly
"""
function map_sites_to_power!(sites::DataFrame, substations::DataFrame, powerlines::DataFrame)
    n_sites = nrow(sites)
    sub_idx = Vector{Int}(undef, n_sites)
    sub_dist = Vector{Float64}(undef, n_sites)
    line_idx = Vector{Int}(undef, n_sites)
    line_dist = Vector{Float64}(undef, n_sites)

    sx_vec, sy_vec = substations.x, substations.y
    lx1, ly1, lx2, ly2 = powerlines.x1, powerlines.y1, powerlines.x2, powerlines.y2

    # Pre-project site coordinates outside the loop (Proj transforms aren't always thread-safe)
    site_xy = [WGS84_TO_AU_ALBERS(Float64(sites.longitude[i]), Float64(sites.latitude[i])) for i in 1:n_sites]

    Threads.@threads for i in 1:n_sites
        px, py = site_xy[i]

        best_sd = Inf
        best_si = 1
        @inbounds for j in eachindex(sx_vec)
            d = hypot(px - sx_vec[j], py - sy_vec[j])
            if d < best_sd
                best_sd = d
                best_si = j
            end
        end
        sub_idx[i] = best_si
        sub_dist[i] = best_sd

        best_ld = Inf
        best_li = 1
        @inbounds for j in eachindex(lx1)
            # Skip if segment is definitely further than best_ld
            (px < min(lx1[j], lx2[j]) - best_ld || px > max(lx1[j], lx2[j]) + best_ld ||
                py < min(ly1[j], ly2[j]) - best_ld || py > max(ly1[j], ly2[j]) + best_ld) && continue

            d = _point_to_segment_distance(px, py, lx1[j], ly1[j], lx2[j], ly2[j])
            if d < best_ld
                best_ld = d
                best_li = j
            end
        end
        line_idx[i] = best_li
        line_dist[i] = best_ld
    end

    sites.nearest_substation_idx = sub_idx
    sites.nearest_substation_id = substations.substation_id[sub_idx]
    sites.nearest_substation_dist_m = sub_dist
    sites.nearest_powerline_seg_idx = line_idx
    sites.nearest_powerline_id = powerlines.line_id[line_idx]
    sites.nearest_powerline_dist_m = line_dist

    @info "Mapped telecom sites to nearest power assets" sites=n_sites median_sub_dist_km=round(median(sub_dist)/1000; digits=2) median_line_dist_km=round(median(line_dist)/1000; digits=2)
    return sites
end