@group(0) @binding(0) var shadow_texture: texture_depth_2d_array;
@group(0) @binding(1) var texture_sampler: sampler;
@group(0) @binding(2) var<uniform> aspect_ratio_and_depth_scale: vec2f;

@fragment fn main(
    @location(0) uv: vec2<f32>,
) -> GBufferOutput {
    let depth = min(1.0, textureSampleLevel(shadow_texture, texture_sampler, uv, 0, 0) / aspect_ratio_and_depth_scale.y);
    return displaySurface(vec4f(srgbToLinear(vec3f(1.0 - depth)), 1.0));
}
