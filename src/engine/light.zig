const std = @import("std");
const zmath = @import("zmath");
const debug = @import("debug");

const utils = @import("./utils.zig");
const BoundBox = @import("./bound_box.zig").BoundBox;
const Camera = @import("./camera.zig").Camera;
const Position = @import("world_math.zig").Position;

pub const shadow_map_resolution = 1024;

const CascadeFootprint = struct {
    center_distance: f64,
    width: f32,

    fn init(projection: zmath.Mat, distance: f64) CascadeFootprint {
        // A symmetric frustum from the eye to the far rectangle. Equate the
        // distances to the eye and a far corner, clamping at the far plane
        // when the rectangle alone determines the enclosing sphere.
        const x = distance / projection[0][0];
        const y = distance / projection[1][1];
        const corner_sq = x * x + y * y;
        const center = @min(distance, (distance * distance + corner_sq) / (2 * distance));
        const radius = @sqrt(corner_sq + (distance - center) * (distance - center));
        // Reserve one texel on each side for half-texel snapping and roundoff.
        return .{
            .center_distance = center,
            .width = @floatCast(2 * radius * shadow_map_resolution / (shadow_map_resolution - 2)),
        };
    }

    fn snappedCenter(self: CascadeFootprint, camera: *const Camera, light_view: zmath.Mat) [2]f32 {
        // Only the storage chunk wraps. Keep the continuous world image for
        // snapping, then subtract its origin before narrowing to GPU precision.
        const size: Position = @splat(@import("chunk_utils.zig").CHUNK_SIZE);
        const origin = @floor(camera.position / size) * size;
        const center = camera.position + camera.forwardDirection() * @as(Position, @splat(self.center_distance));
        const texel = @as(f64, self.width) / shadow_map_resolution;
        var result: [2]f32 = undefined;
        inline for (0..2) |axis| {
            const basis: Position = .{ light_view[0][axis], light_view[1][axis], light_view[2][axis] };
            const world = @reduce(.Add, center * basis);
            const snapped = @round(world / texel) * texel;
            result[axis] = @floatCast(snapped - @reduce(.Add, origin * basis));
        }
        return result;
    }
};

const DEBUG_LIGHT = false;

pub const DirectionalLightParams = struct {
    direction: zmath.Vec,
    color: [4]f32,
    intensity: f32,
};

const DirectLightLayer = enum(u8) {
    layer_0 = 0,
    layer_1 = 1,
    layer_2 = 2,
};

pub const DirectionalLightCascade = struct {
    layer: DirectLightLayer,
    clip_from_chunk: zmath.Mat = undefined,
    // Cascades are anchored at the camera chunk. Forward and shadow passes
    // must use this same origin when projecting their vertices.
    chunk: @import("world_math.zig").ChunkCoords = @splat(0),
    chunk_from_clip: zmath.Mat = undefined,
    caster_frustum: @import("frustum.zig").Frustum = undefined,

    pub fn casterView(self: *const DirectionalLightCascade, layout: *const @import("world_layout.zig").WorldLayout) @import("chunk_visibility.zig").View {
        return .{ .layout = layout, .origin = self.chunk, .frustum = self.caster_frustum };
    }

    // TODO:
    // Current approach with single bounding box is not optimal, the light view
    // can be very toll, so a lot of unused space in bound box.
    pub fn getLightViewBoundBox(cascade: *const DirectionalLightCascade) BoundBox(f32) {
        const cube_points = CubePoints.initFromMatrix(cascade.chunk_from_clip);
        return cube_points.getBoundingBox();
    }
};

pub const DirectionalLight = struct {
    const LIGHT_HEIGHT = 300.0;

    params: DirectionalLightParams,
    cascades: [3]DirectionalLightCascade = .{
        .{ .layer = .layer_0 },
        .{ .layer = .layer_1 },
        .{ .layer = .layer_2 },
    },

    pub fn init(params: DirectionalLightParams) DirectionalLight {
        return .{
            .params = params,
        };
    }

    pub fn applyCameraFrustum(light: *DirectionalLight, cascade: *DirectionalLightCascade, camera: *const Camera) void {
        cascade.chunk = camera.chunk;
        // Finite coverage in view-space units, independent of camera clipping.
        const distance: f32 = switch (cascade.layer) {
            .layer_0 => 200,
            .layer_1 => 50,
            .layer_2 => 10.53,
        };
        const frustum_points = camera.getChunkFrustumPoints(distance);

        if (DEBUG_LIGHT) {
            debug.printVecAsVec3Labeled("camera view bound box min", frustum_points.getMin());
            debug.printVecAsVec3Labeled("camera view bound box max", frustum_points.getMax());
        }

        const look_to = zmath.lookToRh(
            zmath.Vec{ 0, 0, 0, 1 },
            light.params.direction,
            zmath.Vec{ 0, 0, 1, 1 },
        );

        const projected_frustum_points = frustum_points.applyMatrix(look_to);

        if (DEBUG_LIGHT) {
            debug.printVecAsVec3Labeled("projected camera view bound box min", projected_frustum_points.getMin());
            debug.printVecAsVec3Labeled("projected camera view bound box max", projected_frustum_points.getMax());
        }

        const footprint = CascadeFootprint.init(camera.clip_from_view, distance);
        const center = footprint.snappedCenter(camera, look_to);
        const clip_from_view = zmath.orthographicRh(footprint.width, footprint.width, 0.001, LIGHT_HEIGHT);

        if (DEBUG_LIGHT) {
            std.debug.print("orthographic width and height: {d}\n", .{footprint.width});
        }

        const min_z = projected_frustum_points.getMin()[2];
        const move_mat = zmath.translation(
            -center[0],
            -center[1],
            -(min_z + LIGHT_HEIGHT),
        );

        // --
        if (DEBUG_LIGHT) {
            const mat = utils.matMul(move_mat, look_to);

            const projected_and_moved_frustum_points = frustum_points.applyMatrix(mat);

            debug.printVecAsVec3Labeled(
                "projected and moved camera view bound box min",
                projected_and_moved_frustum_points.getMin(),
            );
            debug.printVecAsVec3Labeled(
                "projected and moved camera view bound box max",
                projected_and_moved_frustum_points.getMax(),
            );
        }
        // --

        cascade.clip_from_chunk = utils.matMul(
            utils.matMul(clip_from_view, move_mat),
            look_to,
        );

        // --
        if (DEBUG_LIGHT) {
            const ort_frustum_points = frustum_points.applyMatrix(cascade.clip_from_chunk);

            debug.printVecAsVec3Labeled(
                "ort camera view bound box min",
                ort_frustum_points.getMin(),
            );
            debug.printVecAsVec3Labeled(
                "ort camera view bound box max",
                ort_frustum_points.getMax(),
            );
        }
        // --

        cascade.chunk_from_clip = zmath.inverse(cascade.clip_from_chunk);
        const receivers = @import("shadow_culling.zig").Footprint.init(camera.clip_from_world_chunked, cascade.chunk_from_clip);
        cascade.caster_frustum = receivers.casterFrustum(cascade.clip_from_chunk, shadow_map_resolution);
    }
};

inline fn resolve(mat: zmath.Mat, vec: zmath.Vec) zmath.Vec {
    return utils.resolvePosition(utils.matApply(mat, vec));
}

const CubePoints = struct {
    left_bottom_far: zmath.Vec,
    left_top_far: zmath.Vec,
    right_bottom_far: zmath.Vec,
    right_top_far: zmath.Vec,
    left_bottom_near: zmath.Vec,
    left_top_near: zmath.Vec,
    right_bottom_near: zmath.Vec,
    right_top_near: zmath.Vec,

    pub fn initFromMatrix(matrix: zmath.Mat) CubePoints {
        return .{
            .left_bottom_far = resolve(matrix, zmath.Vec{ -1, -1, 1, 1 }),
            .left_top_far = resolve(matrix, zmath.Vec{ -1, 1, 1, 1 }),
            .right_bottom_far = resolve(matrix, zmath.Vec{ 1, -1, 1, 1 }),
            .right_top_far = resolve(matrix, zmath.Vec{ 1, 1, 1, 1 }),
            .left_bottom_near = resolve(matrix, zmath.Vec{ -1, -1, -1, 1 }),
            .left_top_near = resolve(matrix, zmath.Vec{ -1, 1, -1, 1 }),
            .right_bottom_near = resolve(matrix, zmath.Vec{ 1, -1, -1, 1 }),
            .right_top_near = resolve(matrix, zmath.Vec{ 1, 1, -1, 1 }),
        };
    }

    pub fn getMin(self: *const CubePoints) zmath.Vec {
        return @min(
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.left_bottom_near,
            self.left_top_near,
            self.right_bottom_near,
            self.right_top_near,
        );
    }

    pub fn getMax(self: *const CubePoints) zmath.Vec {
        return @max(
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.left_bottom_near,
            self.left_top_near,
            self.right_bottom_near,
            self.right_top_near,
        );
    }

    pub fn getBoundingBox(self: *const CubePoints) BoundBox(f32) {
        const min = self.getMin();
        const max = self.getMax();

        return .{
            .x = .{ .start = min[0], .end = max[0] },
            .y = .{ .start = min[1], .end = max[1] },
            .z = .{ .start = min[2], .end = max[2] },
        };
    }
};
