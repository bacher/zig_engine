struct ColorGradingUniform {
    white_balance: vec3f,
    flags: u32,
    shadow_offset: vec3f,
    contrast: f32,
    highlight_offset: vec3f,
    saturation: f32,
    vibrance: f32,
    balance: f32,
}

// GPU_ColorGrading in color_grading.zig.
const WHITE_BALANCE_ENABLED = 1u;
const COLOR_CONTROLS_ENABLED = 2u;
const SPLIT_TONING_ENABLED = 4u;
const LUMINANCE_WEIGHTS = vec3f(0.2126, 0.7152, 0.0722);

fn gradeLinearSdr(input: vec3f, grading: ColorGradingUniform) -> vec3f {
    var rgb = clamp(input, vec3f(0.0), vec3f(1.0));
    if (grading.flags & COLOR_CONTROLS_ENABLED) != 0u {
        const pivot = vec3f(0.18);
        rgb = pivot + (rgb - pivot) * grading.contrast;
        let luminance = vec3f(dot(rgb, LUMINANCE_WEIGHTS));
        var saturation = grading.saturation;
        if grading.vibrance != 0.0 {
            let peak = max(max(rgb.r, rgb.g), rgb.b);
            let floor_rgb = min(min(rgb.r, rgb.g), rgb.b);
            let relative_chroma = clamp((peak - floor_rgb) / max(peak, 1e-6), 0.0, 1.0);
            saturation *= 1.0 + grading.vibrance * (1.0 - relative_chroma);
        }
        rgb = luminance + (rgb - luminance) * saturation;
    }
    if (grading.flags & SPLIT_TONING_ENABLED) != 0u {
        let luminance = clamp(dot(rgb, LUMINANCE_WEIGHTS), 0.0, 1.0);
        let highlight = smoothstep(0.18, 0.62, luminance + 0.35 * grading.balance);
        let mask = 2.0 * min(luminance, 1.0 - luminance);
        rgb += mix(grading.shadow_offset, grading.highlight_offset, highlight) * mask;
    }
    return rgb;
}
