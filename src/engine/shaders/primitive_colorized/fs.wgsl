@group(0) @binding(1) var<uniform> solid_color: vec4<f32>;

@fragment fn main() -> GBufferOutput {
    return displaySurface(vec4f(srgbToLinear(solid_color.rgb), solid_color.a));
}
