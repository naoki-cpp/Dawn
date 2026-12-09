#[compute]
#version 450
layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;
layout(rgba16f, set = 0, binding = 1) uniform image2D color_image;
layout(set = 0, binding = 2) uniform sampler2D depth_sampler;
layout(rg16f, set = 0, binding = 3) uniform image2D scatter_image;
layout(set = 1, binding = 0, std140) uniform LensData {
    vec4 source_color;
    vec4 tint;
    vec4 source; // UV, visibility, physical occlusion radius in pixels
    vec4 shape;  // streak sigma x/y, streak energy fraction, glare fraction
    vec4 glare;  // glare sigma, source variance, integrated source flux, squeeze
    vec4 rays;   // shaft radius, strength, sample count, unused
    vec4 ray_response; // per-step decay, density, occlusion weight, unused
    vec4 reflections; // ghost fraction, ghost sigma, halo fraction, halo radius
    vec4 veil; // glare share, wide scatter sigma, unused, unused
    mat4 inverse_projection;
    vec4 occlusion; // number of angular planet discs
    vec4 planet_discs[8]; // view-space unit direction, cosine of angular radius
    vec4 streak_weights; // normalized primary, secondary and diagonal shares
} lens;
layout(push_constant, std430) uniform DispatchRegion { vec4 rect; vec4 pass_data; } dispatch_region;
shared float source_visibility;

float psf(vec2 delta, vec2 variance) {
    vec2 normalized = delta * delta / variance;
    if (max(normalized.x, normalized.y) >= 36.0) {
        return 0.0;
    }
    float gaussian = exp(-0.5 * (normalized.x + normalized.y))
        / (6.28318530718 * sqrt(variance.x * variance.y));
    // A resolved disc is not another centrally peaked Gaussian. Blend toward
    // a flat-topped fourth-order kernel with the same covariance and unit integral.
    float q = normalized.x + normalized.y;
    float disc = exp(-q * q / 12.56637061436)
        / (9.86960440109 * sqrt(variance.x * variance.y));
    float source_weight = clamp(lens.glare.y / min(variance.x, variance.y), 0.0, 1.0);
    return mix(gaussian, disc, source_weight * source_weight);
}

// Compact, smooth falloff with no late circular rim: value and slope reach
// zero at the dispatch boundary, while attenuation starts at the source.
float soft_extent(float r) {
    float remaining = max(1.0 - r * r, 0.0);
    return remaining * remaining * remaining;
}

vec3 glare_psf(vec2 delta) {
    if (lens.veil.x >= 1.0) {
        return lens.tint.rgb * psf(delta, vec2(lens.veil.y * lens.veil.y + lens.glare.y));
    }
    vec2 sigma = lens.glare.x * vec2(lens.glare.w * 2.0, 0.8);
    float inner = psf(delta, sigma * sigma + vec2(lens.glare.y));
    float outer = psf(delta, vec2(pow(lens.glare.x * 5.0, 2.0) + lens.glare.y));
    // Compact diagonal diffraction shoulders, distinct from horizontal coating scatter.
    vec2 axis_a = vec2(0.939693, 0.342020);
    vec2 axis_b = vec2(0.882948, -0.469472);
    vec2 diagonal_a = vec2(dot(delta, axis_a), dot(delta, vec2(-axis_a.y, axis_a.x)));
    vec2 diagonal_b = vec2(dot(delta, axis_b), dot(delta, vec2(-axis_b.y, axis_b.x)));
    vec2 spike_sigma = lens.glare.x * vec2(3.6, 0.32);
    vec2 short_sigma = spike_sigma * vec2(0.70, 1.20);
    float spikes = 0.68 * psf(diagonal_a, spike_sigma * spike_sigma + vec2(lens.glare.y))
        + 0.32 * psf(diagonal_b, short_sigma * short_sigma + vec2(lens.glare.y));
    vec3 compact = vec3(0.72 * inner + 0.16 * spikes) + 0.12 * lens.tint.rgb * outer;
    if (lens.veil.x <= 0.0) return compact;
    float wide = psf(delta, vec2(lens.veil.y * lens.veil.y + lens.glare.y));
    return mix(compact, lens.tint.rgb * wide, lens.veil.x);
}

vec3 streak_psf(vec2 delta) {
    // Unit-integral mixture: a long narrow line and shorter, broader coating bands.
    vec2 sigma = lens.shape.xy;
    float field = clamp(length(lens.source.xy - 0.5) * 1.41421356, 0.0, 1.0);
    float stretch = 1.0 + 0.35 * field * field;
    sigma *= vec2(stretch, 1.0 / stretch);
    float core = psf(delta, sigma * sigma + vec2(lens.glare.y));
    vec2 band_sigma = sigma * vec2(0.45, 2.5);
    float bands = psf(delta, band_sigma * band_sigma + vec2(lens.glare.y));
    // A weaker parallel reflection sits below the primary sensor streak.
    vec2 secondary_sigma = sigma * vec2(0.72, 1.15);
    float secondary = psf(delta - vec2(0.0, 0.007),
        secondary_sigma * secondary_sigma + vec2(lens.glare.y));
    // Offset short lobes along their own axes so they extend mainly to one side.
    vec2 a = vec2(0.978148, -0.207912);
    vec2 b = vec2(-0.939693, -0.342020);
    vec2 c = vec2(0.898794, 0.438371);
    vec2 thread = vec2(sigma.x * 0.15, max(sigma.y, 0.0011));
    vec2 pa = vec2(dot(delta, a) - 0.033, dot(delta, vec2(-a.y, a.x)));
    vec2 pb = vec2(dot(delta, b) - 0.026, dot(delta, vec2(-b.y, b.x)));
    vec2 pc = vec2(dot(delta, c) - 0.021, dot(delta, vec2(-c.y, c.x)));
    vec2 variance = thread * thread;
    vec2 disc = vec2(lens.glare.y);
    // The compact horizontal highlight belongs to the lens, not the star disc.
    vec2 highlight_sigma = sigma * vec2(0.08, 1.8);
    float highlight = psf(delta, highlight_sigma * highlight_sigma + disc);
    float primary = (0.36 * core + 0.07 * bands + 0.25 * highlight) / 0.68;
    float diagonal = 0.5 * psf(pa, variance + disc)
        + (1.0 / 3.0) * psf(pb, variance * vec2(0.55, 1.0) + disc)
        + (1.0 / 6.0) * psf(pc, variance * vec2(0.30, 1.0) + disc);
    return lens.tint.rgb * dot(lens.streak_weights.xyz, vec3(primary, secondary, diagonal));
}

float ghost_image(vec2 delta, vec2 variance, float stretch, float angle) {
    mat2 rotation = mat2(cos(angle), -sin(angle), sin(angle), cos(angle));
    mat2 shape = mat2(1.0 / stretch, 0.0, 0.0, stretch) * rotation;
    return psf(shape * delta, variance + vec2(lens.glare.y));
}

vec3 ghost_psf(vec2 point, vec2 source_offset) {
    // Three defocused internal images, sharing a unit-integral energy budget.
    float field = clamp(length(lens.source.xy - 0.5) * 1.41421356, 0.0, 1.0);
    vec2 sigma = lens.reflections.y * vec2(lens.glare.w * 2.5, 0.28);
    vec2 variance = sigma * sigma;
    vec2 offset = vec2(0.0, source_offset.y * 0.25);
    // Area-preserving field deformation keeps authored energy independent of shape.
    float stretch = 1.0 + 0.6 * field * field;
    float angle = 0.35 * (lens.source.x - 0.5) * (lens.source.y - 0.5);
    // Weighted coating responses sum to one in every channel. Source spectrum
    // and the combined reflection energy remain unchanged.
    return lens.tint.rgb * (
        0.5 * vec3(1.08, 0.98, 0.90) * ghost_image(point + source_offset * 0.65 + offset,
            variance, stretch, angle)
        + 0.3 * vec3(0.90, 1.00, 1.12) * ghost_image(point + source_offset * 1.25 - offset,
            variance * vec2(1.4, 2.8), 1.0 + 1.2 * field * field, -angle)
        + 0.2 * vec3(0.95, 1.05, 1.07) * ghost_image(point - source_offset * 0.3,
            variance * vec2(0.9, 0.4), 1.0 - 0.2 * field * field, angle * 0.5));
}

vec3 halo_psf(vec2 point, vec2 source_offset) {
    // Smooth compact annulus. Substitution u=r^2 makes its integral exactly one.
    float radius = lens.reflections.w;
    float width = sqrt(pow(radius * 0.22, 2.0) + lens.glare.y);
    float inner = max(0.0, radius - width);
    float outer = radius + width;
    float area = outer * outer - inner * inner;
    float field = clamp(length(lens.source.xy - 0.5) * 1.41421356, 0.0, 1.0);
    float stretch = 1.0 + 0.35 * field * field;
    vec2 delta = (point + source_offset) * vec2(1.0 / stretch, stretch);
    float u = (dot(delta, delta) - inner * inner) / area;
    if (u <= 0.0 || u >= 1.0) return vec3(0.0);
    return lens.tint.rgb * (30.0 * u * u * pow(1.0 - u, 2.0) / (3.14159265359 * area));
}

float visible_source(ivec2 pixel) {
    if (any(lessThan(pixel, ivec2(0))) || any(greaterThanEqual(pixel, textureSize(depth_sampler, 0)))) {
        return 0.0;
    }
    return float(texelFetch(depth_sampler, pixel, 0).r <= 0.0);
}

float visible_through_planets(vec2 pixel_center, ivec2 size) {
    if (lens.occlusion.x == 0.0) return 1.0;
    vec2 ndc = pixel_center / vec2(size) * 2.0 - 1.0;
    vec3 ray = normalize((lens.inverse_projection * vec4(ndc, 1.0, 1.0)).xyz);
    for (int i = 0; i < int(lens.occlusion.x); ++i) {
        vec4 disc = lens.planet_discs[i];
        if (dot(ray, disc.xyz) >= disc.w) return 0.0;
    }
    return 1.0;
}

float visible_optical_source(ivec2 pixel, ivec2 size) {
    float visible = visible_source(pixel);
    return visible == 0.0 ? 0.0 : visible_through_planets(vec2(pixel) + 0.5, size);
}

vec2 source_disc_sample(int index) {
    float radius = sqrt((float(index) + 0.5) / 48.0);
    float angle = float(index) * 2.39996323;
    return radius * vec2(cos(angle), sin(angle));
}

float planet_source_visibility(vec2 center, ivec2 size) {
    if (lens.occlusion.x == 0.0) return 1.0;
    float radius_pixels = 2.0 * sqrt(lens.glare.y) * float(size.y);
    float visible = 0.0;
    for (int i = 0; i < 48; ++i) {
        visible += visible_through_planets(center + radius_pixels * source_disc_sample(i), size);
    }
    return visible / 48.0;
}

// Screen-space shaft approximation: radial integration of the background mask.
// Unlike camera flare, this is suppressed on foreground surfaces and can remain
// visible beside a partially hidden source. It is not volumetric dust transport.
float light_shafts(vec2 pixel, vec2 source_pixel, vec2 delta) {
    float distance = length(delta);
    if (lens.rays.y <= 0.0 || distance >= lens.rays.x) {
        return 0.0;
    }
    int samples = clamp(int(lens.rays.z), 8, 96);
    float jitter = fract(sin(dot(pixel, vec2(12.9898, 78.233))) * 43758.5453);
    float blocked = 0.0;
    float total = 0.0;
    float weight = 1.0;
    for (int i = 0; i < samples; ++i) {
        float t = (float(i) + jitter) / float(samples) * lens.ray_response.y;
        ivec2 sample_pixel = ivec2(mix(pixel, source_pixel, t));
        blocked += (1.0 - visible_source(sample_pixel)) * weight;
        total += weight;
        weight *= lens.ray_response.x;
    }
    // ARez-style decayed occlusion integration followed by a squared inverse
    // mask. Normalize weights so changing sample quality does not change gain.
    float mask = 1.0 - clamp(blocked / total * lens.ray_response.z, 0.0, 1.0);
    float r = distance / lens.rays.x;
    // Screen-space proxy for forward scattering: a bright forward lobe and
    // a broader shoulder, both fading smoothly at the dispatch boundary.
    float forward = 1.0 / pow(1.0 + 18.0 * r * r, 1.5);
    float shoulder = exp(-1.5 * r * r) * (1.0 - smoothstep(0.65, 1.0, r));
    float glow = mix(forward * soft_extent(r), shoulder, 0.34);
    return mask * mask * glow * lens.rays.y;
}

void main() {
    ivec2 size = imageSize(color_image);
    vec2 source_uv = lens.source.xy;
    if (lens.source.z <= 0.0 || any(lessThan(source_uv, vec2(0.0)))
        || any(greaterThanEqual(source_uv, vec2(1.0)))) {
        return;
    }
    if (dispatch_region.pass_data.x == 1.0) {
        vec2 source_pixel = source_uv * vec2(size);
        if (gl_LocalInvocationIndex == 0) {
            source_visibility = planet_source_visibility(source_pixel, size);
        }
        barrier();
        ivec2 tile = ivec2(gl_GlobalInvocationID.xy) * 2;
        if (any(greaterThanEqual(tile, size))) return;
        vec2 sample_center = min(vec2(tile) + 1.0, vec2(size) - 0.5);
        vec2 delta = (sample_center - source_pixel) / float(size.y);
        float coverage = 0.0;
        for (int y = 0; y < 2; ++y) {
            for (int x = 0; x < 2; ++x) {
                coverage += visible_source(min(tile + ivec2(x, y), size - 1));
            }
        }
        // Zero-coverage taps have zero reconstruction weight. Still overwrite
        // their texels so the next frame cannot sample stale scatter.
        float shafts = source_visibility > 0.0 && coverage > 0.0
            ? light_shafts(sample_center, source_pixel, delta) * source_visibility : 0.0;
        imageStore(scatter_image, tile / 2, vec4(shafts, coverage * 0.25, 0, 0));
        return;
    }
    if (dispatch_region.pass_data.x == 2.0) {
        ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
        if (visible_source(pixel) <= 0.0) return;
        vec2 coord = (vec2(pixel) + 0.5) * 0.5 - 0.5;
        ivec2 base = ivec2(floor(coord));
        vec2 blend = fract(coord);
        vec2 sum = vec2(0.0);
        for (int y = 0; y < 2; ++y) {
            for (int x = 0; x < 2; ++x) {
                ivec2 tap = clamp(base + ivec2(x, y), ivec2(0), imageSize(scatter_image) - 1);
                vec2 sample_data = imageLoad(scatter_image, tap).rg;
                float weight = mix(1.0 - blend.x, blend.x, float(x))
                    * mix(1.0 - blend.y, blend.y, float(y)) * sample_data.y;
                sum += vec2(sample_data.x * weight, weight);
            }
        }
        if (sum.y > 0.0 && sum.x > 0.0) {
            vec4 original = imageLoad(color_image, pixel);
            vec3 scatter = lens.source_color.rgb * lens.source_color.a * lens.source.z * (sum.x / sum.y);
            imageStore(color_image, pixel, vec4(original.rgb + scatter, original.a));
        }
        return;
    }
    // Physical source visibility is shared per workgroup, not sampled along
    // the streak: lens artifacts can overlay a foreground hull.
    if (gl_LocalInvocationIndex == 0) {
        ivec2 center = ivec2(source_uv * vec2(size));
        int spread = max(1, int(lens.source.w));
        bool subpixel = 2.0 * sqrt(lens.glare.y) * float(size.y) < 1.0;
        float visible = subpixel ? visible_source(center) : visible_optical_source(center, size);
        const ivec2 offsets[8] = ivec2[8](ivec2(1,0), ivec2(-1,0), ivec2(0,1), ivec2(0,-1),
            ivec2(1,1), ivec2(-1,1), ivec2(1,-1), ivec2(-1,-1));
        for (int i = 0; i < 8; ++i) {
            ivec2 pixel = center + offsets[i] * spread;
            visible += subpixel ? visible_source(pixel) : visible_optical_source(pixel, size);
        }
        source_visibility = visible / 9.0;
        if (subpixel) source_visibility *= planet_source_visibility(source_uv * vec2(size), size);
        if (lens.source.w > 12.0) {
            // Equal-area disc samples: an occulted centre must not extinguish
            // the whole resolved star. Keep work bounded for a screen-sized disc.
            visible = 0.0;
            for (int i = 0; i < 48; ++i) {
                visible += visible_optical_source(ivec2(source_uv * vec2(size)
                    + lens.source.w * source_disc_sample(i)), size);
            }
            source_visibility = visible / 48.0;
        }
    }
    barrier();
    ivec2 local = ivec2(gl_GlobalInvocationID.xy);
    ivec2 pixel = local + ivec2(dispatch_region.rect.xy);
    if (any(greaterThanEqual(local, ivec2(dispatch_region.rect.zw)))
        || any(greaterThanEqual(pixel, size)) || source_visibility <= 0.0) {
        return;
    }
    vec2 delta = (vec2(pixel) + 0.5 - source_uv * vec2(size)) / float(size.y);
    // Second-moment disc convolution: the same source variance broadens every
    // normalized PSF component. Their energy weights, not peaks, are authored.
    vec2 point = (vec2(pixel) + 0.5 - vec2(size) * 0.5) / float(size.y);
    vec2 source_offset = (source_uv - 0.5) * vec2(size) / float(size.y);
    // Coefficients are uniform across the dispatch. Never evaluate an
    // entire PSF for a camera response that is disabled in the preset.
    vec3 kernel = vec3(0.0);
    if (lens.shape.w > 0.0) kernel += lens.shape.w * glare_psf(delta);
    if (lens.shape.z > 0.0) kernel += lens.shape.z * streak_psf(delta);
    if (lens.reflections.x > 0.0) kernel += lens.reflections.x * ghost_psf(point, source_offset);
    if (lens.reflections.z > 0.0) kernel += lens.reflections.z * halo_psf(point, source_offset);
    if (all(equal(kernel, vec3(0.0)))) return;
    vec4 original = imageLoad(color_image, pixel);
    vec3 optical_light = lens.source_color.rgb * lens.source_color.a
        * lens.glare.z * kernel * lens.source.z * source_visibility;
    imageStore(color_image, pixel, vec4(original.rgb + optical_light, original.a));
}
