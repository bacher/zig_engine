const std = @import("std");

pub const enabled = @import("builtin").mode == .debug;
pub const default_receiver_texels = 0.25;
pub const default_slope_scale = 1.0;
pub const default_max_slope_texels = 2.0;

pub const Visualization = enum(u2) {
    normal,
    cascades,
    shadow_factor,

    pub fn encode(self: Visualization, existing: u32) u32 {
        return (existing & 0x3fff_ffff) | (@as(u32, @backingInt(self)) << 30);
    }
};

pub const Culling = enum(u2) { default, back, front, none };

pub const Settings = struct {
    receiver_texels: f32 = default_receiver_texels,
    slope_scale: f32 = default_slope_scale,
    max_slope_texels: f32 = default_max_slope_texels,
    disabled: bool = false,
    culling: Culling = .default,

    pub fn hardwareSlope(self: Settings) f32 {
        return if (self.disabled) 0 else self.slope_scale;
    }

    pub fn valid(self: Settings) bool {
        return self.receiver_texels >= 0 and self.receiver_texels <= 2 and
            self.slope_scale >= 0 and self.slope_scale <= 4 and
            self.max_slope_texels >= 1 and self.max_slope_texels <= 8;
    }
};

pub const Controls = struct {
    pending: Settings = .{},
    applied: Settings = .{},
    visualization: Visualization = .normal,
    apply_failed: bool = false,
};

pub fn fragment(comptime source: [:0]const u8, comptime camera_w: []const u8, comptime terrain: bool) [:0]const u8 {
    if (!enabled) return source;
    @setEvalBranchQuota(10000);
    const color = "color.rgb * modifier";
    const index = std.mem.indexOf(u8, source, color) orelse @compileError("Missing shadowed fragment color");
    const mode_word = if (terrain) "time_ms" else "shadow_debug_settings";
    const parameters = if (terrain) "" else "@group(0) @binding(3) var<uniform> shadow_debug_settings: u32;\n";
    const replacement = "shadowDebugColor(color.rgb, modifier, " ++ camera_w ++ ", " ++ mode_word ++ " >> 30u)";
    const with_color = source[0..index] ++ replacement ++ source[index + color.len ..];
    const body = if (terrain) blk: {
        const clock = "time_ms / 256";
        const offset = std.mem.indexOf(u8, with_color, clock) orelse @compileError("Missing terrain dither clock");
        break :blk with_color[0..offset] ++ "(time_ms & 0x3fffffffu) / 256u" ++ with_color[offset + clock.len ..];
    } else with_color;
    return parameters ++ @embedFile("shaders/shadow_map/debug.wgsl") ++ "\n" ++ body;
}
