struct HeldBlock {
    clip_from_block: mat4x4f,
    view_from_block: mat4x4f,
    material: vec2u,
    exposure_ev: f32,
    tone_mapper: u32,
}
@group(0) @binding(0) var<uniform> held: HeldBlock;
@group(1) @binding(0) var atlas: texture_2d<f32>;
@group(1) @binding(1) var atlas_sampler: sampler;

struct HeldVertex {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
    @location(1) normal: vec3f,
    @location(2) @interpolate(flat) material_and_side: vec2u,
}

@vertex fn vs(@builtin(vertex_index) index: u32) -> HeldVertex {
    var vertex: VoxelVertex;
    if held.material.x == BASKET_MATERIAL || held.material.x == FOOD_CRATE_MATERIAL {
        vertex = foodContainerVertex(index, held.material.x, held.material.y);
    }
    else if held.material.x == 23u { vertex = palletVertex(index); }
    else if held.material.x == SAPLING_MATERIAL { vertex = saplingVertex(index); }
    else { vertex = blockVertex(index, held.material.x); }
    return HeldVertex(
        held.clip_from_block * vertex.position,
        vertex.uv,
        (held.view_from_block * vec4f(vertex.normal, 0.0)).xyz,
        vertex.material_and_side,
    );
}

@fragment fn fs(input: HeldVertex) -> @location(0) vec4f {
    let color = materialColor(input.material_and_side, textureSample(atlas, atlas_sampler, input.uv), input.uv);
    if color.a < 0.25 { discard; }
    // A steady light above and to the left keeps the held material readable.
    let diffuse = max(dot(normalize(input.normal), normalize(vec3f(-0.4, 0.7, 0.6))), 0.0);
    let light = srgbToLinear(vec3f(0.65 + 0.35 * diffuse)).r;
    let scene_rgb = color.rgb * light;
    if held.material.x == BASKET_MATERIAL || held.material.x == FOOD_CRATE_MATERIAL {
        return vec4f(displayRgb(scene_rgb, DisplaySettings(held.exposure_ev, held.tone_mapper)), 1.0);
    }
    return vec4f(linearToSrgb(scene_rgb), 1.0);
}
