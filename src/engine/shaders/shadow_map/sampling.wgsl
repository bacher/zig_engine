// Shared by mesh, skinned mesh, voxel, height-map, and packed fragment shaders.
// Texture parameters keep this independent of each pipeline's bind group index.
fn shadowFactor(
    shadow_texture: texture_2d_array<f32>,
    shadow_sampler: sampler,
    reciprocal_view_depth: f32,
    position_light_clip_0: vec4<f32>,
    position_light_clip_1: vec4<f32>,
    position_light_clip_2: vec4<f32>,
) -> f32 {
    if (reciprocal_view_depth <= SHADOW_CASCADE_FAR_RECIPROCAL.x) {
        return 1.0;
    }

    var layer = 0;
    var light_clip_pos = position_light_clip_0;
    var next_light_clip_pos = position_light_clip_0;
    if (reciprocal_view_depth > SHADOW_CASCADE_FAR_RECIPROCAL.z) {
        layer = 2;
        light_clip_pos = position_light_clip_2;
        next_light_clip_pos = position_light_clip_1;
    } else if (reciprocal_view_depth > SHADOW_CASCADE_FAR_RECIPROCAL.y) {
        layer = 1;
        light_clip_pos = position_light_clip_1;
    }

    let factor = sampleShadowLayer(shadow_texture, shadow_sampler, light_clip_pos, layer);
    if (reciprocal_view_depth >= SHADOW_TRANSITION_START_RECIPROCAL[layer]) {
        return factor;
    }

    let weight = smoothstep(SHADOW_TRANSITION_START[layer], SHADOW_CASCADE_FAR[layer], 1.0 / reciprocal_view_depth);
    if (layer == 0) {
        return mix(factor, 1.0, weight);
    }
    let next_factor = sampleShadowLayer(shadow_texture, shadow_sampler, next_light_clip_pos, layer - 1);
    return mix(factor, next_factor, weight);
}

fn sampleShadowLayer(
    shadow_texture: texture_2d_array<f32>,
    shadow_sampler: sampler,
    light_clip_pos: vec4f,
    layer: i32,
) -> f32 {
    // The shadow map has a single mip level. Explicit LOD avoids depending on
    // derivatives when neighboring fragments choose different cascades.
    let shadow_map_depth = textureSampleLevel(
        shadow_texture,
        shadow_sampler,
        shadowClipToUv(light_clip_pos),
        layer,
        0.0,
    ).r;
    // The receiver matrix already applies the layer's depth bias.
    return select(1.0, 0.5, shadow_map_depth < light_clip_pos.z / light_clip_pos.w);
}

// Light projections are orthographic, so x/y are already in clip-space bounds.
fn shadowClipToUv(light_clip_pos: vec4<f32>) -> vec2<f32> {
    return vec2f(
        (light_clip_pos.x + 1.0) * 0.5,
        1.0 - (light_clip_pos.y + 1.0) * 0.5,
    );
}
