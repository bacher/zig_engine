//! Opt in: zig build bench-object-visibility -Doptimize=ReleaseFast
//! CPU only, synthetic fixtures, both application topologies. Cached bounds,
//! pass matrices and storage reservation are prepared before timed queries.
const std = @import("std");
const builtin = @import("builtin");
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
const flat = @import("flat_object_visibility.zig");

const Object = struct {
    id: usize,
    position: world.Position,
    visibility_index: ?usize = null,
    visibility_bounds: ?bounds.Bounds,

    pub fn visibleInView(self: *const @This(), view: *const View, _: bounds.Pass) bool {
        return self.visibility_bounds.?.visible(view);
    }
};
const Tree = visibility.Index(Object);
const Flat = flat.Registry(Object);
const Shape = enum { sparse, dense, one_cell };
const Query = enum { flat, indexed, selected, cells };
const query_count = std.enums.values(Query).len;
const Motion = enum { within_cell, crossing_cells, teleport };
const samples = 9;
const view_count = 8;
const Views = [view_count][4]View;

fn elapsed(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
}

fn median(values: *[samples]u64, operations: usize) f64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(values[samples / 2])) / @as(f64, @floatFromInt(operations));
}

fn position(id: usize, count: usize, shape: Shape) world.Position {
    return switch (shape) {
        .sparse => .{
            @as(f64, @floatFromInt(id % 128)) * 96 - 6144.25,
            @as(f64, @floatFromInt(id / 128 % 128)) * 96 - 6144.25,
            @as(f64, @floatFromInt(id / 16384)) * 64 + 0.25,
        },
        .dense => blk: {
            const side: usize = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(count)))));
            break :blk .{
                @as(f64, @floatFromInt(id % side)) * 0.5 - @as(f64, @floatFromInt(side)) * 0.25 + 0.125,
                @as(f64, @floatFromInt(id / side)) * 0.5 + 0.125,
                @as(f64, @floatFromInt(id % 7)) * 0.125 + 0.125,
            };
        },
        // Intentionally permute registration order inside one cell. This
        // exposes the limit of the fixed eight within-cell spatial groups.
        .one_cell => .{
            @as(f64, @floatFromInt(id *% 73 % 127)) * 0.25 + 0.125,
            @as(f64, @floatFromInt(id *% 317 % 113)) * 0.25 + 0.125,
            @as(f64, @floatFromInt(id *% 11 % 17)) * 0.125 + 0.125,
        },
    };
}

fn makeBounds(layout: *const WorldLayout, p: world.Position) bounds.Bounds {
    return bounds.Bounds.init(Transform.init(layout, world.fromSRT(p, zm.quatFromRollPitchYaw(0.1, -0.2, 0.3), 1)), .{
        .min = .{ -0.2, -0.2, -0.2 },
        .max = .{ 0.2, 0.2, 0.2 },
    }, .{});
}

fn makeViews(layout: *const WorldLayout, shape: Shape, teleport: bool) Views {
    var views: Views = undefined;
    for (&views, 0..) |*set, frame| {
        var camera = Camera.init(layout, 1.7);
        camera.updatePosition(if (teleport) .{ 1e9, -1e9, 1e9 } else if (shape == .one_cell)
            .{ 12 + @as(f64, @floatFromInt(frame)) * 0.125, 12, 1 }
        else
            .{ @as(f64, @floatFromInt(frame)) * 0.125, -12, 4 });
        camera.updateView(utils.matMul(zm.rotationZ(@as(f32, @floatFromInt(frame)) * 0.013), zm.rotationY(-0.03)));
        set[0] = View.init(layout, camera.chunk, camera.clip_from_world_chunked);
        var light = Light.init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
        for (&light.cascades, set[1..]) |*cascade, *view| {
            light.applyCameraFrustum(cascade, &camera);
            view.* = cascade.casterView(layout);
        }
    }
    return views;
}

fn query(tree: *Tree, view: *const View, pass: bounds.Pass, mode: Query) []const *Object {
    return switch (mode) {
        .flat => tree.queryFlat(view, pass),
        .indexed => tree.queryIndexed(view, pass),
        .selected => tree.query(view, pass),
        .cells => tree.queryCells(view, pass),
    };
}

fn checkQueries(allocator: std.mem.Allocator, tree: *Tree, views: *const Views) !void {
    var expected = try std.DynamicBitSetUnmanaged.initEmpty(allocator, tree.objects.items.len);
    defer expected.deinit(allocator);
    var actual = try std.DynamicBitSetUnmanaged.initEmpty(allocator, tree.objects.items.len);
    defer actual.deinit(allocator);
    for (views) |*set| for (set, 0..) |*view, pass_index| {
        const pass: bounds.Pass = if (pass_index == 0) .camera else .shadow;
        expected.unsetAll();
        for (tree.queryFlat(view, pass)) |object| {
            if (expected.isSet(object.id)) return error.DuplicateObject;
            expected.set(object.id);
        }
        for ([_]Query{ .indexed, .selected, .cells }) |mode| {
            actual.unsetAll();
            for (query(tree, view, pass, mode)) |object| {
                if (actual.isSet(object.id)) return error.DuplicateObject;
                actual.set(object.id);
            }
            if (!expected.eql(actual)) return error.VisibilityMismatch;
        }
    };
}

fn measureQueries(io: std.Io, tree: *Tree, views: *const Views, mode: Query, frames: usize) u64 {
    var checksum: usize = 0;
    const started = std.Io.Clock.awake.now(io);
    for (0..frames) |frame| {
        const set = &views[frame % view_count];
        std.mem.doNotOptimizeAway(tree);
        std.mem.doNotOptimizeAway(set);
        for (set, 0..) |*view, pass_index| {
            const hits = query(tree, view, if (pass_index == 0) .camera else .shadow, mode);
            checksum +%= hits.len;
            if (hits.len != 0) checksum +%= hits[0].id +% hits[hits.len - 1].id;
        }
    }
    std.mem.doNotOptimizeAway(checksum);
    return elapsed(io, started);
}

fn benchQueries(init: std.process.Init, tree: *Tree, shape: Shape, teleport: bool) !void {
    const views = makeViews(tree.layout, shape, teleport);
    try checkQueries(init.gpa, tree, &views);
    const frames = @max(16, @min(20000, 1000000 / tree.objects.items.len));
    var timings: [query_count][samples]u64 = undefined;
    for (0..samples + 1) |sample| {
        // Rotate the order and discard a full warm-up sample for all paths.
        for (0..query_count) |offset| {
            const mode: Query = @fromBackingInt(@intCast((sample + offset) % query_count));
            const ns = measureQueries(init.io, tree, &views, mode, frames);
            if (sample != 0) timings[@backingInt(mode)][sample - 1] = ns;
        }
    }
    for (std.enums.values(Query)) |mode| {
        var candidates: usize = 0;
        var exact: usize = 0;
        var nodes: usize = 0;
        var hits: usize = 0;
        for (&views) |*set| for (set, 0..) |*view, pass_index| {
            hits += query(tree, view, if (pass_index == 0) .camera else .shadow, mode).len;
            candidates += tree.last_stats.candidates;
            exact += tree.last_stats.exact_tests;
            nodes += tree.last_stats.node_tests;
        };
        std.debug.print("query wrap={any} objects={d} shape={s} scenario={s} path={s} ns_per_4_passes={d:.1} candidates_per_4={d:.1} exact_tests_per_4={d:.1} node_tests_per_4={d:.1} hits_per_4={d:.1} frames_per_sample={d}\n", .{
            WorldLayout.wrap_x,                               tree.objects.items.len,                      @tagName(shape),                             if (teleport) "camera_teleport" else "camera_pan", @tagName(mode), median(&timings[@backingInt(mode)], frames),
            @as(f64, @floatFromInt(candidates)) / view_count, @as(f64, @floatFromInt(exact)) / view_count, @as(f64, @floatFromInt(nodes)) / view_count, @as(f64, @floatFromInt(hits)) / view_count,        frames,
        });
    }
}

fn updateObjects(layout: *const WorldLayout, objects: []Object, tree: ?*Tree, motion: Motion, iteration: usize) void {
    const sign: f64 = if (iteration % 2 == 0) 1 else -1;
    const delta: world.Position = switch (motion) {
        .within_cell => .{ 0.0625 * sign, 0.0625 * sign, 0 },
        .crossing_cells => .{ 32 * sign, -32 * sign, 32 * sign },
        .teleport => .{ 12345.125 * sign, 1e9 * sign, -1e9 * sign },
    };
    for (objects) |*object| {
        object.visibility_bounds = makeBounds(layout, object.position + delta);
        if (tree) |index| index.updateObject(object);
    }
    std.mem.doNotOptimizeAway(objects.ptr);
}

fn benchMutation(init: std.process.Init, tree: *Tree, objects: []Object, flat_objects: []Object, shape: Shape) !void {
    const loops = @max(1, 20000 / objects.len);
    for (std.enums.values(Motion)) |motion| {
        var timings: [2][samples]u64 = undefined;
        for (0..samples + 1) |sample| for (0..2) |offset| {
            const indexed = (sample + offset) % 2 != 0;
            const start = std.Io.Clock.awake.now(init.io);
            for (0..loops) |iteration| updateObjects(tree.layout, if (indexed) objects else flat_objects, if (indexed) tree else null, motion, iteration + sample * loops);
            const ns = elapsed(init.io, start);
            if (sample != 0) timings[@intFromBool(indexed)][sample - 1] = ns;
        };
        std.debug.print("update wrap={any} objects={d} shape={s} motion={s} flat_ns_per_object={d:.1} indexed_ns_per_object={d:.1} includes_cached_bounds=true allocations=0\n", .{
            WorldLayout.wrap_x, objects.len, @tagName(shape), @tagName(motion), median(&timings[0], loops * objects.len), median(&timings[1], loops * objects.len),
        });
    }
    const reference = try Flat.init(init.gpa);
    defer reference.deinit();
    try reference.reserve(flat_objects.len);
    for (flat_objects) |*object| try reference.addObject(object);
    var timings: [2][samples]u64 = undefined;
    for (0..samples + 1) |sample| for (0..2) |offset| {
        const indexed = (sample + offset) % 2 != 0;
        const start = std.Io.Clock.awake.now(init.io);
        for (0..loops) |_| {
            if (indexed) {
                for (objects) |*object| tree.removeObject(object);
                for (objects) |*object| try tree.addObject(object);
            } else {
                for (flat_objects) |*object| reference.removeObject(object);
                for (flat_objects) |*object| try reference.addObject(object);
            }
        }
        const ns = elapsed(init.io, start);
        if (sample != 0) timings[@intFromBool(indexed)][sample - 1] = ns;
    };
    std.debug.print("lifecycle wrap={any} objects={d} shape={s} flat_remove_add_ns_per_object={d:.1} indexed_remove_add_ns_per_object={d:.1} reserved=true\n", .{
        WorldLayout.wrap_x, objects.len, @tagName(shape), median(&timings[0], loops * objects.len), median(&timings[1], loops * objects.len),
    });
}

pub fn main(init: std.process.Init) !void {
    if (builtin.mode != .fast) return error.UseReleaseFast;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4096, 4096, 8 } });
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--shadows")) return benchCasters(init, &layout);
    std.debug.print("object_visibility_benchmark synthetic=true mode={s} arch={s} wrap={any} samples={d} small_scene_threshold={d} node_bytes={d} max_key_bits=131 cpu_queries_only=true\n", .{
        @tagName(builtin.mode), @tagName(builtin.cpu.arch), WorldLayout.wrap_x, samples, Tree.flat_threshold, Tree.node_size,
    });
    const cases = .{
        .{ 1, Shape.dense },
        .{ 5, Shape.dense },
        .{ 5, Shape.one_cell },
        .{ 16, Shape.one_cell },
        .{ 32, Shape.one_cell },
        .{ 64, Shape.one_cell },
        .{ 338, Shape.dense },
        .{ 338, Shape.one_cell },
        .{ 16384, Shape.sparse },
        .{ 65536, Shape.sparse },
        .{ 16384, Shape.dense },
        .{ 65536, Shape.dense },
        .{ 16384, Shape.one_cell },
    };
    inline for (cases) |case| {
        const count = case[0];
        const shape = case[1];
        const tree = try Tree.init(init.gpa, &layout);
        defer tree.deinit();
        const objects = try init.gpa.alloc(Object, count);
        defer init.gpa.free(objects);
        const flat_objects = try init.gpa.alloc(Object, count);
        defer init.gpa.free(flat_objects);
        try tree.reserve(count);
        for (objects, flat_objects, 0..) |*object, *flat_object, id| {
            const p = position(id, count, shape);
            object.* = .{ .id = id, .position = p, .visibility_bounds = makeBounds(&layout, p) };
            flat_object.* = object.*;
            try tree.addObject(object);
        }
        std.debug.print("storage wrap={any} objects={d} shape={s} index_capacity_bytes={d} flat_equivalent_capacity_bytes={d} live_nodes={d} max_nodes={d}\n", .{
            WorldLayout.wrap_x, count, @tagName(shape), tree.allocatedBytes(), (tree.objects.capacity + tree.hits.capacity) * @sizeOf(*Object), tree.nodes.items.len, count * 2 - 1,
        });
        try benchQueries(init, tree, shape, false);
        try benchQueries(init, tree, shape, true);
        try benchMutation(init, tree, objects, flat_objects, shape);
    }
}

// Compare full-map and slice-rectangle queries on the same fitted cascades.
const CasterMode = enum { full, rect };
const ChunkIndex = @import("chunk_visibility.zig").Index(world.ChunkCoords);
const Counts = struct { chunks: usize = 0, objects: usize = 0 };

fn measureCasters(tree: *Tree, index: *ChunkIndex, poses: []const Light, mode: CasterMode) Counts {
    var total: Counts = .{};
    for (poses) |*light| for (&light.cascades) |*cascade| {
        const view = switch (mode) {
            .full => View.init(tree.layout, cascade.chunk, cascade.clip_from_chunk),
            .rect => cascade.casterView(tree.layout),
        };
        total.objects += tree.query(&view, .shadow).len;
        total.chunks += index.query(&view).len;
    };
    return total;
}

fn benchCasters(init: std.process.Init, layout: *const WorldLayout) !void {
    const tree = try Tree.init(init.gpa, layout);
    defer tree.deinit();
    const objects = try init.gpa.alloc(Object, 128 * 128);
    defer init.gpa.free(objects);
    try tree.reserve(objects.len);
    for (objects, 0..) |*object, id| {
        const p: world.Position = .{ @as(f64, @floatFromInt(id % 128)) * 4 - 256, @as(f64, @floatFromInt(id / 128)) * 4 - 256, 1 + @as(f64, @floatFromInt(id % 5)) };
        object.* = .{ .id = id, .position = p, .visibility_bounds = makeBounds(layout, p) };
        try tree.addObject(object);
    }
    var index: ChunkIndex = .{};
    defer index.deinit(init.gpa);
    try index.begin(init.gpa, layout, 32 * 32);
    for (0..32 * 32) |i| {
        const coord = layout.origin_chunk + world.ChunkCoords{ @as(i32, @intCast(i % 32)) - 16, @as(i32, @intCast(i / 32)) - 16, -1 };
        index.add(coord, coord);
    }
    index.finish();

    var poses: [24]Light = undefined;
    for (&poses, 0..) |*pose, i| {
        var camera = Camera.init(layout, 16.0 / 9.0);
        camera.updatePosition(.{ 0.25, -4.5, 8 });
        camera.updateView(utils.matMul(zm.rotationX(0.22), zm.rotationY(@as(f32, @floatFromInt(i)) * std.math.pi / 12)));
        pose.* = Light.init(.{ .direction = .{ 0.2, 0.3, -1, 0 }, .color = @splat(1), .intensity = 1 });
        for (&pose.cascades) |*cascade| pose.applyCameraFrustum(cascade, &camera);
    }
    const modes = std.enums.values(CasterMode);
    var timings: [modes.len][samples]u64 = undefined;
    var counts: [modes.len]Counts = undefined;
    for (0..samples + 1) |sample| for (0..modes.len) |offset| {
        const i = (sample + offset) % modes.len;
        const start = std.Io.Clock.awake.now(init.io);
        counts[i] = measureCasters(tree, &index, &poses, modes[i]);
        const ns = elapsed(init.io, start);
        if (sample != 0) timings[i][sample - 1] = ns;
    };
    for (modes, counts, &timings) |mode, count, *times| {
        // One exposed 32x32 top surface per terrain chunk, one cube per object.
        const triangles = count.chunks * 2048 + count.objects * 12;
        std.debug.print("shadow synthetic wrap={any} mode={s} frames={d} total_chunks={d} total_objects={d} estimated_triangles={d} query_us_per_frame={d:.2}\n", .{
            WorldLayout.wrap_x, @tagName(mode), poses.len, count.chunks, count.objects, triangles, median(times, poses.len) / 1000,
        });
    }
}
