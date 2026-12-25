//! Conservative XY footprint of potential shadow receivers in light clip space.
//! sampling.wgsl chooses by cascade bounds, so even a receiver beyond the
//! nominal slice distance can sample this layer. Keep the entire light Z range.
const std = @import("std");
const zm = @import("zmath");
const utils = @import("utils.zig");
const Frustum = @import("frustum.zig").Frustum;
const Point = @Vector(2, f64);
const Plane = @Vector(4, f64);

// Four camera sides yield four endpoint tests and at most 2*2 pairs of
// opposing depth bounds. Each cut adds at most one vertex to the square.
pub const Footprint = struct {
    vertices: [12]Point = undefined,
    len: usize = 4,

    fn square() Footprint {
        var polygon: Footprint = .{};
        polygon.vertices[0..4].* = .{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
        return polygon;
    }

    pub fn init(camera_from_chunk: zm.Mat, chunk_from_light: zm.Mat) Footprint {
        const x, const y, _, const w = zm.transpose(utils.matMul(camera_from_chunk, chunk_from_light));
        // Include the eye up to the near plane. The reversed-Z camera has no
        // far plane. Expand each inequality for f32 transform rounding.
        var sides = [4]Plane{ w + x, w - x, w + y, w - y };
        for (&sides, [_]zm.Vec{ x, x, y, y }) |*side, axis| {
            side[3] += 64 * std.math.floatEps(f32) * @reduce(.Add, @abs(w) + @abs(axis));
        }

        // Eliminate light depth z. Each inequality a(x,y) + b*z >= 0
        // bounds z from below (b > 0) or above (b < 0). A common z in
        // [0,1] exists iff every lower bound is <= every upper bound.
        var polygon = square();
        for (sides) |side| {
            var endpoint = side;
            endpoint[3] += @max(0, side[2]);
            if (!polygon.clip(endpoint)) return square();
            if (side[2] <= 0) continue;
            for (sides) |upper| {
                if (upper[2] >= 0) continue;
                const pair = upper * @as(Plane, @splat(side[2])) - side * @as(Plane, @splat(upper[2]));
                if (!polygon.clip(pair)) return square();
            }
        }
        return polygon;
    }

    fn clip(self: *Footprint, plane: Plane) bool {
        const input = self.*;
        self.len = 0;
        const normal: Point = .{ plane[0], plane[1] };
        var a = input.vertices[input.len - 1];
        var da = @reduce(.Add, a * normal) + plane[3];
        for (input.vertices[0..input.len]) |b| {
            const db = @reduce(.Add, b * normal) + plane[3];
            if ((da < 0 and db > 0) or (da > 0 and db < 0)) {
                self.vertices[self.len] = a + (b - a) * @as(Point, @splat(da / (da - db)));
                self.len += 1;
            }
            if (db >= 0) {
                self.vertices[self.len] = b;
                self.len += 1;
            }
            a = b;
            da = db;
        }
        // A fitted cascade always overlaps the camera. Fall back to the
        // original square if numerical degeneracy collapses the polygon.
        return self.len >= 3;
    }

    pub fn casterFrustum(self: *const Footprint, light_from_chunk: zm.Mat, comptime resolution: comptime_int) Frustum {
        var lo: Point = @splat(1);
        var hi: Point = @splat(-1);
        for (self.vertices[0..self.len]) |v| {
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
        // Include the raster sample of a texel straddling the receiver edge.
        const pad: Point = @splat(@as(f64, 2) / resolution);
        return Frustum.initRect(light_from_chunk, @floatCast(@max(@as(Point, @splat(-1)), lo - pad)), @floatCast(@min(@as(Point, @splat(1)), hi + pad)));
    }
};
