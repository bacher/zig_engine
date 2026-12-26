struct FinalPassUniform {
    to_sun: vec3f,
    sun_intensity: f32,
    world_up: vec3f,
    exposure_ev: f32,
    sun_color: vec3f,
    settings: u32,
    ambient_sky: vec3f,
    ambient_ground: vec3f,
}

@group(0) @binding(0) var color_texture: texture_2d<f32>;
@group(0) @binding(1) var view_space_normal_texture: texture_2d<f32>;
@group(0) @binding(2) var ssao_texture: texture_2d<f32>;
@group(0) @binding(3) var texture_sampler: sampler;
@group(0) @binding(4) var<uniform> uniforms: FinalPassUniform;

const SSAO_ENABLED_MASK = 0x1u;
const DEBUG_SSAO_ENABLED_MASK = 0x2u;
const SSAO_BLUR_ENABLED_MASK = 0x4u;

fn ambientOcclusion(uv: vec2f) -> f32 {
    if (uniforms.settings & SSAO_ENABLED_MASK) == 0u {
        return 1.0;
    }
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

fn lightSurface(albedo: vec3f, visibility: f32, normal: vec3f, occlusion: f32) -> vec3f {
    let hemisphere_weight = clamp(dot(normal, uniforms.world_up) * 0.5 + 0.5, 0.0, 1.0);
    let ambient = mix(uniforms.ambient_ground, uniforms.ambient_sky, hemisphere_weight);
    let diffuse = max(dot(normal, uniforms.to_sun), 0.0);
    let sun = uniforms.sun_color * (diffuse * uniforms.sun_intensity * visibility);
    return albedo * (ambient * occlusion + sun);
}

fn displayRgb(scene_rgb: vec3f) -> vec3f {
    return linearToSrgb(pbrNeutral(max(scene_rgb * exp2(uniforms.exposure_ev), vec3f(0.0))));
}

@fragment fn main(
    @builtin(position) frag_coord: vec4f,
    @location(0) uv: vec2f,
) -> @location(0) vec4f {
    const debug_flags = SSAO_ENABLED_MASK | DEBUG_SSAO_ENABLED_MASK;
    if (uniforms.settings & debug_flags) == debug_flags {
        return vec4f(vec3f(ambientOcclusion(uv)), 1.0);
    }

    let pixel = vec2i(frag_coord.xy);
    let color = textureLoad(color_texture, pixel, 0);
    let encoded_normal = textureLoad(view_space_normal_texture, pixel, 0);
    if isLitSurface(encoded_normal) {
        let scene_rgb = lightSurface(color.rgb, color.a, decodeViewNormal(encoded_normal), ambientOcclusion(uv));
        return vec4f(displayRgb(scene_rgb), 1.0);
    }
    if encoded_normal.a > 0.0 {
        return vec4f(displayRgb(color.rgb), color.a);
    }
    return vec4f(linearToSrgb(color.rgb), color.a);
}
