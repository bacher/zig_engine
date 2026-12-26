//! Depth-tested world items, independent of gameplay and blueprints.
const GPU_Mat = @import("gpu_types.zig").GPU_Mat;
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const camera_depth = @import("camera_depth.zig");
const zmath = @import("zmath");
const Camera = @import("camera.zig").Camera;
const Frustum = @import("frustum.zig").Frustum;
const BlockType = @import("voxel/voxel_chunk.zig").BlockType;
const chunks = @import("chunk_utils.zig");
const food_container = @import("food_container.zig");
const display_color = @import("display_color.zig");
const GPU_DisplaySettings = display_color.GPU_DisplaySettings;

pub const side: f32 = 0.5;
pub const vertex_count: u32 = 36;
pub const shader = @embedFile("shaders/voxel/block_geometry.wgsl") ++ food_container.shader ++ display_color.shader ++ @embedFile("shaders/voxel/material_color.wgsl") ++ @embedFile("shaders/cargo.wgsl");

pub const GPU_Instance = extern struct {
    center: [3]f32,
    material: u32,
};
pub const GPU_Transform = extern struct {
    clip_from_chunk: GPU_Mat,
    display: GPU_DisplaySettings,
    _padding: [2]u32 = .{ 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(GPU_Instance) == 16);
    std.debug.assert(@offsetOf(GPU_Instance, "material") == 12);
    std.debug.assert(@sizeOf(GPU_Transform) == 80);
    std.debug.assert(@offsetOf(GPU_Transform, "display") == 64);
}

/// Storage-space center, including lifted X from the shared flight segment.
/// Reduce to a camera-relative chunk before any narrowing conversion.
pub fn cubeInstance(camera: *const Camera, center: [3]f64, material: BlockType) GPU_Instance {
    var chunk: @Vector(3, i32) = undefined;
    var local: [3]f64 = undefined;
    inline for (0..3) |axis| {
        const coordinate = @floor(center[axis] / chunks.CHUNK_SIZE);
        chunk[axis] = @intFromFloat(coordinate);
        local[axis] = center[axis] - coordinate * chunks.CHUNK_SIZE;
    }
    const delta = camera.layout.getChunkDelta(chunk, camera.chunk);
    var result: GPU_Instance = .{ .center = undefined, .material = @backingInt(material) };
    inline for (0..3) |axis| result.center[axis] = @floatCast(@as(f64, @floatFromInt(delta[axis])) * chunks.CHUNK_SIZE + local[axis]);
    return result;
}

pub fn foodContainerInstance(camera: *const Camera, center: [3]f64, material: BlockType, fill_level: u4) GPU_Instance {
    var instance = cubeInstance(camera, center, material);
    instance.material = food_container.materialWithFill(material, fill_level);
    return instance;
}

fn visibleWithSide(frustum: *const Frustum, instance: GPU_Instance, width: f32) bool {
    const center: zmath.Vec = .{ instance.center[0], instance.center[1], instance.center[2], 1 };
    const half: zmath.Vec = .{ width / 2, width / 2, width / 2, 0 };
    return frustum.classify(center - half, center + half) != .outside;
}

/// Conservative world-frustum AABB test. No terrain or world cache is read.
pub fn visibleInFrustum(frustum: *const Frustum, instance: GPU_Instance) bool {
    return visibleWithSide(frustum, instance, side);
}

pub fn foodContainerVisible(frustum: *const Frustum, instance: GPU_Instance) bool {
    return visibleWithSide(frustum, instance, 1.0);
}

pub fn visible(camera: *const Camera, instance: GPU_Instance) bool {
    return visibleInFrustum(&Frustum.init(camera.clip_from_world_chunked), instance);
}

pub const Renderer = struct {
    pub const Geometry = enum { cube, food_container };

    layout: zgpu.BindGroupLayoutHandle,
    uniform: zgpu.BufferHandle,
    instances: zgpu.BufferHandle,
    binding: zgpu.BindGroupHandle,
    pipeline: zgpu.RenderPipelineHandle,
    vertices: u32,
    allocated_capacity: usize = 1,

    pub fn init(gctx: *zgpu.GraphicsContext, atlas_layout: zgpu.BindGroupLayoutHandle, format: wgpu.TextureFormat) Renderer {
        return initGeometry(gctx, atlas_layout, format, .cube);
    }

    pub fn initFoodContainers(gctx: *zgpu.GraphicsContext, atlas_layout: zgpu.BindGroupLayoutHandle, format: wgpu.TextureFormat) Renderer {
        return initGeometry(gctx, atlas_layout, format, .food_container);
    }

    fn initGeometry(gctx: *zgpu.GraphicsContext, atlas_layout: zgpu.BindGroupLayoutHandle, format: wgpu.TextureFormat, geometry: Geometry) Renderer {
        const layout = gctx.createBindGroupLayout(&.{
            zgpu.bufferEntry(0, .{ .vertex = true, .fragment = geometry == .food_container }, .uniform, false, @sizeOf(GPU_Transform)),
            zgpu.bufferEntry(1, .{ .vertex = true }, .read_only_storage, false, @sizeOf(GPU_Instance)),
        });
        const uniform = gctx.createBuffer(.{ .label = "cargo camera", .usage = .{ .uniform = true, .copy_dst = true }, .size = @sizeOf(GPU_Transform) });
        const instances = gctx.createBuffer(.{ .label = "visible cargo cubes", .usage = .{ .storage = true, .copy_dst = true }, .size = @sizeOf(GPU_Instance) });
        const binding = gctx.createBindGroup(layout, &.{
            .{ .binding = 0, .buffer_handle = uniform, .size = @sizeOf(GPU_Transform) },
            .{ .binding = 1, .buffer_handle = instances, .size = @sizeOf(GPU_Instance) },
        });
        const pipeline_layout = gctx.createPipelineLayout(&.{ layout, atlas_layout });
        defer gctx.releaseResource(pipeline_layout);
        const module = zgpu.createWgslShaderModule(gctx.device, shader, "cargo cubes");
        defer module.release();
        const targets = [_]wgpu.ColorTargetState{.{ .format = format }};
        const pipeline = gctx.createRenderPipeline(pipeline_layout, .{
            .label = "cargo cubes",
            .primitive = .{ .topology = .triangle_list, .front_face = .ccw, .cull_mode = .back },
            .depth_stencil = &camera_depth.opaque_inclusive,
            .vertex = .{ .module = module, .entry_point = switch (geometry) {
                .cube => "vs",
                .food_container => "foodContainerVs",
            } },
            .fragment = &.{ .module = module, .entry_point = switch (geometry) {
                .cube => "fs",
                .food_container => "foodContainerFs",
            }, .targets = &targets, .target_count = targets.len },
        });
        return .{ .layout = layout, .uniform = uniform, .instances = instances, .binding = binding, .pipeline = pipeline, .vertices = switch (geometry) {
            .cube => vertex_count,
            .food_container => food_container.vertex_count,
        } };
    }

    pub fn deinit(self: Renderer, gctx: *zgpu.GraphicsContext) void {
        gctx.releaseResource(self.pipeline);
        gctx.releaseResource(self.binding);
        gctx.releaseResource(self.instances);
        gctx.releaseResource(self.uniform);
        gctx.releaseResource(self.layout);
    }

    /// One upload and draw on the existing world-depth pass. The buffer belongs
    /// only to cargo, so simultaneous blueprint uploads cannot overwrite it.
    pub fn draw(self: *Renderer, gctx: *zgpu.GraphicsContext, pass: wgpu.RenderPassEncoder, atlas: wgpu.BindGroup, camera: *const Camera, values: []const GPU_Instance) !void {
        try self.drawWithDisplay(gctx, pass, atlas, camera, values, .{});
    }

    pub fn drawWithDisplay(self: *Renderer, gctx: *zgpu.GraphicsContext, pass: wgpu.RenderPassEncoder, atlas: wgpu.BindGroup, camera: *const Camera, values: []const GPU_Instance, display: GPU_DisplaySettings) !void {
        if (values.len == 0) return;
        if (values.len > self.allocated_capacity) {
            var limits: wgpu.SupportedLimits = .{};
            if (!gctx.device.getLimits(&limits)) return error.DeviceLimitsUnavailable;
            const maximum: usize = @intCast(@min(limits.limits.max_buffer_size, limits.limits.max_storage_buffer_binding_size) / @sizeOf(GPU_Instance));
            if (values.len > maximum or values.len > std.math.maxInt(u32)) return error.CargoCapacityExceeded;
            const capacity = @min(maximum, std.math.ceilPowerOfTwoAssert(usize, values.len));
            const instances = gctx.createBuffer(.{ .label = "visible cargo cubes", .usage = .{ .storage = true, .copy_dst = true }, .size = @sizeOf(GPU_Instance) * capacity });
            const binding = gctx.createBindGroup(self.layout, &.{
                .{ .binding = 0, .buffer_handle = self.uniform, .size = @sizeOf(GPU_Transform) },
                .{ .binding = 1, .buffer_handle = instances, .size = @sizeOf(GPU_Instance) * capacity },
            });
            gctx.releaseResource(self.binding);
            gctx.releaseResource(self.instances);
            self.instances = instances;
            self.binding = binding;
            self.allocated_capacity = capacity;
        }
        const transform: GPU_Transform = .{ .clip_from_chunk = GPU_Mat.init(camera.clip_from_world_chunked), .display = display };
        gctx.queue.writeBuffer(gctx.lookupResource(self.uniform).?, 0, GPU_Transform, &.{transform});
        gctx.queue.writeBuffer(gctx.lookupResource(self.instances).?, 0, GPU_Instance, values);
        pass.setPipeline(gctx.lookupResource(self.pipeline).?);
        pass.setBindGroup(0, gctx.lookupResource(self.binding).?, null);
        pass.setBindGroup(1, atlas, null);
        pass.draw(self.vertices, @intCast(values.len), 0, 0);
    }
};

test "cargo cubes retain fractional storage centers near large coordinates and the wrapped seam" {
    const WorldLayout = @import("world_layout.zig").WorldLayout;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 1 << 24, 4, 4 } });
    var camera = Camera.init(&layout, 1);
    for ([_]f64{ 0, 1 << 25, -(1 << 25) }) |offset| {
        camera.updatePosition(.{ offset + 0.125, 0.25, 0.5 });
        const center: [3]f64 = .{ offset + @as(f64, @floatFromInt(layout.origin_chunk[0])) * 32 + 0.625, 64.75, 64.875 };
        const instance = cubeInstance(&camera, center, .crushed_stone);
        try std.testing.expectEqual([3]f32{ 0.625, 0.75, 0.875 }, instance.center);
        try std.testing.expectEqual(@backingInt(BlockType.crushed_stone), instance.material);
    }
    if (comptime WorldLayout.wrap_x) {
        camera.updatePosition(.{ -@as(f64, @floatFromInt(layout.size_in_blocks[0])) / 2 + 0.125, 0, 0 });
        const instance = cubeInstance(&camera, .{ @as(f64, @floatFromInt(layout.size_in_blocks[0])) + 0.625, 64.75, 64.875 }, .planks);
        try std.testing.expectEqual([3]f32{ 0.625, 0.75, 0.875 }, instance.center);
    }
}

test "cargo cubes use the ordinary world frustum without a far plane" {
    const layout = try @import("world_layout.zig").WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var camera = Camera.init(&layout, 1);
    camera.updatePosition(.{ 0, 0, 0 });
    try std.testing.expect(visible(&camera, cubeInstance(&camera, .{ 64, 72, 64 }, .planks)));
    try std.testing.expect(!visible(&camera, cubeInstance(&camera, .{ 64, 56, 64 }, .planks)));
    try std.testing.expect(visible(&camera, cubeInstance(&camera, .{ 64, 364, 64 }, .planks)));
    try std.testing.expect(!visible(&camera, cubeInstance(&camera, .{ 74, 72, 64 }, .planks)));
}

test "finite frustum retains the far face accepted by shader clip rounding" {
    const layout = try @import("world_layout.zig").WorldLayout.init(.{ .size_in_chunks = .{ 64, 64, 32 } });
    var camera = Camera.init(&layout, 1);
    camera.updatePosition(.{ 0, 0, 0 });
    const finite_projection = zmath.perspectiveFovRh(std.math.pi / 4.0, 1, 0.01, 200);
    camera.clip_from_world_chunked = zmath.mul(camera.view_from_world_chunked, finite_projection);
    // The old unpadded center/radius test rejected this cube even though its
    // closest face rounds to z == w in the shader's clip transform.
    const instance: GPU_Instance = .{ .center = .{ 0, 200.46550, 0 }, .material = @backingInt(BlockType.planks) };
    const closest_corner = zmath.mul(zmath.Vec{ -side / 2, instance.center[1] - side / 2, -side / 2, 1 }, camera.clip_from_world_chunked);
    try std.testing.expectEqual(closest_corner[3], closest_corner[2]);
    try std.testing.expect(@abs(closest_corner[0]) <= closest_corner[3] and @abs(closest_corner[1]) <= closest_corner[3] and closest_corner[2] >= 0);
    const frustum = Frustum.init(camera.clip_from_world_chunked);
    try std.testing.expect(visibleInFrustum(&frustum, instance));
    try std.testing.expect(!visibleInFrustum(&frustum, .{ .center = .{ 0, 300, 0 }, .material = instance.material }));
}
