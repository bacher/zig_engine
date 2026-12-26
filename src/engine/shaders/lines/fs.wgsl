@group(0) @binding(1) var<uniform> color: vec4<f32>;

@fragment fn main() -> GBufferOutput {
    return displaySurface(color);
}
