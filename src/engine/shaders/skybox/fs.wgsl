// TODO: Should be texture f32 or u8 is also okay?
@group(1) @binding(1) var color_texture: texture_2d<f32>;
@group(1) @binding(2) var texture_sampler: sampler;

@fragment fn main(
    @location(0) uv: vec2<f32>,
) -> GBufferOutput {
    return unlitSceneSurface(textureSample(color_texture, texture_sampler, uv));
}
