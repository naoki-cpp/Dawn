## Shared scene-linear source model for the sky and camera PSF, not SI radiometry.
extends RefCounted

const SURFACE_RADIANCE := 160.0
const LENS_RESPONSE_GAIN := 10.0
const LENS_RESPONSE_KNEE_RADIUS := 0.006
const SOLAR_RADIUS_M := 695_700_000.0
const ASTRONOMICAL_UNIT_M := 149_597_870_700.0
const SOLAR_TEMPERATURE_K := 5772.0
const SOLAR_LIGHT_ENERGY := 1.8


## Representative temperatures for the catalog's O, A, G and cool K/M anchors.
static func effective_temperature_k(spectral_type: float) -> float:
	if not is_finite(spectral_type):
		return SOLAR_TEMPERATURE_K
	var index := clampf(spectral_type, 0.0, 1.0)
	if index < 0.30:
		return lerpf(30_000.0, 8500.0, index / 0.30)
	if index < 0.60:
		return lerpf(8500.0, SOLAR_TEMPERATURE_K, (index - 0.30) / 0.30)
	if index < 0.85:
		return lerpf(SOLAR_TEMPERATURE_K, 3900.0, (index - 0.60) / 0.25)
	return lerpf(3900.0, 2500.0, (index - 0.85) / 0.15)


static func radiance_scale(spectral_type: float) -> float:
	return pow(effective_temperature_k(spectral_type) / SOLAR_TEMPERATURE_K, 4.0)


## Irradiance relative to the nominal Sun at 1 au, outside the photosphere.
static func relative_irradiance(angular_radius: float, source_scale: float) -> float:
	if not is_finite(angular_radius) or angular_radius <= 0.0:
		return 0.0
	var radius_over_distance := sin(minf(angular_radius, PI * 0.5))
	return source_scale * pow(radius_over_distance / (SOLAR_RADIUS_M / ASTRONOMICAL_UNIT_M), 2.0)


static func directional_light_energy(angular_radius: float, source_scale: float) -> float:
	# Godot light energy is an art exposure unit, not watts per square metre.
	return minf(SOLAR_LIGHT_ENERGY * relative_irradiance(angular_radius, source_scale), 8.0)


## Integrated image-plane energy in viewport-height coordinates.
static func flux(projected_radius: float) -> float:
	if not is_finite(projected_radius) or projected_radius <= 0.0:
		return 0.0
	return SURFACE_RADIANCE * PI * projected_radius * projected_radius


## Smooth camera response: unresolved stars retain lens visibility while large
## sources approach a bounded highlight level without a distance-based switch.
static func lens_flux(projected_radius: float, source_scale: float = 1.0) -> float:
	var incident := flux(projected_radius) * source_scale
	if incident <= 0.0:
		return 0.0
	var knee := flux(LENS_RESPONSE_KNEE_RADIUS)
	return LENS_RESPONSE_GAIN * incident / (1.0 + incident / knee)


## Uniform disc's second moment along either image-plane axis.
static func variance(projected_radius: float) -> float:
	if not is_finite(projected_radius) or projected_radius <= 0.0:
		return 0.0
	return projected_radius * projected_radius * 0.25
