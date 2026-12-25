// Shared by mesh, skinned mesh, voxel, height-map, and packed fragment shaders.
// Texture parameters keep this independent of each pipeline's bind group index.
fn shadowFactor(
    shadow_texture: texture_2d_array<f32>,
    shadow_sampler: sampler,
    position_light_clip_0: vec4<f32>,
    position_light_clip_1: vec4<f32>,
    position_light_clip_2: vec4<f32>,
) -> f32 {
    var layer = 0;
    var light_clip_pos = position_light_clip_0;
    var bias = 0.02;
    if (shadowClipContains(position_light_clip_2)) {
        layer = 2;
        light_clip_pos = position_light_clip_2;
        bias = 0.002;
    } else if (shadowClipContains(position_light_clip_1)) {
        layer = 1;
        light_clip_pos = position_light_clip_1;
        bias = 0.008;
    } else if (any(abs(position_light_clip_0.xy) > vec2f(1)) ||
        position_light_clip_0.z < 0 || position_light_clip_0.z > 1) {
        // The camera can see beyond the last finite shadow cascade.
        return 1.0;
    }

    // The shadow map has a single mip level. Explicit LOD avoids depending on
    // derivatives when neighboring fragments choose different cascades.
    let shadow_map_depth = textureSampleLevel(
        shadow_texture,
        shadow_sampler,
        shadowClipToUv(light_clip_pos),
        layer,
        0.0,
    ).r;
    return select(1.0, 0.5, shadow_map_depth + bias < light_clip_pos.z / light_clip_pos.w);
}

fn shadowClipContains(light_clip_pos: vec4<f32>) -> bool {
    return all(abs(light_clip_pos.xy) <= vec2f(1)) && light_clip_pos.z >= 0 && light_clip_pos.z <= 1;
}

// Light projections are orthographic, so x/y are already in clip-space bounds.
fn shadowClipToUv(light_clip_pos: vec4<f32>) -> vec2<f32> {
    return vec2f(
        (light_clip_pos.x + 1.0) * 0.5,
        1.0 - (light_clip_pos.y + 1.0) * 0.5,
    );
}
