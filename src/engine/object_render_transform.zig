//! The render basis is shared by instance preparation and cached object bounds.
const GPU_Mat = @import("gpu_types.zig").GPU_Mat;
const std = @import("std");
const zm = @import("zmath");
const utils = @import("utils.zig");
const world = @import("world_math.zig");
const WorldLayout = @import("world_layout.zig").WorldLayout;
const Transform = @import("chunk_transform.zig").GPU_ChunkTransform;
const Camera = @import("camera.zig").Camera;

pub const BillboardMode = enum(u8) { none = 0, spherical = 1, cylindrical = 2 };
pub const Options = struct { mesh_y_up: bool = false, billboard_mode: BillboardMode = .none };
pub const xRotate = zm.rotationX(0.5 * std.math.pi);

const billboard_normalization = utils.matMul(
    zm.matFromQuat(zm.quatFromNormAxisAngle(.{ 0, 0, 1, 1 }, std.math.pi)),
    zm.matFromQuat(zm.quatFromNormAxisAngle(.{ 1, 0, 0, 1 }, 0.5 * std.math.pi)),
);

/// A billboard's remaining rotation is camera dependent. Bounds enclose every
/// orientation of this basis about the object's origin, including off-center meshes.
pub fn boundsBasis(layout: *const WorldLayout, aggregated: world.Mat, options: Options) Transform {
    var transform = Transform.init(layout, aggregated);
    if (options.billboard_mode != .none) {
        transform.chunk_from_model = GPU_Mat.init(utils.matMul(
            zm.translationV(transform.chunk_from_model.columns[3]),
            zm.scalingV(zm.util.getScaleVec(transform.chunk_from_model.toMath())),
        ));
    }
    if (options.mesh_y_up) transform.chunk_from_model = GPU_Mat.init(utils.matMul(transform.chunk_from_model.toMath(), xRotate));
    return transform;
}

pub fn init(layout: *const WorldLayout, aggregated: world.Mat, options: Options, camera: *const Camera) Transform {
    if (options.billboard_mode == .none) return boundsBasis(layout, aggregated, options);
    var transform = Transform.init(layout, aggregated);
    const scale = zm.util.getScaleVec(transform.chunk_from_model.toMath());
    const position = transform.chunk_from_model.columns[3];
    const direction = camera.getLocalPosition() - transform.relativeTo(layout, camera.chunk)[3];
    const rotation = if (options.billboard_mode == .spherical)
        utils.matMul(zm.inverse(zm.lookAtRh(.{ 0, 0, 0, 1 }, direction, .{ 0, 0, 1, 0 })), billboard_normalization)
    else
        zm.matFromNormAxisAngle(.{ 0, 0, 1, 1 }, std.math.atan2(direction[1], direction[0]) + 0.5 * std.math.pi);
    transform.chunk_from_model = GPU_Mat.init(utils.matMul(zm.translationV(position), utils.matMul(rotation, zm.scalingV(scale))));
    if (options.mesh_y_up) transform.chunk_from_model = GPU_Mat.init(utils.matMul(transform.chunk_from_model.toMath(), xRotate));
    return transform;
}
