# ============================================================
# MODEL STRUCTURES
# ============================================================

"""
Coverage scenario defined by its nominal coverage distance, path-loss exponent and shadow-fading standard deviation.
Distances are in metres and shadow fading is in dB.
"""
struct CoverageScenario
    name::String
    nominal_distance_m::Float64
    pathloss_exponent::Float64
    shadow_fading_std_db::Float64

    function CoverageScenario(name::AbstractString, nominal_distance_m::Real, pathloss_exponent::Real, shadow_fading_std_db::Real)
        nominal_distance_m > 0 || throw(ArgumentError("nominal_distance_m must be positive"))
        pathloss_exponent > 0 || throw(ArgumentError("pathloss_exponent must be positive"))
        shadow_fading_std_db > 0 || throw(ArgumentError("shadow_fading_std_db must be positive"))
        new(String(name), Float64(nominal_distance_m), Float64(pathloss_exponent), Float64(shadow_fading_std_db))
    end
end

"""
    coverage_scenario(name)

Create a CoverageScenario using a named entry in COVERAGE_SCENARIOS.
"""
function coverage_scenario(name::AbstractString)
    key = titlecase(strip(name))
    haskey(COVERAGE_SCENARIOS, key) || throw(ArgumentError("Unknown coverage scenario: $name"))

    params = COVERAGE_SCENARIOS[key]
    return CoverageScenario(key, params.nominal_distance_m, params.pathloss_exponent, params.shadow_fading_std_db)
end

scenarios = [(name, coverage_scenario(name)) for name in SCENARIO_ORDER]

"""
Configuration for the probabilistic telecommunications resilience model.
Values are populated from the constants defined in the configuration section.
"""
struct ModelConfig
    minimum_coverage_probability::Float64

    function ModelConfig()
        0 < MIN_COVERAGE_PROBABILITY < 1 || throw(ArgumentError("MIN_COVERAGE_PROBABILITY must be in (0, 1)"))
        new(MIN_COVERAGE_PROBABILITY)
    end
end

const MODEL_CONFIG = ModelConfig()

# ============================================================
# COVERAGE & PSRLG EVENT-LEVEL HELPERS
# ============================================================

"""
    coverage_probability(distance_m, scenario)

Calculate telecommunications coverage probability using a log-distance
path-loss model with log-normal shadowing:
pₑₜ(s) = Φ(10nₛ log₁₀(Dₛⁿᵒᵐ / dₑₜ) / σₛ).
"""
function coverage_probability(distance_m::Real, scenario::CoverageScenario)
    distance_m >= 0 || throw(ArgumentError("Distance cannot be negative"))
    iszero(distance_m) && return 1.0

    z = 10 * scenario.pathloss_exponent * log10(scenario.nominal_distance_m / distance_m) / scenario.shadow_fading_std_db
    return cdf(Normal(), z)
end

function _coverage_distance_threshold(scenario::CoverageScenario, config::ModelConfig)
    p = config.minimum_coverage_probability
    0.0 < p < 1.0 || throw(ArgumentError("minimum_coverage_probability must be between 0 and 1"))

    z = quantile(Normal(), p)
    return scenario.nominal_distance_m * 10.0^(-scenario.shadow_fading_std_db * z / (10 * scenario.pathloss_exponent))
end

"""
    usable_coverage_probability(p_et, q_th)

Probability that a telecommunications asset is usable under a hazard event,
given its baseline coverage probability `p_et` and event-conditional failure
probability `q_th`: pₑₜ(s) * (1 - qₜₕʸ).
"""
usable_coverage_probability(p_et::Real, q_th::Real) =
    (0 <= p_et <= 1 && 0 <= q_th <= 1) ? Float64(p_et * (1 - q_th)) : throw(ArgumentError("Probabilities must be in [0, 1]"))

"""
    event_asset_failure_probability(q_th, exposed_y)

Event-conditional telecommunications asset failure probability: qₜₕʸ = qₜₕ · Eₕʸ(t).
"""
event_asset_failure_probability(q_th::Real, exposed_y::Union{Bool,Real}) =
    (0.0 <= q_th <= 1.0) ? Float64(q_th) * Float64(exposed_y) : throw(ArgumentError("q_th must be in [0, 1]"))

"""
    event_facility_failure_probability(a_eh, exposed_y)

Event-conditional evacuation facility failure probability: aₑₕʸ = aₑₕ · Hₕʸ(e).
"""
event_facility_failure_probability(a_eh::Real, exposed_y::Union{Bool,Real}) =
    (0.0 <= a_eh <= 1.0) ? Float64(a_eh) * Float64(exposed_y) : throw(ArgumentError("a_eh must be in [0, 1]"))

"""
    scale_to_n_years(p1, N)

Scale a single-year event-aggregated probability `p1` to an `N`-year window: 1 - (1 - p1)^N.
"""
function scale_to_n_years(p1::Real, N::Integer)
    N > 0 || throw(ArgumentError("Analysis period N must be positive"))
    0.0 <= p1 <= 1.0 || throw(ArgumentError("Single-year probability p1 must be in [0, 1]"))
    return clamp(1.0 - (1.0 - Float64(p1))^N, 0.0, 1.0)
end

"""
    get_candidate_assets(assets, scenario; config=ModelConfig())

Filter rows using pₑₜ(s) ≥ ε. `assets` must contain `asset_id` and `distance` (in metres).
Returns a copy with a `coverage_probability` column added.
"""
function get_candidate_assets(assets::AbstractDataFrame, scenario::CoverageScenario; config::ModelConfig=ModelConfig())
    required = (:asset_id, :distance)
    missing_cols = filter(c -> !(c in propertynames(assets)), required)
    isempty(missing_cols) || throw(ArgumentError("Missing asset columns: $(collect(missing_cols))"))
    result = DataFrame(assets)
    result.coverage_probability = [coverage_probability(d, scenario) for d in result.distance]
    filter!(row -> row.coverage_probability >= config.minimum_coverage_probability, result)
    return result
end

function _validate_hazard_probability(probability::Real, hazard_type::AbstractString, probability_type::AbstractString)
    lowercase(strip(hazard_type)) in HAZARDS || throw(ArgumentError("Unsupported hazard type '$hazard_type'"))
    0 <= probability <= 1 || throw(ArgumentError("$probability_type must be in [0, 1]"))
    return Float64(probability)
end

"""
    normal_coverage_probability(assets, scenario)

Calculate baseline (hazard-free) coverage probability using the candidate assets and coverage scenario.
"""
normal_coverage_probability(assets::AbstractDataFrame, scenario::CoverageScenario) =
    isempty(assets) ? 0.0 :
    1.0 - prod(1.0 .- coverage_probability.(assets.distance, Ref(scenario)))

"""
    facility_no_coverage_probability(assets, scenario)

Calculate baseline no-coverage probability: ∏ (1 - pₑₜ(s)) over all candidate assets.
"""
function facility_no_coverage_probability(assets::AbstractDataFrame, scenario::CoverageScenario)
    return prod((1.0 - coverage_probability(row.distance, scenario) for row in eachrow(assets)); init=1.0)
end