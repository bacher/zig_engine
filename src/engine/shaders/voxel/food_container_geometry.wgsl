// Open wooden container. Both models share a floor, four posts and two
// rails on each side. The fill grows from one fixed bottom inside the rails.
const BASKET_MATERIAL = 27u;
const FOOD_CRATE_MATERIAL = 28u;
const FOOD_FILL_MATERIAL = 256u;

fn foodContainerVertex(index: u32, material: u32, level: u32) -> VoxelVertex {
    let part = index / 36u;
    let side = (index % 36u) / 6u;
    let corner = index % 6u;
    var origin: vec3f;
    var size: vec3f;
    var appearance = material;
    if part == 0u {
        origin = vec3f(0.10, 0.10, 0.0);
        size = vec3f(0.80, 0.80, 0.09);
    } else if part < 5u {
        let post = part - 1u;
        origin = vec3f(0.10 + 0.71 * f32(post % 2u), 0.10 + 0.71 * f32(post / 2u), 0.09);
        size = vec3f(0.09, 0.09, 0.67);
    } else if part < 13u {
        let rail = part - 5u;
        let edge = rail % 4u;
        let height = 0.19 + 0.35 * f32(rail / 4u);
        let inset = 0.10 + 0.73 * f32(edge % 2u);
        if edge < 2u {
            origin = vec3f(inset, 0.19, height);
            size = vec3f(0.07, 0.62, 0.19);
        } else {
            origin = vec3f(0.19, inset, height);
            size = vec3f(0.62, 0.07, 0.19);
        }
    } else {
        origin = vec3f(0.19, 0.19, 0.09);
        // Collapse the empty basket's fill to a point, including its top face.
        size = vec3f(0.62, 0.62, 0.061 * f32(min(10u, level))) * select(0.0, 1.0, level != 0u);
        appearance = FOOD_FILL_MATERIAL;
    }
    let height_scale = select(1.0, 0.83, material == BASKET_MATERIAL);
    let position = (origin + vec3f(getPosition(side, corner)) * size) * vec3f(1.0, 1.0, height_scale);
    return VoxelVertex(vec4f(position, 1.0), getNormal(side), getUv(side, corner, 10u), vec2u(appearance, side));
}
