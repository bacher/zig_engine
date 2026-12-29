struct DirectionalDiffuse {
    model: u32,
    strength: f32,
    wrap: f32,
    bands: u32,
    lower_threshold: f32,
    upper_threshold: f32,
    softness: f32,
}

struct FinalPassUniform {
    to_sun: vec3f,
    sun_intensity: f32,
    world_up: vec3f,
    exposure_ev: f32,
    sun_color: vec3f,
    settings: u32,
    ambient_sky: vec3f,
    ssao_strength: f32,
    ambient_ground: vec3f,
    @align(16) diffuse: DirectionalDiffuse,
    grading: ColorGradingUniform,
}

@group(0) @binding(0) var color_texture: texture_2d<f32>;
@group(0) @binding(1) var view_space_normal_texture: texture_2d<f32>;
@group(0) @binding(2) var ssao_texture: texture_2d<f32>;
@group(0) @binding(3) var texture_sampler: sampler;
@group(0) @binding(4) var<uniform> uniforms: FinalPassUniform;

const SSAO_ENABLED_MASK = 0x1u;
const SSAO_BLUR_ENABLED_MASK = 0x2u;
// GPU_PostEffectShaderRuntimeSettings in bind_group_layouts/_types.zig.
const VIEW_SHIFT = 2u;
const VIEW_MASK = 0x7u;
const VIEW_ALBEDO = 1u;
const VIEW_NORMAL = 2u;
const VIEW_SHADOW = 3u;
const VIEW_AO = 4u;
const VIEW_DIRECT = 5u;
const VIEW_AMBIENT = 6u;
const TONE_MAPPER_SHIFT = 5u;
const TONE_MAPPER_MASK = 0x3u;

// DiffuseModel and ToonBands in light.zig.
const DIFFUSE_LAMBERT = 0u;
const DIFFUSE_HALF_LAMBERT = 1u;
const DIFFUSE_WRAP = 2u;
const DIFFUSE_TOON = 3u;
const DIFFUSE_SMOOTH_TOON = 4u;
const TOON_THREE_BANDS = 3u;

fn sampleAmbientOcclusion(uv: vec2f) -> f32 {
    if (uniforms.settings & SSAO_BLUR_ENABLED_MASK) == 0u {
        return textureSampleLevel(ssao_texture, texture_sampler, uv, 0).r;
    }

    let texel_size = 1.0 / vec2f(textureDimensions(ssao_texture));
    var occlusion = 0.0;
    for (var x: f32 = -1; x <= 1; x += 1) {
        for (var y: f32 = -1; y <= 1; y += 1) {
            let weight = select(1.0, 2.0, x == 0) * select(1.0, 2.0, y == 0);
            occlusion += textureSampleLevel(ssao_texture, texture_sampler, uv + vec2f(x, y) * texel_size, 0).r * weight;
        }
    }
    return occlusion / 16.0;
}

fn ambientOcclusion(uv: vec2f) -> f32 {
    if (uniforms.settings & SSAO_ENABLED_MASK) == 0u || uniforms.ssao_strength <= 0.0 {
        return 1.0;
    }
    return clamp(1.0 - (1.0 - sampleAmbientOcclusion(uv)) * uniforms.ssao_strength, 0.0, 1.0);
}

fn hemisphericIrradiance(normal: vec3f) -> vec3f {
    let hemisphere_weight = clamp(dot(normal, uniforms.world_up) * 0.5 + 0.5, 0.0, 1.0);
    return mix(uniforms.ambient_ground, uniforms.ambient_sky, hemisphere_weight);
}

fn toonBand(angle: f32, threshold: f32, softness: f32) -> f32 {
    let lower = threshold - softness;
    let upper = threshold + softness;
    // A small positive softness can round both edges to the threshold.
    if lower < upper {
        return smoothstep(lower, upper, angle);
    }
    return step(threshold, angle);
}

fn directionalDiffuse(angle: f32, settings: DirectionalDiffuse) -> f32 {
    let lambert = max(angle, 0.0);
    if settings.model == DIFFUSE_LAMBERT || settings.strength == 0.0 {
        return lambert;
    }

    var response = lambert;
    switch settings.model {
        case DIFFUSE_HALF_LAMBERT: {
            let remapped = clamp(angle * 0.5 + 0.5, 0.0, 1.0);
            response = remapped * remapped;
        }
        case DIFFUSE_WRAP: {
            response = clamp((angle + settings.wrap) / (1.0 + settings.wrap), 0.0, 1.0);
        }
        case DIFFUSE_TOON, DIFFUSE_SMOOTH_TOON: {
            let softness = select(0.0, settings.softness, settings.model == DIFFUSE_SMOOTH_TOON);
            let lower = toonBand(lambert, settings.lower_threshold, softness);
            response = lower;
            if settings.bands == TOON_THREE_BANDS {
                let upper = toonBand(lambert, settings.upper_threshold, softness);
                response = 0.5 * (lower + upper);
            }
        }
        default: {}
    }
    return mix(lambert, response, settings.strength);
}

fn sunIrradiance(normal: vec3f, visibility: f32) -> vec3f {
    let diffuse = directionalDiffuse(dot(normal, uniforms.to_sun), uniforms.diffuse);
    return uniforms.sun_color * (diffuse * uniforms.sun_intensity * visibility);
}

fn compositeToneMapper() -> u32 {
    let mapper = (uniforms.settings >> TONE_MAPPER_SHIFT) & TONE_MAPPER_MASK;
    return select(0u, mapper, LIGHTING_DEBUG);
}

fn compositeDisplaySettings() -> DisplaySettings {
    return DisplaySettings(uniforms.exposure_ev, compositeToneMapper(), uniforms.grading);
}

fn debugLightingRgb(scene_rgb: vec3f) -> vec3f {
    return linearToSrgb(toneMap(exposeRgb(scene_rgb, uniforms.exposure_ev), compositeToneMapper()));
}

fn debugLighting(view: u32, color: vec4f, encoded_normal: vec4f, uv: vec2f) -> vec3f {
    if view == VIEW_ALBEDO {
        return linearToSrgb(color.rgb);
    }
    if !isLitSurface(encoded_normal) {
        return vec3f(0.0);
    }
    let normal = decodeViewNormal(encoded_normal);
    switch view {
        case VIEW_NORMAL: { return normal * 0.5 + 0.5; }
        case VIEW_SHADOW: { return vec3f(color.a); }
        case VIEW_DIRECT: { return debugLightingRgb(color.rgb * sunIrradiance(normal, color.a)); }
        case VIEW_AMBIENT: { return debugLightingRgb(color.rgb * hemisphericIrradiance(normal) * ambientOcclusion(uv)); }
        default: { return vec3f(0.0); }
    }
}

@fragment fn main(
    @builtin(position) frag_coord: vec4f,
    @location(0) uv: vec2f,
) -> @location(0) vec4f {
    let view = (uniforms.settings >> VIEW_SHIFT) & VIEW_MASK;
    // Ctrl+R remains available in builds without the Lighting panel.
    if view == VIEW_AO {
        return vec4f(vec3f(ambientOcclusion(uv)), 1.0);
    }

    let pixel = vec2i(frag_coord.xy);
    let color = textureLoad(color_texture, pixel, 0);
    let encoded_normal = textureLoad(view_space_normal_texture, pixel, 0);
    if LIGHTING_DEBUG && view != 0u {
        return vec4f(debugLighting(view, color, encoded_normal, uv), 1.0);
    }
    if isLitSurface(encoded_normal) {
        let normal = decodeViewNormal(encoded_normal);
        let ambient = hemisphericIrradiance(normal) * ambientOcclusion(uv);
        let direct = sunIrradiance(normal, color.a);
        let scene_rgb = color.rgb * (ambient + direct);
        return vec4f(displayRgb(scene_rgb, compositeDisplaySettings()), 1.0);
    }
    if encoded_normal.a > 0.0 {
        return vec4f(displayRgb(color.rgb, compositeDisplaySettings()), color.a);
    }
    return vec4f(linearToSrgb(color.rgb), color.a);
}
