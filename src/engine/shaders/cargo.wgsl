struct GPU_CargoTransform {
    clip_from_chunk: mat4x4f,
    display: DisplaySettings,
}
struct GPU_CargoInstance { center: vec3f, material: u32 }
@group(0) @binding(0) var<uniform> transform: GPU_CargoTransform;
@group(0) @binding(1) var<storage, read> instances: array<GPU_CargoInstance>;
@group(1) @binding(0) var atlas: texture_2d<f32>;
@group(1) @binding(1) var atlas_sampler: sampler;

struct CargoVertex {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
    @location(1) normal: vec3f,
    @location(2) @interpolate(flat) material_side: vec2u,
}

@vertex fn vs(@builtin(vertex_index) index: u32, @builtin(instance_index) instance_index: u32) -> CargoVertex {
    let instance = instances[instance_index];
    let side = index / 6u;
    let corner = index % 6u;
    // Every material is a solid half-metre cube, including adaptive geometry.
    let position = instance.center + (vec3f(getPosition(side, corner)) - vec3f(0.5)) * 0.5;
    return CargoVertex(transform.clip_from_chunk * vec4f(position, 1),
        getUv(side, corner, instance.material), getNormal(side), vec2u(instance.material, side));
}

@vertex fn foodContainerVs(@builtin(vertex_index) index: u32, @builtin(instance_index) instance_index: u32) -> CargoVertex {
    let instance = instances[instance_index];
    let vertex = foodContainerVertex(index, instance.material & 255u, instance.material >> 8u);
    let position = instance.center + vertex.position.xyz - vec3f(0.5);
    return CargoVertex(transform.clip_from_chunk * vec4f(position, 1.0),
        vertex.uv, vertex.normal, vertex.material_and_side);
}

fn shadedCargoColor(input: CargoVertex) -> vec3f {
    let color = materialColor(input.material_side, textureSample(atlas, atlas_sampler, input.uv), input.uv);
    let shade = 0.6 + 0.4 * max(dot(input.normal, normalize(vec3f(-0.4, -0.3, 0.8))), 0.0);
    return color.rgb * srgbToLinear(vec3f(shade)).r;
}

@fragment fn fs(input: CargoVertex) -> @location(0) vec4f {
    return vec4f(linearToSrgb(shadedCargoColor(input)), 1.0);
}

@fragment fn foodContainerFs(input: CargoVertex) -> @location(0) vec4f {
    return vec4f(displayRgb(shadedCargoColor(input), transform.display), 1.0);
}
