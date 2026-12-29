//! Color/depth regression through the production blueprint renderer and shaders.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zmath = @import("zmath");
const blueprint = @import("blueprint_renderer.zig");
const Camera = @import("camera.zig").Camera;
const callbacks = @import("world_coordinate_readback.zig");

const side = 128;
const pixel_count = side * side;
const image_bytes = pixel_count * 4;
const background: [4]u8 = .{ 32, 64, 96, 255 };
const Case = enum { visible, visible_selected, hidden, hidden_selected, hidden_reference, coverage_hidden, coverage_unselected, work_visible, work_hidden };
const cases = std.enums.values(Case);
const Image = struct { pixels: []const [4]u8, depths: []const f32 };

pub fn check(device: wgpu.Device, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    var gctx: zgpu.GraphicsContext = undefined;
    gctx.device = device;
    gctx.queue = device.getQueue();
    defer gctx.queue.release();
    const pools = .{ "buffer_pool", "bind_group_pool", "bind_group_layout_pool", "pipeline_layout_pool", "render_pipeline_pool" };
    inline for (pools) |name| @field(gctx, name) = .{ .pool = try @TypeOf(@field(gctx, name).pool).initCapacity(allocator, 16) };
    defer inline for (pools) |name| @field(gctx, name).pool.deinit();
    try checkDraw(&gctx, mapping);
    try checkCachedPreview(&gctx, mapping);
    try checkCachedMiniatures(&gctx, mapping);
    // Renderer owns both pipelines and every transient binding/buffer it creates.
    inline for (pools) |name| try std.testing.expectEqual(@as(usize, 0), @field(gctx, name).pool.liveHandleCount());
}

fn checkDraw(gctx: *zgpu.GraphicsContext, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    const device = gctx.device;
    var atlas_layout = @import("bind_group_layouts/regular.zig").RegularBindGroupLayout.init(gctx, .tvdim_2d);
    defer atlas_layout.deinit(gctx);
    var renderer = blueprint.Renderer.init(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm);
    defer renderer.deinit(gctx);

    const texel_extent = wgpu.Extent3D{ .width = 1, .height = 1, .depth_or_array_layers = 1 };
    const atlas = device.createTexture(.{ .size = texel_extent, .format = .rgba8_unorm_srgb, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer atlas.release();
    const atlas_view = atlas.createView(.{});
    defer atlas_view.release();
    const sampler = device.createSampler(.{});
    defer sampler.release();
    const atlas_entries = [_]wgpu.BindGroupEntry{ .{ .binding = 0, .texture_view = atlas_view, .size = 0 }, .{ .binding = 1, .sampler = sampler, .size = 0 } };
    const atlas_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(atlas_layout.bind_group_layout_handle).?, .entries = &atlas_entries, .entry_count = atlas_entries.len });
    defer atlas_binding.release();
    gctx.queue.writeTexture(.{ .texture = atlas }, .{ .bytes_per_row = 4, .rows_per_image = 1 }, texel_extent, u8, &.{ 255, 255, 255, 255 });

    const layout = try @import("world_layout.zig").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    var camera = Camera.init(&layout, 1);
    // Oblique orthographic view separates front/back rails, with all geometry
    // behind the simulated foreground surface at depth 0.75 and in front of 0.
    camera.clip_from_world_chunked = zmath.identity();
    camera.clip_from_world_chunked[0][0] = 0.25;
    camera.clip_from_world_chunked[1][1] = 0.25;
    camera.clip_from_world_chunked[2] = .{ 0.06, 0.04, 0.05, 0 };
    camera.clip_from_world_chunked[3] = .{ -0.75, -0.75, 0.25, 1 };
    var instances: std.ArrayList(blueprint.Instance) = .empty;
    defer instances.deinit(allocator);
    // Miniature, full-size preview, and another instance's frame precede the
    // selected twelve rails, so a wrong first-instance/count leaks into readback.
    try instances.append(allocator, blueprint.blockInstance(&camera, .{ 128, 132, 128 }, .planks, true, false));
    try instances.append(allocator, blueprint.blockInstance(&camera, .{ 132, 132, 128 }, .dirt, false, false));
    try blueprint.appendFrame(&instances, allocator, &camera, .{ 132, 128, 128 }, .{ 2, 2, 1 });
    const selected_start: u32 = @intCast(instances.items.len);
    try blueprint.appendFrame(&instances, allocator, &camera, .{ 128, 128, 128 }, .{ 2, 2, 1 });
    try std.testing.expectEqual(@as(usize, blueprint.frame_instance_count), instances.items.len - selected_start);
    var coverage_camera = camera;
    const wrapped = @import("world_layout.zig").WorldLayout.wrap_x;
    if (wrapped) coverage_camera.chunk[0] = 0;
    const seam: i64 = if (wrapped) 512 else 256;
    const coverage = try blueprint.appendCoverageFrame(&instances, allocator, &coverage_camera, .{ seam - 4, 257, 257 }, .{ seam + 6, 261, 261 });

    var work_camera = camera;
    work_camera.clip_from_world_chunked[0][0] = 0.15;
    work_camera.clip_from_world_chunked[1][1] = 0.43;
    work_camera.clip_from_world_chunked[3] = .{ -0.90, -0.82, 0.25, 1 };
    const work_start: u32 = @intCast(instances.items.len);
    for ([_]blueprint.FrameStyle{ .yellow, .green, .gray, .draft }, 0..) |style, i| {
        try blueprint.appendStyledFrame(&instances, allocator, &work_camera, .{ 128 + @as(i64, @intCast(i)) * 3, 128, 128 }, .{ 1, 2, 1 }, style);
    }
    const work_frustum = @import("frustum.zig").Frustum.init(work_camera.clip_from_world_chunked);
    try blueprint.appendLumberjack(&instances, allocator, &work_camera, &work_frustum, .{ 136, 131, 128 }, 0.5, 64);
    try std.testing.expectEqual(4 * blueprint.frame_instance_count + blueprint.lumberjack_max_instances, instances.items.len - work_start);

    const extent = wgpu.Extent3D{ .width = side, .height = side, .depth_or_array_layers = 1 };
    const color = device.createTexture(.{ .size = extent, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer color.release();
    const color_view = color.createView(.{});
    defer color_view.release();
    const depth = device.createTexture(.{ .size = extent, .format = .depth32_float, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer depth.release();
    const depth_view = depth.createView(.{});
    defer depth_view.release();
    const readback = device.createBuffer(.{ .size = image_bytes * 2 * cases.len, .usage = .{ .copy_dst = true, .map_read = true } });
    defer readback.release();
    for (cases, 0..) |case, index| {
        const encoder = device.createCommandEncoder(null);
        defer encoder.release();
        const attachments = [_]wgpu.RenderPassColorAttachment{.{ .view = color_view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 32.0 / 255.0, .g = 64.0 / 255.0, .b = 96.0 / 255.0, .a = 1 } }};
        const pass = encoder.beginRenderPass(.{
            .color_attachments = &attachments,
            .color_attachment_count = attachments.len,
            .depth_stencil_attachment = &.{ .view = depth_view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = switch (case) {
                .visible, .visible_selected, .work_visible => 0,
                else => 0.75,
            } },
        });
        defer pass.release();
        switch (case) {
            .coverage_hidden, .coverage_unselected => {
                const rails = instances.items[coverage.start..work_start];
                try renderer.drawWithFrame(gctx, pass, atlas_binding, &coverage_camera, rails, if (case == .coverage_hidden) .{ .start = 0, .count = coverage.count } else null, allocator, null);
            },
            .work_visible, .work_hidden => {
                const work = instances.items[work_start..];
                const confirmed = blueprint.FrameDraw{ .start = 0, .count = 3 * blueprint.frame_instance_count };
                const draft = blueprint.FrameDraw{ .start = confirmed.count, .count = blueprint.frame_instance_count };
                try renderer.drawWithFrames(gctx, pass, atlas_binding, &work_camera, work, &.{ confirmed, draft }, allocator, null);
            },
            else => {
                const normal = instances.items[0..coverage.start];
                const reference = case == .hidden_reference;
                renderer.draw(gctx, pass, atlas_binding, &camera, if (reference) normal[selected_start..] else normal, switch (case) {
                    .visible_selected, .hidden_selected => selected_start,
                    .hidden_reference => 0,
                    else => null,
                });
            },
        }
        pass.end();
        const offset = index * 2 * image_bytes;
        encoder.copyTextureToBuffer(.{ .texture = color }, .{ .buffer = readback, .layout = .{ .offset = offset, .bytes_per_row = side * 4, .rows_per_image = side } }, extent);
        encoder.copyTextureToBuffer(.{ .texture = depth, .aspect = .depth_only }, .{ .buffer = readback, .layout = .{ .offset = offset + image_bytes, .bytes_per_row = side * 4, .rows_per_image = side } }, extent);
        const command = encoder.finish(null);
        defer command.release();
        // Submit each upload/draw before Renderer.draw can overwrite its buffers.
        gctx.queue.submit(&.{command});
    }
    mapping.* = .{};
    readback.mapAsync(.{ .read = true }, 0, image_bytes * 2 * cases.len, callbacks.MapResponse.callback, mapping);
    defer readback.unmap();
    try callbacks.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    var images: [cases.len]Image = undefined;
    for (&images, 0..) |*image, index| {
        const offset = index * 2 * image_bytes;
        image.* = .{
            .pixels = readback.getConstMappedRange([4]u8, offset, pixel_count) orelse return error.NoMappedGpuResults,
            .depths = readback.getConstMappedRange(f32, offset + image_bytes, pixel_count) orelse return error.NoMappedGpuResults,
        };
    }
    const visible = images[@backingInt(Case.visible)];
    const visible_selected = images[@backingInt(Case.visible_selected)];
    const hidden = images[@backingInt(Case.hidden)];
    const selected = images[@backingInt(Case.hidden_selected)];
    const reference = images[@backingInt(Case.hidden_reference)];
    // Adding occluded-only rendering cannot change any visible surface or depth.
    try std.testing.expectEqualSlices([4]u8, visible.pixels, visible_selected.pixels);
    try std.testing.expectEqualSlices(f32, visible.depths, visible_selected.depths);
    // Shared storage offsets select precisely the same rails as a separate batch.
    try std.testing.expectEqualSlices([4]u8, reference.pixels, selected.pixels);
    var visible_count: usize = 0;
    var ghost_count: usize = 0;
    var quarter_blend_count: usize = 0;
    for (visible.pixels, visible.depths, hidden.pixels, hidden.depths, selected.pixels, selected.depths, reference.depths) |solid, visible_depth, absent, absent_depth, ghost, ghost_depth, reference_depth| {
        try std.testing.expectEqual(background, absent);
        try std.testing.expectEqual(@as(f32, 0.75), absent_depth);
        try std.testing.expectEqual(@as(f32, 0.75), ghost_depth);
        try std.testing.expectEqual(@as(f32, 0.75), reference_depth);
        if (visible_depth > 0) visible_count += 1;
        if (!std.meta.eql(ghost, background)) {
            ghost_count += 1;
            try std.testing.expectEqual(@as(u8, 255), ghost[3]);
            // Isolated yellow rail fragments blend at alpha .25. Some overlapping
            // rails legitimately accumulate more than one translucent fragment.
            if (solid[0] > background[0] and solid[1] > background[1]) {
                var quarter_blend = true;
                for (0..3) |channel| {
                    const expected = 0.25 * @as(f32, @floatFromInt(solid[channel])) + 0.75 * @as(f32, @floatFromInt(background[channel]));
                    if (@abs(@as(f32, @floatFromInt(ghost[channel])) - expected) > 2) quarter_blend = false;
                }
                if (quarter_blend) quarter_blend_count += 1;
            }
        }
    }
    try std.testing.expect(visible_count > 100);
    try std.testing.expect(ghost_count > 20 and ghost_count < pixel_count / 10);
    try std.testing.expect(quarter_blend_count > 5);

    const work_visible = images[@backingInt(Case.work_visible)];
    const work_hidden = images[@backingInt(Case.work_hidden)];
    var paint_pixels: [4]usize = @splat(0);
    var black_stripes: [4]usize = @splat(0);
    var ghost_pixels: [4]usize = @splat(0);
    var gauge_pixels: usize = 0;
    for (work_visible.pixels, work_hidden.pixels, work_hidden.depths, 0..) |pixel, ghost, hidden_depth, index| {
        try std.testing.expectEqual(@as(f32, 0.75), hidden_depth);
        const x = index % side;
        const y = index / side;
        if (y < 46) {
            if (pixel[1] > 180 and pixel[2] > 235) gauge_pixels += 1;
            try std.testing.expectEqual(background, ghost);
            continue;
        }
        const region: usize = if (x < 29) 0 else if (x < 58) 1 else if (x < 86) 2 else 3;
        if (!std.meta.eql(ghost, background)) ghost_pixels[region] += 1;
        if (pixel[0] < 20 and pixel[1] < 20 and pixel[2] < 20) black_stripes[region] += 1;
        const paint = switch (region) {
            0 => pixel[0] > 120 and pixel[1] > 100 and pixel[2] < 45,
            1 => pixel[1] > 115 and pixel[0] < pixel[1] / 2 and pixel[2] < 50,
            2 => pixel[0] > 55 and pixel[0] == pixel[1] and pixel[1] == pixel[2],
            3 => pixel[1] > 80 and pixel[2] > 120 and pixel[0] < pixel[2] / 2,
            else => unreachable,
        };
        if (paint) paint_pixels[region] += 1;
    }
    for (paint_pixels, black_stripes, ghost_pixels) |paint, dark, ghost| {
        try std.testing.expect(paint > 5 and dark > 5 and ghost > 5);
    }
    try std.testing.expect(gauge_pixels > 5);

    const coverage_hidden = images[@backingInt(Case.coverage_hidden)];
    const coverage_unselected = images[@backingInt(Case.coverage_unselected)];
    var coverage_pixels: usize = 0;
    for (coverage_hidden.pixels, coverage_unselected.pixels, coverage_hidden.depths) |ghost, absent, depth_value| {
        try std.testing.expectEqual(background, absent);
        try std.testing.expectEqual(@as(f32, 0.75), depth_value);
        if (!std.meta.eql(ghost, background)) coverage_pixels += 1;
    }
    try std.testing.expect(coverage_pixels > 100 and coverage_pixels < pixel_count / 4);
}

const BlockType = @import("voxel/voxel_chunk.zig").BlockType;
const WorldLayout = @import("world_layout.zig").WorldLayout;

fn checkCachedMiniatures(gctx: *zgpu.GraphicsContext, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    const device = gctx.device;
    var atlas_layout = @import("bind_group_layouts/regular.zig").RegularBindGroupLayout.init(gctx, .tvdim_2d);
    defer atlas_layout.deinit(gctx);
    var reference = blueprint.Renderer.initWithAllocator(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm, allocator);
    defer reference.deinit(gctx);
    var renderer = blueprint.Renderer.initWithAllocator(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm, allocator);
    defer renderer.deinit(gctx);
    const extent = wgpu.Extent3D{ .width = 1, .height = 1, .depth_or_array_layers = 1 };
    const atlas = device.createTexture(.{ .size = extent, .format = .rgba8_unorm_srgb, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer atlas.release();
    const atlas_view = atlas.createView(.{});
    defer atlas_view.release();
    const sampler = device.createSampler(.{});
    defer sampler.release();
    const entries = [_]wgpu.BindGroupEntry{ .{ .binding = 0, .texture_view = atlas_view, .size = 0 }, .{ .binding = 1, .sampler = sampler, .size = 0 } };
    const atlas_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(atlas_layout.bind_group_layout_handle).?, .entries = &entries, .entry_count = entries.len });
    defer atlas_binding.release();
    gctx.queue.writeTexture(.{ .texture = atlas }, .{ .bytes_per_row = 4, .rows_per_image = 1 }, extent, u8, &.{ 255, 255, 255, 255 });
    const target = PreviewTarget.init(device);
    defer target.deinit();
    var dynamic: std.ArrayList(blueprint.Instance) = .empty;
    defer dynamic.deinit(allocator);
    var extras: std.ArrayList(blueprint.Instance) = .empty;
    defer extras.deinit(allocator);
    const visible = [_]blueprint.ChunkId{ 0, 1 };
    var pair_index: usize = 0;
    for (preview_scenes, 0..) |scene, scene_index| {
        const layout = try WorldLayout.init(.{ .size_in_chunks = scene.size_in_chunks });
        const camera = previewCamera(&layout, scene);
        const origin = previewOriginCell(scene.origin);
        var chunk: @Vector(3, i32) = undefined;
        var next_chunk: @Vector(3, i32) = undefined;
        var cells: [2]blueprint.MiniatureCell = undefined;
        for (&cells, 0..) |*cell, index| {
            const position = origin + blueprint.Cell{ @intCast(index), 0, 0 };
            inline for (0..3) |axis| {
                cell.local[axis] = @intCast(@mod(position[axis], 32));
                next_chunk[axis] = @intCast(@divFloor(position[axis], 32));
            }
            if (WorldLayout.wrap_x) next_chunk[0] = @intCast(@as(u32, @bitCast(next_chunk[0])) & layout.id_masks[0]);
            if (index == 0) chunk = next_chunk;
            cell.material = @backingInt(if (index == 0) BlockType.planks else BlockType.rebar);
        }
        const split = !@reduce(.And, chunk == next_chunk);
        const revision: u64 = @intCast(scene_index + 1);
        try renderer.replaceMiniatureChunk(gctx, 0, chunk, revision, cells[0..if (split) 1 else 2]);
        try renderer.replaceMiniatureChunk(gctx, 1, next_chunk, revision, if (split) cells[1..] else &.{});
        try std.testing.expectEqual(@as(u32, 2), renderer.miniatureCacheStats().cached_instances);
        dynamic.clearRetainingCapacity();
        extras.clearRetainingCapacity();
        for (0..2) |index| try dynamic.append(allocator, blueprint.blockInstance(&camera, origin + blueprint.Cell{ @intCast(index), 0, 0 }, if (index == 0) .planks else .rebar, true, false));
        try blueprint.appendFrame(&extras, allocator, &camera, origin, .{ 2, 2, 2 });
        try extras.append(allocator, blueprint.blockInstance(&camera, origin + blueprint.Cell{ 4, 2, 0 }, .dirt, false, true));
        try dynamic.appendSlice(allocator, extras.items);
        const clear_depth: f32 = if (scene_index % 2 == 0) 0 else 0.75;
        try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, 2, null, false, allocator, clear_depth, pair_index * 2);
        const ids = try renderer.visibleMiniatures(&camera);
        try target.drawWithMiniatures(gctx, &renderer, atlas_binding, &camera, extras.items, 0, null, false, allocator, clear_depth, pair_index * 2 + 1, ids);
        pair_index += 1;
        const stats = renderer.miniatureCacheStats();
        try std.testing.expect(stats.counters_enabled);
        // A repeated publication key does not inspect cells or upload source.
        try renderer.replaceMiniatureChunk(gctx, 0, chunk, revision, &.{.{ .local = .{ 99, 99, 99 }, .material = 0 }});
        var moved = camera;
        moved.chunk[0] +%= 1;
        try target.drawWithMiniatures(gctx, &renderer, atlas_binding, &moved, &.{}, null, null, false, allocator, 0, null, &visible);
        try std.testing.expectEqual(stats.cache_builds, renderer.miniatureCacheStats().cache_builds);
        try std.testing.expectEqual(stats.source_upload_bytes, renderer.miniatureCacheStats().source_upload_bytes);
    }

    // Replacement, failure, empty removal, unload and ID reuse happen before
    // readback waits, exercising release of resources still referenced by draws.
    renderer.clearMiniatures(gctx);
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const camera = previewCamera(&layout, preview_scenes[0]);
    const original = [_]blueprint.MiniatureCell{.{ .local = .{ 0, 0, 0 }, .material = @backingInt(BlockType.planks) }};
    const replacement = [_]blueprint.MiniatureCell{.{ .local = .{ 1, 0, 0 }, .material = @backingInt(BlockType.rebar) }};
    for (0..4) |stage| {
        switch (stage) {
            0 => try renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 100, &original),
            1 => try renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 101, &replacement),
            2 => try std.testing.expectError(error.InvalidMiniatureChunk, renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 102, &.{.{ .local = .{ 32, 0, 0 }, .material = 10 }})),
            3 => try renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 101, &.{}), // Empty removes even with the same revision.
            else => unreachable,
        }
        try std.testing.expectEqual(@as(u32, if (stage == 3) 0 else 1), renderer.miniatureChunkCount(0));
        dynamic.clearRetainingCapacity();
        if (stage != 3) try dynamic.append(allocator, blueprint.blockInstance(&camera, if (stage == 0) .{ 128, 128, 128 } else .{ 129, 128, 128 }, if (stage == 0) .planks else .rebar, true, false));
        try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, null, null, false, allocator, 0, pair_index * 2);
        try target.drawWithMiniatures(gctx, &renderer, atlas_binding, &camera, &.{}, null, null, false, allocator, 0, pair_index * 2 + 1, &visible);
        pair_index += 1;
    }
    try renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 110, &original);
    renderer.removeMiniatureChunk(gctx, 0);
    renderer.removeMiniatureChunk(gctx, 0);
    try std.testing.expectEqual(@as(u32, 0), renderer.miniatureChunkCount(0));
    // Unload/clear must allow an ID and revision to refer to fresh source data.
    try renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 110, &replacement);
    renderer.clearMiniatures(gctx);
    try renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 110, &original);
    try std.testing.expectEqual(@as(u32, 1), renderer.miniatureChunkCount(0));
    try std.testing.expectError(error.MiniatureCapacityExceeded, target.drawWithMiniaturesLimit(gctx, &renderer, atlas_binding, &camera, &.{}, null, null, false, allocator, 0, null, &.{0}, 0));
    try std.testing.expectError(error.InvalidMiniatureChunk, renderer.replaceMiniatureChunk(gctx, 0, .{ 4, 4, 4 }, 111, &.{.{ .local = .{ 0, 0, 0 }, .material = 0 }}));
    try std.testing.expectEqual(@as(u32, 1), renderer.miniatureChunkCount(0));

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var allocation_failure = blueprint.Renderer.initWithAllocator(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm, failing.allocator());
    defer allocation_failure.deinit(gctx);
    try std.testing.expectError(error.OutOfMemory, allocation_failure.replaceMiniatureChunk(gctx, 2, .{ 4, 4, 4 }, 1, &original));
    try std.testing.expectEqual(@as(u64, 0), allocation_failure.miniatureCacheStats().source_upload_bytes);
    try std.testing.expectEqual(@as(u32, 0), allocation_failure.miniatureCacheStats().cached_chunks);

    // A full cache can replace an existing source without counting it twice.
    // Shrinking releases capacity immediately for another resident chunk.
    renderer.clearMiniatures(gctx);
    const chunk_volume = 32 * 32 * 32;
    const dense = try allocator.alloc(blueprint.MiniatureCell, chunk_volume);
    defer allocator.free(dense);
    for (dense, 0..) |*cell, index| cell.* = .{ .local = .{ @intCast(index % 32), @intCast((index / 32) % 32), @intCast(index / (32 * 32)) }, .material = @backingInt(BlockType.planks) };
    const dense_chunk_count = (blueprint.capacity + chunk_volume - 1) / chunk_volume;
    for (0..dense_chunk_count) |index| {
        const count = @min(chunk_volume, blueprint.capacity - index * chunk_volume);
        try renderer.replaceMiniatureChunk(gctx, @intCast(index), .{ @intCast(index), 4, 4 }, 1000, dense[0..count]);
    }
    try std.testing.expectEqual(@as(u32, blueprint.capacity), renderer.miniatureCacheStats().cached_instances);
    var dense_ids: [dense_chunk_count]blueprint.ChunkId = undefined;
    for (&dense_ids, 0..) |*id, i| id.* = @intCast(i);
    const fitted = renderer.fitMiniatureChunks(&dense_ids, blueprint.capacity - blueprint.frame_instance_count);
    try std.testing.expectEqual(dense_chunk_count - 1, fitted.len);
    for (fitted, 0..) |id, expected| try std.testing.expectEqual(expected, id);
    try std.testing.expectError(error.MiniatureCapacityExceeded, renderer.replaceMiniatureChunk(gctx, dense_chunk_count, .{ 0, 0, 0 }, 1000, &original));
    const last_count = blueprint.capacity - (dense_chunk_count - 1) * chunk_volume;
    try std.testing.expectError(error.MiniatureCapacityExceeded, renderer.replaceMiniatureChunk(gctx, dense_chunk_count - 1, .{ dense_chunk_count - 1, 4, 4 }, 1001, dense));
    try std.testing.expectEqual(@as(u32, last_count), renderer.miniatureChunkCount(dense_chunk_count - 1));
    try std.testing.expectEqual(@as(u32, blueprint.capacity), renderer.miniatureCacheStats().cached_instances);
    try renderer.replaceMiniatureChunk(gctx, 0, .{ 0, 4, 4 }, 1001, dense);
    try std.testing.expectEqual(@as(u32, blueprint.capacity), renderer.miniatureCacheStats().cached_instances);
    try renderer.replaceMiniatureChunk(gctx, 0, .{ 0, 4, 4 }, 1002, dense[0..1]);
    try renderer.replaceMiniatureChunk(gctx, dense_chunk_count, .{ 0, 0, 0 }, 1000, &original);
    try std.testing.expectEqual(@as(u32, blueprint.capacity - chunk_volume + 2), renderer.miniatureCacheStats().cached_instances);
    renderer.clearMiniatures(gctx);
    // @min(capacity, usize) narrows its inferred result to u21. Keep buffer
    // byte arithmetic wide: a valid 320k dynamic batch previously wrapped its
    // allocation to zero in ReleaseFast (and overflowed in checked builds).
    const large = try allocator.alloc(blueprint.Instance, 320_000);
    defer allocator.free(large);
    @memset(large, .{ .position = .{ 10000, 10000, 10000, 0 }, .scale = .{ 0.25, 0.25, 0.25, 0 }, .material = .{ @backingInt(BlockType.planks), 0, 0, 0 } });
    large[0] = blueprint.blockInstance(&camera, .{ 128, 128, 128 }, .planks, true, false);
    large[1] = blueprint.blockInstance(&camera, .{ 129, 128, 128 }, .rebar, true, false);
    try target.draw(gctx, &reference, atlas_binding, &camera, large[0..2], null, null, false, allocator, 0, pair_index * 2);
    try target.draw(gctx, &renderer, atlas_binding, &camera, large, null, null, false, allocator, 0, pair_index * 2 + 1);
    try std.testing.expect(renderer.allocated_capacity >= large.len);
    pair_index += 1;
    mapping.* = .{};
    target.readback.mapAsync(.{ .read = true }, 0, image_bytes * 4 * pair_index, callbacks.MapResponse.callback, mapping);
    defer target.readback.unmap();
    try callbacks.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    for (0..pair_index) |index| {
        errdefer std.debug.print("cached miniature readback mismatch in pair {d}\n", .{index});
        const expected = try target.image(index * 2);
        const actual = try target.image(index * 2 + 1);
        try std.testing.expectEqualSlices([4]u8, expected.pixels, actual.pixels);
        try std.testing.expectEqualSlices(f32, expected.depths, actual.depths);
        if (index == 0) {
            var changed: usize = 0;
            for (expected.pixels) |pixel| if (!std.meta.eql(pixel, background)) {
                changed += 1;
            };
            try std.testing.expect(changed > 4);
        }
    }
}

const PreviewScene = struct {
    origin: [3]u32,
    camera_chunk: @Vector(3, i32),
    size_in_chunks: [3]u32 = .{ 8, 8, 8 },
    depth_axis: ?u2 = null,
};
const preview_scenes = [_]PreviewScene{
    .{ .origin = .{ 128, 128, 128 }, .camera_chunk = .{ 4, 4, 4 } },
    .{ .origin = .{ 128, 128, 128 }, .camera_chunk = .{ 4, 4, 4 } }, // Stable warm draw.
    .{ .origin = .{ 130, 129, 128 }, .camera_chunk = .{ 4, 4, 4 } },
    .{ .origin = .{ 159, 128, 128 }, .camera_chunk = .{ 5, 4, 4 } }, // Chunk transition.
    .{ .origin = .{ 255, 128, 128 }, .camera_chunk = .{ 7, 4, 4 } }, // World seam.
    .{ .origin = .{ 159, 128, 128 }, .camera_chunk = .{ 0, 4, 4 } }, // Positive half-period tie.
    .{ .origin = .{ 255, 128, 128 }, .camera_chunk = .{ 4, 4, 4 } }, // Negative half-period tie.
    .{ .origin = .{ (1 << 31) - 32, 128, 128 }, .camera_chunk = .{ (1 << 26) - 1, 4, 4 }, .size_in_chunks = .{ 1 << 26, 8, 8 } },
    .{ .origin = .{ (1 << 31) - 1, 128, 128 }, .camera_chunk = .{ (1 << 26) - 1, 4, 4 }, .size_in_chunks = .{ 1 << 26, 8, 8 } },
    .{ .origin = .{ 0, 128, 128 }, .camera_chunk = .{ std.math.minInt(i32), 4, 4 }, .depth_axis = if (WorldLayout.wrap_x) null else 0 },
    .{ .origin = .{ 255, 128, 128 }, .camera_chunk = .{ std.math.maxInt(i32), 4, 4 }, .depth_axis = if (WorldLayout.wrap_x) null else 0 },
    .{ .origin = .{ 128, 128, 128 }, .camera_chunk = .{ 4, std.math.minInt(i32), 4 }, .depth_axis = 1 },
    .{ .origin = .{ 128, 128, 128 }, .camera_chunk = .{ 4, std.math.maxInt(i32), 4 }, .depth_axis = 1 },
    .{ .origin = .{ 128, 128, 128 }, .camera_chunk = .{ 4, 4, std.math.minInt(i32) }, .depth_axis = 2 },
    .{ .origin = .{ 128, 128, 128 }, .camera_chunk = .{ 4, 4, std.math.maxInt(i32) }, .depth_axis = 2 },
};
const preview_pair_count = preview_scenes.len * 4 + 6;

/// Submit before the next draw can overwrite renderer uniforms or dynamic instances.
const PreviewTarget = struct {
    color: wgpu.Texture,
    color_view: wgpu.TextureView,
    depth: wgpu.Texture,
    depth_view: wgpu.TextureView,
    readback: wgpu.Buffer,

    fn init(device: wgpu.Device) PreviewTarget {
        const extent = wgpu.Extent3D{ .width = side, .height = side, .depth_or_array_layers = 1 };
        const color = device.createTexture(.{ .size = extent, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
        const depth = device.createTexture(.{ .size = extent, .format = .depth32_float, .usage = .{ .render_attachment = true, .copy_src = true } });
        return .{
            .color = color,
            .color_view = color.createView(.{}),
            .depth = depth,
            .depth_view = depth.createView(.{}),
            .readback = device.createBuffer(.{ .size = image_bytes * 4 * preview_pair_count, .usage = .{ .copy_dst = true, .map_read = true } }),
        };
    }

    fn deinit(self: PreviewTarget) void {
        self.readback.release();
        self.depth_view.release();
        self.depth.release();
        self.color_view.release();
        self.color.release();
    }

    fn draw(self: PreviewTarget, gctx: *zgpu.GraphicsContext, renderer: *blueprint.Renderer, atlas: wgpu.BindGroup, camera: *const Camera, instances: []const blueprint.Instance, selected_start: ?u32, preview: ?blueprint.Preview, cached: bool, allocator: std.mem.Allocator, clear_depth: f32, capture_index: ?usize) !void {
        return self.drawWithMiniatures(gctx, renderer, atlas, camera, instances, selected_start, preview, cached, allocator, clear_depth, capture_index, null);
    }

    fn drawWithMiniatures(self: PreviewTarget, gctx: *zgpu.GraphicsContext, renderer: *blueprint.Renderer, atlas: wgpu.BindGroup, camera: *const Camera, instances: []const blueprint.Instance, selected_start: ?u32, preview: ?blueprint.Preview, cached: bool, allocator: std.mem.Allocator, clear_depth: f32, capture_index: ?usize, miniature_ids: ?[]const blueprint.ChunkId) !void {
        return self.drawWithMiniaturesLimit(gctx, renderer, atlas, camera, instances, selected_start, preview, cached, allocator, clear_depth, capture_index, miniature_ids, blueprint.capacity - @as(u32, @intCast(instances.len)));
    }

    fn drawWithMiniaturesLimit(self: PreviewTarget, gctx: *zgpu.GraphicsContext, renderer: *blueprint.Renderer, atlas: wgpu.BindGroup, camera: *const Camera, instances: []const blueprint.Instance, selected_start: ?u32, preview: ?blueprint.Preview, cached: bool, allocator: std.mem.Allocator, clear_depth: f32, capture_index: ?usize, miniature_ids: ?[]const blueprint.ChunkId, miniature_limit: u32) !void {
        const encoder = gctx.device.createCommandEncoder(null);
        defer encoder.release();
        const attachments = [_]wgpu.RenderPassColorAttachment{.{ .view = self.color_view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 32.0 / 255.0, .g = 64.0 / 255.0, .b = 96.0 / 255.0, .a = 1 } }};
        const pass = encoder.beginRenderPass(.{
            .color_attachments = &attachments,
            .color_attachment_count = attachments.len,
            .depth_stencil_attachment = &.{ .view = self.depth_view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = clear_depth },
        });
        defer pass.release();
        var draw_error: ?anyerror = null;
        if (cached) {
            renderer.drawWithPreview(gctx, pass, atlas, camera, instances, selected_start, allocator, preview) catch |err| {
                draw_error = err;
            };
        } else {
            renderer.draw(gctx, pass, atlas, camera, instances, selected_start);
        }
        if (miniature_ids) |ids| renderer.drawMiniatures(gctx, pass, atlas, camera, ids, miniature_limit) catch |err| {
            draw_error = err;
        };
        pass.end();
        if (capture_index) |index| {
            const extent = wgpu.Extent3D{ .width = side, .height = side, .depth_or_array_layers = 1 };
            const offset = index * 2 * image_bytes;
            encoder.copyTextureToBuffer(.{ .texture = self.color }, .{ .buffer = self.readback, .layout = .{ .offset = offset, .bytes_per_row = side * 4, .rows_per_image = side } }, extent);
            encoder.copyTextureToBuffer(.{ .texture = self.depth, .aspect = .depth_only }, .{ .buffer = self.readback, .layout = .{ .offset = offset + image_bytes, .bytes_per_row = side * 4, .rows_per_image = side } }, extent);
        }
        const command = encoder.finish(null);
        defer command.release();
        gctx.queue.submit(&.{command});
        if (draw_error) |err| return err;
    }

    fn image(self: PreviewTarget, index: usize) !Image {
        const offset = index * 2 * image_bytes;
        return .{
            .pixels = self.readback.getConstMappedRange([4]u8, offset, pixel_count) orelse return error.NoMappedGpuResults,
            .depths = self.readback.getConstMappedRange(f32, offset + image_bytes, pixel_count) orelse return error.NoMappedGpuResults,
        };
    }
};

fn previewCamera(layout: *const WorldLayout, scene: PreviewScene) Camera {
    var camera = Camera.init(layout, 1);
    camera.chunk = scene.camera_chunk;
    const anchor = blueprint.blockInstance(&camera, previewOriginCell(scene.origin), .planks, false, false).position;
    if (scene.depth_axis) |depth_axis| {
        // At signed camera limits one block is smaller than the f32 spacing on
        // that axis. Project the other two axes onto the screen and retain the
        // distant axis in depth: an overflowing signed delta visibly changes
        // depth without relying on subpixel geometry or huge cancellation.
        const a = (@as(usize, depth_axis) + 1) % 3;
        const b = (@as(usize, depth_axis) + 2) % 3;
        camera.clip_from_world_chunked = .{ @splat(0), @splat(0), @splat(0), @splat(0) };
        camera.clip_from_world_chunked[a][0] = 0.24;
        camera.clip_from_world_chunked[b][0] = 0.06;
        camera.clip_from_world_chunked[b][1] = 0.28;
        camera.clip_from_world_chunked[depth_axis][2] = -0x1p-38;
        camera.clip_from_world_chunked[3] = .{ -0.7 - anchor[a] * 0.24 - anchor[b] * 0.06, -0.6 - anchor[b] * 0.28, 0.5, 1 };
        return camera;
    }
    camera.clip_from_world_chunked = zmath.identity();
    camera.clip_from_world_chunked[0] = .{ 0.24, 0, 0, 0 };
    camera.clip_from_world_chunked[1] = .{ 0, 0.28, 0, 0 };
    camera.clip_from_world_chunked[2] = .{ 0.06, 0.04, 0.05, 0 };
    camera.clip_from_world_chunked[3] = .{ -0.75 - anchor[0] * 0.24 - anchor[2] * 0.06, -0.65 - anchor[1] * 0.28 - anchor[2] * 0.04, 0.25 - anchor[2] * 0.05, 1 };
    return camera;
}

fn previewOriginCell(origin: [3]u32) blueprint.Cell {
    return .{ origin[0], origin[1], origin[2] };
}

/// Independent reference: rotate cell offsets, then let the existing full-cell
/// instance path perform CPU chunk-relative and wrapping calculations.
fn appendPreviewReference(list: *std.ArrayList(blueprint.Instance), allocator: std.mem.Allocator, camera: *const Camera, preview: blueprint.Preview) !void {
    const origin = preview.origin.?;
    for (preview.cells, 0..) |material, index| {
        if (material == .none) continue;
        const x: u32 = @intCast(index % preview.size[0]);
        const y: u32 = @intCast((index / preview.size[0]) % preview.size[1]);
        const z: u32 = @intCast(index / (@as(usize, preview.size[0]) * preview.size[1]));
        const rotated: [3]u32 = switch (preview.rotation) {
            0 => .{ x, y, z },
            1 => .{ y, preview.size[0] - 1 - x, z },
            2 => .{ preview.size[0] - 1 - x, preview.size[1] - 1 - y, z },
            3 => .{ preview.size[1] - 1 - y, x, z },
        };
        const cell: blueprint.Cell = .{
            @as(i64, origin[0]) + rotated[0],
            @as(i64, origin[1]) + rotated[1],
            @as(i64, origin[2]) + rotated[2],
        };
        try list.append(allocator, blueprint.blockInstance(camera, cell, material, false, false));
    }
}

fn checkLongFrameEnd(gctx: *zgpu.GraphicsContext, renderer: *blueprint.Renderer, atlas: wgpu.BindGroup, target: PreviewTarget, pair_index: *usize) !void {
    const allocator = std.testing.allocator;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    var camera = Camera.init(&layout, 1);
    camera.chunk = .{ 5, 4, 4 }; // Storage X160: the box ends nearby at X158.
    camera.clip_from_world_chunked = zmath.identity();
    camera.clip_from_world_chunked[0][0] = 0.5;
    camera.clip_from_world_chunked[1][1] = 0.5;
    camera.clip_from_world_chunked[2] = .{ 0.12, 0.08, 0.08, 0 };
    camera.clip_from_world_chunked[3] = .{ 1.4, -0.5, 0.25, 1 };
    var actual: std.ArrayList(blueprint.Instance) = .empty;
    defer actual.deinit(allocator);
    var expected: std.ArrayList(blueprint.Instance) = .empty;
    defer expected.deinit(allocator);
    const miniature = blueprint.blockInstance(&camera, .{ 157, 128, 128 }, .planks, true, false);
    try std.testing.expectEqual(@as(f32, -3 + 0.375), miniature.position[0]);
    try std.testing.expectEqual(@as(f32, -2), blueprint.blockInstance(&camera, .{ 158, 128, 128 }, .planks, false, false).position[0]);
    try actual.append(allocator, miniature);
    try blueprint.appendFrame(&actual, allocator, &camera, .{ 159, 129, 128 }, .{ 1, 1, 1 });
    try expected.appendSlice(allocator, actual.items);
    const selected_start: u32 = @intCast(actual.items.len);
    const size: [3]u32 = .{ 127, 2, 1 };
    try blueprint.appendFrame(&actual, allocator, &camera, .{ 31, 128, 128 }, size);
    // Construct the same continuous box at zero, then explicitly translate its
    // minimum to 31 - 160 = -129. Only the supported nearby end is in view.
    var zero_camera = Camera.init(&layout, 1);
    zero_camera.chunk = @splat(0);
    try blueprint.appendFrame(&expected, allocator, &zero_camera, .{ 0, 0, 0 }, size);
    for (expected.items[selected_start..]) |*rail| rail.position[0] -= 129;
    try std.testing.expectEqual(@as(u32, 12), blueprint.frame_instance_count);
    try std.testing.expectEqual(@as(u32, 13), selected_start);
    try std.testing.expectEqual(@as(usize, 12), actual.items.len - selected_start);
    try std.testing.expectEqual(actual.items.len, expected.items.len);
    for ([_]f32{ 0, 0.75 }) |clear_depth| {
        try target.draw(gctx, renderer, atlas, &camera, expected.items, selected_start, null, false, allocator, clear_depth, pair_index.* * 2);
        try target.draw(gctx, renderer, atlas, &camera, actual.items, selected_start, null, false, allocator, clear_depth, pair_index.* * 2 + 1);
        pair_index.* += 1;
    }
}

fn checkCachedPreview(gctx: *zgpu.GraphicsContext, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    const device = gctx.device;
    var atlas_layout = @import("bind_group_layouts/regular.zig").RegularBindGroupLayout.init(gctx, .tvdim_2d);
    defer atlas_layout.deinit(gctx);
    var reference = blueprint.Renderer.init(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm);
    defer reference.deinit(gctx);
    var renderer = blueprint.Renderer.init(gctx, atlas_layout.bind_group_layout_handle, .rgba8_unorm);
    defer renderer.deinit(gctx);

    // Every atlas tile has an asymmetric pattern, so rotating block vertices/UVs
    // together with cell offsets cannot accidentally pass a white-atlas test.
    const atlas_side = 256;
    var texels: [atlas_side * atlas_side][4]u8 = undefined;
    for (&texels, 0..) |*texel, index| {
        const x = index % atlas_side;
        const y = index / atlas_side;
        texel.* = .{ @intCast(32 + (13 * x + 3 * y) % 192), @intCast(32 + (5 * x + 17 * y) % 192), @intCast(32 + (19 * x + 7 * y) % 192), 255 };
    }
    const atlas_extent = wgpu.Extent3D{ .width = atlas_side, .height = atlas_side, .depth_or_array_layers = 1 };
    const atlas = device.createTexture(.{ .size = atlas_extent, .format = .rgba8_unorm_srgb, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer atlas.release();
    const atlas_view = atlas.createView(.{});
    defer atlas_view.release();
    const sampler = device.createSampler(.{});
    defer sampler.release();
    const entries = [_]wgpu.BindGroupEntry{ .{ .binding = 0, .texture_view = atlas_view, .size = 0 }, .{ .binding = 1, .sampler = sampler, .size = 0 } };
    const atlas_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(atlas_layout.bind_group_layout_handle).?, .entries = &entries, .entry_count = entries.len });
    defer atlas_binding.release();
    gctx.queue.writeTexture(.{ .texture = atlas }, .{ .bytes_per_row = atlas_side * 4, .rows_per_image = atlas_side }, atlas_extent, [4]u8, &texels);
    const target = PreviewTarget.init(device);
    defer target.deinit();
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const cells = [_]BlockType{ .planks, .none, .dirt, .tree_trunk, .rebar, .none, .none, .sand, .reinforced_concrete, .planks, .none, .packed_dirt };
    var preview = blueprint.Preview{ .definition_id = 10, .generation = 20, .size = .{ 3, 2, 2 }, .cells = &cells, .target_count = 8, .rotation = 0 };
    var dynamic: std.ArrayList(blueprint.Instance) = .empty;
    defer dynamic.deinit(allocator);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var pair_index: usize = 0;
    for (0..4) |rotation| {
        preview.rotation = @intCast(rotation);
        for (preview_scenes) |scene| {
            preview.origin = scene.origin;
            const scene_layout = try WorldLayout.init(.{ .size_in_chunks = scene.size_in_chunks });
            const camera = previewCamera(&scene_layout, scene);
            dynamic.clearRetainingCapacity();
            var miniature = blueprint.blockInstance(&camera, previewOriginCell(scene.origin), .planks, true, false);
            miniature.position[0] += 4;
            miniature.position[1] += 1;
            try dynamic.append(allocator, miniature);
            const frame_size: [3]u32 = if (rotation & 1 == 0) preview.size else .{ preview.size[1], preview.size[0], preview.size[2] };
            try blueprint.appendFrame(&dynamic, allocator, &camera, previewOriginCell(scene.origin), frame_size);
            const extras = dynamic.items.len;
            try appendPreviewReference(&dynamic, allocator, &camera, preview);
            try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, 1, null, false, allocator, 0, pair_index * 2);
            try target.draw(gctx, &renderer, atlas_binding, &camera, dynamic.items[0..extras], 1, preview, true, if (pair_index == 0) allocator else failing.allocator(), 0, pair_index * 2 + 1);
            const stats = renderer.previewCacheStats();
            try std.testing.expect(stats.counters_enabled);
            try std.testing.expectEqual(@as(u64, 1), stats.cache_builds);
            try std.testing.expectEqual(@as(u64, 8 * 16), stats.source_upload_bytes);
            try std.testing.expectEqual(@as(u64, 0), stats.cache_releases);
            try std.testing.expectEqual(@as(u32, 8), stats.cached_instances);
            pair_index += 1;
        }
    }

    try checkLongFrameEnd(gctx, &reference, atlas_binding, target, &pair_index);

    const camera = previewCamera(&layout, preview_scenes[0]);
    preview.origin = preview_scenes[0].origin;
    preview.rotation = 0;
    dynamic.clearRetainingCapacity();
    try appendPreviewReference(&dynamic, allocator, &camera, preview);
    // A cached preview also draws when there are no dynamic instances at all.
    try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, null, null, false, allocator, 0, pair_index * 2);
    try target.draw(gctx, &renderer, atlas_binding, &camera, &.{}, null, preview, true, failing.allocator(), 0, pair_index * 2 + 1);
    pair_index += 1;
    dynamic.clearRetainingCapacity();
    try dynamic.append(allocator, blueprint.blockInstance(&camera, .{ 132, 132, 128 }, .planks, true, false));
    try blueprint.appendFrame(&dynamic, allocator, &camera, .{ 128, 128, 128 }, preview.size);
    // Cached preview must never enter the selected rails' faint occluded pass.
    try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, 1, null, false, allocator, 0.75, pair_index * 2);
    try target.draw(gctx, &renderer, atlas_binding, &camera, dynamic.items, 1, preview, true, failing.allocator(), 0.75, pair_index * 2 + 1);
    pair_index += 1;
    // An unavailable origin hides geometry while retaining the cached source.
    preview.origin = null;
    try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, 1, null, false, allocator, 0, pair_index * 2);
    try target.draw(gctx, &renderer, atlas_binding, &camera, dynamic.items, 1, preview, true, failing.allocator(), 0, pair_index * 2 + 1);
    pair_index += 1;
    try std.testing.expectEqual(@as(usize, preview_pair_count - 1), pair_index);
    try std.testing.expectEqual(@as(u64, 1), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 8 * 16), renderer.previewCacheStats().source_upload_bytes);
    try std.testing.expectEqual(@as(u32, 8), renderer.previewCacheStats().cached_instances);
    try std.testing.expect(!failing.has_induced_failure);

    // Definition and scene-generation changes independently invalidate one cache.
    preview.origin = preview_scenes[0].origin;
    preview.definition_id += 1;
    try target.draw(gctx, &renderer, atlas_binding, &camera, &.{}, null, preview, true, allocator, 0, null);
    try std.testing.expectEqual(@as(u64, 2), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 1), renderer.previewCacheStats().cache_releases);
    preview.generation += 1;
    try target.draw(gctx, &renderer, atlas_binding, &camera, &.{}, null, preview, true, allocator, 0, null);
    try std.testing.expectEqual(@as(u64, 3), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 3 * 8 * 16), renderer.previewCacheStats().source_upload_bytes);
    try std.testing.expectEqual(@as(u64, 2), renderer.previewCacheStats().cache_releases);
    for (0..2) |_| try target.draw(gctx, &renderer, atlas_binding, &camera, &.{}, null, null, true, failing.allocator(), 0, null);
    try std.testing.expectEqual(@as(u32, 0), renderer.previewCacheStats().cached_instances);
    try std.testing.expectEqual(@as(u64, 3), renderer.previewCacheStats().cache_releases);
    try target.draw(gctx, &renderer, atlas_binding, &camera, &.{}, null, preview, true, allocator, 0, null);
    try std.testing.expectEqual(@as(u64, 4), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 4 * 8 * 16), renderer.previewCacheStats().source_upload_bytes);
    try std.testing.expectEqual(@as(u32, 8), renderer.previewCacheStats().cached_instances);

    // Replacement allocation failure clears the previous definition before
    // rendering dynamic miniatures/rails; it cannot leave an old preview behind.
    preview.generation += 1;
    try target.draw(gctx, &reference, atlas_binding, &camera, dynamic.items, 1, null, false, allocator, 0, pair_index * 2);
    try std.testing.expectError(error.OutOfMemory, target.draw(gctx, &renderer, atlas_binding, &camera, dynamic.items, 1, preview, true, failing.allocator(), 0, pair_index * 2 + 1));
    pair_index += 1;
    try std.testing.expectEqual(@as(usize, preview_pair_count), pair_index);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(u64, 4), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 4), renderer.previewCacheStats().cache_releases);
    try std.testing.expectEqual(@as(u32, 0), renderer.previewCacheStats().cached_instances);

    var budget_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var oversized = preview;
    oversized.target_count = blueprint.capacity + 1;
    try std.testing.expectError(error.PreviewCapacityExceeded, target.draw(gctx, &renderer, atlas_binding, &camera, dynamic.items, 1, oversized, true, budget_allocator.allocator(), 0, null));
    try std.testing.expect(!budget_allocator.has_induced_failure);
    try std.testing.expectEqual(@as(u64, 4), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 4), renderer.previewCacheStats().cache_releases);
    try std.testing.expectEqual(@as(u32, 0), renderer.previewCacheStats().cached_instances);
    // Recover after both errors and leave a live cache for the deinit leak check.
    try target.draw(gctx, &renderer, atlas_binding, &camera, &.{}, null, preview, true, allocator, 0, null);
    try std.testing.expectEqual(@as(u64, 5), renderer.previewCacheStats().cache_builds);
    try std.testing.expectEqual(@as(u64, 5 * 8 * 16), renderer.previewCacheStats().source_upload_bytes);
    try std.testing.expectEqual(@as(u32, 8), renderer.previewCacheStats().cached_instances);

    mapping.* = .{};
    target.readback.mapAsync(.{ .read = true }, 0, image_bytes * 4 * preview_pair_count, callbacks.MapResponse.callback, mapping);
    defer target.readback.unmap();
    try callbacks.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    for (0..preview_pair_count) |index| {
        errdefer std.debug.print("cached blueprint readback mismatch in pair {d} (rotation {d}, scene {d})\n", .{ index, index / preview_scenes.len, index % preview_scenes.len });
        const expected = try target.image(index * 2);
        const actual = try target.image(index * 2 + 1);
        try std.testing.expectEqualSlices([4]u8, expected.pixels, actual.pixels);
        try std.testing.expectEqualSlices(f32, expected.depths, actual.depths);
        var changed: usize = 0;
        for (expected.pixels) |pixel| if (!std.meta.eql(pixel, background)) {
            changed += 1;
        };
        try std.testing.expect(changed > 20);
        if (index == preview_scenes.len * 4 + 1 or index == preview_pair_count - 3) for (actual.depths) |depth| try std.testing.expectEqual(@as(f32, 0.75), depth);
    }
}
