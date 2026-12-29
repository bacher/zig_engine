// Shared linear material colors for world faces and overlays. Water and leaves ignore atlas alpha.
fn materialColor(material_and_side: vec2u, sampled: vec4f, uv: vec2f) -> vec4f {
    let material = material_and_side.x;
    switch material {
        case 4u: { return vec4f(srgbToLinear(vec3f(0.075, 0.30, 0.73)), 1.0); }
        case 15u: { return vec4f(srgbToLinear(vec3f(0.16, 0.42, 0.10)), 1.0); }
        case 16u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(0.72, 0.48, 0.31)), 1.0); }
        case 17u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(1.12, 1.08, 0.91)), 1.0); }
        case 18u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(0.90, 0.55, 0.39)), 1.0); }
        case 19u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(0.25)), 1.0); }
        case 20u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(0.28, 0.30, 0.34)), 1.0); }
        case 24u: {
            let p = uv / 0.046875;
            let side = material_and_side.y;
            // Red metal case with a dark lid seam, silver corner guards and
            // paired latches. The top carries a broad dark handle silhouette.
            var color = srgbToLinear(vec3f(0.68, 0.075, 0.045));
            if side == 5u {
                color = srgbToLinear(vec3f(0.79, 0.12, 0.065));
                let outer = all(abs(p - vec2f(0.5)) < vec2f(0.29, 0.19));
                let inner = all(abs(p - vec2f(0.5)) < vec2f(0.18, 0.08));
                if outer && !inner { color = srgbToLinear(vec3f(0.07, 0.085, 0.10)); }
            } else if side < 4u {
                if p.y < 0.29 { color = srgbToLinear(vec3f(0.79, 0.12, 0.065)); }
                if abs(p.y - 0.29) < 0.025 { color = srgbToLinear(vec3f(0.10, 0.12, 0.14)); }
                if p.x < 0.07 || p.x > 0.93 { color = srgbToLinear(vec3f(0.45, 0.49, 0.52)); }
                if (abs(p.x - 0.25) < 0.055 || abs(p.x - 0.75) < 0.055) && abs(p.y - 0.31) < 0.105 {
                    color = srgbToLinear(vec3f(0.76, 0.79, 0.80));
                }
            } else { color = srgbToLinear(vec3f(0.18, 0.20, 0.22)); }
            return vec4f(color, 1.0);
        }
        case 25u: {
            let p = uv / 0.046875;
            let side = material_and_side.y;
            // Kraft paper package with folded seams and a contrasting side band.
            var color = srgbToLinear(vec3f(0.56, 0.39, 0.23));
            if side < 4u && abs(p.y - 0.49) < 0.15 {
                color = srgbToLinear(vec3f(0.31, 0.33, 0.25));
            }
            if p.y < 0.07 || p.y > 0.93 || p.x < 0.04 || p.x > 0.96 {
                color *= srgbToLinear(vec3f(0.77)).r;
            }
            return vec4f(color, 1.0);
        }
        case 26u: {
            let base = srgbToLinear(vec3f(0.32, 0.34, 0.35));
            let highlight = srgbToLinear(vec3f(0.54, 0.56, 0.57));
            return vec4f(mix(base, highlight, sampled.rgb), 1.0);
        }
        case 27u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(1.25, 0.98, 0.63)), 1.0); }
        case 28u: { return vec4f(sampled.rgb * srgbToLinear(vec3f(0.94, 0.75, 0.57)), 1.0); }
        case 31u: { return vec4f(srgbToLinear(vec3f(0.29, 0.62, 0.19)), 1.0); }
        // The food fill is a shader appearance, outside the 8-bit block IDs.
        case 256u: { return vec4f(srgbToLinear(vec3f(0.19, 0.59, 0.14)) * srgbToLinear(vec3f(0.84 + 0.22 * sampled.r)).r, 1.0); }
        case 21u: {
            if (material_and_side.y == 5u) {
                let brightness = dot(sampled.rgb, vec3f(0.2126, 0.7152, 0.0722));
                return vec4f(brightness * srgbToLinear(vec3f(1.22, 1.04, 0.38)), sampled.a);
            }
        }
        default: {}
    }
    return sampled;
}
