// Shared by world faces and held previews. Water and leaves ignore atlas alpha.
fn materialColor(material_and_side: vec2u, sampled: vec4f, uv: vec2f) -> vec4f {
    let material = material_and_side.x;
    switch material {
        case 4u: { return vec4f(0.075, 0.30, 0.73, 1.0); }
        case 15u: { return vec4f(0.16, 0.42, 0.10, 1.0); }
        case 16u: { return vec4f(sampled.rgb * vec3f(0.72, 0.48, 0.31), 1.0); }
        case 17u: { return vec4f(sampled.rgb * vec3f(1.12, 1.08, 0.91), 1.0); }
        case 18u: { return vec4f(sampled.rgb * vec3f(0.90, 0.55, 0.39), 1.0); }
        case 19u: { return vec4f(sampled.rgb * 0.25, 1.0); }
        case 20u: { return vec4f(sampled.rgb * vec3f(0.28, 0.30, 0.34), 1.0); }
        case 24u: {
            let p = uv / 0.046875;
            let side = material_and_side.y;
            // Red metal case with a dark lid seam, silver corner guards and
            // paired latches. The top carries a broad dark handle silhouette.
            var color = vec3f(0.68, 0.075, 0.045);
            if side == 5u {
                color = vec3f(0.79, 0.12, 0.065);
                let outer = all(abs(p - vec2f(0.5)) < vec2f(0.29, 0.19));
                let inner = all(abs(p - vec2f(0.5)) < vec2f(0.18, 0.08));
                if outer && !inner { color = vec3f(0.07, 0.085, 0.10); }
            } else if side < 4u {
                if p.y < 0.29 { color = vec3f(0.79, 0.12, 0.065); }
                if abs(p.y - 0.29) < 0.025 { color = vec3f(0.10, 0.12, 0.14); }
                if p.x < 0.07 || p.x > 0.93 { color = vec3f(0.45, 0.49, 0.52); }
                if (abs(p.x - 0.25) < 0.055 || abs(p.x - 0.75) < 0.055) && abs(p.y - 0.31) < 0.105 {
                    color = vec3f(0.76, 0.79, 0.80);
                }
            } else { color = vec3f(0.18, 0.20, 0.22); }
            return vec4f(color, 1.0);
        }
        case 21u: {
            if (material_and_side.y == 5u) {
                let brightness = dot(sampled.rgb, vec3f(0.299, 0.587, 0.114));
                return vec4f(brightness * vec3f(1.22, 1.04, 0.38), sampled.a);
            }
        }
        default: {}
    }
    return sampled;
}
