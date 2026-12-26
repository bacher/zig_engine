const projection = @import("projection.zig");
const std = @import("std");
const math = std.math;
const zmath = @import("zmath");

const utils = @import("./utils.zig");
const FrustumPoints = @import("./frustum.zig").FrustumPoints;
const chunk_utils = @import("./chunk_utils.zig");
const WorldLayout = @import("world_layout.zig").WorldLayout;
const Position = @import("world_math.zig").Position;

pub const CHUNK_SIZE = chunk_utils.CHUNK_SIZE;

pub const Camera = struct {
    layout: *const WorldLayout,
    aspect_ratio: f32,

    position: Position,
    chunk: @import("world_math.zig").ChunkCoords,

    camera_from_world_chunked: zmath.Mat,
    normalized_view_from_camera: zmath.Mat,
    view_from_normalized_view: zmath.Mat,
    clip_from_view: zmath.Mat,
    view_from_clip: zmath.Mat,

    // derived
    view_from_camera: zmath.Mat,
    clip_from_world_chunked: zmath.Mat,
    view_from_world_chunked: zmath.Mat,
    world_from_clip_chunked: zmath.Mat,

    pub fn init(layout: *const WorldLayout, aspect_ratio: f32) Camera {
        const position: Position = @splat(0);

        const no_translation = zmath.translation(0, 0, 0);

        // NOTE: this matrix is effectively the same as:
        // const normalized_view_from_camera = zmath.rotationX(-0.5 * math.pi);
        const normalized_view_from_camera = zmath.lookAtRh(
            zmath.Vec{ 0, 0, 0, 1 },
            zmath.Vec{ 0, 1, 0, 1 },
            zmath.Vec{ 0, 0, 1, 0 },
        );

        const clip_from_view = projection.camera(aspect_ratio);

        var camera = Camera{
            .layout = layout,
            .aspect_ratio = aspect_ratio,

            .position = position,
            .chunk = layout.getChunkCoords(position),

            .camera_from_world_chunked = no_translation,
            .normalized_view_from_camera = normalized_view_from_camera,
            .view_from_normalized_view = zmath.identity(),
            .clip_from_view = clip_from_view,
            .view_from_clip = zmath.inverse(clip_from_view),

            // derived:
            .view_from_camera = undefined,
            .clip_from_world_chunked = undefined,
            .view_from_world_chunked = undefined,
            .world_from_clip_chunked = undefined,
        };

        camera.updateDerivedMatrices();

        return camera;
    }

    pub fn deinit(_: *Camera) void {}

    fn updateDerivedMatrices(camera: *Camera) void {
        camera.view_from_camera = utils.matMul(
            camera.view_from_normalized_view,
            camera.normalized_view_from_camera,
        );

        camera.view_from_world_chunked = utils.matMul(
            camera.view_from_camera,
            camera.camera_from_world_chunked,
        );

        camera.clip_from_world_chunked = utils.matMul(
            camera.clip_from_view,
            camera.view_from_world_chunked,
        );

        camera.world_from_clip_chunked = zmath.inverse(camera.clip_from_world_chunked);
    }

    pub fn updateTargetScreenSize(camera: *Camera, aspect_ratio: f32) void {
        if (camera.aspect_ratio == aspect_ratio) {
            return;
        }

        camera.aspect_ratio = aspect_ratio;
        camera.clip_from_view = projection.camera(aspect_ratio);
        camera.view_from_clip = zmath.inverse(camera.clip_from_view);
        camera.updateDerivedMatrices();
    }

    pub fn updatePosition(camera: *Camera, position: Position) void {
        camera.position = position;
        camera.chunk = camera.layout.getChunkCoords(position);
        // Narrow only after removing the chunk origin in f64.
        const local = -chunk_utils.getLocalPosition(position);
        camera.camera_from_world_chunked = zmath.translation(local[0], local[1], local[2]);
        camera.updateDerivedMatrices();
    }

    /// Movement deltas are local distances; accumulate them into the f64 position.
    pub fn translate(camera: *Camera, delta: Position) void {
        camera.updatePosition(camera.position + delta);
    }

    pub fn updateView(camera: *Camera, view_mat: zmath.Mat) void {
        camera.view_from_normalized_view = view_mat;
        camera.updateDerivedMatrices();
    }

    pub fn getLocalPosition(camera: *const Camera) zmath.Vec {
        const local = chunk_utils.getLocalPosition(camera.position);
        return .{ local[0], local[1], local[2], 1 };
    }

    /// World-space direction through the centre of the camera view.
    pub fn forwardDirection(camera: *const Camera) Position {
        const forward = utils.matApply(zmath.transpose(camera.view_from_camera), zmath.Vec{ 0, 0, -1, 0 });
        return @floatCast(@shuffle(f32, forward, undefined, @Vector(3, i32){ 0, 1, 2 }));
    }

    /// Return the eye and four far corners in the camera chunk frame.
    pub fn getChunkFrustumPoints(camera: *const Camera, distance: f32) FrustumPoints {
        return FrustumPoints.initFromMatrix(camera.world_from_clip_chunked, camera.getLocalPosition(), projection.near / distance);
    }

    /// Return the four near corners followed by the four far corners in the
    /// camera chunk frame. Distances are measured along the camera's view axis.
    pub fn getChunkFrustumCorners(camera: *const Camera, near: f32, far: f32) [8]zmath.Vec {
        var corners: [8]zmath.Vec = undefined;
        for ([_]f32{ near, far }, 0..) |distance, end| {
            const depth = projection.near / distance;
            for (0..4) |side| {
                const clip: zmath.Vec = .{ if (side & 1 == 0) -1 else 1, if (side & 2 == 0) -1 else 1, depth, 1 };
                corners[end * 4 + side] = utils.resolvePosition(utils.matApply(camera.world_from_clip_chunked, clip));
            }
        }
        return corners;
    }
};

test "camera forward direction follows yaw and pitch independently of its position" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var camera = Camera.init(&layout, 1);
    const views = [_]zmath.Mat{
        zmath.identity(),
        zmath.rotationY(-math.pi / 2.0),
        zmath.rotationX(math.pi / 2.0),
        zmath.rotationX(-math.pi / 2.0),
    };
    const expected = [_]Position{ .{ 0, 1, 0 }, .{ -1, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 } };
    for (views, expected) |view, direction| {
        camera.updateView(view);
        camera.updatePosition(.{ 1000000000.5, -0.5, 31.5 });
        const actual = camera.forwardDirection();
        inline for (0..3) |axis| try std.testing.expectApproxEqAbs(direction[axis], actual[axis], 0.000001);
    }
}

test "infinite reversed Z preserves distant depth and finite cascade slices" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var camera = Camera.init(&layout, 1);
    camera.updateTargetScreenSize(1.5);
    var previous: f32 = 2;
    for ([_]f32{ projection.near, 1, 200, 1000000 }) |distance| {
        const clip = utils.matApply(camera.clip_from_view, .{ 0, 0, -distance, 1 });
        const depth = clip[2] / clip[3];
        try std.testing.expectEqual(@as(f32, projection.near) / distance, depth);
        try std.testing.expect(depth > projection.camera_depth.clear and depth < previous);
        previous = depth;
        const view = utils.matApply(camera.view_from_clip, .{ 0, 0, depth, 1 });
        try std.testing.expectApproxEqRel(-distance, view[2] / view[3], 1e-5);
    }
    const sky = utils.matApply(camera.view_from_clip, .{ 0, 0, projection.camera_depth.clear, 1 });
    try std.testing.expectEqual(@as(f32, 0), sky[3]);
    const corners = camera.getChunkFrustumCorners(50, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 50), corners[0][1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 200), corners[4][1], 0.001);
}
