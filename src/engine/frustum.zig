const std = @import("std");
const zmath = @import("zmath");

const BoundBox = @import("./bound_box.zig").BoundBox;
const utils = @import("./utils.zig");

pub const Relation = enum { outside, intersecting, inside };

/// Precomputed conservative AABB classifier for perspective or orthographic
/// WebGPU clip transforms. Bounds must use the transform's coordinate frame;
/// callers handle world origins and wrapping before classification.
pub const Frustum = struct {
    planes: [6]Plane,

    const Plane = struct {
        equation: zmath.Vec,
        roundoff: zmath.Vec,

        fn init(a: zmath.Vec, b: zmath.Vec) Plane {
            // The GPU evaluates two separate clip coordinates before comparing
            // them. Preserve their rounding allowance, especially for w-z.
            return .{ .equation = a + b, .roundoff = (@abs(a) + @abs(b)) * @as(zmath.Vec, @splat(8 * std.math.floatEps(f32))) };
        }
    };

    pub fn init(clip_from_space: zmath.Mat) Frustum {
        return initRect(clip_from_space, @splat(-1), @splat(1));
    }

    /// Restrict CPU visibility to an XY rectangle without changing rasterization.
    pub fn initRect(clip_from_space: zmath.Mat, lo: @Vector(2, f32), hi: @Vector(2, f32)) Frustum {
        const x, const y, const z, const w = zmath.transpose(clip_from_space);
        // WebGPU clip volume: -w <= x,y <= w and 0 <= z <= w.
        return .{ .planes = .{
            Plane.init(x, w * @as(zmath.Vec, @splat(-lo[0]))),
            Plane.init(-x, w * @as(zmath.Vec, @splat(hi[0]))),
            Plane.init(y, w * @as(zmath.Vec, @splat(-lo[1]))),
            Plane.init(-y, w * @as(zmath.Vec, @splat(hi[1]))),
            Plane.init(z, @splat(0)),
            Plane.init(w, -z),
        } };
    }

    /// Pass homogeneous bounds with w = 1. A box touching a plane or its
    /// rounding allowance remains intersecting, so it cannot be culled.
    pub fn classify(self: *const Frustum, lo: zmath.Vec, hi: zmath.Vec) Relation {
        std.debug.assert(lo[3] == 1 and hi[3] == 1);
        var relation: Relation = .inside;
        const magnitude = @max(@abs(lo), @abs(hi));
        for (self.planes) |plane| {
            const positive = plane.equation >= @as(zmath.Vec, @splat(0));
            const allowance = @reduce(.Add, plane.roundoff * magnitude);
            if (@reduce(.Add, plane.equation * @select(f32, positive, hi, lo)) < -allowance) return .outside;
            if (@reduce(.Add, plane.equation * @select(f32, positive, lo, hi)) <= allowance) relation = .intersecting;
        }
        return relation;
    }
};

inline fn resolve(mat: zmath.Mat, vec: zmath.Vec) zmath.Vec {
    return utils.resolvePosition(utils.matApply(mat, vec));
}

pub const FrustumPoints = struct {
    left_bottom_far: zmath.Vec,
    left_top_far: zmath.Vec,
    right_bottom_far: zmath.Vec,
    right_top_far: zmath.Vec,
    point_of_view: zmath.Vec,

    pub fn initFromMatrix(matrix: zmath.Mat, point_of_view: zmath.Vec, depth: f32) FrustumPoints {
        return .{
            .left_bottom_far = resolve(matrix, zmath.Vec{ -1, -1, depth, 1 }),
            .left_top_far = resolve(matrix, zmath.Vec{ -1, 1, depth, 1 }),
            .right_bottom_far = resolve(matrix, zmath.Vec{ 1, -1, depth, 1 }),
            .right_top_far = resolve(matrix, zmath.Vec{ 1, 1, depth, 1 }),
            .point_of_view = point_of_view,
        };
    }

    pub fn getMin(self: *const FrustumPoints) zmath.Vec {
        return @min(
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.point_of_view,
        );
    }

    pub fn getMax(self: *const FrustumPoints) zmath.Vec {
        return @max(
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.point_of_view,
        );
    }

    pub fn applyMatrix(self: *const FrustumPoints, matrix: zmath.Mat) FrustumPoints {
        return .{
            .left_bottom_far = resolve(matrix, self.left_bottom_far),
            .left_top_far = resolve(matrix, self.left_top_far),
            .right_bottom_far = resolve(matrix, self.right_bottom_far),
            .right_top_far = resolve(matrix, self.right_top_far),
            .point_of_view = resolve(matrix, self.point_of_view),
        };
    }

    pub fn getBoundingBox(self: *const FrustumPoints) BoundBox(f32) {
        const min = self.getMin();
        const max = self.getMax();

        return .{
            .x = .init(min[0], max[0]),
            .y = .init(min[1], max[1]),
            .z = .init(min[2], max[2]),
        };
    }

    pub fn debugPrint(self: *const FrustumPoints) void {
        std.debug.print("frustum points:\n  left bottom far:  {any}\n  left top far:     {any}\n  right bottom far: {any}\n  right top far:    {any}\n  point of view:    {any}\n", .{
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.point_of_view,
        });
    }
};

test "frustum classifies AABBs at all six perspective and orthographic planes" {
    const Face = struct { center: zmath.Vec, outward: zmath.Vec, tangent_distance: f32 = 0.25 };
    const Projection = struct { clip: zmath.Mat, faces: [6]Face };
    const projections = [_]Projection{
        .{ .clip = zmath.orthographicRh(8, 6, 2, 18), .faces = .{
            .{ .center = .{ -4, 0, -10, 1 }, .outward = .{ -1, 0, 0, 0 } },
            .{ .center = .{ 4, 0, -10, 1 }, .outward = .{ 1, 0, 0, 0 } },
            .{ .center = .{ 0, -3, -10, 1 }, .outward = .{ 0, -1, 0, 0 } },
            .{ .center = .{ 0, 3, -10, 1 }, .outward = .{ 0, 1, 0, 0 } },
            .{ .center = .{ 0, 0, -2, 1 }, .outward = .{ 0, 0, 1, 0 } },
            .{ .center = .{ 0, 0, -18, 1 }, .outward = .{ 0, 0, -1, 0 } },
        } },
        .{ .clip = zmath.perspectiveFovRh(std.math.pi / 2.0, 1, 1, 32), .faces = .{
            .{ .center = .{ -8, 0, -8, 1 }, .outward = .{ -1, 0, 0, 0 }, .tangent_distance = 0.5 },
            .{ .center = .{ 8, 0, -8, 1 }, .outward = .{ 1, 0, 0, 0 }, .tangent_distance = 0.5 },
            .{ .center = .{ 0, -8, -8, 1 }, .outward = .{ 0, -1, 0, 0 }, .tangent_distance = 0.5 },
            .{ .center = .{ 0, 8, -8, 1 }, .outward = .{ 0, 1, 0, 0 }, .tangent_distance = 0.5 },
            .{ .center = .{ 0, 0, -1, 1 }, .outward = .{ 0, 0, 1, 0 } },
            .{ .center = .{ 0, 0, -32, 1 }, .outward = .{ 0, 0, -1, 0 } },
        } },
    };
    const half: zmath.Vec = .{ 0.25, 0.25, 0.25, 0 };
    for (projections) |projection| {
        const frustum = Frustum.init(projection.clip);
        for (projection.faces) |face| {
            const inside = face.center - face.outward;
            const tangent = face.center + face.outward * @as(zmath.Vec, @splat(face.tangent_distance));
            const outside = face.center + face.outward;
            try std.testing.expectEqual(Relation.inside, frustum.classify(inside - half, inside + half));
            try std.testing.expectEqual(Relation.intersecting, frustum.classify(face.center - half, face.center + half));
            try std.testing.expectEqual(Relation.intersecting, frustum.classify(tangent - half, tangent + half));
            try std.testing.expectEqual(Relation.outside, frustum.classify(outside - half, outside + half));
        }
    }
}
