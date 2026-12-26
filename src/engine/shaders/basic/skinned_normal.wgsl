fn transformSkinnedNormal(linear: mat3x3f, normal: vec3f) -> vec3f {
    // Remove a common scale before forming cofactors to keep their range stable.
    let extents = max(max(abs(linear[0]), abs(linear[1])), abs(linear[2]));
    let scale = max(extents.x, max(extents.y, extents.z));
    if scale == 0.0 {
        return normal;
    }
    let x = linear[0] / scale;
    let y = linear[1] / scale;
    let z = linear[2] / scale;
    let cofactors = mat3x3f(cross(y, z), cross(z, x), cross(x, y));
    let perpendicular = cofactors * normal;
    if dot(perpendicular, perpendicular) > 0.0 {
        // Normalization removes the determinant's magnitude. Its sign still
        // matters for mirrored transforms. A zero determinant can retain a
        // perpendicular for a surviving plane, so use the cofactor direction.
        let orientation = select(1.0, -1.0, dot(x, cofactors[0]) < 0.0);
        return normalize(perpendicular) * orientation;
    }

    // A collapsed tangent plane has no perpendicular from the transform.
    let direction = mat3x3f(x, y, z) * normal;
    if dot(direction, direction) > 0.0 {
        return normalize(direction);
    }
    return normal;
}
