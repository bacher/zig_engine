// Normal alpha classifies display color (0), unlit scene color (1/3), or lit geometry (1).
struct GBufferOutput {
    @location(0) color: vec4f,
    @location(1) normal: vec4f,
}

fn litSurface(albedo: vec3f, visibility: f32, view_normal: vec3f) -> GBufferOutput {
    return GBufferOutput(vec4f(albedo, visibility), vec4f(normalize(view_normal) * 0.5 + 0.5, 1.0));
}

fn unlitSceneSurface(color: vec4f) -> GBufferOutput {
    return GBufferOutput(color, vec4f(0.0, 0.0, 0.0, 1.0 / 3.0));
}

fn displaySurface(color: vec4f) -> GBufferOutput {
    return GBufferOutput(color, vec4f(0.0));
}

fn isLitSurface(encoded_normal: vec4f) -> bool {
    return encoded_normal.a > 0.5;
}

fn decodeViewNormal(encoded_normal: vec4f) -> vec3f {
    return normalize(encoded_normal.rgb * 2.0 - 1.0);
}
