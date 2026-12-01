// star_sprite.gdshader
//
// Billboard sprite for one star of the ADR-0054 starfield. Positions, colours
// and flux come from the MultiMesh, so this shader generates nothing: it only
// expands each instance into a screen-facing quad and shades the point spread.
//
// The quad is sized in PIXELS rather than in world or angular units. A real
// point source stays a point at any zoom. The core must still span enough
// pixels to limit brightness modulation as its centre crosses pixel boundaries;
// a fixed quad alone does not prevent undersampling.

shader_type spatial;
// Background stars have angular positions, not physical scene depths.
// Exclude presentation fog and put their final depth behind opaque geometry.
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, fog_disabled;

// Lets the whole field be dimmed or lifted without rebuilding the MultiMesh.
uniform float flux_scale : hint_range(0.0, 4.0) = 0.75;
uniform float background_gain = 1.0;
uniform float bright_star_knee = 0.0;
uniform vec3 sun_direction = vec3(0.0, 0.0, -1.0);
uniform float sun_angular_radius = 0.0;
// Half-width of every star's quad, in pixels. It contains both the point core
// and its faint halo; it does not represent the physical size of a star.
uniform float point_spread_pixels : hint_range(1.0, 12.0) = 6.0;
// Viewport size in pixels, pushed from WorldPresentation every frame.
// VIEWPORT_SIZE is a FRAGMENT-stage built-in in Godot's spatial shaders: it
// is silently unusable here in vertex(), which collapses the quad instead of
// raising a compile error, so the size has to arrive as a uniform.
uniform vec2 viewport_pixels = vec2(1280.0, 720.0);
uniform float core_sigma_pixels = 0.55;
uniform float halo_sigma_pixels = 1.6;
uniform float halo_peak_ratio = 0.004;

varying vec2 corner;
varying float flux;
varying float pixel_solid_angle;

void vertex() {
	// CPU-generated flux and colour already include foreground dust attenuation.
	float stellar_flux = INSTANCE_CUSTOM.r;
	if (bright_star_knee > 0.0 && stellar_flux > bright_star_knee) {
		float excess = stellar_flux - bright_star_knee;
		stellar_flux = bright_star_knee + excess / (1.0 + excess / bright_star_knee);
	}
	flux = stellar_flux * flux_scale * background_gain;
	vec3 star_direction = normalize(MODEL_MATRIX[3].xyz - CAMERA_POSITION_WORLD);
	if (sun_angular_radius > 0.0 && dot(star_direction, sun_direction) > cos(sun_angular_radius)) {
		flux = 0.0;
	}
	float pixels = max(1.0, point_spread_pixels);

	// QuadMesh spans -0.5 .. 0.5, so this is the unit corner offset.
	corner = VERTEX.xy * 2.0;

	// Project the instance centre, then widen in clip space. NDC spans two
	// units across the viewport, hence the factor of two.
	vec4 clip = PROJECTION_MATRIX * MODELVIEW_MATRIX * vec4(0.0, 0.0, 0.0, 1.0);
	// Convert integrated angular flux to radiance per pixel. Equal flux must
	// not become brighter simply because the viewport or FOV changes.
	vec2 ndc = clip.xy / max(abs(clip.w), 0.000001);
	vec2 slope = ndc / vec2(PROJECTION_MATRIX[0][0], PROJECTION_MATRIX[1][1]);
	// Vulkan can flip projection Y. Solid angle is a positive area.
	pixel_solid_angle = 4.0 / (abs(PROJECTION_MATRIX[0][0] * PROJECTION_MATRIX[1][1])
		* max(viewport_pixels.x * viewport_pixels.y, 1.0))
		/ pow(1.0 + dot(slope, slope), 1.5);
	clip.xy += corner * (pixels * 2.0 / max(viewport_pixels, vec2(1.0))) * clip.w;
	clip.z = CLIP_SPACE_FAR * clip.w;
	POSITION = clip;
}

void fragment() {
	vec2 point = corner * point_spread_pixels;
	float radius_pixels = length(point);
	float radius_squared = radius_pixels * radius_pixels;
	// Integrate the narrow core over a pixel with three Gaussian quadrature
	// samples per axis to stabilize flux as the star crosses the pixel grid.
	vec2 mid = point / core_sigma_pixels;
	vec2 low = (point - 0.387298) / core_sigma_pixels;
	vec2 high = (point + 0.387298) / core_sigma_pixels;
	vec2 core_axes = (5.0 * (exp(-0.5 * low * low) + exp(-0.5 * high * high))
		+ 8.0 * exp(-0.5 * mid * mid)) / 18.0;
	float core = core_axes.x * core_axes.y;
	float halo = halo_peak_ratio
		* exp(-0.5 * radius_squared / (halo_sigma_pixels * halo_sigma_pixels));
	float psf_integral = TAU * (core_sigma_pixels * core_sigma_pixels
		+ halo_peak_ratio * halo_sigma_pixels * halo_sigma_pixels);
	float base = (core + halo) / psf_integral;
	float peak_radiance = flux / max(psf_integral * pixel_solid_angle, 1e-12);
	float bright = smoothstep(0.25, 4.0, peak_radiance);
	float shoulder_variance = 0.8 * 0.8;
	float shoulder = exp(-0.5 * radius_squared / shoulder_variance)
		/ (TAU * shoulder_variance);
	vec2 spike_variance = vec2(1.2 * 1.2, core_sigma_pixels * core_sigma_pixels);
	float spikes = (exp(-0.5 * dot(point * point, 1.0 / spike_variance))
		+ exp(-0.5 * dot(point.yx * point.yx, 1.0 / spike_variance)))
		/ (2.0 * TAU * sqrt(spike_variance.x * spike_variance.y));
	// Redistribute bright-source light; do not add another emission budget.
	float profile = (1.0 - 0.10 * bright) * base
		+ bright * (0.07 * shoulder + 0.03 * spikes);
	ALBEDO = COLOR.rgb * flux * profile / max(pixel_solid_angle, 1e-12);
	ALPHA = 1.0;
}
