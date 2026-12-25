const layout = @import("test_world.zig").layout;
const std = @import("std");
const zmath = @import("zmath");
const GameObjectGroup = @import("game_object_group.zig").GameObjectGroup;
const GameObject = @import("game_object.zig").GameObject;
const Scene = @import("scene.zig").Scene;
const VisibilityIndex = @import("scene_object_visibility.zig").Index;
const PrimitiveModel = @import("model.zig").PrimitiveModel;
const GPU_ChunkTransform = @import("chunk_transform.zig").GPU_ChunkTransform;
const world_math = @import("world_math.zig");

fn expectPosition(expected: world_math.Position, matrix: world_math.Mat) !void {
    inline for (0..3) |i| try std.testing.expectApproxEqAbs(expected[i], matrix[3][i], 0.000001);
}

test "nested groups inherit f64 translation rotation and scale without changing local positions" {
    const root = try GameObjectGroup.init(std.testing.allocator);
    defer root.deinit_recursively();
    root.setPosition(.{ 1e9, -1e9, 1e9 });
    root.setRotation(zmath.quatFromNormAxisAngle(.{ 0, 0, 1, 0 }, std.math.pi / 2.0));
    root.setScale(2);
    const child = try root.addGroup();
    try std.testing.expectEqual(root, child.parent.?);
    try expectPosition(.{ 1e9, -1e9, 1e9 }, child.aggregated_matrix);
    child.setPosition(.{ 0.125, 0.25, 0.5 });
    const grandchild = try child.addGroup();
    grandchild.setPosition(.{ 0.25, -0.125, 0.5 });
    try expectPosition(.{ 1e9 - 0.25, -1e9 + 0.75, 1e9 + 2 }, grandchild.aggregated_matrix);
    child.setScale(0.5);
    try expectPosition(.{ 1e9 - 0.375, -1e9 + 0.5, 1e9 + 1.5 }, grandchild.aggregated_matrix);
    root.setPosition(.{ 1e9 + 0.03125, -1e9, 1e9 });
    try expectPosition(.{ 1e9 - 0.34375, -1e9 + 0.5, 1e9 + 1.5 }, grandchild.aggregated_matrix);
    try std.testing.expectEqual(world_math.Position{ 0.125, 0.25, 0.5 }, child.position);
    try std.testing.expectEqual(world_math.Position{ 0.25, -0.125, 0.5 }, grandchild.position);
}

test "objects supplied a parent receive updates and retain sub-f32-world offsets on upload" {
    const allocator = std.testing.allocator;
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scene = &fixture.scene;
    const root = try scene.addGroup();
    const child = try root.addGroup();
    root.setPosition(.{ 1e9, -1e9, 1e9 });
    child.setPosition(.{ 0.125, 0.25, 0.5 });
    var model: PrimitiveModel = undefined;
    model.model_descriptor.geometry_bounds = .unit_geometry_bounds;
    const object = try GameObject.init(allocator, .{
        .scene = scene,
        .position = .{ 0.015625, 0.03125, 0.0625 },
        .model = .{ .primitive_colorized = &model },
        .parent = child,
        .instance_index = 0,
    });
    defer object.deinit(undefined);
    try std.testing.expectEqual(1, child.children.items.len);
    try child.addObject(object); // Reattaching must not duplicate notifications.
    try std.testing.expectEqual(1, child.children.items.len);
    scene.instance_buffer.outdated_indices.unset(0);
    root.setPosition(.{ 1e9 + 0.5, -1e9, 1e9 });
    try std.testing.expect(scene.instance_buffer.outdated_indices.isSet(0));
    try expectPosition(.{ 1e9 + 0.640625, -1e9 + 0.28125, 1e9 + 0.5625 }, object.aggregated_matrix);
    const upload = GPU_ChunkTransform.init(&layout, object.getModelMatrix());
    const relative = upload.relativeTo(&layout, layout.getChunkCoords(.{ 1e9, -1e9, 1e9 }));
    inline for (0..3) |i| try std.testing.expectApproxEqAbs((@as([3]f32, .{ 0.640625, 0.28125, 0.5625 }))[i], relative[3][i], 0.000001);
    try std.testing.expectEqual(world_math.Position{ 0.015625, 0.03125, 0.0625 }, object.position);

    object.setParent(root);
    try std.testing.expectEqual(0, child.children.items.len);
    child.setPosition(.{ 500, 500, 500 });
    try expectPosition(.{ 1e9 + 0.515625, -1e9 + 0.03125, 1e9 + 0.0625 }, object.aggregated_matrix);
    object.setParent(null);
    root.setPosition(.{ 0, 0, 0 });
    try expectPosition(object.position, object.aggregated_matrix);
}

test "reparented groups follow only their current parent and preserve local transforms" {
    const first = try GameObjectGroup.init(std.testing.allocator);
    defer first.deinit_recursively();
    const second = try GameObjectGroup.init(std.testing.allocator);
    defer second.deinit_recursively();
    const child = try first.addGroup();
    child.setPosition(.{ 0.125, 0, 0 });
    second.setPosition(.{ 1e9, 0, 0 });
    child.setParent(second);
    try std.testing.expectEqual(0, first.children.items.len);
    try std.testing.expectEqual(1, second.children.items.len);
    first.setPosition(.{ -1e9, 0, 0 });
    try expectPosition(.{ 1e9 + 0.125, 0, 0 }, child.aggregated_matrix);
    second.setPosition(.{ 1e9 + 0.25, 0, 0 });
    try expectPosition(.{ 1e9 + 0.375, 0, 0 }, child.aggregated_matrix);
    child.setParent(null);
    try expectPosition(.{ 0.125, 0, 0 }, child.aggregated_matrix);
    try std.testing.expectEqual(0, second.children.items.len);
}

test "object destruction borrows a terrain model shared by other objects" {
    const allocator = std.testing.allocator;
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scene = &fixture.scene;
    const group = try scene.addGroup();
    var terrain: @import("model.zig").TerrainHeightMapModel = undefined;
    terrain.max_height = 1;
    const first = try GameObject.init(allocator, .{
        .scene = scene,
        .model = .{ .terrain_height_map_model = &terrain },
        .position = .{ 0, 0, 0 },
        .parent = group,
        .instance_index = null,
        .skip_space_tree = true,
    });
    const second = try GameObject.init(allocator, .{
        .scene = scene,
        .model = .{ .terrain_height_map_model = &terrain },
        .position = .{ 1, 0, 0 },
        .parent = group,
        .instance_index = null,
        .skip_space_tree = true,
    });
    defer second.deinit(undefined);
    first.deinit(undefined);
    try std.testing.expectEqual(@as(usize, 1), group.children.items.len);
    try std.testing.expect(second.model.terrain_height_map_model == &terrain);
    second.setPosition(.{ 2, 0, 0 });
}

/// Real object/group APIs with CPU instance storage; these tests never grow or
/// access GPU resources. Headless tests exercise growth and animated instances.
const SceneFixture = struct {
    engine: @import("engine.zig").Engine,
    scene: Scene,
    model: PrimitiveModel = undefined,
    camera: @import("camera.zig").Camera,

    fn init(self: *SceneFixture) !void {
        try self.initCapacity(8);
    }

    fn initCapacity(self: *SceneFixture, capacity: u32) !void {
        const allocator = std.testing.allocator;
        self.engine = undefined;
        self.engine.allocator = allocator;
        self.engine.gctx = undefined;
        self.engine.models_hash = .init(allocator);
        self.engine.active_scene = &self.scene;
        self.model.model_descriptor.geometry_bounds = .unit_geometry_bounds;
        self.camera = .init(&layout, 1.5);
        self.engine.temp_buffers = .{
            .visible_objects_lists = .empty,
            .visible_objects_lists_chunks = .empty,
            .regular_objects = .empty,
            .skinned_objects = .empty,
            .wireframe_objects = .empty,
            .rest_objects = .empty,
        };
        const tree = try VisibilityIndex(GameObject).init(allocator, &layout);
        errdefer tree.deinit();
        const buffer = try allocator.alloc(GPU_ChunkTransform, capacity);
        errdefer allocator.free(buffer);
        @memset(buffer, std.mem.zeroes(GPU_ChunkTransform));
        var dirty = try std.DynamicBitSetUnmanaged.initEmpty(allocator, capacity);
        errdefer dirty.deinit(allocator);
        const free = try std.ArrayList(u32).initCapacity(allocator, capacity);
        self.scene = undefined;
        self.scene.layout = &layout;
        self.scene.camera = &self.camera;
        self.scene.directional_light = .init(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
        self.scene.engine = &self.engine;
        self.scene.allocator = allocator;
        self.scene.is_drawing = false;
        self.scene.skybox_object = null;
        self.scene.groups = .empty;
        self.scene.game_objects = .empty;
        self.scene.space_tree = tree;
        self.scene.instance_buffer = .{
            .buffer = buffer,
            .max_capacity = capacity,
            .free_indices = free,
            .outdated_indices = dirty,
            .handle = undefined,
            .gpu_buffer = undefined,
        };
    }

    fn add(self: *SceneFixture, parent: ?*GameObjectGroup) !*GameObject {
        const object = try self.scene.addPrimitiveObject(.{ .model = &self.model, .position = .{ 1, 2, 3 } });
        object.setParent(parent);
        return object;
    }

    fn deinit(self: *SceneFixture) void {
        const allocator = std.testing.allocator;
        if (self.scene.skybox_object) |object| object.deinit(undefined);
        for (self.scene.game_objects.items) |object| object.deinit(undefined);
        self.scene.game_objects.deinit(allocator);
        while (self.scene.groups.pop()) |group| group.deinit();
        self.scene.groups.deinit(allocator);
        self.scene.space_tree.deinit();
        self.scene.instance_buffer.outdated_indices.deinit(allocator);
        self.scene.instance_buffer.free_indices.deinit(allocator);
        allocator.free(self.scene.instance_buffer.buffer);
        self.engine.models_hash.deinit();
        inline for (.{ "visible_objects_lists", "visible_objects_lists_chunks", "regular_objects", "skinned_objects", "wireframe_objects", "rest_objects" }) |name| {
            @field(self.engine.temp_buffers, name).deinit(allocator);
        }
    }
};

fn passContains(fixture: *const SceneFixture, pass: usize, object: *const GameObject) bool {
    const buffers = &fixture.engine.temp_buffers;
    var start: usize = 0;
    for (buffers.visible_objects_lists_chunks.items[0..pass]) |count| start += count;
    const entries = buffers.visible_objects_lists.items[start .. start + buffers.visible_objects_lists_chunks.items[pass]];
    return std.mem.indexOfScalar(*GameObject, entries, @constCast(object)) != null;
}

test "scene visibility CPU collection preserves upload dirtiness across repeated collections" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const object = try fixture.add(null);
    object.setPosition(.{ 0, 4, 0 });
    for (0..2) |_| {
        const changed = fixture.engine.collectSceneObjects();
        try std.testing.expect(passContains(&fixture, 3, object));
        try std.testing.expect(changed.first == 0 and changed.end == 1);
        try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(0));
        try std.testing.expect(!object.render_transform_collected);
        try std.testing.expectEqualDeep(object.getRenderTransform(&fixture.camera), fixture.scene.instance_buffer.buffer[0]);
    }
    object.setPosition(.{ 0.125, 4.25, 0.5 });
    const changed = fixture.engine.collectSceneObjects();
    try std.testing.expect(changed.first == 0 and changed.end == 1);
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(0));
    try std.testing.expectEqualDeep(object.getRenderTransform(&fixture.camera), fixture.scene.instance_buffer.buffer[0]);
}

test "scene visibility terrain height accepts uint color and stencil views while rejecting depth aspects" {
    const Terrain = @import("model.zig").TerrainHeightMapModel;
    const wgpu = @import("zgpu").wgpu;
    for ([_]wgpu.TextureFormat{ .r8_uint, .rg8_uint, .rgba8_uint, .stencil8 }) |format| {
        try std.testing.expectEqual(@as(f32, 255.0 / 65535.0), try Terrain.maxHeightForView(.{ .format = format }));
    }
    for ([_]wgpu.TextureFormat{ .stencil8, .depth24_plus_stencil8, .depth32_float_stencil8 }) |format| {
        try std.testing.expectEqual(@as(f32, 255.0 / 65535.0), try Terrain.maxHeightForView(.{ .format = format, .aspect = .stencil_only }));
        try std.testing.expectError(error.InvalidTerrainHeightFormat, Terrain.maxHeightForView(.{ .format = format, .aspect = .depth_only }));
    }
    for ([_]wgpu.TextureFormat{ .depth16_unorm, .depth24_plus, .depth24_plus_stencil8, .depth32_float, .depth32_float_stencil8, .rgba8_unorm, .r32_sint }) |format| {
        try std.testing.expectError(error.InvalidTerrainHeightFormat, Terrain.maxHeightForView(.{ .format = format }));
    }
    try std.testing.expectError(error.InvalidTerrainHeightFormat, Terrain.maxHeightForView(.{ .format = .r16_uint, .aspect = .stencil_only }));
    try std.testing.expectEqual(@as(f32, 1), try Terrain.maxHeightForView(.{ .format = .r16_uint }));
    try std.testing.expectEqual(@as(f32, 65537), try Terrain.maxHeightForView(.{ .format = .r32_uint }));
}

test "scene visibility hierarchy changes refresh cached bounds without allocation or registry churn" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const root = try fixture.scene.addGroup();
    const child = try root.addGroup();
    root.setPosition(.{ 1e9, -1e9, 1e9 });
    child.setPosition(.{ 0, 10, 0 });
    fixture.camera.updatePosition(root.position);
    const visible = try fixture.add(child);
    visible.setPosition(.{ 0, 10, 0 });
    const late = try fixture.add(root);
    late.setPosition(.{ 0, 1000000, 1000000 });
    _ = fixture.engine.collectSceneObjects();
    try std.testing.expect(passContains(&fixture, 3, visible));
    try std.testing.expectEqual(@as(usize, 8), fixture.engine.frame_stats.object_visibility.candidates);
    try std.testing.expectEqual(@as(usize, 8), fixture.engine.frame_stats.object_visibility.exact_tests);
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(visible.instance_index.?));
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(late.instance_index.?));

    const registration = visible.visibility_index;
    const registry = try std.testing.allocator.dupe(*GameObject, fixture.scene.space_tree.objects.items);
    defer std.testing.allocator.free(registry);
    const old_bounds = visible.visibility_bounds.?;
    const old_late_transform = fixture.scene.instance_buffer.buffer[late.instance_index.?];
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    fixture.scene.space_tree.allocator = failing.allocator();
    defer fixture.scene.space_tree.allocator = std.testing.allocator;
    root.setScale(1.25);
    child.setRotation(zmath.quatFromNormAxisAngle(.{ 0, 0, 1, 0 }, 0.1));
    visible.setScale(-0.5);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(registration, visible.visibility_index);
    try std.testing.expectEqualSlices(*GameObject, registry, fixture.scene.space_tree.objects.items);
    try std.testing.expect(!std.meta.eql(old_bounds, visible.visibility_bounds.?));
    _ = fixture.engine.collectSceneObjects();
    try std.testing.expectEqual(@as(usize, 8), fixture.engine.frame_stats.object_visibility.candidates);
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(visible.instance_index.?));
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(late.instance_index.?));
    try std.testing.expectEqualDeep(old_late_transform, fixture.scene.instance_buffer.buffer[late.instance_index.?]);

    // A culled dirty instance receives its latest aggregate transform when a
    // parent change moves it into view, even after several missed frames.
    late.setParent(child);
    late.setPosition(.{ 0, 12, 0 });
    const changed = fixture.engine.collectSceneObjects();
    try std.testing.expect(passContains(&fixture, 3, late));
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(late.instance_index.?));
    try std.testing.expect(changed.first <= late.instance_index.? and changed.end > late.instance_index.?);
    try std.testing.expectEqualDeep(late.getRenderTransform(&fixture.camera), fixture.scene.instance_buffer.buffer[late.instance_index.?]);
}

test "scene visibility shadow-only dirty objects update before their cascade pass" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const object = try fixture.add(null);
    const light = &fixture.scene.directional_light.?;
    for (&light.cascades) |*cascade| light.applyCameraFrustum(cascade, &fixture.camera);
    const View = @import("chunk_visibility.zig").View;
    const camera_view = View.init(&layout, fixture.camera.chunk, fixture.camera.clip_from_world_chunked);
    var found = false;
    search: for (1..9) |height| {
        for (0..9) |x| {
            object.setPosition(.{ (@as(f64, @floatFromInt(x)) - 4) * 20, 20, @as(f64, @floatFromInt(height)) * 20 });
            if (object.visibleInView(&camera_view, .camera)) continue;
            for (light.cascades) |cascade| {
                const view = cascade.casterView(&layout);
                if (object.visibleInView(&view, .shadow)) {
                    found = true;
                    break :search;
                }
            }
        }
    }
    try std.testing.expect(found);
    const changed = fixture.engine.collectSceneObjects();
    try std.testing.expect(!passContains(&fixture, 3, object));
    try std.testing.expect(passContains(&fixture, 0, object) or passContains(&fixture, 1, object) or passContains(&fixture, 2, object));
    try std.testing.expectEqual(@as(u32, 0), changed.first);
    try std.testing.expectEqual(@as(u32, 1), changed.end);
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(0));
    try std.testing.expectEqualDeep(object.getRenderTransform(&fixture.camera), fixture.scene.instance_buffer.buffer[0]);
}

test "scene visibility billboards refresh for candidates and skinned objects retain their envelope while stopped" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var model: @import("model.zig").Model = undefined;
    model.model_descriptor.geometry_bounds = .unit_geometry_bounds;
    model.model_descriptor.options = .{ .billboard_mode = .spherical, .mesh_y_up = true };
    model.model_descriptor.has_skin = true;
    model.skeletal_animation_data = null;
    const id: @import("engine.zig").Engine.LoadedModelId = @fromBackingInt(@intCast(1));
    try fixture.engine.models_hash.put(id, &model);
    const object = try fixture.scene.addObject(.{ .model_id = id, .position = .{ 0, 20, 0 }, .parent = null });
    try std.testing.expect(object.animation == null);
    const radius: f32 = @sqrt(@as(f32, 3)) * 1.5;
    const box = object.visibility_bounds.?;
    inline for (0..3) |axis| try std.testing.expect(box.hi[axis] - box.lo[axis] >= radius * 2);
    _ = fixture.engine.collectSceneObjects();
    const previous = fixture.scene.instance_buffer.buffer[0];
    try std.testing.expect(fixture.scene.instance_buffer.outdated_indices.isSet(0));
    // Emulate the completed upload here; the headless regression checks the
    // actual queue write and dirty-bit clearing. A clean billboard still refreshes.
    fixture.scene.instance_buffer.outdated_indices.unset(0);
    fixture.camera.updatePosition(.{ 5, 0, 0 });
    const changed = fixture.engine.collectSceneObjects();
    try std.testing.expect(changed.first == 0 and changed.end == 1);
    try std.testing.expect(!std.meta.eql(previous, fixture.scene.instance_buffer.buffer[0]));
    try std.testing.expectEqualDeep(object.getRenderTransform(&fixture.camera), fixture.scene.instance_buffer.buffer[0]);
    // Playback state cannot shrink the cached author-supplied animation envelope.
    object.stopAnimation(undefined);
    try std.testing.expectEqualDeep(box, object.visibility_bounds.?);
}

test "scene visibility skyboxes bypass finite bounds and never enter cascade lists" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var model: @import("model.zig").SkyBoxModel = undefined;
    const sky = try fixture.scene.addSkyBoxObject(.{ .model = &model });
    var cubemap: @import("model.zig").SkyBoxCubemapModel = undefined;
    const cube = try fixture.scene.setSkyBoxCubemapObject(.{ .model = &cubemap });
    fixture.camera.updatePosition(.{ 1e9, -1e9, 1e9 });
    _ = fixture.engine.collectSceneObjects();
    try std.testing.expect(passContains(&fixture, 3, sky));
    for (0..3) |pass| try std.testing.expect(!passContains(&fixture, pass, sky));
    try std.testing.expectEqual(@as(usize, 1), fixture.scene.space_tree.objects.items.len);
    try std.testing.expectEqual(cube, fixture.scene.skybox_object.?);
    try std.testing.expect(cube.visibility_index == null);
}

fn failedVisibilityRegistration(allocator: std.mem.Allocator) !void {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const parent = try fixture.scene.addGroup();
    const tree = try VisibilityIndex(GameObject).init(allocator, &layout);
    fixture.scene.space_tree.deinit();
    fixture.scene.space_tree = tree;
    const object = GameObject.init(std.testing.allocator, .{
        .scene = &fixture.scene,
        .model = .{ .primitive_colorized = &fixture.model },
        .position = .{ 1e9 + 0.125, -1e9 + 0.25, 20 },
        .parent = parent,
        .instance_index = null,
    }) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), parent.children.items.len);
        try std.testing.expectEqual(@as(usize, 0), fixture.scene.space_tree.objects.items.len);
        return err;
    };
    defer object.deinit(undefined);
    try std.testing.expectEqual(@as(?usize, 0), object.visibility_index);
    try std.testing.expect(object.visibility_bounds != null);
    try expectPosition(object.position, object.aggregated_matrix);
}

test "scene visibility registration allocation failures roll back the object and parent" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, failedVisibilityRegistration, .{});
}

test "gameplay removal reuses slots indefinitely and detaches scene and visibility entries" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scene = &fixture.scene;
    const group = try scene.addGroup();
    const survivor = try fixture.add(group);
    for (0..5000) |_| {
        const object = try fixture.add(group);
        try std.testing.expectEqual(@as(u32, 1), object.instance_index.?);
        try scene.removeObject(object);
        try std.testing.expectEqual(@as(usize, 1), scene.game_objects.items.len);
        try std.testing.expectEqual(@as(usize, 1), group.children.items.len);
        try std.testing.expectEqual(@as(usize, 1), scene.space_tree.objects.items.len);
        try std.testing.expect(!scene.instance_buffer.outdated_indices.isSet(1));
    }
    try std.testing.expectEqual(@as(u32, 2), scene.instance_buffer.next_index);
    survivor.setPosition(.{ 4, 5, 6 });
    try std.testing.expect(scene.instance_buffer.outdated_indices.isSet(0));
}

test "group removal follows current hierarchy including moved-in descendants and detached survivors" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scene = &fixture.scene;
    const car = try scene.addGroup();
    const outside = try scene.addGroup();
    const moved_out = try car.addGroup();
    moved_out.setParent(outside);
    const survivor = try fixture.add(moved_out);
    const detached = try car.addGroup();
    detached.setParent(null);
    _ = try fixture.add(detached);
    const moved_in = try outside.addGroup();
    moved_in.setParent(car);
    const nested = try moved_in.addGroup();
    _ = try fixture.add(nested);
    _ = try fixture.add(car);

    // Even with no allocation available, removal must complete.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    scene.allocator = failing.allocator();
    defer scene.allocator = std.testing.allocator;
    try scene.removeGroup(car);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 3), scene.groups.items.len);
    try std.testing.expectEqual(@as(usize, 2), scene.game_objects.items.len);
    try std.testing.expectEqual(@as(usize, 2), scene.space_tree.objects.items.len);
    try std.testing.expectEqual(outside, moved_out.parent.?);
    outside.setPosition(.{ 10, 0, 0 });
    try expectPosition(.{ 11, 2, 3 }, survivor.aggregated_matrix);
    try scene.removeGroup(outside);
    try std.testing.expectEqual(@as(usize, 1), scene.groups.items.len);
    try std.testing.expectEqual(@as(usize, 1), scene.game_objects.items.len);
    try std.testing.expect(detached.parent == null);
    try scene.removeGroup(detached);
    try std.testing.expectEqual(@as(usize, 0), scene.groups.items.len);
    try std.testing.expectEqual(@as(usize, 0), scene.space_tree.objects.items.len);
}

test "scene mutations reject foreign membership and drawing without changing live objects" {
    var first: SceneFixture = undefined;
    try first.init();
    defer first.deinit();
    var second: SceneFixture = undefined;
    try second.init();
    defer second.deinit();
    const group = try first.scene.addGroup();
    const object = try first.add(group);
    try std.testing.expectError(error.ObjectNotInScene, second.scene.removeObject(object));
    try std.testing.expectError(error.GroupNotInScene, second.scene.removeGroup(group));
    const foreign = try second.add(null);
    try std.testing.expectError(error.GroupBelongsToAnotherScene, group.addObject(foreign));
    first.scene.is_drawing = true;
    defer first.scene.is_drawing = false;
    try std.testing.expectError(error.SceneMutationDuringDraw, first.scene.addGroup());
    try std.testing.expectError(error.SceneMutationDuringDraw, group.addGroup());
    try std.testing.expectError(error.SceneMutationDuringDraw, first.scene.removeObject(object));
    try std.testing.expectError(error.SceneMutationDuringDraw, first.scene.removeGroup(group));
    try std.testing.expectError(error.SceneMutationDuringDraw, first.scene.addPrimitiveObject(.{ .model = &first.model, .position = .{ 0, 0, 0 } }));
    try std.testing.expectEqual(@as(usize, 1), first.scene.game_objects.items.len);
    try std.testing.expectEqual(@as(usize, 1), first.scene.groups.items.len);
}

test "capacity exhaustion preserves existing objects and freed slots remain usable" {
    var fixture: SceneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var objects: [8]*GameObject = undefined;
    for (&objects) |*object| object.* = try fixture.add(null);
    try std.testing.expectError(error.SceneCapacityReached, fixture.add(null));
    try std.testing.expectEqual(@as(usize, 8), fixture.scene.game_objects.items.len);
    try fixture.scene.removeObject(objects[3]);
    const replacement = try fixture.add(null);
    try std.testing.expectEqual(@as(u32, 3), replacement.instance_index.?);
    try std.testing.expectEqual(@as(usize, 8), fixture.scene.space_tree.objects.items.len);
}

test "shadow collection drops unused map margins and keeps offscreen casters for the slice" {
    try checkShadowCollection(2);
    try checkShadowCollection(VisibilityIndex(GameObject).flat_threshold + 1);
}

fn checkShadowCollection(count: u32) !void {
    var fixture: SceneFixture = undefined;
    try fixture.initCapacity(count);
    defer fixture.deinit();
    fixture.camera.updateTargetScreenSize(0.7);
    fixture.scene.directional_light.?.params.direction = .{ 0, 0.01, -1, 0 };
    const margin = try fixture.add(null);
    margin.setPosition(.{ 100, 100, 0 });
    const caster = try fixture.add(null);
    // Light travels down and slightly toward +Y, reaching the far slice
    // floor around Y=191 even though the caster is above the camera frustum.
    caster.setPosition(.{ 0, 190, 110 });

    var index: @import("chunk_visibility.zig").Index(usize) = .{};
    defer index.deinit(std.testing.allocator);
    try index.begin(std.testing.allocator, &layout, count);
    index.add(layout.getChunkCoords(margin.position), 0);
    index.add(layout.getChunkCoords(caster.position), 1);
    // Distinct distant cells force both trees to split and leave the same
    // two nearby candidates as in the flat scenario.
    for (2..count) |id| {
        const filler = try fixture.add(null);
        filler.setPosition(.{ 0, 512 + 32 * @as(f64, @floatFromInt(id)), 0 });
        index.add(layout.getChunkCoords(filler.position), id);
    }
    index.finish();
    _ = fixture.engine.collectSceneObjects();

    const cascade = &fixture.scene.directional_light.?.cascades[0];
    const full = @import("chunk_visibility.zig").View.init(&layout, cascade.chunk, cascade.clip_from_chunk);
    try std.testing.expect(margin.visibleInView(&full, .shadow));
    try std.testing.expect(!passContains(&fixture, 0, margin));
    try std.testing.expect(!passContains(&fixture, 3, caster));
    try std.testing.expect(passContains(&fixture, 0, caster));

    try std.testing.expectEqual(2, index.query(&full).len);
    try std.testing.expectEqualSlices(usize, &.{1}, index.query(&cascade.casterView(&layout)));
    if (count > VisibilityIndex(GameObject).flat_threshold) {
        try std.testing.expect(fixture.engine.frame_stats.object_visibility.node_tests > 1);
        try std.testing.expect(index.tested_nodes > 1);
    }
}
