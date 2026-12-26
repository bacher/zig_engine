fn srgbToLinear(rgb: vec3f) -> vec3f {
    return select(pow(max(rgb + 0.055, vec3f(0.0)) / 1.055, vec3f(2.4)), rgb / 12.92, rgb <= vec3f(0.04045));
}

fn linearToSrgb(rgb: vec3f) -> vec3f {
    let clipped = clamp(rgb, vec3f(0.0), vec3f(1.0));
    return select(1.055 * pow(clipped, vec3f(1.0 / 2.4)) - 0.055, 12.92 * clipped, clipped <= vec3f(0.0031308));
}
