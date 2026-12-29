// Minimal AgX fit by Benjamin Wrensch, based on Troy Sobotka's AgX.
// https://iolite-engine.com/blog_posts/minimal_agx_implementation
fn agxApproximation(rgb: vec3f) -> vec3f {
    const inset = mat3x3f(
        vec3f(0.84247906, 0.04232824, 0.04237565),
        vec3f(0.07843360, 0.87846864, 0.07843360),
        vec3f(0.07922375, 0.07916613, 0.87914297),
    );
    const outset = mat3x3f(
        vec3f( 1.19687901, -0.05289685, -0.05297164),
        vec3f(-0.09802088,  1.15190313, -0.09804345),
        vec3f(-0.09902974, -0.09896118,  1.15107367),
    );
    const min_ev = -12.47393;
    const max_ev = 4.026069;
    let ev = log2(max(inset * rgb, vec3f(exp2(min_ev))));
    let x = clamp((ev - min_ev) / (max_ev - min_ev), vec3f(0.0), vec3f(1.0));
    let x2 = x * x;
    let x4 = x2 * x2;
    let contrast = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
    // The fit yields a gamma-2.2 display value. Return linear RGB so the
    // composite applies the same sRGB transfer function to every mapper.
    return pow(max(outset * contrast, vec3f(0.0)), vec3f(2.2));
}

// Krzysztof Narkowicz's fit to the ACES RRT + ODT curve with pre-exposed input.
// https://knarkowicz.wordpress.com/2016/01/06/aces-filmic-tone-mapping-curve/
fn acesApproximation(rgb: vec3f) -> vec3f {
    return clamp((rgb * (2.51 * rgb + 0.03)) / (rgb * (2.43 * rgb + 0.59) + 0.14), vec3f(0.0), vec3f(1.0));
}

struct DisplaySettings {
    exposure_ev: f32,
    tone_mapper: u32,
    grading: ColorGradingUniform,
}

fn exposeRgb(scene_rgb: vec3f, exposure_ev: f32) -> vec3f {
    return max(scene_rgb * exp2(exposure_ev), vec3f(0.0));
}

fn toneMap(rgb: vec3f, mapper: u32) -> vec3f {
    // ToneMapper in bind_group_layouts/_types.zig.
    switch mapper {
        case 1u: { return agxApproximation(rgb); }
        case 2u: { return acesApproximation(rgb); }
        default: { return pbrNeutral(rgb); }
    }
}

fn displayRgb(scene_rgb: vec3f, settings: DisplaySettings) -> vec3f {
    var rgb = exposeRgb(scene_rgb, settings.exposure_ev);
    if (settings.grading.flags & WHITE_BALANCE_ENABLED) != 0u {
        rgb *= settings.grading.white_balance;
    }
    rgb = toneMap(rgb, settings.tone_mapper);
    if (settings.grading.flags & (COLOR_CONTROLS_ENABLED | SPLIT_TONING_ENABLED)) != 0u {
        rgb = gradeLinearSdr(rgb, settings.grading);
    }
    return linearToSrgb(rgb);
}
