//! The flat path remains the exact set oracle, including its rounding margin.
const std = @import("std");
const zm = @import("zmath");
const world = @import("world_math.zig");
const WorldLayout = @import("world_layout.zig").WorldLayout;
const bounds = @import("object_bounds.zig");
const Transform = @import("chunk_transform.zig").GPU_ChunkTransform;
const View = @import("chunk_visibility.zig").View;
const Camera = @import("camera.zig").Camera;
const Light = @import("light.zig").DirectionalLight;
const utils = @import("utils.zig");
const visibility = @import("scene_object_visibility.zig");

const Object = struct {
    id: usize,
    visibility_index: ?usize = null,
    visibility_bounds: ?bounds.Bounds,

    pub fn visibleInView(self: *const @This(), view: *const View, pass: bounds.Pass) bool {
        const box = self.visibility_bounds orelse return pass == .camera;
        return box.visible(view);
    }
};
const Tree = visibility.Index(Object);
const Bits = std.StaticBitSet(2048);

fn expectFlat(tree: *Tree, view: *const View, pass: bounds.Pass) !Bits {
    var expected = Bits.initEmpty();
    for (tree.queryFlat(view, pass)) |object| expected.set(object.id);
    var actual = Bits.initEmpty();
    for (tree.queryIndexed(view, pass)) |object| {
        try std.testing.expect(!actual.isSet(object.id));
        actual.set(object.id);
    }
    try std.testing.expectEqual(expected, actual);
    actual = Bits.initEmpty();
    for (tree.queryCells(view, pass)) |object| {
        try std.testing.expect(!actual.isSet(object.id));
        actual.set(object.id);
    }
    try std.testing.expectEqual(expected, actual);
    // Leave the production indexed counters available to pruning assertions.
    _ = tree.queryIndexed(view, pass);
    return actual;
}

fn transformed(layout: *const WorldLayout, position: world.Position, id: usize) bounds.Bounds {
    const local: bounds.Local = if (id % 19 == 0)
        // Deliberately reaches several cells away from its origin, including
        // beyond the small world's antipode. It still has exactly one leaf.
        .{ .min = .{ -320, -20, -5 }, .max = .{ 80, 30, 40 } }
    else if (id % 11 == 0)
        .{ .min = .{ -1, -1, 0 }, .max = .{ 1, 1, 255.0 / 65535.0 } }
    else
        .{ .min = .{ 2, -3, -1 }, .max = .{ 6, 1, 2 } };
    const matrix = world.fromSRT(position, zm.quatFromRollPitchYaw(@as(f32, @floatFromInt(id)) * 0.17, 0.3, -0.2), if (id % 2 == 0) 1.5 else -0.5);
    return bounds.Bounds.init(Transform.init(layout, matrix), local, .{ .animated = id % 7 == 0, .billboard = id % 13 == 0 });
}

test "sparse scene visibility equals flat for independent camera and cascades across world sizes and teleports" {
    for ([_]u32{ 8, 128, 4096 }) |width| {
        const layout = try WorldLayout.init(.{ .size_in_chunks = .{ width, 16, 8 } });
        const tree = try Tree.init(std.testing.allocator, &layout);
        defer tree.deinit();
        var objects: [1024]Object = undefined;
        const half_width = @as(f64, @floatFromInt(width)) * 16;
        for (&objects, 0..) |*object, id| {
            object.* = .{ .id = id, .visibility_bounds = transformed(&layout, .{
                @as(f64, @floatFromInt(id % 16)) * 32 - half_width + 1,
                1e9 + @as(f64, @floatFromInt(id / 16 % 16)) * 32 - 224,
                -1e9 + @as(f64, @floatFromInt(id / 256)) * 32 - 48,
            }, id) };
            try tree.addObject(object);
        }
        // A background in the same tree must survive every camera position,
        // including an entirely culled finite subtree, and never cast shadows.
        objects[objects.len - 1].visibility_bounds = null;
        tree.updateObject(&objects[objects.len - 1]);
        var offscreen_casters: usize = 0;
        for (0..8) |step| {
            var camera = Camera.init(&layout, 1.7);
            camera.updatePosition(.{
                -half_width + 12 + @as(f64, @floatFromInt(step)) * 31.75,
                1e9 - 80 + (if (step == 7) @as(f64, 1000000) else @as(f64, 0)),
                -1e9 + 12.35,
            });
            camera.updateView(utils.matMul(zm.rotationX(0.13), zm.rotationY(@as(f32, @floatFromInt(step)) * -0.17)));
            const camera_view = View.init(&layout, camera.chunk, camera.clip_from_world_chunked);
            const camera_hits = try expectFlat(tree, &camera_view, .camera);
            try std.testing.expect(camera_hits.isSet(objects.len - 1));
            var light = Light.init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
            for (&light.cascades) |*cascade| {
                light.applyCameraFrustum(cascade, &camera);
                const view = View.init(&layout, cascade.chunk, cascade.clip_from_chunk);
                const shadow_hits = try expectFlat(tree, &view, .shadow);
                try std.testing.expect(!shadow_hits.isSet(objects.len - 1));
                offscreen_casters += shadow_hits.differenceWith(camera_hits).count();
            }
        }
        try std.testing.expect(offscreen_casters > 0);
    }
}

test "sparse scene visibility preserves origin images for large offcenter boxes at both wrap cuts" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const tree = try Tree.init(std.testing.allocator, &layout);
    defer tree.deinit();
    var objects: [40]Object = undefined;
    const origin = layout.getChunkCoords(.{ 0, 1e9, -1e9 });
    for (&objects, 0..) |*object, id| {
        const x: f64 = if (id % 2 == 0) 120 else -120;
        const transform = Transform.init(&layout, world.translation(x, 1e9, -1e9));
        const local: bounds.Local = .{
            .min = .{ if (id % 2 == 0) 19.5 else -20.5, -0.5, -5.5 },
            .max = .{ if (id % 2 == 0) 20.5 else -19.5, 0.5, -4.5 },
        };
        object.* = .{ .id = id, .visibility_bounds = bounds.Bounds.init(transform, local, .{}) };
        try tree.addObject(object);
    }
    for ([_]f32{ -396, -140, 116, 140, 396 }) |x| {
        const view = View.init(&layout, origin, utils.matMul(zm.orthographicRh(4, 4, 1, 10), zm.translation(-x, 0, 0)));
        const hits = try expectFlat(tree, &view, .camera);
        if (x == 140 or x == -140) try std.testing.expectEqual(@as(usize, 20), hits.count());
        if (x == 396 or x == -396) try std.testing.expectEqual(@as(usize, 0), hits.count());
    }
    // Keep an origin fixed while an off-center bound changes size, crosses
    // cell boundaries, and moves to another within-cell ordering group.
    for (0..16) |step| {
        const offset: f32 = @as(f32, @floatFromInt(step)) * 31 - 240;
        for (&objects) |*object| {
            object.visibility_bounds.?.lo[0] = offset - 40;
            object.visibility_bounds.?.hi[0] = offset + 40;
            tree.updateObject(object);
        }
        const view = View.init(&layout, origin, utils.matMul(zm.orthographicRh(80, 80, 1, 10), zm.translation(-offset, 0, 0)));
        _ = try expectFlat(tree, &view, .camera);
        _ = try expectFlat(tree, &view, .shadow);
    }
}

test "sparse scene visibility lifecycle reallocation and repeated relocations allocate only on reservation" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 512, 256, 8 } });
    const tree = try Tree.init(std.testing.allocator, &layout);
    defer tree.deinit();
    var objects: [513]Object = undefined;
    for (&objects, 0..) |*object, id| {
        object.* = .{ .id = id, .visibility_bounds = transformed(&layout, .{
            @as(f64, @floatFromInt(id % 16)) * 17.75,
            @as(f64, @floatFromInt(id / 16)) * 8.5,
            0,
        }, id) };
        try tree.addObject(object);
        try tree.addObject(object);
        try std.testing.expectEqual(id + 1, tree.objects.items.len);
    }
    try tree.reserve(objects.len * 2);
    const nodes_capacity = tree.nodes.capacity;
    const registry = try std.testing.allocator.dupe(*Object, tree.objects.items);
    defer std.testing.allocator.free(registry);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    tree.allocator = failing.allocator();
    defer tree.allocator = std.testing.allocator;
    var camera = Camera.init(&layout, 1.5);
    for (0..12) |step| {
        for (&objects, 0..) |*object, id| {
            const handle = object.visibility_index;
            object.visibility_bounds = transformed(&layout, .{
                @as(f64, @floatFromInt((id * 79 + step * 53) % 1024)) * 32 - 16000,
                @as(f64, @floatFromInt(id % 23)) * 15 - 160 + (if (step % 2 == 0) @as(f64, 1e9) else @as(f64, 0)),
                @as(f64, @floatFromInt(id % 5)) * 16,
            }, id + step);
            tree.updateObject(object);
            try std.testing.expectEqual(handle, object.visibility_index);
        }
        try std.testing.expectEqualSlices(*Object, registry, tree.objects.items);
        camera.updatePosition(.{ @as(f64, @floatFromInt(step)) * 7, if (step % 2 == 0) 1e9 else 0, 24 });
        const view = View.init(&layout, camera.chunk, camera.clip_from_world_chunked);
        _ = try expectFlat(tree, &view, .camera);
        _ = try expectFlat(tree, &view, .shadow);
    }
    for (0..8) |cycle| {
        for (&objects, 0..) |*object, id| {
            if ((id + cycle) % 3 == 0) {
                tree.removeObject(object);
                tree.removeObject(object);
            }
        }
        for (tree.objects.items, 0..) |object, index| try std.testing.expectEqual(index, object.visibility_index.?);
        const view = View.init(&layout, camera.chunk, camera.clip_from_world_chunked);
        _ = try expectFlat(tree, &view, .camera);
        for (&objects) |*object| try tree.addObject(object);
        _ = try expectFlat(tree, &view, .camera);
    }
    for (&objects) |*object| tree.removeObject(object);
    try std.testing.expectEqual(@as(usize, 0), tree.objects.items.len);
    try std.testing.expectEqual(@as(usize, 0), tree.queryIndexed(&View.init(&layout, camera.chunk, camera.clip_from_world_chunked), .camera).len);
    for (&objects) |*object| try tree.addObject(object);
    try std.testing.expectEqual(nodes_capacity, tree.nodes.capacity);
    try std.testing.expect(!failing.has_induced_failure);
}

test "sparse scene visibility full signed chunk coordinates and exact plane tangencies match flat" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 128, 16, 8 } });
    const tree = try Tree.init(std.testing.allocator, &layout);
    defer tree.deinit();
    const low = std.math.minInt(i32);
    const high = std.math.maxInt(i32);
    const coords = [_]world.ChunkCoords{
        .{ low, low, low }, .{ high, high, high }, .{ -16777219, 16777219, -16777219 },
        .{ 0, 0, 0 },       .{ 127, -1, 1 },       .{ -513, 0, 0 },
    };
    var objects: [coords.len * 8]Object = undefined;
    for (&objects, 0..) |*object, id| {
        object.* = .{ .id = id, .visibility_bounds = .{
            .chunk = coords[id / 8],
            .lo = .{ if (id % 2 == 0) -1 else 1, if (id % 4 < 2) -1 else 1, if (id % 8 < 4) -1 else 1, 0 },
            .hi = .{ if (id % 2 == 0) -1 else 1, if (id % 4 < 2) -1 else 1, if (id % 8 < 4) -1 else 1, 0 },
        } };
        try tree.addObject(object);
    }
    for (coords) |origin| {
        const view = View.init(&layout, origin, zm.identity());
        _ = try expectFlat(tree, &view, .camera);
        _ = try expectFlat(tree, &view, .shadow);
    }
}

test "sparse scene visibility prunes distant occupied cells without a camera rebuild" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 128, 16, 8 } });
    const tree = try Tree.init(std.testing.allocator, &layout);
    defer tree.deinit();
    var objects: [1024]Object = undefined;
    for (&objects, 0..) |*object, id| {
        object.* = .{ .id = id, .visibility_bounds = .{
            .chunk = .{ 3, @intCast(id * 4), 0 },
            .lo = .{ 0, 0, 0, 0 },
            .hi = .{ 0.5, 0.5, 0.5, 0 },
        } };
        try tree.addObject(object);
    }
    const root = tree.root;
    const node_count = tree.nodes.items.len;
    for ([_]i32{ 0, 1024, 2048, 4092, 1000000000 }) |y| {
        const view = View.init(&layout, .{ 3, y, 0 }, zm.identity());
        const hits = try expectFlat(tree, &view, .camera);
        try std.testing.expectEqual(@as(usize, if (y < 4096) 1 else 0), hits.count());
        try std.testing.expect(tree.last_stats.candidates <= 2);
        try std.testing.expect(tree.last_stats.node_tests < 32);
        try std.testing.expectEqual(root, tree.root);
        try std.testing.expectEqual(node_count, tree.nodes.items.len);
    }
}
