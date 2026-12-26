fn shadowDebugColor(color: vec3f, factor: f32, reciprocal_depth: f32, mode: u32) -> vec3f {
    if (mode == 2u) {
        return vec3f(factor);
    }
    if (mode == 0u) {
        return color * factor;
    }

    let unshadowed = vec3f(0.3);
    if (reciprocal_depth <= SHADOW_CASCADE_FAR_RECIPROCAL.x) {
        return unshadowed;
    }
    var layer = 0;
    if (reciprocal_depth > SHADOW_CASCADE_FAR_RECIPROCAL.z) {
        layer = 2;
    } else if (reciprocal_depth > SHADOW_CASCADE_FAR_RECIPROCAL.y) {
        layer = 1;
    }
    var colors = array(vec3f(0.15, 0.45, 0.95), vec3f(0.95, 0.55, 0.15), vec3f(0.15, 0.85, 0.4));
    if (reciprocal_depth >= SHADOW_TRANSITION_START_RECIPROCAL[layer]) {
        return colors[layer];
    }
    let weight = smoothstep(SHADOW_TRANSITION_START[layer], SHADOW_CASCADE_FAR[layer], 1.0 / reciprocal_depth);
    if (layer == 0) {
        return mix(colors[layer], unshadowed, weight);
    }
    return mix(colors[layer], colors[layer - 1], weight);
}
