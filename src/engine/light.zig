const std = @import("std");
const zmath = @import("zmath");

const utils = @import("./utils.zig");
const BoundBox = @import("./bound_box.zig").BoundBox;
const Camera = @import("./camera.zig").Camera;
const Position = @import("world_math.zig").Position;
const Frustum = @import("frustum.zig").Frustum;
const Interval = @import("shadow_cascades.zig").Interval;

pub const shadow_map_resolution = 1024;
// A fixed viewport-space clamp small enough to keep the scaled depth range
// within [0,1] for our 45-degree vertical FOV and 300 m minimum fit.
pub const shadow_depth_bias_clamp: f32 = 1.0 / 32768.0;
// The far corner of a 2x2 filter can span almost one texel on both axes.
// With the receiver bias, these settings cover the summed depth slopes
// on axis-aligned voxel walls under the default light.
pub const shadow_depth_bias_slope_scale: f32 = 1.65;
const slope_bias_limit_texels = 2.5;
const receiver_bias_texels = 0.25;
// Each bilinear comparison can reach a texel center almost one texel away.
const filter_radius_texels = 1;
const footprint_padding_texels = filter_radius_texels + 1;

const CascadeFootprint = struct {
    center_distance: f64,
    width: f32,

    fn init(projection: zmath.Mat, interval: Interval) CascadeFootprint {
        // Equate the distances from a center on the camera axis to a near
        // and a far corner. Clamp at the far plane when its rectangle alone
        // determines the sphere.
        const near: f64 = interval.near;
        const far: f64 = interval.far;
        const x = 1 / @as(f64, projection[0][0]);
        const y = 1 / @as(f64, projection[1][1]);
        const slope_sq = x * x + y * y;
        const center = @min(far, (near + far) * (1 + slope_sq) / 2);
        const radius = @sqrt(slope_sq * far * far + (far - center) * (far - center));
        // Reserve space on each side for the filter, center snapping, and roundoff.
        return .{
            .center_distance = center,
            .width = @floatCast(2 * radius * shadow_map_resolution / (shadow_map_resolution - 2 * footprint_padding_texels)),
        };
    }

    fn snappedCenter(self: CascadeFootprint, camera: *const Camera, light_view: zmath.Mat) [2]f32 {
        // Only the storage chunk wraps. Keep the continuous world image for
        // snapping, then subtract its origin before narrowing to GPU precision.
        const size: Position = @splat(@import("chunk_utils.zig").CHUNK_SIZE);
        const origin = @floor(camera.position / size) * size;
        const center = camera.position + camera.forwardDirection() * @as(Position, @splat(self.center_distance));
        const texel = @as(f64, self.width) / shadow_map_resolution;
        var result: [2]f32 = undefined;
        inline for (0..2) |axis| {
            const basis: Position = .{ light_view[0][axis], light_view[1][axis], light_view[2][axis] };
            const world = @reduce(.Add, center * basis);
            const snapped = @round(world / texel) * texel;
            result[axis] = @floatCast(snapped - @reduce(.Add, origin * basis));
        }
        return result;
    }
};

pub const AmbientLight = struct {
    /// Linear RGB irradiance at unit intensity on upward- and downward-facing surfaces.
    sky: [3]f32 = .{ 0.38, 0.46, 0.60 },
    ground: [3]f32 = .{ 0.18, 0.15, 0.12 },
    sky_intensity: f32 = 1,
    ground_intensity: f32 = 1,
};

pub const SunAngles = struct {
    azimuth: f32,
    elevation: f32,

    pub const min_azimuth = -180;
    pub const max_azimuth = 180;
    // Keep the sun above the horizon and away from the zenith where the
    // shadow camera switches its up vector.
    pub const min_elevation = 1;
    pub const max_elevation = 89;
    const radians_per_degree: f32 = std.math.pi / 180.0;

    pub fn fromDirection(incident: zmath.Vec) SunAngles {
        const x = -incident[0];
        const y = -incident[1];
        return .{
            .azimuth = std.math.atan2(y, x) / radians_per_degree,
            .elevation = std.math.atan2(-incident[2], @sqrt(x * x + y * y)) / radians_per_degree,
        };
    }

    pub fn direction(angles: SunAngles) zmath.Vec {
        const azimuth = std.math.clamp(angles.azimuth, min_azimuth, max_azimuth);
        const azimuth_radians = azimuth * radians_per_degree;
        const elevation = std.math.clamp(angles.elevation, min_elevation, max_elevation) * radians_per_degree;
        const horizontal = @cos(elevation);
        // Preserve the chosen slider endpoint when atan2 reads it back.
        const y = if (@abs(azimuth) == max_azimuth) std.math.copysign(@as(f32, 0), azimuth) else @sin(azimuth_radians);
        return .{ -@cos(azimuth_radians) * horizontal, -y * horizontal, -@sin(elevation), 0 };
    }
};

pub const DiffuseModel = enum(u32) {
    lambert = 0,
    half_lambert = 1,
    wrap = 2,
    toon = 3,
    smooth_toon = 4,
};

pub const ToonBands = enum(u32) {
    two = 2,
    three = 3,
};

pub const DirectionalDiffuse = struct {
    model: DiffuseModel = .lambert,
    /// 0 gives Lambert and 1 gives the full selected response.
    strength: f32 = 1,
    wrap: f32 = 0.35,
    bands: ToonBands = .three,
    lower_threshold: f32 = 0.3,
    upper_threshold: f32 = 0.65,
    /// Half-width of a Smooth Toon transition in N dot L units.
    softness: f32 = 0.08,

    pub const defaults: DirectionalDiffuse = .{};
    pub const max_wrap: f32 = 1;
    pub const min_threshold: f32 = 0.01;
    pub const max_threshold: f32 = 0.99;
    pub const min_band_gap: f32 = 0.01;
    pub const max_softness: f32 = 0.25;

    pub fn clamped(input: DirectionalDiffuse) DirectionalDiffuse {
        var result = input;
        result.strength = clampFinite(input.strength, defaults.strength, 0, 1);
        result.wrap = clampFinite(input.wrap, defaults.wrap, 0, max_wrap);
        result.lower_threshold = clampFinite(input.lower_threshold, defaults.lower_threshold, min_threshold, max_threshold);
        result.upper_threshold = clampFinite(input.upper_threshold, defaults.upper_threshold, min_threshold, max_threshold);
        if (result.bands == .three) {
            result.lower_threshold = @min(result.lower_threshold, max_threshold - min_band_gap);
            result.upper_threshold = @max(result.upper_threshold, result.lower_threshold + min_band_gap);
        }
        result.softness = clampFinite(input.softness, defaults.softness, 0, max_softness);
        return result;
    }

    pub fn transitionHalfWidth(settings: DirectionalDiffuse) f32 {
        // Keep the endpoints at full band values and preserve ordered transitions.
        const limit = switch (settings.bands) {
            .two => @min(settings.lower_threshold, 1 - settings.lower_threshold),
            .three => @min(settings.lower_threshold, 1 - settings.upper_threshold, (settings.upper_threshold - settings.lower_threshold) * 0.5),
        };
        return @min(settings.softness, limit);
    }

    fn clampFinite(value: f32, default: f32, min: f32, max: f32) f32 {
        return if (std.math.isFinite(value)) std.math.clamp(value, min, max) else default;
    }
};

pub const DirectionalLightParams = struct {
    /// World-space direction in which sunlight travels.
    direction: zmath.Vec,
    /// Linear RGB. The fourth component is unused.
    color: [4]f32,
    intensity: f32,
    diffuse: DirectionalDiffuse = .{},
};

pub const default_directional_light: DirectionalLightParams = light: {
    const degrees_to_radians: f32 = std.math.pi / 180.0;
    const azimuth = -47.0 * degrees_to_radians;
    const elevation = 47.0 * degrees_to_radians;
    const horizontal = @cos(elevation);
    break :light .{
        .direction = .{ @cos(azimuth) * horizontal, @sin(azimuth) * horizontal, -@sin(elevation), 0 },
        .color = .{ 1, 0.84, 0.68, 1 },
        .intensity = 1.1,
    };
};

const DirectLightLayer = enum(u8) {
    layer_0 = 0,
    layer_1 = 1,
    layer_2 = 2,
};

pub const DirectionalLightCascade = struct {
    layer: DirectLightLayer,
    clip_from_chunk: zmath.Mat = undefined,
    receiver_depth_bias: f32 = undefined,
    depth_scale: f32 = 1,
    // Cascades are anchored at the camera chunk. Forward and shadow passes
    // must use this same origin when projecting their vertices.
    chunk: @import("world_math.zig").ChunkCoords = @splat(0),
    chunk_from_clip: zmath.Mat = undefined,
    caster_frustum: Frustum = undefined,

    pub fn receiverClipFromChunk(cascade: *const DirectionalLightCascade) zmath.Mat {
        // Light clip W is 1. Match the shadow viewport's stored depth range.
        var clip = cascade.clip_from_chunk;
        clip[3][2] -= cascade.receiver_depth_bias;
        for (&clip) |*column| column[2] *= cascade.depth_scale;
        return clip;
    }

    pub fn casterView(self: *const DirectionalLightCascade, layout: *const @import("world_layout.zig").WorldLayout) @import("chunk_visibility.zig").View {
        return .{ .layout = layout, .origin = self.chunk, .frustum = self.caster_frustum };
    }

    // TODO:
    // Current approach with single bounding box is not optimal, the light view
    // can be very toll, so a lot of unused space in bound box.
    pub fn getLightViewBoundBox(cascade: *const DirectionalLightCascade) BoundBox(f32) {
        const cube_points = CubePoints.initFromMatrix(cascade.chunk_from_clip);
        return cube_points.getBoundingBox();
    }
};

pub const DirectionalLight = struct {
    const min_light_depth = 300.0;
    const caster_headroom = @import("chunk_utils.zig").CHUNK_SIZE;

    params: DirectionalLightParams,
    cascades: [3]DirectionalLightCascade = .{
        .{ .layer = .layer_0 },
        .{ .layer = .layer_1 },
        .{ .layer = .layer_2 },
    },

    pub fn init(params: DirectionalLightParams) DirectionalLight {
        return .{
            .params = params,
        };
    }

    pub fn applyCameraFrustum(light: *DirectionalLight, cascade: *DirectionalLightCascade, camera: *const Camera) void {
        cascade.chunk = camera.chunk;
        const interval = Interval.forReceivers(@backingInt(cascade.layer));
        const direction = light.params.direction;
        const up: zmath.Vec = if (@max(@abs(direction[0]), @abs(direction[1])) <= @abs(direction[2]) * 0.0001)
            .{ 0, 1, 0, 0 }
        else
            .{ 0, 0, 1, 0 };
        const look_to = zmath.lookToRh(.{ 0, 0, 0, 1 }, direction, up);

        var lo: zmath.Vec = @splat(std.math.inf(f32));
        var hi: zmath.Vec = @splat(-std.math.inf(f32));
        for (camera.getChunkFrustumCorners(interval.near, interval.far)) |corner| {
            const point = utils.matApply(look_to, corner);
            lo = @min(lo, point);
            hi = @max(hi, point);
        }

        const footprint = CascadeFootprint.init(camera.clip_from_view, interval);
        const center = footprint.snappedCenter(camera, look_to);
        const texel_width = footprint.width / shadow_map_resolution;
        const max_slope_bias = slope_bias_limit_texels * texel_width;
        // Keep room for casters toward the light even when an oblique or
        // wide slice occupies most of the usual 300 m depth range.
        const depth_pad = @max(0.001, 64 * std.math.floatEps(f32) * @max(@abs(lo[2]), @abs(hi[2])));
        // Reserve depth for the full positive slope bias at the far receiver.
        const far_z = lo[2] - max_slope_bias - depth_pad;
        const depth = @max(min_light_depth, hi[2] - far_z + caster_headroom + depth_pad);
        cascade.receiver_depth_bias = receiver_bias_texels * texel_width / depth;
        cascade.depth_scale = shadow_depth_bias_clamp / (max_slope_bias / depth);
        const clip_from_view = zmath.orthographicRh(footprint.width, footprint.width, 0, depth);
        const move_mat = zmath.translation(-center[0], -center[1], -(far_z + depth));
        cascade.clip_from_chunk = utils.matMul(utils.matMul(clip_from_view, move_mat), look_to);
        cascade.chunk_from_clip = zmath.inverse(cascade.clip_from_chunk);

        // Projected slice corners bound all its receivers. Include the PCF
        // footprint and half a texel around its outermost sample centers.
        const scale = 2 / footprint.width;
        const pad = 2 * (filter_radius_texels + 0.5) / @as(f32, shadow_map_resolution);
        cascade.caster_frustum = Frustum.initRect(
            cascade.clip_from_chunk,
            .{ @max(-1, (lo[0] - center[0]) * scale - pad), @max(-1, (lo[1] - center[1]) * scale - pad) },
            .{ @min(1, (hi[0] - center[0]) * scale + pad), @min(1, (hi[1] - center[1]) * scale + pad) },
        );
    }
};

inline fn resolve(mat: zmath.Mat, vec: zmath.Vec) zmath.Vec {
    return utils.resolvePosition(utils.matApply(mat, vec));
}

const CubePoints = struct {
    left_bottom_far: zmath.Vec,
    left_top_far: zmath.Vec,
    right_bottom_far: zmath.Vec,
    right_top_far: zmath.Vec,
    left_bottom_near: zmath.Vec,
    left_top_near: zmath.Vec,
    right_bottom_near: zmath.Vec,
    right_top_near: zmath.Vec,

    pub fn initFromMatrix(matrix: zmath.Mat) CubePoints {
        return .{
            .left_bottom_far = resolve(matrix, zmath.Vec{ -1, -1, 1, 1 }),
            .left_top_far = resolve(matrix, zmath.Vec{ -1, 1, 1, 1 }),
            .right_bottom_far = resolve(matrix, zmath.Vec{ 1, -1, 1, 1 }),
            .right_top_far = resolve(matrix, zmath.Vec{ 1, 1, 1, 1 }),
            .left_bottom_near = resolve(matrix, zmath.Vec{ -1, -1, -1, 1 }),
            .left_top_near = resolve(matrix, zmath.Vec{ -1, 1, -1, 1 }),
            .right_bottom_near = resolve(matrix, zmath.Vec{ 1, -1, -1, 1 }),
            .right_top_near = resolve(matrix, zmath.Vec{ 1, 1, -1, 1 }),
        };
    }

    pub fn getMin(self: *const CubePoints) zmath.Vec {
        return @min(
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.left_bottom_near,
            self.left_top_near,
            self.right_bottom_near,
            self.right_top_near,
        );
    }

    pub fn getMax(self: *const CubePoints) zmath.Vec {
        return @max(
            self.left_bottom_far,
            self.left_top_far,
            self.right_bottom_far,
            self.right_top_far,
            self.left_bottom_near,
            self.left_top_near,
            self.right_bottom_near,
            self.right_top_near,
        );
    }

    pub fn getBoundingBox(self: *const CubePoints) BoundBox(f32) {
        const min = self.getMin();
        const max = self.getMax();

        return .{
            .x = .{ .start = min[0], .end = max[0] },
            .y = .{ .start = min[1], .end = max[1] },
            .z = .{ .start = min[2], .end = max[2] },
        };
    }
};
