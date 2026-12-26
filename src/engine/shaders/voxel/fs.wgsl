// TODO: Should be texture f32 or u8 is also okay?
@group(1) @binding(0) var color_texture: texture_2d<f32>;
@group(1) @binding(1) var texture_sampler: sampler;

// shadow map bind group
@group(2) @binding(1) var shadow_map_texture: texture_depth_2d_array;
@group(2) @binding(2) var shadow_map_texture_sampler: sampler_comparison;

struct FragmentOut {
    @location(0) color: vec4<f32>,
    @location(1) normal: vec4<f32>,
}

@fragment fn main(
    @builtin(position) fragment_position: vec4f,
    @location(0) normal: vec3<f32>,
    @location(1) uv: vec2<f32>,
    @location(2) position_light_clip_0: vec4<f32>,
    @location(3) position_light_clip_1: vec4<f32>,
    @location(4) position_light_clip_2: vec4<f32>,
    @location(5) @interpolate(flat) material_and_side: vec2u,
) -> FragmentOut {
    let normal_rgb_encoded = vec4f((normalize(normal) + 1.0) * 0.5, 0); // [-1..1] -> [0..1] encoding
    let color = materialColor(material_and_side, textureSample(color_texture, texture_sampler, uv), uv);

    if (color.a < 0.25) {
        discard;
    }

    let modifier = shadowFactor(
        shadow_map_texture,
        shadow_map_texture_sampler,
        fragment_position.w,
        position_light_clip_0,
        position_light_clip_1,
        position_light_clip_2,
    );

    return FragmentOut(
        vec4f(color.rgb * srgbToLinear(vec3f(modifier)).r, color.a),
        normal_rgb_encoded,
    );
}
