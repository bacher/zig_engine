const SAPLING_MATERIAL = 31u;
const SAPLING_VERTEX_COUNT = 4u * 36u;

fn saplingVertex(index: u32) -> VoxelVertex {
    let part = index / 36u;
    let side = (index % 36u) / 6u;
    let corner = index % 6u;
    var origin: vec3f;
    var size: vec3f;
    switch part {
        case 0u: { // stem
            origin = vec3f(0.46, 0.46, 0.0);
            size = vec3f(0.08, 0.08, 0.56);
        }
        case 1u: {
            origin = vec3f(0.18, 0.36, 0.32);
            size = vec3f(0.32, 0.28, 0.16);
        }
        case 2u: {
            origin = vec3f(0.50, 0.38, 0.40);
            size = vec3f(0.30, 0.24, 0.16);
        }
        default: {
            origin = vec3f(0.35, 0.30, 0.56);
            size = vec3f(0.30, 0.40, 0.24);
        }
    }
    let material = select(SAPLING_MATERIAL, 9u, part == 0u);
    let position = origin + vec3f(getPosition(side, corner)) * size;
    return VoxelVertex(vec4f(position, 1.0), getNormal(side), getUv(side, corner, material), vec2u(material, side));
}
