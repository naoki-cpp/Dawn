// Direction-only HDR background. No time, camera position or local stellar state.
// The same static sky supplies ambient light, reflections and aerial perspective.
shader_type sky;

uniform vec3 ambient_color : source_color = vec3(0.0003, 0.0004, 0.0006);
uniform sampler2D background_panorama : filter_linear_mipmap, repeat_enable;
uniform bool background_ready = false;
uniform bool background_visible = true;
uniform float background_gain = 1.0;
uniform float background_detail_contrast : hint_range(0.0, 1.0) = 1.0;

// Equirectangular layout shared with Rust panorama generation, measured
// rather than assumed: u=0 is -Z, u=0.25 is -X, u=0.5 is +Z, u=0.75 is +X,
// and v runs from +Y at 0 to -Y at 1. Getting the u sign wrong samples a
// different part of the sky, which silently misaligns the painted band with
// the starfield's galactic clustering. Negative u relies on repeat_enable,
// which also keeps the seam filtering correctly.
vec2 panorama_uv(vec3 dir) {
	float half_texel_v = 0.5 / float(textureSize(background_panorama, 0).y);
	return vec2(atan(-dir.x, -dir.z) / TAU,
		clamp(acos(clamp(dir.y, -1.0, 1.0)) / PI, half_texel_v, 1.0 - half_texel_v));
}

void sky() {
	vec3 dir = normalize(EYEDIR);
	vec3 col = ambient_color;
	if (background_ready && background_visible) {
		vec2 uv = panorama_uv(dir);
		vec3 detail = textureLod(background_panorama, uv, 0.0).rgb;
		// A fixed angular scale separates broad structure from fine contrast,
		// independent of the source panorama's resolution.
		float lod = max(0.0, log2(float(textureSize(background_panorama, 0).y) / 96.0));
		float pole_margin = exp2(lod) * 0.5 / float(textureSize(background_panorama, 0).y);
		vec3 broad = textureLod(background_panorama, vec2(uv.x, clamp(uv.y, pole_margin, 1.0 - pole_margin)), lod).rgb;
		col += mix(broad, detail, background_detail_contrast) * background_gain;
	}
	COLOR = max(col, vec3(0.0));
}
