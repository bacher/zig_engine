@group(0) @binding(0) var shadow_texture: texture_depth_2d_array;
@group(0) @binding(1) var texture_sampler: sampler;

@fragment fn main(
    @location(0) uv: vec2<f32>,
) -> @location(0) vec4<f32> {
    let depth = textureSampleLevel(shadow_texture, texture_sampler, uv, 0, 0);
    return vec4f(vec3f(1.0 - depth), 1.0);
}
