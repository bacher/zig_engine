const std = @import("std");
const math = std.math;

const gltf_loader = @import("gltf_loader");
const zmath = @import("zmath");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const types = @import("../types.zig");
const load_buffer = @import("../load_buffer.zig");
const load_texture = @import("../load_texture.zig");

pub const BillboardMode = @import("../object_render_transform.zig").BillboardMode;

pub const ModelDescriptorOptions = struct {
    mesh_y_up: bool = false,
    billboard_mode: BillboardMode = .none,
    color_texture_fallback: ?*const types.TextureDescriptor = null,
};

pub const ModelDescriptor = struct {
    // model: gltf_loader.GltfLoader,
    position: types.BufferDescriptor,
    normal: types.BufferDescriptor,
    texcoord: types.BufferDescriptor,
    joints: types.BufferDescriptor,
    weights: types.BufferDescriptor,
    index: types.BufferDescriptor,
    color_texture: types.TextureDescriptor,
    /// Material textures are owned; fallback descriptors are borrowed.
    owns_color_texture: bool = false,
    geometry_bounds: types.GeometryBounds,
    has_skin: bool,
    options: ModelDescriptorOptions,

    pub fn init(
        gctx: *zgpu.GraphicsContext,
        allocator: std.mem.Allocator,
        loader: *const gltf_loader.GltfLoader,
        object: *const gltf_loader.SceneObject,
        options: ModelDescriptorOptions,
    ) !ModelDescriptor {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        const mesh = object.mesh.?;

        const buffers = try loader.loadModelBuffers(arena_allocator, mesh);
        defer buffers.deinit(arena_allocator);

        const positions_buffer_info = try load_buffer.loadBufferIntoGpu(gctx, .vertex, buffers.positions);
        errdefer positions_buffer_info.deinit(gctx);
        const normal_buffer_info = try load_buffer.loadBufferIntoGpu(gctx, .vertex, buffers.normals);
        errdefer normal_buffer_info.deinit(gctx);
        const texcoord_buffer_info = try load_buffer.loadBufferIntoGpu(gctx, .vertex, buffers.texcoord);
        errdefer texcoord_buffer_info.deinit(gctx);
        const joints_buffer_info = try load_buffer.loadBufferIntoGpu(gctx, .vertex, try getJointBuffer(arena_allocator, buffers));
        errdefer joints_buffer_info.deinit(gctx);
        const weights_buffer_info = try load_buffer.loadBufferIntoGpu(gctx, .vertex, try getWeightBuffer(arena_allocator, buffers));
        errdefer weights_buffer_info.deinit(gctx);
        const index_buffer_info = try load_buffer.loadBufferIntoGpu(gctx, .index, buffers.indexes);
        errdefer index_buffer_info.deinit(gctx);

        const material = loader.getObjectMaterial(object);
        var color_texture: types.TextureDescriptor = undefined;
        var owns_color_texture = false;

        if (try loader.loadMaterialTextureData(material)) |image| {
            defer @constCast(&image).deinit();
            // TODO: Do not load the same texture several times. Add cache?
            color_texture = try load_texture.loadTextureIntoGpu(
                gctx,
                allocator,
                image,
                .{ .generate_mipmaps = image.width == image.height, .srgb = true },
            );
            owns_color_texture = true;
        } else if (options.color_texture_fallback) |fallback| {
            color_texture = fallback.*;
        } else {
            return error.NoColorTexture;
        }

        const offset_bounds = getGeometryBoundsOffset(mesh.geometry_bounds);

        return ModelDescriptor{
            // .model = model,
            .position = positions_buffer_info,
            .normal = normal_buffer_info,
            .texcoord = texcoord_buffer_info,
            .joints = joints_buffer_info,
            .weights = weights_buffer_info,
            .index = index_buffer_info,
            .color_texture = color_texture,
            .owns_color_texture = owns_color_texture,
            .geometry_bounds = .{
                .min = arrayF64to32(mesh.geometry_bounds.min),
                .max = arrayF64to32(mesh.geometry_bounds.max),
                .origin_radius = calcBoundingRadius(mesh.geometry_bounds),
                .offset = offset_bounds.offset,
                .radius = offset_bounds.radius,
            },
            .has_skin = object.skin != null,
            .options = options,
        };
    }

    pub fn deinit(self: ModelDescriptor, gctx: *zgpu.GraphicsContext) void {
        self.position.deinit(gctx);
        self.normal.deinit(gctx);
        self.texcoord.deinit(gctx);
        self.joints.deinit(gctx);
        self.weights.deinit(gctx);
        self.index.deinit(gctx);
        if (self.owns_color_texture) self.color_texture.deinit(gctx);
    }
};

fn getJointBuffer(
    allocator: std.mem.Allocator,
    buffers: gltf_loader.ModelBuffers,
) !gltf_loader.ModelBuffer {
    const vertex_count = buffers.positions.elements_count;
    const joints = try allocator.alloc([4]u32, vertex_count);

    if (buffers.joints) |joint_buffer| {
        if (joint_buffer.elements_count != vertex_count) {
            return error.InvalidJointBufferLength;
        }

        switch (joint_buffer.type) {
            .u8 => {
                const source = try joint_buffer.asTypedSlice([4]u8);
                for (source, 0..) |joint, index| {
                    joints[index] = .{
                        @intCast(joint[0]),
                        @intCast(joint[1]),
                        @intCast(joint[2]),
                        @intCast(joint[3]),
                    };
                }
            },
            .u16 => {
                const source = try joint_buffer.asTypedSlice([4]u16);
                for (source, 0..) |joint, index| {
                    joints[index] = .{
                        @intCast(joint[0]),
                        @intCast(joint[1]),
                        @intCast(joint[2]),
                        @intCast(joint[3]),
                    };
                }
            },
            .u32 => {
                const source = try joint_buffer.asTypedSlice([4]u32);
                std.mem.copyForwards([4]u32, joints, source);
            },
            else => return error.UnsupportedJointBufferType,
        }
    } else {
        for (joints) |*joint| {
            joint.* = .{ 0, 0, 0, 0 };
        }
    }

    const bytes = std.mem.sliceAsBytes(joints);
    return .{
        .type = .u32,
        .component_number = 4,
        .elements_count = vertex_count,
        .byte_length = @intCast(bytes.len),
        .buffer = bytes,
    };
}

fn getWeightBuffer(
    allocator: std.mem.Allocator,
    buffers: gltf_loader.ModelBuffers,
) !gltf_loader.ModelBuffer {
    const vertex_count = buffers.positions.elements_count;

    if (buffers.weights) |weight_buffer| {
        if (weight_buffer.elements_count != vertex_count) {
            return error.InvalidWeightBufferLength;
        }

        return weight_buffer;
    }

    const weights = try allocator.alloc([4]f32, vertex_count);
    for (weights) |*weight| {
        weight.* = .{ 1, 0, 0, 0 };
    }

    const bytes = std.mem.sliceAsBytes(weights);
    return .{
        .type = .float,
        .component_number = 4,
        .elements_count = vertex_count,
        .byte_length = @intCast(bytes.len),
        .buffer = bytes,
    };
}

fn arrayF64to32(input: [3]f64) @Vector(3, f32) {
    return .{
        @floatCast(input[0]),
        @floatCast(input[1]),
        @floatCast(input[2]),
    };
}

fn calcBoundingRadius(geometry_bounds: gltf_loader.GeometryBounds) f32 {
    const min = geometry_bounds.min;
    const max = geometry_bounds.max;

    const x = @max(@abs(min[0]), @abs(max[0]));
    const y = @max(@abs(min[1]), @abs(max[1]));
    const z = @max(@abs(min[2]), @abs(max[2]));

    return len(.{ x, y, z });
}

fn convertToZUp(offset: zmath.Vec) zmath.Vec {
    return .{
        offset[0],
        -offset[2],
        offset[1],
        offset[3],
    };
}

fn getGeometryBoundsOffset(bounds: gltf_loader.GeometryBounds) struct {
    offset: zmath.Vec,
    radius: f32,
} {
    const x_radius = (bounds.max[0] - bounds.min[0]) / 2;
    const y_radius = (bounds.max[1] - bounds.min[1]) / 2;
    const z_radius = (bounds.max[2] - bounds.min[2]) / 2;

    return .{
        .offset = convertToZUp(.{
            @floatCast(bounds.min[0] + x_radius),
            @floatCast(bounds.min[1] + y_radius),
            @floatCast(bounds.min[2] + z_radius),
            0,
        }),
        .radius = len(.{
            x_radius,
            y_radius,
            z_radius,
        }),
    };
}

fn len(vec: [3]f64) f32 {
    return @floatCast(
        math.sqrt(vec[0] * vec[0] + vec[1] * vec[1] + vec[2] * vec[2]),
    );
}
