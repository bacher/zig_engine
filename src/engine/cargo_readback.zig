//! Real-atlas color/depth readback through the gameplay cargo renderer.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zmath = @import("zmath");
const cargo = @import("cargo_renderer.zig");
const blueprint = @import("blueprint_renderer.zig");
const held_block = @import("held_block.zig");
const GPU_DisplaySettings = @import("display_color.zig").GPU_DisplaySettings;
const ToneMapper = @import("bind_group_layouts/_types.zig").ToneMapper;
const Camera = @import("camera.zig").Camera;
const WorldLayout = @import("world_layout.zig").WorldLayout;
const BlockType = @import("voxel/voxel_chunk.zig").BlockType;
const callbacks = @import("world_coordinate_readback.zig");
const utils = @import("utils.zig");
const background = [4]u8{ 32, 64, 96, 255 };

pub fn check(device: wgpu.Device, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    var gctx: zgpu.GraphicsContext = undefined;
    gctx.device = device;
    gctx.queue = device.getQueue();
    defer gctx.queue.release();
    const pools = .{ "buffer_pool", "bind_group_pool", "bind_group_layout_pool", "pipeline_layout_pool", "render_pipeline_pool" };
    inline for (pools) |name| @field(gctx, name) = .{ .pool = try @TypeOf(@field(gctx, name).pool).initCapacity(allocator, 32) };
    defer inline for (pools) |name| @field(gctx, name).pool.deinit();
    try checkOwned(&gctx, mapping);
    inline for (pools) |name| try std.testing.expectEqual(@as(usize, 0), @field(gctx, name).pool.liveHandleCount());
}

fn checkOwned(gctx: *zgpu.GraphicsContext, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    const device = gctx.device;
    var atlas_layout = @import("bind_group_layouts/regular.zig").RegularBindGroupLayout.init(gctx, .tvdim_2d);
    defer atlas_layout.deinit(gctx);
    var renderer = cargo.Renderer.init(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm);
    defer renderer.deinit(gctx);
    var scenery = blueprint.Renderer.initWithAllocator(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm, allocator);
    defer scenery.deinit(gctx);
    // Separate reference buffers prevent a later upload from changing scenery
    // already encoded into this render pass.
    var reference = blueprint.Renderer.initWithAllocator(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm, allocator);
    defer reference.deinit(gctx);

    const zstbi = @import("zstbi");
    try zstbi.init(allocator);
    defer zstbi.deinit();
    var image = try @import("gltf_loader").StbiWrapper.loadTextureData(allocator, "content/minecraft.png", .{});
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 1024), image.width);
    try std.testing.expectEqual(@as(u32, 1024), image.height);
    const atlas_extent = wgpu.Extent3D{ .width = image.width, .height = image.height, .depth_or_array_layers = 1 };
    const atlas = device.createTexture(.{ .size = atlas_extent, .format = .rgba8_unorm_srgb, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer atlas.release();
    const atlas_view = atlas.createView(.{});
    defer atlas_view.release();
    const sampler = device.createSampler(.{ .address_mode_u = .repeat, .address_mode_v = .repeat });
    defer sampler.release();
    gctx.queue.writeTexture(.{ .texture = atlas }, .{ .bytes_per_row = image.width * 4, .rows_per_image = image.height }, atlas_extent, u8, image.data);
    const entries = [_]wgpu.BindGroupEntry{ .{ .binding = 0, .texture_view = atlas_view, .size = 0 }, .{ .binding = 1, .sampler = sampler, .size = 0 } };
    const atlas_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(atlas_layout.bind_group_layout_handle).?, .entries = &entries, .entry_count = entries.len });
    defer atlas_binding.release();

    var target = Target.init(device, 256, 256);
    defer target.deinit();
    var fixture = Fixture{ .gctx = gctx, .mapping = mapping, .renderer = &renderer, .scenery = &scenery, .reference = &reference, .atlas = atlas_binding, .target = &target };
    const world = try WorldLayout.init(.{ .size_in_chunks = .{ 1 << 26, 2, 2 } });
    const eye = [3]f64{ 63.75, 64.25, 67.5 };
    const center = [3]f64{ 64.5, 69.5, 65.5 };
    const camera = perspectiveCamera(&world, eye, 1, 0.34, 0.14);
    const values = [_]cargo.GPU_Instance{cargo.cubeInstance(&camera, center, .crushed_stone)};
    const visible = try fixture.capture(&camera, .{ .cargo_values = &values });
    defer visible.deinit();
    try expectProjectedCenter(visible, &camera, values[0]);
    try std.testing.expect(visible.coverage() > 100);
    try checkMaterialAndGeometry(&fixture, &camera, center, visible);
    try checkBatch(&fixture, &camera, center, visible.coverage());
    try checkCoordinates(&fixture, &world, eye, center, visible);
    try checkDepthAndCoexistence(&fixture, &camera, center, visible);
    const directory = if (std.c.getenv("CARGO_RENDER_ARTIFACT_DIR")) |path| std.mem.span(path) else null;
    try checkFoodContainers(&fixture, &world, center, directory);
    if (directory) |path| try visible.write(path, "half-block-yield");
    try checkTravelSamples(&fixture, &world, directory);
    std.debug.print("Cargo GPU readback: real atlas, half-block geometry, yield appearance, perspective/rebasing, opaque depth, selection and cached miniatures ({s})\n", .{if (WorldLayout.wrap_x) "wrapped" else "finite"});
}

fn checkFoodContainers(fixture: *Fixture, world: *const WorldLayout, center: [3]f64, directory: ?[]const u8) !void {
    var atlas_layout = @import("bind_group_layouts/regular.zig").RegularBindGroupLayout.init(fixture.gctx, .tvdim_2d);
    defer atlas_layout.deinit(fixture.gctx);
    var renderer = cargo.Renderer.initFoodContainers(fixture.gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm);
    defer renderer.deinit(fixture.gctx);
    const held = held_block.Renderer.init(fixture.gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm);
    defer held.deinit(fixture.gctx);
    const previous = fixture.renderer;
    fixture.renderer = &renderer;
    defer fixture.renderer = previous;

    const camera = perspectiveCamera(world, .{ center[0], center[1] - 2.5, center[2] + 3 }, 1, 0.87, 0);
    const empty = try fixture.capture(&camera, .{ .cargo_values = &.{cargo.foodContainerInstance(&camera, center, .basket, 0)} });
    defer empty.deinit();
    try std.testing.expect(empty.coverage() > 100);
    try std.testing.expectEqual(null, firstGreenRow(empty));

    const filled_basket = cargo.foodContainerInstance(&camera, center, .basket, 10);
    try checkFoodExposure(fixture, &camera, .{ .cargo_values = &.{filled_basket} }, directory);
    try checkFoodExposure(fixture, &camera, .{ .held = .{ .renderer = &held, .material = .food_crate, .fill_level = 10 } }, null);

    const ordinary_held = HeldDraw{ .renderer = &held, .material = .planks };
    const default_hand = try fixture.capture(&camera, .{ .held = ordinary_held });
    defer default_hand.deinit();
    const bright_hand = try fixture.capture(&camera, .{ .held = ordinary_held, .display = .{
        .exposure_ev = 1,
        .tone_mapper = @backingInt(ToneMapper.aces),
        .grading = .init(.{ .temperature = 0.75, .saturation = 0, .split_toning = .{ .strength = 1 } }),
    } });
    defer bright_hand.deinit();
    try std.testing.expect(default_hand.coverage() > 100);
    try expectSame(default_hand, bright_hand);

    const sapling = try fixture.capture(&camera, .{ .held = .{ .renderer = &held, .material = .sapling } });
    defer sapling.deinit();
    try std.testing.expect(firstGreenRow(sapling) != null);

    var previous_row: ?usize = null;
    for (1..11) |level| {
        const crate = cargo.foodContainerInstance(&camera, center, .food_crate, @intCast(level));
        const frame = try fixture.capture(&camera, .{ .cargo_values = &.{crate} });
        defer frame.deinit();
        const row = firstGreenRow(frame) orelse return error.CrateFillNotVisible;
        if (previous_row) |lower| try std.testing.expect(row < lower);
        previous_row = row;
    }
}

fn checkFoodExposure(fixture: *Fixture, camera: *const Camera, draw: Options, directory: ?[]const u8) !void {
    var options = draw;
    options.display.exposure_ev = -1;
    const dark = try fixture.capture(camera, options);
    defer dark.deinit();
    options.display.exposure_ev = 1;
    const bright = try fixture.capture(camera, options);
    defer bright.deinit();
    options.display.tone_mapper = @backingInt(ToneMapper.aces);
    const aces = try fixture.capture(camera, options);
    defer aces.deinit();
    try std.testing.expectEqualSlices(f32, dark.depth, bright.depth);
    try std.testing.expectEqualSlices(f32, dark.depth, aces.depth);

    var fill_pixels: usize = 0;
    var bright_wood_pixels: usize = 0;
    var remapped_pixels: usize = 0;
    for (dark.color, bright.color, aces.color, dark.depth) |low, high, remapped, depth| {
        if (depth == 0) {
            try std.testing.expectEqual(background, high);
            try std.testing.expectEqual(background, remapped);
            continue;
        }
        if (!std.meta.eql(high, remapped)) remapped_pixels += 1;
        if (isGreenPixel(low)) {
            // On the fill, both exposures keep the peak below the Neutral shoulder.
            // The linear G-R difference cancels the common black offset. Two stops
            // must multiply it by four, within 8-bit output quantization error.
            const low_chroma = linearChannel(low[1]) - linearChannel(low[0]);
            const high_chroma = linearChannel(high[1]) - linearChannel(high[0]);
            try std.testing.expectApproxEqAbs(low_chroma * 4, high_chroma, 0.008);
            fill_pixels += 1;
        } else if (high[0] > low[0] +| 8) {
            bright_wood_pixels += 1;
        }
    }
    try std.testing.expect(fill_pixels > 100);
    try std.testing.expect(bright_wood_pixels > 100);
    try std.testing.expect(remapped_pixels > 100);

    options.display.grading = .init(.{ .enabled = false, .temperature = 0.75, .saturation = 0, .split_toning = .{ .strength = 1 } });
    const bypassed = try fixture.capture(camera, options);
    defer bypassed.deinit();
    try expectSame(aces, bypassed);

    options.display.grading = .init(.{ .saturation = 0 });
    const graded = try fixture.capture(camera, options);
    defer graded.deinit();
    try std.testing.expectEqualSlices(f32, aces.depth, graded.depth);
    var graded_fill: usize = 0;
    var graded_wood: usize = 0;
    for (aces.color, graded.color, graded.depth) |neutral, color, depth| {
        if (depth == 0) {
            try std.testing.expectEqual(background, color);
            continue;
        }
        try std.testing.expectEqual([4]u8{ color[0], color[0], color[0], 255 }, color);
        const neutral_luminance = 0.2126 * linearChannel(neutral[0]) + 0.7152 * linearChannel(neutral[1]) + 0.0722 * linearChannel(neutral[2]);
        // The reference luma is reconstructed from quantized baseline pixels.
        try std.testing.expectApproxEqAbs(neutral_luminance, linearChannel(color[0]), 0.01);
        if (isGreenPixel(neutral)) graded_fill += 1 else if (!std.meta.eql(neutral, color)) graded_wood += 1;
    }
    try std.testing.expect(graded_fill > 100);
    try std.testing.expect(graded_wood > 100);

    if (directory) |path| {
        try dark.write(path, "basket-ev-minus-one");
        try bright.write(path, "basket-ev-plus-one");
    }
}

fn linearChannel(encoded: u8) f32 {
    const value = @as(f32, @floatFromInt(encoded)) / 255.0;
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
}

fn isGreenPixel(color: [4]u8) bool {
    return color[1] > @as(u16, color[0]) * 2 and color[1] > @as(u16, color[2]) * 2;
}

fn firstGreenRow(frame: Snapshot) ?usize {
    for (frame.color, 0..) |color, i| {
        if (isGreenPixel(color)) return i / frame.width;
    }
    return null;
}

fn checkBatch(fixture: *Fixture, camera: *const Camera, center: [3]f64, one_cube_pixels: usize) !void {
    const centers = [_][3]f64{
        .{ center[0] - 0.8, center[1], center[2] },
        .{ center[0], center[1], center[2] + 0.75 },
        .{ center[0] + 0.8, center[1], center[2] },
    };
    const materials = [_]BlockType{ .crushed_stone, .planks, .rebar };
    var values: [3]cargo.GPU_Instance = undefined;
    var expected: [3]blueprint.Instance = undefined;
    for (centers, materials, 0..) |point, material, index| {
        values[index] = cargo.cubeInstance(camera, point, material);
        expected[index] = halfCube(camera, point, material);
    }
    const actual = try fixture.capture(camera, .{ .cargo_values = &values });
    defer actual.deinit();
    const reference = try fixture.capture(camera, .{ .reference_values = &expected });
    defer reference.deinit();
    try expectSame(actual, reference);
    try std.testing.expect(actual.coverage() > one_cube_pixels * 2);
    const empty = try fixture.capture(camera, .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.coverage());
}

fn checkMaterialAndGeometry(fixture: *Fixture, camera: *const Camera, center: [3]f64, visible: Snapshot) !void {
    const expected = [_]blueprint.Instance{halfCube(camera, center, .crushed_stone)};
    const reference = try fixture.capture(camera, .{ .reference_values = &expected });
    defer reference.deinit();
    // Independent production cube geometry proves the side is exactly 0.5;
    // atlas colors prove the material is the quarry yield, rather than stone.
    try expectSame(visible, reference);
    const original = [_]blueprint.Instance{halfCube(camera, center, .stone)};
    const wrong_material = try fixture.capture(camera, .{ .reference_values = &original });
    defer wrong_material.deinit();
    var different: usize = 0;
    for (visible.color, wrong_material.color) |actual, stone| {
        if (!std.meta.eql(actual, stone)) different += 1;
    }
    try std.testing.expect(different > visible.coverage() / 2);
    for ([_]BlockType{ .country_road_adaptive, .pallet, .water, .leaves }) |material| {
        const values = [_]cargo.GPU_Instance{cargo.cubeInstance(camera, center, material)};
        const actual = try fixture.capture(camera, .{ .cargo_values = &values });
        defer actual.deinit();
        // Material appearance must not select road relief, pallet holes, or
        // transparent atlas geometry for a flying package's solid cube.
        try std.testing.expectEqualSlices(f32, visible.depth, actual.depth);
        try std.testing.expectEqual(visible.coverage(), actual.coverage());
        for (actual.color, actual.depth) |pixel, depth| {
            if (depth > 0) try std.testing.expectEqual(@as(u8, 255), pixel[3]);
        }
    }
}

fn checkCoordinates(fixture: *Fixture, world: *const WorldLayout, eye: [3]f64, center: [3]f64, visible: Snapshot) !void {
    const shift = [3]f64{ 33554432, 268435456, -536870912 };
    var shifted_eye: [3]f64 = undefined;
    var shifted_center: [3]f64 = undefined;
    for (0..3) |axis| {
        shifted_eye[axis] = eye[axis] + shift[axis];
        shifted_center[axis] = center[axis] + shift[axis];
    }
    const camera = perspectiveCamera(world, shifted_eye, 1, 0.34, 0.14);
    const shifted_values = [_]cargo.GPU_Instance{cargo.cubeInstance(&camera, shifted_center, .crushed_stone)};
    const translated = try fixture.capture(&camera, .{ .cargo_values = &shifted_values });
    defer translated.deinit();
    try expectSame(visible, translated);
    try expectProjectedCenter(translated, &camera, shifted_values[0]);

    const small_world = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const near_camera = perspectiveCamera(&small_world, .{ 31.75, eye[1], eye[2] }, 1, 0.34, 0.14);
    const near_values = [_]cargo.GPU_Instance{cargo.cubeInstance(&near_camera, .{ 32.5, center[1], center[2] }, .crushed_stone)};
    const near = try fixture.capture(&near_camera, .{ .cargo_values = &near_values });
    defer near.deinit();
    const seam_camera = perspectiveCamera(&small_world, .{ 255.75, eye[1], eye[2] }, 1, 0.34, 0.14);
    const seam_values = [_]cargo.GPU_Instance{cargo.cubeInstance(&seam_camera, .{ if (WorldLayout.wrap_x) 0.5 else 256.5, center[1], center[2] }, .crushed_stone)};
    const seam = try fixture.capture(&seam_camera, .{ .cargo_values = &seam_values });
    defer seam.deinit();
    try expectSame(near, seam);
    try expectProjectedCenter(seam, &seam_camera, seam_values[0]);
}

fn checkDepthAndCoexistence(fixture: *Fixture, camera: *const Camera, center: [3]f64, visible: Snapshot) !void {
    const values = [_]cargo.GPU_Instance{cargo.cubeInstance(camera, center, .crushed_stone)};
    const hidden = try fixture.capture(camera, .{ .cargo_values = &values, .clear_depth = 0.5 });
    defer hidden.deinit();
    for (hidden.color, hidden.depth) |color, depth| {
        try std.testing.expectEqual(background, color);
        try std.testing.expectEqual(@as(f32, 0.5), depth);
    }

    const occluder = [_]blueprint.Instance{halfCube(camera, .{ center[0] + 0.25, center[1] - 0.6, center[2] }, .planks)};
    const occluder_only = try fixture.capture(camera, .{ .scenery_values = &occluder });
    defer occluder_only.deinit();
    const partial = try fixture.capture(camera, .{ .scenery_values = &occluder, .cargo_values = &values });
    defer partial.deinit();
    const reversed = try fixture.capture(camera, .{ .scenery_values = &occluder, .cargo_values = &values, .cargo_first = true });
    defer reversed.deinit();
    try expectSame(partial, reversed);
    const expected = [_]blueprint.Instance{halfCube(camera, center, .crushed_stone)};
    const reference = try fixture.capture(camera, .{ .scenery_values = &occluder, .reference_values = &expected });
    defer reference.deinit();
    try expectSame(partial, reference);
    var obscured: usize = 0;
    var exposed: usize = 0;
    for (visible.depth, partial.color, partial.depth, occluder_only.color, occluder_only.depth) |cargo_depth, final_color, final_depth, foreground, foreground_depth| {
        if (cargo_depth == 0) continue;
        if (foreground_depth > cargo_depth) {
            obscured += 1;
            try std.testing.expectEqual(foreground, final_color);
            try std.testing.expectEqual(foreground_depth, final_depth);
        } else {
            exposed += 1;
            try std.testing.expectApproxEqAbs(cargo_depth, final_depth, 0.000001);
        }
    }
    try std.testing.expect(obscured > 10 and exposed > 10);

    // One cached miniature sits inside the flying cube; the second remains
    // visible beside it. A selected capture frame exercises its own pipelines.
    try fixture.scenery.replaceMiniatureChunk(fixture.gctx, 1, .{ 2, 2, 2 }, 1, &.{
        .{ .local = .{ 0, 5, 1 }, .material = @backingInt(BlockType.planks) },
        .{ .local = .{ 2, 5, 1 }, .material = @backingInt(BlockType.rebar) },
    });
    defer fixture.scenery.clearMiniatures(fixture.gctx);
    var frames: std.ArrayList(blueprint.Instance) = .empty;
    defer frames.deinit(std.testing.allocator);
    try blueprint.appendFrame(&frames, std.testing.allocator, camera, .{ 62, 69, 65 }, .{ 1, 1, 1 });
    const scenery_only = try fixture.capture(camera, .{ .scenery_values = frames.items, .selection_start = 0, .miniature_ids = &.{1} });
    defer scenery_only.deinit();
    const coexist = try fixture.capture(camera, .{ .scenery_values = frames.items, .selection_start = 0, .miniature_ids = &.{1}, .cargo_values = &values });
    defer coexist.deinit();
    const cargo_first = try fixture.capture(camera, .{ .scenery_values = frames.items, .selection_start = 0, .miniature_ids = &.{1}, .cargo_values = &values, .cargo_first = true });
    defer cargo_first.deinit();
    try expectSame(coexist, cargo_first);
    var surviving_scenery: usize = 0;
    for (visible.color, visible.depth, scenery_only.color, scenery_only.depth, coexist.color, coexist.depth) |cargo_color, cargo_depth, scene_color, scene_depth, actual_color, actual_depth| {
        if (cargo_depth > 0) {
            try std.testing.expectEqual(cargo_color, actual_color);
            try std.testing.expectApproxEqAbs(cargo_depth, actual_depth, 0.000001);
        } else {
            try std.testing.expectEqual(scene_color, actual_color);
            try std.testing.expectEqual(scene_depth, actual_depth);
            if (scene_depth > 0) surviving_scenery += 1;
        }
    }
    try std.testing.expect(surviving_scenery > 50);
    if (std.c.getenv("CARGO_RENDER_ARTIFACT_DIR")) |path| {
        try partial.write(std.mem.span(path), "partial-occlusion");
        try coexist.write(std.mem.span(path), "selection-miniature-coexist");
    }
}

fn perspectiveCamera(world: *const WorldLayout, eye: [3]f64, aspect: f32, pitch: f32, yaw: f32) Camera {
    var camera = Camera.init(world, aspect);
    var position: @Vector(3, f64) = undefined;
    inline for (0..3) |axis| position[axis] = eye[axis] - @as(f64, @floatFromInt(world.origin_chunk[axis])) * 32;
    camera.updatePosition(position);
    camera.updateView(utils.matMul(zmath.rotationX(pitch), zmath.rotationY(yaw)));
    return camera;
}

fn halfCube(camera: *const Camera, center: [3]f64, material: BlockType) blueprint.Instance {
    var cell: blueprint.Cell = undefined;
    inline for (0..3) |axis| cell[axis] = @intFromFloat(@floor(center[axis]));
    var value = blueprint.blockInstance(camera, cell, material, false, false);
    for (0..3) |axis| {
        value.position[axis] += @as(f32, @floatCast(center[axis] - @floor(center[axis]))) - 0.25;
        value.scale[axis] = 0.5;
    }
    return value;
}

fn expectSame(actual: Snapshot, expected: Snapshot) !void {
    try std.testing.expectEqualSlices([4]u8, expected.color, actual.color);
    try std.testing.expectEqual(expected.depth.len, actual.depth.len);
    for (actual.depth, expected.depth) |a, b| try std.testing.expectApproxEqAbs(b, a, 0.000001);
}

fn expectProjectedCenter(image: Snapshot, camera: *const Camera, instance: cargo.GPU_Instance) !void {
    try std.testing.expect(image.depth[try projectedCenterIndex(image, camera, instance)] > 0);
}

fn projectedCenterIndex(image: Snapshot, camera: *const Camera, instance: cargo.GPU_Instance) !usize {
    const clip = utils.matApply(camera.clip_from_world_chunked, .{ instance.center[0], instance.center[1], instance.center[2], 1 });
    try std.testing.expect(clip[3] > 0);
    const x: usize = @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(image.width)));
    const y: usize = @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * @as(f32, @floatFromInt(image.height)));
    try std.testing.expect(x < image.width and y < image.height);
    return y * image.width + x;
}

const HeldDraw = struct {
    renderer: *const held_block.Renderer,
    material: BlockType,
    fill_level: u4 = 0,
};

const Options = struct {
    cargo_values: []const cargo.GPU_Instance = &.{},
    scenery_values: []const blueprint.Instance = &.{},
    reference_values: []const blueprint.Instance = &.{},
    miniature_ids: []const blueprint.ChunkId = &.{},
    selection_start: ?u32 = null,
    clear_depth: f32 = 0,
    cargo_first: bool = false,
    held: ?HeldDraw = null,
    display: GPU_DisplaySettings = .{},
};

const Fixture = struct {
    gctx: *zgpu.GraphicsContext,
    mapping: *callbacks.MapResponse,
    renderer: *cargo.Renderer,
    scenery: *blueprint.Renderer,
    reference: *blueprint.Renderer,
    atlas: wgpu.BindGroup,
    target: *Target,

    fn capture(self: *Fixture, camera: *const Camera, options: Options) !Snapshot {
        const device = self.gctx.device;
        const target = self.target;
        const encoder = device.createCommandEncoder(null);
        defer encoder.release();
        const attachments = [_]wgpu.RenderPassColorAttachment{.{ .view = target.color_view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 32.0 / 255.0, .g = 64.0 / 255.0, .b = 96.0 / 255.0, .a = 1 } }};
        const pass = encoder.beginRenderPass(.{ .color_attachments = &attachments, .color_attachment_count = attachments.len, .depth_stencil_attachment = &.{ .view = target.depth_view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = options.clear_depth } });
        defer pass.release();
        if (options.cargo_first) try self.renderer.drawWithDisplay(self.gctx, pass, self.atlas, camera, options.cargo_values, options.display);
        self.scenery.draw(self.gctx, pass, self.atlas, camera, options.scenery_values, options.selection_start);
        try self.scenery.drawMiniatures(self.gctx, pass, self.atlas, camera, options.miniature_ids, blueprint.capacity);
        if (!options.cargo_first) try self.renderer.drawWithDisplay(self.gctx, pass, self.atlas, camera, options.cargo_values, options.display);
        self.reference.draw(self.gctx, pass, self.atlas, camera, options.reference_values, null);
        if (options.held) |held| held.renderer.drawWithFillAndDisplay(self.gctx, pass, self.atlas, camera.clip_from_view, held.material, held.fill_level, .{
            .screen_position = .{ 0, -0.88 },
            .rotation_degrees = .{ 28, 36, -0.1 },
        }, options.display);
        pass.end();
        const extent = wgpu.Extent3D{ .width = target.width, .height = target.height, .depth_or_array_layers = 1 };
        const image_bytes = @as(u64, target.width) * target.height * 4;
        encoder.copyTextureToBuffer(.{ .texture = target.color }, .{ .buffer = target.readback, .layout = .{ .bytes_per_row = target.width * 4, .rows_per_image = target.height } }, extent);
        encoder.copyTextureToBuffer(.{ .texture = target.depth, .aspect = .depth_only }, .{ .buffer = target.readback, .layout = .{ .offset = image_bytes, .bytes_per_row = target.width * 4, .rows_per_image = target.height } }, extent);
        const command = encoder.finish(null);
        defer command.release();
        self.gctx.queue.submit(&.{command});
        self.mapping.* = .{};
        target.readback.mapAsync(.{ .read = true }, 0, image_bytes * 2, callbacks.MapResponse.callback, self.mapping);
        defer target.readback.unmap();
        try callbacks.waitForCallback(device, &self.mapping.done);
        try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, self.mapping.status);
        const count = @as(usize, target.width) * target.height;
        const colors = target.readback.getConstMappedRange([4]u8, 0, count) orelse return error.NoMappedGpuResults;
        const depths = target.readback.getConstMappedRange(f32, image_bytes, count) orelse return error.NoMappedGpuResults;
        const result_colors = try std.testing.allocator.dupe([4]u8, colors);
        errdefer std.testing.allocator.free(result_colors);
        return .{ .color = result_colors, .depth = try std.testing.allocator.dupe(f32, depths), .width = target.width, .height = target.height };
    }
};

const Target = struct {
    width: u32,
    height: u32,
    color: wgpu.Texture,
    color_view: wgpu.TextureView,
    depth: wgpu.Texture,
    depth_view: wgpu.TextureView,
    readback: wgpu.Buffer,

    fn init(device: wgpu.Device, width: u32, height: u32) Target {
        const extent = wgpu.Extent3D{ .width = width, .height = height, .depth_or_array_layers = 1 };
        const color = device.createTexture(.{ .size = extent, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
        const depth = device.createTexture(.{ .size = extent, .format = .depth32_float, .usage = .{ .render_attachment = true, .copy_src = true } });
        return .{ .width = width, .height = height, .color = color, .color_view = color.createView(.{}), .depth = depth, .depth_view = depth.createView(.{}), .readback = device.createBuffer(.{ .size = @as(u64, width) * height * 8, .usage = .{ .copy_dst = true, .map_read = true } }) };
    }
    fn deinit(self: Target) void {
        self.readback.release();
        self.depth_view.release();
        self.depth.release();
        self.color_view.release();
        self.color.release();
    }
};

const Snapshot = struct {
    color: [][4]u8,
    depth: []f32,
    width: u32,
    height: u32,

    fn deinit(self: Snapshot) void {
        std.testing.allocator.free(self.color);
        std.testing.allocator.free(self.depth);
    }
    fn coverage(self: Snapshot) usize {
        var count: usize = 0;
        for (self.depth) |depth| {
            if (depth > 0) count += 1;
        }
        return count;
    }
    fn write(self: Snapshot, directory: []const u8, name: []const u8) !void {
        const allocator = std.testing.allocator;
        const header = try std.fmt.allocPrint(allocator, "P6\n{d} {d}\n255\n", .{ self.width, self.height });
        defer allocator.free(header);
        const pixels = try allocator.alloc(u8, header.len + self.color.len * 3);
        defer allocator.free(pixels);
        @memcpy(pixels[0..header.len], header);
        for (self.color, 0..) |color, index| @memcpy(pixels[header.len + index * 3 ..][0..3], color[0..3]);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}-{s}.ppm", .{ directory, name, if (WorldLayout.wrap_x) "wrapped" else "finite" });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = pixels });
    }
};

fn checkTravelSamples(fixture: *Fixture, world: *const WorldLayout, directory: ?[]const u8) !void {
    const width: u32 = if (directory != null) 640 else 256;
    const height: u32 = if (directory != null) 384 else 256;
    var target = Target.init(fixture.gctx.device, width, height);
    defer target.deinit();
    const previous_target = fixture.target;
    fixture.target = &target;
    defer fixture.target = previous_target;
    const camera = perspectiveCamera(world, .{ 61.75, 61.25, 70.5 }, @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height)), 0.52, 0.38);
    var scenery: std.ArrayList(blueprint.Instance) = .empty;
    defer scenery.deinit(std.testing.allocator);
    for (62..71) |x| for (65..74) |y| {
        try scenery.append(std.testing.allocator, blueprint.blockInstance(&camera, .{ @intCast(x), @intCast(y), 63 }, if (x == 63 or x == 67) .reinforced_concrete else .grass, false, false));
    };
    try scenery.append(std.testing.allocator, blueprint.blockInstance(&camera, .{ 63, 68, 64 }, .crushed_stone, false, false));
    try scenery.append(std.testing.allocator, blueprint.blockInstance(&camera, .{ 67, 70, 64 }, .planks, false, false));
    try scenery.append(std.testing.allocator, blueprint.blockInstance(&camera, .{ 67, 70, 65 }, .planks, false, false));
    const selected_start: u32 = @intCast(scenery.items.len);
    try blueprint.appendFrame(&scenery, std.testing.allocator, &camera, .{ 67, 70, 66 }, .{ 1, 1, 1 });
    const source = [3]f64{ 63.5, 68.5, 65.5 };
    const destination = [3]f64{ 67.5, 70.5, 66.5 };
    const progress = [_]f64{ 0, 0.25, 0.5, 1, 1 };
    var points: [progress.len][3]f64 = undefined;
    for (progress, 0..) |fraction, index| {
        for (0..3) |axis| points[index][axis] = source[axis] + (destination[axis] - source[axis]) * fraction;
    }
    const names = [_][]const u8{ "flight-start", "flight-quarter", "flight-midpoint", "flight-destination", "flight-mount-hold" };
    const backdrop = try fixture.capture(&camera, .{ .scenery_values = scenery.items, .selection_start = selected_start });
    defer backdrop.deinit();
    var previous: ?Snapshot = null;
    defer if (previous) |last| last.deinit();
    for (points, names, 0..) |center, name, index| {
        const instances = [_]cargo.GPU_Instance{cargo.cubeInstance(&camera, center, .crushed_stone)};
        const frame = try fixture.capture(&camera, .{ .scenery_values = scenery.items, .selection_start = selected_start, .cargo_values = &instances });
        errdefer frame.deinit();
        const center_pixel = try projectedCenterIndex(frame, &camera, instances[0]);
        try std.testing.expect(frame.depth[center_pixel] > backdrop.depth[center_pixel]);
        if (directory) |path| try frame.write(path, name);
        // The renderer preserves a supplied destination throughout mount hold.
        // Client tests independently exercise actual Flight.pointAt phase laws.
        if (index == points.len - 1) {
            try expectSame(frame, previous.?);
        } else if (previous) |last| {
            var changed: usize = 0;
            for (frame.depth, last.depth) |current_depth, old_depth| {
                if (current_depth != old_depth) changed += 1;
            }
            try std.testing.expect(changed > 20);
        }
        if (previous) |last| last.deinit();
        previous = frame;
    }
}
