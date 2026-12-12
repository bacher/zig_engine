//! Conservative bounds in an object's origin chunk, never absolute-world f32.
const std = @import("std");
const zm = @import("zmath");
const world = @import("world_math.zig");
const Transform = @import("chunk_transform.zig").GPU_ChunkTransform;
const View = @import("chunk_visibility.zig").View;

pub const Pass = enum { camera, shadow };
pub const Local = struct { min: @Vector(3, f32), max: @Vector(3, f32) };

pub const Sphere = struct {
    center: world.Vec,
    radius: f64,

    /// Asset authors guarantee every skinned vertex in every animation remains
    /// inside this sphere in mesh space. Its rest-pose center is never inflated
    /// or recentered; only its radius is multiplied by exactly 1.5.
    pub fn animated(local: Local) Sphere {
        const lo: @Vector(3, f64) = local.min;
        const hi: @Vector(3, f64) = local.max;
        const center = (lo + hi) * @as(@Vector(3, f64), @splat(0.5));
        const half = (hi - lo) * @as(@Vector(3, f64), @splat(0.5));
        return .{ .center = .{ center[0], center[1], center[2], 0 }, .radius = @sqrt(@reduce(.Add, half * half)) * 1.5 };
    }
};

pub const Bounds = struct {
    /// Wrapping must select the origin's image, even when the bounds' center
    /// lies across the antipode. This is the chunk used by relativePosition WGSL.
    chunk: world.ChunkCoords,
    lo: zm.Vec,
    hi: zm.Vec,

    pub fn init(transform: Transform, local: Local, options: struct { animated: bool = false, billboard: bool = false }) Bounds {
        const matrix = world.fromFloat32(@bitCast(transform.chunk_from_model));
        const sphere = Sphere.animated(local);
        const half: world.Vec = .{
            (@as(f64, local.max[0]) - local.min[0]) * 0.5,
            (@as(f64, local.max[1]) - local.min[1]) * 0.5,
            (@as(f64, local.max[2]) - local.min[2]) * 0.5,
            0,
        };
        const center = world.matApply(matrix, sphere.center);
        var extent: world.Vec = @splat(0);
        var magnitude = @abs(matrix[3]);
        var column_norm: f64 = 0;
        var row_sums: world.Vec = @splat(0);
        inline for (0..3) |axis| {
            const column = matrix[axis];
            extent += if (options.animated) column * column else @abs(column) * @as(world.Vec, @splat(half[axis]));
            magnitude += @abs(column) * @as(world.Vec, @splat(@abs(sphere.center[axis]) + if (options.animated) sphere.radius else half[axis]));
            row_sums += @abs(column);
            column_norm = @max(column_norm, @reduce(.Add, @abs(column)));
        }
        if (options.animated) extent = @sqrt(extent) * @as(world.Vec, @splat(sphere.radius));

        var low = matrix[3] + center - extent;
        var high = matrix[3] + center + extent;
        if (options.billboard) {
            // The static box's farthest point is a corner. An animated sphere
            // becomes an ellipsoid; sqrt(norm1 * normInf) bounds its stretch,
            // including nonuniform scale, reflection, and shear in the basis.
            var radius: f64 = 0;
            if (options.animated) {
                radius = @sqrt(@reduce(.Add, center * center)) + sphere.radius * @sqrt(column_norm * @reduce(.Max, row_sums));
            } else {
                for (0..8) |corner| {
                    var vertex: world.Vec = @splat(0);
                    inline for (0..3) |axis| vertex[axis] = if (corner & (@as(usize, 1) << axis) != 0) local.max[axis] else local.min[axis];
                    const point = world.matApply(matrix, vertex);
                    radius = @max(radius, @sqrt(@reduce(.Add, point * point)));
                }
            }
            low = matrix[3] - @as(world.Vec, @splat(radius));
            high = matrix[3] + @as(world.Vec, @splat(radius));
            magnitude = @abs(matrix[3]) + @as(world.Vec, @splat(radius));
        }
        // Enclose f32 matrix/vertex arithmetic (including camera-dependent
        // billboard rotations) and outward narrowing of these f64 intervals.
        const allowance = @max(magnitude, @as(world.Vec, @splat(std.math.floatMin(f32)))) * @as(world.Vec, @splat(32 * std.math.floatEps(f32)));
        var lo: zm.Vec = @floatCast(low - allowance);
        var hi: zm.Vec = @floatCast(high + allowance);
        lo[3] = 0;
        hi[3] = 0;
        return .{ .chunk = transform.getChunkCoords(), .lo = lo, .hi = hi };
    }

    pub fn visible(self: *const Bounds, view: *const View) bool {
        const offset = view.chunkOffset(self.chunk);
        return view.classify(self.lo + offset, self.hi + offset) != .outside;
    }
};
