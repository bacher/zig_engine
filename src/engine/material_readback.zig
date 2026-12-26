//! Execute production material appearance code against a transparent atlas sample.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const voxel = @import("voxel/voxel_chunk.zig");
const readback = @import("world_coordinate_readback.zig");

const material_sample_count = (@backingInt(voxel.RenderMaterial.plain_concrete) + 1) * 6;
const compute = std.fmt.comptimePrint(
    "const material_sample_count = {d}u;\nconst toolbox_material = {d}u;\n",
    .{ material_sample_count, @backingInt(voxel.RenderMaterial.toolbox) },
) ++
    \\struct MaterialResult { color: vec4f, uv: vec2f, padding: vec2f, }
    \\@group(0) @binding(0) var<storage, read_write> results: array<MaterialResult>;
    \\@compute @workgroup_size(1)
    \\fn main(@builtin(global_invocation_id) id: vec3u) {
    \\    if id.x >= material_sample_count {
    \\        let points = array<vec2f, 5>(vec2f(0.5, 0.7), vec2f(0.25, 0.31), vec2f(0.5, 0.35), vec2f(0.5, 0.5), vec2f(0.5, 0.29));
    \\        let sides = array<u32, 5>(2u, 2u, 5u, 5u, 2u);
    \\        let p = id.x - material_sample_count;
    \\        let uv = points[p] * ATLAS_SLOT;
    \\        results[id.x] = MaterialResult(materialColor(vec2u(toolbox_material, sides[p]), vec4f(0.0), uv), uv, vec2f(0.0));
    \\        return;
    \\    }
    \\    let material = id.x / 6u;
    \\    let side = id.x % 6u;
    \\    results[id.x] = MaterialResult(materialColor(vec2u(material, side), vec4f(0.2, 0.4, 0.6, 0.0), getUv(side, 2u, material)), getUv(side, 2u, material), vec2f(0.0));
    \\}
;
const Result = extern struct { color: [4]f32, uv: [2]f32, padding: [2]f32 };

pub fn check(device: wgpu.Device, mapping: *readback.MapResponse) !void {
    const count: usize = material_sample_count;
    const result_count = count + 5;
    const bytes = result_count * @sizeOf(Result);
    const source = @embedFile("shaders/voxel/block_geometry.wgsl") ++ @embedFile("shaders/color_space.wgsl") ++ @embedFile("shaders/voxel/material_color.wgsl") ++ compute;
    const shader = zgpu.createWgslShaderModule(device, source, "material_readback");
    defer shader.release();
    const pipeline = device.createComputePipeline(.{ .compute = .{ .module = shader, .entry_point = "main" } });
    defer pipeline.release();
    const layout = pipeline.getBindGroupLayout(0);
    defer layout.release();
    const output = device.createBuffer(.{ .size = bytes, .usage = .{ .storage = true, .copy_src = true } });
    defer output.release();
    const mapped = device.createBuffer(.{ .size = bytes, .usage = .{ .map_read = true, .copy_dst = true } });
    defer mapped.release();
    const entries = [_]wgpu.BindGroupEntry{.{ .binding = 0, .buffer = output, .size = bytes }};
    const bindings = device.createBindGroup(.{ .layout = layout, .entry_count = entries.len, .entries = &entries });
    defer bindings.release();
    const queue = device.getQueue();
    defer queue.release();
    const encoder = device.createCommandEncoder(null);
    defer encoder.release();
    const pass = encoder.beginComputePass(null);
    defer pass.release();
    pass.setPipeline(pipeline);
    pass.setBindGroup(0, bindings, null);
    pass.dispatchWorkgroups(result_count, 1, 1);
    pass.end();
    encoder.copyBufferToBuffer(output, 0, mapped, 0, bytes);
    const commands = encoder.finish(null);
    defer commands.release();
    queue.submit(&.{commands});
    mapping.* = .{};
    mapped.mapAsync(.{ .read = true }, 0, bytes, readback.MapResponse.callback, mapping);
    defer mapped.unmap();
    try readback.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    const results = mapped.getConstMappedRange(Result, 0, result_count) orelse return error.NoMappedGpuResults;
    for (results[0..count], 0..) |result, i| {
        const material = i / 6;
        const side = i % 6;
        if (material == @backingInt(voxel.RenderMaterial.water)) {
            try std.testing.expectEqual(@as(f32, 1), result.color[3]);
            try std.testing.expect(result.color[2] > result.color[1] and result.color[1] > result.color[0]);
        } else if (material == @backingInt(voxel.RenderMaterial.leaves)) {
            try std.testing.expectEqual(@as(f32, 1), result.color[3]);
            try std.testing.expect(result.color[1] > result.color[0] and result.color[1] > result.color[2]);
        } else if (material >= @backingInt(voxel.RenderMaterial.metal_ore) and material <= @backingInt(voxel.RenderMaterial.deeprock)) {
            try std.testing.expectEqual(@as(f32, 1), result.color[3]);
        } else if (material == @backingInt(voxel.RenderMaterial.toolbox)) {
            try std.testing.expectEqual(@as(f32, 1), result.color[3]);
        } else if (material == @backingInt(voxel.RenderMaterial.cement)) {
            try std.testing.expectEqual(@as(f32, 1), result.color[3]);
            try std.testing.expect(result.color[0] > result.color[1] and result.color[1] > result.color[2]);
            try std.testing.expectEqual([2]f32{ 0, 0 }, result.uv);
        } else if (material == @backingInt(voxel.RenderMaterial.plain_concrete)) {
            try std.testing.expectEqual(@as(f32, 1), result.color[3]);
            try std.testing.expect(result.color[2] - result.color[0] < 0.15);
            try std.testing.expectEqual([2]f32{ 0.046875, 0 }, result.uv);
        } else {
            try std.testing.expectEqual(@as(f32, 0), result.color[3]);
        }
        if (material == @backingInt(voxel.RenderMaterial.grass_steppe) and side == 5) {
            try std.testing.expect(result.color[0] > result.color[1] and result.color[1] > result.color[2]);
        }
        if (material == @backingInt(voxel.RenderMaterial.grass_frozen)) {
            const expected: [2]f32 = if (side == 5) .{ 0, 4 * 0.046875 } else .{ 2 * 0.046875, 0 };
            try std.testing.expectEqualSlices(f32, &expected, &result.uv);
        }
    }
    const body = results[count].color;
    const latch = results[count + 1].color;
    const handle = results[count + 2].color;
    const lid = results[count + 3].color;
    const seam = results[count + 4].color;
    try std.testing.expect(body[0] > body[1] * 4 and body[0] > body[2] * 4);
    try std.testing.expect(latch[0] > 0.48 and latch[1] > 0.48 and latch[2] > 0.48);
    try std.testing.expect(handle[0] < 0.015 and handle[1] < 0.015 and handle[2] < 0.015);
    try std.testing.expect(lid[0] > body[0]);
    try std.testing.expect(seam[0] < body[0] / 2);
}
