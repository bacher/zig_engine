//! Exercise the production skinned normal transform with scaled joint bases.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const callbacks = @import("world_coordinate_readback.zig");

const source = @embedFile("shaders/basic/skinned_normal.wgsl") ++
    \\@group(0) @binding(0) var<storage, read_write> normals: array<vec4f, 4>;
    \\
    \\fn scale(x: f32, y: f32, z: f32) -> mat3x3f {
    \\    return mat3x3f(vec3f(x, 0, 0), vec3f(0, y, 0), vec3f(0, 0, z));
    \\}
    \\
    \\@compute @workgroup_size(1)
    \\fn main() {
    \\    let oblique = normalize(vec3f(1.0, 1.0, 0.0));
    \\    normals[0] = vec4f(transformSkinnedNormal(scale(4, 1, 2), oblique), 0.0);
    \\    normals[1] = vec4f(transformSkinnedNormal(scale(-4, 1, 2), oblique), 0.0);
    \\    normals[2] = vec4f(transformSkinnedNormal(scale(4, 1, 0), normalize(vec3f(1.0, 0.0, 1.0))), 0.0);
    \\    normals[3] = vec4f(transformSkinnedNormal(scale(0, 0, 0), oblique), 0.0);
    \\}
;

pub fn check(device: wgpu.Device, mapping: *callbacks.MapResponse) !void {
    const expected = [4][4]f32{
        .{ 0.24253563, 0.9701425, 0.0, 0.0 },
        .{ -0.24253563, 0.9701425, 0.0, 0.0 },
        .{ 0.0, 0.0, 1.0, 0.0 },
        .{ 0.70710677, 0.70710677, 0.0, 0.0 },
    };
    const size = @sizeOf(@TypeOf(expected));
    const shader = zgpu.createWgslShaderModule(device, source, "skinned normal readback");
    defer shader.release();
    const pipeline = device.createComputePipeline(.{ .compute = .{ .module = shader, .entry_point = "main" } });
    defer pipeline.release();
    const layout = pipeline.getBindGroupLayout(0);
    defer layout.release();
    const output = device.createBuffer(.{ .size = size, .usage = .{ .storage = true, .copy_src = true } });
    defer output.release();
    const readback = device.createBuffer(.{ .size = size, .usage = .{ .copy_dst = true, .map_read = true } });
    defer readback.release();
    const bindings = device.createBindGroup(.{
        .layout = layout,
        .entries = &.{.{ .binding = 0, .buffer = output, .size = size }},
        .entry_count = 1,
    });
    defer bindings.release();
    const encoder = device.createCommandEncoder(null);
    defer encoder.release();
    const pass = encoder.beginComputePass(null);
    defer pass.release();
    pass.setPipeline(pipeline);
    pass.setBindGroup(0, bindings, null);
    pass.dispatchWorkgroups(1, 1, 1);
    pass.end();
    encoder.copyBufferToBuffer(output, 0, readback, 0, size);
    const commands = encoder.finish(null);
    defer commands.release();
    const queue = device.getQueue();
    defer queue.release();
    queue.submit(&.{commands});
    readback.mapAsync(.{ .read = true }, 0, size, callbacks.MapResponse.callback, mapping);
    defer readback.unmap();
    try callbacks.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    const result = readback.getConstMappedRange([4]f32, 0, expected.len) orelse return error.NoMappedGpuResults;
    for (expected, result) |want, actual| {
        for (want, actual) |target, value| try std.testing.expectApproxEqAbs(target, value, 1e-6);
    }
}
