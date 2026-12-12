//! GPU-free reference checks for the flat scene-object visibility path.
const std = @import("std");
const zm = @import("zmath");
const world = @import("world_math.zig");
const WorldLayout = @import("world_layout.zig").WorldLayout;
const layout = @import("test_world.zig").layout;
const bounds = @import("object_bounds.zig");
const render = @import("object_render_transform.zig");
const Transform = @import("chunk_transform.zig").GPU_ChunkTransform;
const View = @import("chunk_visibility.zig").View;
const Camera = @import("camera.zig").Camera;
const Light = @import("light.zig").DirectionalLight;
const utils = @import("utils.zig");

const off_center: bounds.Local = .{ .min = .{ 2, -3, -1 }, .max = .{ 6, 1, 2 } };

fn corner(local: bounds.Local, index: usize) zm.Vec {
    var vertex: zm.Vec = .{ 0, 0, 0, 1 };
    inline for (0..3) |axis| vertex[axis] = if (index & (@as(usize, 1) << axis) != 0) local.max[axis] else local.min[axis];
    return vertex;
}

fn contains(box: bounds.Bounds, point: zm.Vec) !void {
    inline for (0..3) |axis| {
        try std.testing.expect(point[axis] >= box.lo[axis]);
        try std.testing.expect(point[axis] <= box.hi[axis]);
    }
}

fn affine() world.Mat {
    // Parent nonuniform/reflected scale composed with a child rotation produces
    // shear. Bounds must enclose the complete linear transform, without a TRS
    // decomposition or a uniform-scale assumption.
    var parent = world.fromFloat32(zm.rotationY(0.43));
    parent[0] *= @as(world.Vec, @splat(-3));
    parent[1] *= @as(world.Vec, @splat(0.25));
    parent[2] *= @as(world.Vec, @splat(2));
    parent[3] = .{ 1e9 + 0.125, -1e9 + 0.25, 1e9 + 0.5, 1 };
    return world.matMul(parent, world.fromSRT(.{ 1.125, -2.25, 0.5 }, zm.quatFromRollPitchYaw(0.71, -0.29, 0.18), -1.5));
}

test "scene visibility static off-center bounds enclose full affine transforms and mesh_y_up" {
    const aggregate = affine();
    for ([_]bool{ false, true }) |y_up| {
        const options: render.Options = .{ .mesh_y_up = y_up };
        const transform = render.boundsBasis(&layout, aggregate, options);
        const box = bounds.Bounds.init(transform, off_center, .{});
        for (0..8) |i| try contains(box, utils.matApply(transform.chunk_from_model.toMath(), corner(off_center, i)));
        try std.testing.expectEqual(transform.getChunkCoords(), box.chunk);
        // The cached interval keeps its off-center translation rather than
        // treating the mesh's origin as its geometric center.
        const center = (box.lo + box.hi) * @as(zm.Vec, @splat(0.5));
        try std.testing.expect(zm.length3(center - transform.chunk_from_model.columns[3])[0] > 1);
    }
}

test "scene visibility animation sphere inflates only the static radius by exactly 1.5" {
    const local: bounds.Local = .{ .min = .{ 2, -1, -6 }, .max = .{ 4, 1, -4 } };
    const sphere = bounds.Sphere.animated(local);
    try std.testing.expectEqual(world.Vec{ 3, 0, -5, 0 }, sphere.center);
    try std.testing.expectApproxEqAbs(@sqrt(@as(f64, 3)) * 1.5, sphere.radius, 1e-12);
    const transform = Transform.init(&layout, world.identity());
    const view = View.init(&layout, transform.getChunkCoords(), zm.orthographicRh(2, 20, 1, 20));
    const static = bounds.Bounds.init(transform, local, .{});
    const animated = bounds.Bounds.init(transform, local, .{ .animated = true });
    try std.testing.expect(!static.visible(&view));
    // Recentering to 1.5 * center or retaining the uninflated radius would
    // incorrectly reject this sphere at the right plane.
    try std.testing.expect(animated.visible(&view));

    for ([_]bool{ false, true }) |y_up| {
        const transformed = render.boundsBasis(&layout, affine(), .{ .mesh_y_up = y_up });
        const box = bounds.Bounds.init(transformed, local, .{ .animated = true });
        for (0..257) |i| {
            const angle = @as(f32, @floatFromInt(i)) * 0.37;
            const unit = zm.normalize3(.{ @cos(angle), @sin(angle), @sin(angle * 2.3), 0 });
            const point: zm.Vec = @as(zm.Vec, @floatCast(sphere.center)) + unit * @as(zm.Vec, @splat(@floatCast(sphere.radius)));
            var vertex = point;
            vertex[3] = 1;
            try contains(box, utils.matApply(transformed.chunk_from_model.toMath(), vertex));
        }
    }
}

test "scene visibility billboard bounds cover every orientation including off-center animated meshes" {
    const aggregate = affine();
    for ([_]render.BillboardMode{ .spherical, .cylindrical }) |mode| {
        for ([_]bool{ false, true }) |y_up| {
            const options: render.Options = .{ .billboard_mode = mode, .mesh_y_up = y_up };
            for ([_]bool{ false, true }) |animated| {
                const box = bounds.Bounds.init(render.boundsBasis(&layout, aggregate, options), off_center, .{ .billboard = true, .animated = animated });
                const sphere = bounds.Sphere.animated(off_center);
                for (0..32) |direction_index| {
                    const angle = @as(f64, @floatFromInt(direction_index)) * 0.37;
                    var camera = Camera.init(&layout, 1);
                    camera.updatePosition(.{ aggregate[3][0] + @cos(angle) * 10, aggregate[3][1] + @sin(angle) * 10, aggregate[3][2] + @sin(angle * 2.3) * 8 });
                    const actual = render.init(&layout, aggregate, options, &camera);
                    for (0..8) |i| try contains(box, utils.matApply(actual.chunk_from_model.toMath(), corner(off_center, i)));
                    if (animated) {
                        const unit = zm.normalize3(.{ @floatCast(@cos(angle * 1.7)), @floatCast(@sin(angle * 1.7)), 0.5, 0 });
                        var vertex = @as(zm.Vec, @floatCast(sphere.center)) + unit * @as(zm.Vec, @splat(@floatCast(sphere.radius)));
                        vertex[3] = 1;
                        try contains(box, utils.matApply(actual.chunk_from_model.toMath(), vertex));
                    }
                }
            }
        }
    }
}

test "scene visibility wrapping chooses the shader's object-origin image rather than its bound-center image" {
    const small = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const repeated: f64 = if (WorldLayout.wrap_x) 256.0 * 100000000.0 else 0;
    const transform = Transform.init(&small, world.translation(repeated + 120, 1e9, -1e9));
    const origin = small.getChunkCoords(.{ 0, 1e9, -1e9 });
    const local: bounds.Local = .{ .min = .{ 19.5, -0.5, -5.5 }, .max = .{ 20.5, 0.5, -4.5 } };
    const box = bounds.Bounds.init(transform, local, .{});
    const actual = transform.relativeTo(&small, origin);
    const center = utils.matApply(actual, .{ 20, 0, -5, 1 });
    const at_shader_image = View.init(&small, origin, utils.matMul(zm.orthographicRh(4, 4, 1, 10), zm.translation(-center[0], -center[1], -actual[3][2])));
    const at_other_image = View.init(&small, origin, utils.matMul(zm.orthographicRh(4, 4, 1, 10), zm.translation(-center[0] + 256, -center[1], -actual[3][2])));
    try std.testing.expect(box.visible(&at_shader_image));
    try std.testing.expect(!box.visible(&at_other_image));
    try std.testing.expectApproxEqAbs(@as(f32, 140), center[0], 0.00001);
}

const Candidate = struct {
    visibility_index: ?usize = null,
    box: bounds.Bounds,
    transform: Transform,

    pub fn visibleInView(self: *const @This(), view: *const View, _: bounds.Pass) bool {
        return self.box.visible(view);
    }
};

test "scene visibility per-pass queries conservatively match homogeneous corners and retain offscreen shadow casters" {
    const small = try WorldLayout.init(.{ .size_in_chunks = .{ 16, 16, 8 } });
    var camera = Camera.init(&small, 1.7);
    camera.updatePosition(.{ 252.4, 1e9 + 12.35, -1e9 + 4.82 });
    camera.updateView(utils.matMul(zm.rotationX(0.23), zm.rotationY(-0.79)));
    var light = Light.init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
    var matrices: [4]zm.Mat = undefined;
    matrices[0] = camera.clip_from_world_chunked;
    for (&light.cascades, matrices[1..]) |*cascade, *matrix| {
        light.applyCameraFrustum(cascade, &camera);
        matrix.* = cascade.clip_from_chunk;
    }
    const tree = try @import("flat_object_visibility.zig").Registry(Candidate).init(std.testing.allocator);
    defer tree.deinit();
    var objects: [16 * 12 * 8]Candidate = undefined;
    for (&objects, 0..) |*object, i| {
        const aggregate = world.fromSRT(.{
            @as(f64, @floatFromInt(i % 16)) * 32 - 252,
            1e9 + @as(f64, @floatFromInt(i / 16 % 12)) * 32 - 148,
            -1e9 + @as(f64, @floatFromInt(i / 192)) * 32 - 80,
        }, zm.quatFromRollPitchYaw(@as(f32, @floatFromInt(i)) * 0.17, 0.3, -0.2), if (i % 2 == 0) 1.5 else -0.5);
        const transform = render.boundsBasis(&small, aggregate, .{ .mesh_y_up = i % 3 == 0 });
        object.* = .{ .transform = transform, .box = bounds.Bounds.init(transform, off_center, .{}) };
        try tree.addObject(object);
    }
    var camera_hits = std.StaticBitSet(objects.len).empty;
    var offscreen_casters: usize = 0;
    var pass_counts: [4]usize = undefined;
    for (matrices, 0..) |matrix, pass| {
        const view = View.init(&small, camera.chunk, matrix);
        var hits = std.StaticBitSet(objects.len).empty;
        for (tree.query(&view, if (pass == 0) .camera else .shadow)) |object| {
            const id = (@intFromPtr(object) - @intFromPtr(&objects[0])) / @sizeOf(Candidate);
            try std.testing.expect(!hits.isSet(id));
            hits.set(id);
        }
        for (objects, 0..) |object, id| {
            const relative = object.transform.relativeTo(&small, camera.chunk);
            var offset = view.chunkOffset(object.transform.getChunkCoords());
            offset[3] = 0;
            var outside_all: u6 = 0b111111;
            for (0..8) |i| {
                // Literal shader order: model-local transform, chunk offset,
                // then projection. Other object pipelines precompose the clip
                // matrix on the CPU, so check their arithmetic order as well.
                const p = utils.matApply(matrix, utils.matApply(object.transform.chunk_from_model.toMath(), corner(off_center, i)) + offset);
                const outside = [_]bool{ p[0] < -p[3], p[0] > p[3], p[1] < -p[3], p[1] > p[3], p[2] < 0, p[2] > p[3] };
                inline for (outside, 0..) |beyond, plane| if (!beyond) {
                    outside_all &= ~(@as(u6, 1) << plane);
                };
                const composed = utils.matApply(utils.matMul(matrix, relative), corner(off_center, i));
                if (composed[0] >= -composed[3] and composed[0] <= composed[3] and composed[1] >= -composed[3] and composed[1] <= composed[3] and composed[2] >= 0 and composed[2] <= composed[3]) try std.testing.expect(hits.isSet(id));
            }
            if (outside_all == 0) try std.testing.expect(hits.isSet(id));
        }
        pass_counts[pass] = hits.count();
        try std.testing.expect(hits.count() > 0 and hits.count() < objects.len / 2);
        if (pass == 0) camera_hits = hits else offscreen_casters += hits.differenceWith(camera_hits).count();
    }
    try std.testing.expect(offscreen_casters > 0);
    try std.testing.expect(pass_counts[1] != pass_counts[2] and pass_counts[2] != pass_counts[3]);
}

test "scene visibility terrain bounds enclose every GPU generated strip vertex and full height range" {
    for ([_]f32{ 255.0 / 65535.0, 1, 65537 }) |max_height| {
        const local: bounds.Local = .{ .min = .{ -1, -1, 0 }, .max = .{ 1, 1, max_height } };
        const transform = Transform.init(&layout, affine());
        const box = bounds.Bounds.init(transform, local, .{});
        // Same procedural strip addressing as terrain_height_map/geometry.wgsl,
        // with both endpoints of the texture format's possible displacement.
        const side = 64;
        const count = (side * 2 + 4) * 2;
        for (0..(side * 2 + 4) * side) |index| {
            const a = index / count;
            const b = index % count;
            const c = b % (count / 2);
            const d = b / (count / 2);
            const x = @max(0, @min(64, @floor(65.5 - @abs((@as(f32, @floatFromInt(b)) - 130.5) / 2))));
            const y: f32 = @floatFromInt(@min(d + 1, (b + d + 1) % 2 + @intFromBool(c >= 130) + d) + a * 2);
            for ([_]f32{ 0, max_height }) |height| try contains(box, utils.matApply(transform.chunk_from_model.toMath(), .{ x / 32 - 1, y / 32 - 1, height, 1 }));
        }
    }
}
