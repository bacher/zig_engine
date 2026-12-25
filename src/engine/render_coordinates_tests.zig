const GPU_Mat = @import("gpu_types.zig").GPU_Mat;
const layout = @import("test_world.zig").layout;
const WorldLayout = @import("world_layout.zig").WorldLayout;
const std = @import("std");
const zmath = @import("zmath");
const chunks = @import("chunk_utils.zig");
const GPU_ChunkTransform = @import("chunk_transform.zig").GPU_ChunkTransform;
const Camera = @import("camera.zig").Camera;
const DirectionalLight = @import("light.zig").DirectionalLight;
const ShadowInterval = @import("shadow_cascades.zig").Interval;
const utils = @import("utils.zig");
const world_math = @import("world_math.zig");

test {
    _ = @import("flat_object_visibility.zig");
    _ = @import("scene_object_visibility.zig");
    _ = @import("scene_object_visibility_tests.zig");
    _ = @import("object_visibility_tests.zig");
}

fn expectVector(expected: zmath.Vec, actual: zmath.Vec, tolerance: f32) !void {
    inline for (0..4) |i| try std.testing.expectApproxEqAbs(expected[i], actual[i], tolerance);
}

test "f64 world translations are rebased before narrowing to the GPU matrix" {
    const object = GPU_ChunkTransform.init(&layout, world_math.translation(1e9 + 0.125, -1e9 - 0.25, 1e9 + 31.875));
    try expectVector(.{ 0.125, 31.75, 31.875, 1 }, object.chunk_from_model.columns[3], 0.000001);
    try expectVector(.{ 0.125, -0.25, 31.875, 1 }, object.relativeTo(&layout, layout.getChunkCoords(.{ 1e9, -1e9, 1e9 }))[3], 0.000001);
    // The lost offset is observable if a caller narrows the absolute position first.
    const rounded_world: f32 = @floatCast(@as(f64, 1e9 + 0.125));
    try std.testing.expectEqual(@as(f32, 1e9), rounded_world);
}

test "small camera movements accumulate in f64 across distant chunk boundaries" {
    var camera = Camera.init(&layout, 1.5);
    camera.updatePosition(.{ 1e9 + 31.5, -1e9 + 31.5, 1e9 + 31.5 });
    const before_chunk = camera.chunk;
    for (0..1024) |_| camera.translate(.{ 1.0 / 1024.0, -2.0 / 1024.0, 3.0 / 1024.0 });
    try std.testing.expectEqual(world_math.Position{ 1e9 + 32.5, -1e9 + 29.5, 1e9 + 34.5 }, camera.position);
    try std.testing.expectEqual(@Vector(3, i64){ 1, 0, 1 }, layout.getChunkDelta(camera.chunk, before_chunk));
    try expectVector(.{ 0.5, 29.5, 2.5, 1 }, camera.getLocalPosition(), 0.000001);
    try expectVector(.{ -0.5, -29.5, -2.5, 1 }, camera.camera_from_world_chunked[3], 0.000001);
}

test "x wraps before conversion to the GPU integer chunk range" {
    if (comptime !WorldLayout.wrap_x) return error.SkipZigTest;
    const repeated_worlds: f64 = 16384.0 * 100000000.0;
    try std.testing.expectEqual(layout.getChunkCoords(.{ 0.125, 0, 0 }), layout.getChunkCoords(.{ repeated_worlds + 0.125, 0, 0 }));
    try std.testing.expectEqual(layout.getChunkCoords(.{ -0.125, 0, 0 }), layout.getChunkCoords(.{ -repeated_worlds - 0.125, 0, 0 }));
    const transform = GPU_ChunkTransform.init(&layout, world_math.translation(repeated_worlds + 0.125, 0, 0));
    try expectVector(.{ 0.125, 0, 0, 1 }, transform.chunk_from_model.columns[3], 0.000001);
}

test "chunk-local transforms preserve tiny vertices in far neighboring chunks" {
    // Adjacent integer chunks above f32's exact integer range must be subtracted
    // before conversion. This also checks the shared WGSL storage-buffer layout.
    try std.testing.expectEqual(80, @sizeOf(GPU_ChunkTransform));
    try std.testing.expectEqual(64, @offsetOf(GPU_ChunkTransform, "chunk"));
    const object: GPU_ChunkTransform = .{
        .chunk = .{ 301, 16777219, -16777219, 0 },
        .chunk_from_model = GPU_Mat.init(zmath.translation(0.125, 0.25, 0.5)),
    };
    const relative = object.relativeTo(&layout, .{ 300, 16777218, -16777220 });
    try expectVector(.{ 32.125, 32.25, 32.5, 1 }, relative[3], 0.00001);
    try expectVector(.{ 32.126, 32.252, 32.503, 1 }, utils.matApply(relative, .{ 0.001, 0.002, 0.003, 1 }), 0.00001);
}

test "signed chunk differences span the full i32 range and wrap repeated x worlds" {
    const low = std.math.minInt(i32);
    const high = std.math.maxInt(i32);
    const a: world_math.ChunkCoords = .{ low, high, low };
    const b: world_math.ChunkCoords = .{ high, low, high };
    const expected: @Vector(3, i64) = .{ if (WorldLayout.wrap_x) 1 else -4294967295, 4294967295, -4294967295 };
    try std.testing.expectEqual(expected, layout.getChunkDelta(a, b));
    try std.testing.expectEqual(-expected, layout.getChunkDelta(b, a));

    const object: GPU_ChunkTransform = .{
        .chunk = .{ -513, high, low, 0 },
        .chunk_from_model = GPU_Mat.init(zmath.translation(0.125, 0.25, 0.5)),
    };
    try expectVector(.{ if (WorldLayout.wrap_x) -31.875 else -16415.875, 32.25, -31.5, 1 }, object.relativeTo(&layout, .{ 0, high - 1, low + 1 })[3], 0.00001);
}

test "camera supports the signed chunk limits after applying the world offset" {
    const low = std.math.minInt(i32);
    const high = std.math.maxInt(i32);
    var camera = Camera.init(&layout, 1);
    camera.updatePosition(.{
        0.125,
        (@as(f64, low) - layout.origin_chunk[1]) * chunks.CHUNK_SIZE + 0.25,
        (@as(f64, high) - layout.origin_chunk[2]) * chunks.CHUNK_SIZE + 0.5,
    });
    try std.testing.expectEqual(world_math.ChunkCoords{ layout.origin_chunk[0], low, high }, camera.chunk);
    try expectVector(.{ 0.125, 0.25, 0.5, 1 }, camera.getLocalPosition(), 0.00001);
    try expectVector(.{ -0.125, -0.25, -0.5, 1 }, camera.camera_from_world_chunked[3], 0.00001);
}

test "negative boundaries and the x seam use the same local frame" {
    const negative = GPU_ChunkTransform.init(&layout, world_math.translation(-0.25, -32.25, -64));
    try std.testing.expectEqual(@Vector(4, i32){ 255, 126, 2, 0 }, negative.chunk);
    try expectVector(.{ 31.75, 31.75, 0, 1 }, negative.chunk_from_model.columns[3], 0.00001);
    const across_seam = GPU_ChunkTransform.init(&layout, world_math.translation(-8191.75, 0, 0));
    const camera_chunk = layout.getChunkCoords(.{ 8191.75, 0, 0 });
    try expectVector(.{ if (WorldLayout.wrap_x) 32.25 else -16351.75, 0, 0, 1 }, across_seam.relativeTo(&layout, camera_chunk)[3], 0.00001);
    const reverse = GPU_ChunkTransform.init(&layout, world_math.translation(8191.75, 0, 0));
    try expectVector(.{ if (WorldLayout.wrap_x) -0.25 else 16383.75, 0, 0, 1 }, reverse.relativeTo(&layout, across_seam.getChunkCoords())[3], 0.00001);
}

test "camera initialization agrees with updating its initial position" {
    var camera = Camera.init(&layout, 1.5);
    const initial_chunk = camera.chunk;
    const initial_clip = camera.clip_from_world_chunked;
    camera.updatePosition(.{ 0, 0, 0 });
    try std.testing.expectEqual(initial_chunk, camera.chunk);
    for (initial_clip, camera.clip_from_world_chunked) |expected, actual| try expectVector(expected, actual, 0.00001);
}

const texels_per_clip_unit = @as(f32, @import("light.zig").shadow_map_resolution) / 2;

test "fixed geometry moves by whole shadow texels across chunks and the wrapped seam" {
    const small = try WorldLayout.init(.{ .size_in_chunks = .{ 16, 16, 8 } });
    var camera = Camera.init(&small, 16.0 / 9.0);
    var light = DirectionalLight.init(.{ .direction = .{ 0.2, 0.3, -1, 0 }, .color = @splat(1), .intensity = 1 });
    // Camera X stays continuous while the storage chunk wraps from 15 to 0.
    const seam: world_math.Position = .{ 256, 1e9, -1e9 };
    const object = GPU_ChunkTransform.init(&small, world_math.translation(256.25, 1e9 + 4, -1e9 + 0.5));
    var initial: [3]zmath.Vec = undefined;
    var previous: [3]zmath.Vec = undefined;
    var moved: [3]bool = @splat(false);
    for (0..129) |step| {
        const delta = (@as(f64, @floatFromInt(step)) - 64) / 64;
        const old_position = camera.position;
        camera.updatePosition(seam + world_math.Position{ delta, -delta, delta });
        const movement: @Vector(3, f32) = @floatCast(camera.position - old_position);
        if (WorldLayout.wrap_x) try std.testing.expectEqual(@as(i32, if (delta < 0) 15 else 0), camera.chunk[0]);
        const point = object.relativeTo(&small, camera.chunk)[3];
        for (&light.cascades, 0..) |*cascade, layer| {
            light.applyCameraFrustum(cascade, &camera);
            const projected = utils.matApply(cascade.clip_from_chunk, point);
            if (step == 0) initial[layer] = projected;
            inline for (0..2) |axis| {
                try std.testing.expect(@abs(projected[axis]) <= 1);
                const shift = (projected[axis] - initial[layer][axis]) * texels_per_clip_unit;
                try std.testing.expectApproxEqAbs(@round(shift), shift, 0.001);
                if (@abs(shift) >= 0.5) moved[layer] = true;
            }
            if (step != 0) {
                // A fixed point moves opposite the camera. Each endpoint can
                // round by half a texel, even across a chunk origin change.
                const camera_step = utils.matApply(cascade.clip_from_chunk, .{ movement[0], movement[1], movement[2], 0 });
                inline for (0..2) |axis| {
                    const actual = (projected[axis] - previous[layer][axis]) * texels_per_clip_unit;
                    try std.testing.expectApproxEqAbs(-camera_step[axis] * texels_per_clip_unit, actual, 1.001);
                }
            }
            previous[layer] = projected;
        }
    }
    for (moved) |changed| try std.testing.expect(changed);
}

test "rotating the camera preserves cascade scale and texel alignment with full slice coverage" {
    var camera = Camera.init(&layout, 1);
    camera.updatePosition(.{ 31.95, -7.2, 15.03 });
    var light = DirectionalLight.init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
    for ([_]f32{ 1, 16.0 / 9.0, 5 }) |aspect| {
        camera.updateTargetScreenSize(aspect);
        var initial: [3]zmath.Mat = undefined;
        for (0..32) |step| {
            const angle = @as(f32, @floatFromInt(step)) * (std.math.pi / 16.0);
            camera.updateView(utils.matMul(zmath.rotationX(angle * 0.5), zmath.rotationY(angle)));
            for (&light.cascades, 0..) |*cascade, layer| {
                light.applyCameraFrustum(cascade, &camera);
                const matrix = cascade.clip_from_chunk;
                if (step == 0) initial[layer] = matrix;
                inline for (0..2) |axis| {
                    for (0..3) |row| try std.testing.expectEqual(initial[layer][row][axis], matrix[row][axis]);
                    const shift = (matrix[3][axis] - initial[layer][3][axis]) * texels_per_clip_unit;
                    try std.testing.expectApproxEqAbs(@round(shift), shift, 0.001);
                }
                const interval = ShadowInterval.forReceivers(@backingInt(cascade.layer));
                for (camera.getChunkFrustumCorners(interval.near, interval.far)) |corner| {
                    const clip = utils.matApply(matrix, corner);
                    try std.testing.expect(@abs(clip[0]) <= 1 and @abs(clip[1]) <= 1);
                    try std.testing.expect(clip[2] > 0 and clip[2] < 1);
                    const nearer_light = corner - zmath.normalize3(light.params.direction) * @as(zmath.Vec, @splat(chunks.CHUNK_SIZE));
                    const caster_clip = utils.matApply(matrix, nearer_light);
                    try std.testing.expect(caster_clip[2] >= 0);
                }
            }
        }
    }
}

test "shadow bias stays in texel units across cascade fits, overlap and yaw" {
    const light_module = @import("light.zig");
    var camera = Camera.init(&layout, 1);
    var light = DirectionalLight.init(.{ .direction = .{ 1, 0, 0, 0 }, .color = @splat(1), .intensity = 1 });
    var expanded_depth = false;
    var minimum_depth = false;
    for ([_]f32{ 0.01, 16.0 / 9.0, 5 }) |aspect| {
        camera.updateTargetScreenSize(aspect);
        for ([_]f32{ 0, std.math.pi / 6.0 }) |yaw| {
            camera.updateView(zmath.rotationY(yaw));
            for (&light.cascades) |*cascade| {
                light.applyCameraFrustum(cascade, &camera);
                const depth_per_meter = @abs(cascade.clip_from_chunk[0][2]);
                const light_depth = 1 / depth_per_meter;
                expanded_depth = expanded_depth or light_depth > 320;
                minimum_depth = minimum_depth or @abs(light_depth - 300) < 0.001;
                const texel_width = 2 / (@abs(cascade.clip_from_chunk[1][0]) * light_module.shadow_map_resolution);
                const depth_per_texel = texel_width * depth_per_meter;
                try std.testing.expectApproxEqAbs(@as(f32, 0.25), cascade.receiver_depth_bias / depth_per_texel, 0.00001);
                try std.testing.expect(cascade.depth_scale > 0 and cascade.depth_scale <= 1);
                const stored_depth_per_texel = depth_per_texel * cascade.depth_scale;
                try std.testing.expectApproxEqAbs(@as(f32, 2), light_module.shadow_depth_bias_clamp / stored_depth_per_texel, 0.00001);
                const interval = ShadowInterval.forReceivers(@backingInt(cascade.layer));
                for (camera.getChunkFrustumCorners(interval.near, interval.far)) |receiver| {
                    const raw = utils.matApply(cascade.clip_from_chunk, receiver);
                    const biased = utils.matApply(cascade.receiverClipFromChunk(), receiver);
                    inline for ([_]usize{ 0, 1, 3 }) |axis| try std.testing.expectEqual(raw[axis], biased[axis]);
                    const stored_depth = raw[2] * cascade.depth_scale;
                    const rounding_texels = 2 * std.math.floatEps(f32) * cascade.depth_scale / stored_depth_per_texel;
                    try std.testing.expectApproxEqAbs(@as(f32, 0.25), (stored_depth - biased[2]) / stored_depth_per_texel, rounding_texels);
                    try std.testing.expect(stored_depth + light_module.shadow_depth_bias_clamp < cascade.depth_scale);
                }
            }
        }
    }
    try std.testing.expect(expanded_depth and minimum_depth);
}

test "debug shadow bias cap keeps a valid viewport at narrow aspect" {
    if (comptime @import("shadow_debug.zig").enabled) {
        var camera = Camera.init(&layout, 0.001);
        var light = DirectionalLight.init(.{ .direction = .{ 1, 0, 0, 0 }, .color = @splat(1), .intensity = 1 });
        const cascade = &light.cascades[2];
        for ([_]f32{ 1, 8 }) |cap| {
            light.shadow_debug.applied = .{ .receiver_texels = 2, .max_slope_texels = cap };
            light.applyCameraFrustum(cascade, &camera);
            try std.testing.expect(cascade.depth_scale > 0 and cascade.depth_scale <= 1);
            const depth_per_meter = @abs(cascade.clip_from_chunk[0][2]);
            const depth_per_texel = depth_per_meter * cascade.debug_texel_width;
            try std.testing.expectApproxEqAbs(cap, @import("light.zig").shadow_depth_bias_clamp / (cascade.depth_scale * depth_per_texel), 0.00001);
            try std.testing.expectApproxEqAbs(@as(f32, 2), cascade.receiver_depth_bias / depth_per_texel, 0.00001);
            light.shadow_debug.applied.disabled = true;
            light.applyCameraFrustum(cascade, &camera);
            try std.testing.expectEqual(@as(f32, 0), cascade.receiver_depth_bias);
        }
    }
}

test "distant translation preserves camera projection and shadow precision" {
    var near = Camera.init(&layout, 1.5);
    near.updatePosition(.{ 3.25, -2.5, 6.125 });
    near.updateView(zmath.rotationZ(0.3));
    var far = Camera.init(&layout, 1.5);
    far.updatePosition(.{ 3.25 + 1e9, -2.5 + 1e9, 6.125 - 1e9 });
    far.updateView(zmath.rotationZ(0.3));

    const near_object = GPU_ChunkTransform.init(&layout, world_math.fromSRT(.{ 5.25, 40.5, 8.125 }, zmath.quatFromRollPitchYaw(0.4, 0, 0), 1));
    const far_object = GPU_ChunkTransform.init(&layout, world_math.fromSRT(.{ 5.25 + 1e9, 40.5 + 1e9, 8.125 - 1e9 }, zmath.quatFromRollPitchYaw(0.4, 0, 0), 1));
    const near_model = near_object.relativeTo(&layout, near.chunk);
    const far_model = far_object.relativeTo(&layout, far.chunk);
    const vertex: zmath.Vec = .{ 0.001, 0.002, 0.003, 1 };
    try expectVector(
        utils.matApply(utils.matMul(near.clip_from_world_chunked, near_model), vertex),
        utils.matApply(utils.matMul(far.clip_from_world_chunked, far_model), vertex),
        0.00001,
    );

    var near_light = DirectionalLight.init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = .{ 1, 1, 1, 1 }, .intensity = 1 });
    var far_light = near_light;
    for (&near_light.cascades, &far_light.cascades) |*near_cascade, *far_cascade| {
        near_light.applyCameraFrustum(near_cascade, &near);
        far_light.applyCameraFrustum(far_cascade, &far);
        try std.testing.expectEqual(far.chunk, far_cascade.chunk);
        for (0..3) |row| try expectVector(near_cascade.clip_from_chunk[row], far_cascade.clip_from_chunk[row], 0.00001);
        const near_shadow = utils.matApply(utils.matMul(near_cascade.clip_from_chunk, near_model), vertex);
        const far_shadow = utils.matApply(utils.matMul(far_cascade.clip_from_chunk, far_model), vertex);
        // A billion metres need not span an integral number of texels.
        // Each center rounds by at most half a texel on the world grid.
        inline for (0..2) |axis| try std.testing.expectApproxEqAbs(near_shadow[axis], far_shadow[axis], 1 / texels_per_clip_unit + 0.00001);
        inline for (2..4) |axis| try std.testing.expectApproxEqAbs(near_shadow[axis], far_shadow[axis], 0.00001);
        // The CPU per-object path and GPU-style position-then-projection path agree.
        try expectVector(far_shadow, utils.matApply(far_cascade.clip_from_chunk, utils.matApply(far_model, vertex)), 0.00001);
    }
}

test "crossing a chunk boundary moves camera-space geometry continuously" {
    var before = Camera.init(&layout, 1);
    before.updatePosition(.{ 31.875, 1000000000, 10 });
    var after = Camera.init(&layout, 1);
    after.updatePosition(.{ 32.125, 1000000000, 10 });
    const object = GPU_ChunkTransform.init(&layout, world_math.translation(33, 100010, 11));
    const before_position = utils.matApply(before.view_from_world_chunked, object.relativeTo(&layout, before.chunk)[3]);
    const after_position = utils.matApply(after.view_from_world_chunked, object.relativeTo(&layout, after.chunk)[3]);
    try expectVector(.{ -0.25, 0, 0, 0 }, after_position - before_position, 0.00001);
}

test "camera and object projections use the application topology at runtime-selected dimensions" {
    const small = try WorldLayout.init(.{ .size_in_chunks = .{ 128, 64, 16 } });
    var camera = Camera.init(&small, 1);
    camera.updatePosition(.{ 2047.75, 0, 0 });
    const object = GPU_ChunkTransform.init(&small, world_math.translation(-2047.75, 0, 0));
    const relative = object.relativeTo(&small, camera.chunk);
    const view = utils.matApply(camera.view_from_world_chunked, relative[3]);
    try std.testing.expectApproxEqAbs(@as(f32, if (WorldLayout.wrap_x) 0.5 else -4095.5), view[0], 0.00001);
    camera.translate(.{ 0.5, 0, 0 });
    try std.testing.expectEqual(@as(i32, if (WorldLayout.wrap_x) 0 else 128), camera.chunk[0]);

    if (comptime !WorldLayout.wrap_x) {
        const low = std.math.minInt(i32);
        const high = std.math.maxInt(i32);
        const delta = small.getChunkDelta(.{ high, low, high }, .{ low, high, low });
        try std.testing.expectEqual(@Vector(3, i64){ 4294967295, -4294967295, 4294967295 }, delta);
        const adjacent = GPU_ChunkTransform{
            .chunk_from_model = GPU_Mat.init(zmath.translation(0.125, 0.25, 0.5)),
            .chunk = .{ high, low, high, 0 },
        };
        try expectVector(.{ 32.125, -31.75, 32.5, 1 }, adjacent.relativeTo(&small, .{ high - 1, low + 1, high - 1 })[3], 0.00001);
        camera.updatePosition(.{ (@as(f64, low) - small.origin_chunk[0]) * chunks.CHUNK_SIZE + 0.125, 0, 0 });
        try std.testing.expectEqual(@as(i32, low), camera.chunk[0]);
        try expectVector(.{ 0.125, 0, 0, 1 }, camera.getLocalPosition(), 0.00001);
    }
}

test "chunk visibility prunes offscreen subtrees and keeps boundary cells" {
    const visibility = @import("chunk_visibility.zig");
    var index: visibility.Index(usize) = .{};
    defer index.deinit(std.testing.allocator);
    const far_chunks = 4096;
    const origin: world_math.ChunkCoords = .{ -17, std.math.minInt(i32), std.math.maxInt(i32) };
    try index.begin(std.testing.allocator, &layout, far_chunks + 1);
    index.add(origin, 0);
    for (0..far_chunks) |i| index.add(.{ origin[0], @intCast(i), 0 }, i + 1);
    index.finish();
    var view = visibility.View.init(&layout, origin, zmath.identity());
    const hits = index.query(&view);
    try std.testing.expectEqual(1, hits.len);
    try std.testing.expectEqual(0, hits[0]);
    try std.testing.expectEqual(3, index.tested_nodes);
    const corners = [_]zmath.Vec{ .{ 1, 0, 0, 1 }, .{ 2, 0, 0, 1 }, .{ 0, 0, -1, 1 }, .{ 0, 0, -2, 1 } };
    for (corners, [_]visibility.Relation{ .intersecting, .outside, .intersecting, .outside }) |lo, expected| {
        try std.testing.expectEqual(expected, view.classify(lo, lo + zmath.Vec{ 1, 1, 1, 0 }));
    }
    view.origin[2] -= 20;
    try std.testing.expectEqual(0, index.query(&view).len);
}

test "chunk visibility matches homogeneous corner clipping for camera and each light cascade" {
    const visibility = @import("chunk_visibility.zig");
    const small = try WorldLayout.init(.{ .size_in_chunks = .{ 16, 16, 8 } });
    var camera = Camera.init(&small, 1.7);
    camera.updatePosition(.{ 252.4, 1e9 + 12.35, -1e9 + 4.82 });
    camera.updateView(utils.matMul(zmath.rotationX(0.23), zmath.rotationY(-0.79)));
    var light = DirectionalLight.init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
    var matrices: [4]zmath.Mat = undefined;
    matrices[0] = camera.clip_from_world_chunked;
    for (&light.cascades, matrices[1..]) |*cascade, *matrix| {
        light.applyCameraFrustum(cascade, &camera);
        matrix.* = cascade.clip_from_chunk;
    }
    var index: visibility.Index(usize) = .{};
    defer index.deinit(std.testing.allocator);
    var coords: [16 * 12 * 8]world_math.ChunkCoords = undefined;
    try index.begin(std.testing.allocator, &small, coords.len);
    for (&coords, 0..) |*coord, id| {
        coord.* = .{ @intCast(id % 16), camera.chunk[1] + @as(i32, @intCast(id / 16 % 12)) - 5, camera.chunk[2] + @as(i32, @intCast(id / 192)) - 3 };
        index.add(coord.*, id);
    }
    index.finish();
    var camera_hits = std.StaticBitSet(coords.len).empty;
    var offscreen_casters: usize = 0;
    for (matrices, 0..) |matrix, pass| {
        const view = visibility.View.init(&small, camera.chunk, matrix);
        var actual = std.StaticBitSet(coords.len).empty;
        for (index.query(&view)) |id| {
            try std.testing.expect(!actual.isSet(id));
            actual.set(id);
        }
        for (coords, 0..) |coord, id| {
            var outside_all: u6 = 0b111111;
            const offset = view.chunkOffset(coord);
            for (0..8) |corner| {
                const vertex = offset + zmath.Vec{ if (corner & 1 != 0) 32 else 0, if (corner & 2 != 0) 32 else 0, if (corner & 4 != 0) 32 else 0, 0 };
                const p = utils.matApply(matrix, vertex);
                const outside = [_]bool{ p[0] < -p[3], p[0] > p[3], p[1] < -p[3], p[1] > p[3], p[2] < 0, p[2] > p[3] };
                inline for (outside, 0..) |beyond, plane| if (!beyond) {
                    outside_all &= ~(@as(u6, 1) << plane);
                };
            }
            if (outside_all == 0) try std.testing.expect(actual.isSet(id));
        }
        try std.testing.expect(actual.count() > 0 and actual.count() < coords.len / 2);
        if (pass == 0) camera_hits = actual else offscreen_casters += actual.differenceWith(camera_hits).count();
    }
    try std.testing.expect(offscreen_casters > 0);
}

test "caster culling retains slice and overlap receivers across the entire light depth" {
    const visibility = @import("chunk_visibility.zig");
    const resolution: f32 = @import("light.zig").shadow_map_resolution;
    var camera = Camera.init(&layout, 1);
    var light = DirectionalLight.init(.{ .direction = .{ 0.2, 0.3, -1, 0 }, .color = @splat(1), .intensity = 1 });
    var offscreen = false;
    var pruned = false;
    const receiver_starts = [3]f32{ 46.053, 9.478, @import("projection.zig").near };
    for ([_]f32{ 0.7, 16.0 / 9.0, 5 }) |aspect| {
        camera.updateTargetScreenSize(aspect);
        for (0..12) |i| {
            const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 6.0;
            light.params.direction = if (i % 2 == 0) .{ 0, 0, -1, 0 } else .{ 0.2, 0.3, -1, 0 };
            camera.updatePosition(.{ 8191.75 + @as(f64, @floatFromInt(i)) / 16, -1e9 + 31.8, 1e9 + 0.25 });
            camera.updateView(utils.matMul(zmath.rotationX(0.6 * @sin(angle)), zmath.rotationY(angle)));
            const eye = visibility.View.init(&layout, camera.chunk, camera.clip_from_world_chunked);
            for (&light.cascades) |*cascade| {
                light.applyCameraFrustum(cascade, &camera);
                const view = cascade.casterView(&layout);
                const layer = @backingInt(cascade.layer);
                const interval = ShadowInterval.forLayer(layer);
                const overlap_start = receiver_starts[layer];
                try std.testing.expectApproxEqAbs(overlap_start, ShadowInterval.forReceivers(layer).near, 0.00001);
                // Sample the overlap boundaries, nominal slice, and screen edges.
                for ([_]f32{ overlap_start, (overlap_start + interval.near) * 0.5, interval.near, (interval.near + interval.far) * 0.5, interval.far }) |d| {
                    const grid = [_]f32{ -1, -0.5, 0, 0.5, 1 };
                    for (grid) |x| for (grid) |y| {
                        const receiver = utils.resolvePosition(utils.matApply(camera.world_from_clip_chunked, .{ x, y, @import("projection.zig").near / d, 1 }));
                        const clip = utils.matApply(cascade.clip_from_chunk, receiver);
                        try std.testing.expect(@abs(clip[0]) <= 1 and @abs(clip[1]) <= 1);
                        try std.testing.expect(clip[2] > 0 and clip[2] < 1);
                        // Sampling reads the texel center, which may lie just
                        // outside the projected receiver bounds.
                        var sample = clip;
                        inline for (0..2) |axis| {
                            const texel = @min(resolution - 1, @floor((clip[axis] + 1) * resolution / 2));
                            sample[axis] = (texel + 0.5) * 2 / resolution - 1;
                        }
                        for ([_]f32{ 0.001, 0.5, 0.999 }) |z| {
                            sample[2] = z;
                            const caster = utils.resolvePosition(utils.matApply(cascade.chunk_from_clip, sample));
                            try std.testing.expect(view.classify(caster, caster) != .outside);
                            if (z < clip[2] and eye.classify(caster, caster) == .outside) offscreen = true;
                        }
                    };
                }
                const full = visibility.View.init(&layout, cascade.chunk, cascade.clip_from_chunk);
                for ([_]f32{ -0.95, 0.95 }) |x| for ([_]f32{ -0.95, 0.95 }) |y| {
                    const point = utils.resolvePosition(utils.matApply(cascade.chunk_from_clip, .{ x, y, 0.5, 1 }));
                    try std.testing.expect(full.classify(point, point) != .outside);
                    if (view.classify(point, point) == .outside) pruned = true;
                };
            }
        }
    }
    try std.testing.expect(offscreen and pruned);
}
