//! Passive world-level feedback; measurement and episode lifetime belong to the clock.
const std = @import("std");
const zgui = @import("engine").zgui;
const clock = @import("world_clock.zig");

pub const warning = "Sustained simulation overload";
pub const text_color: [4]f32 = .{ 0.88, 0.91, 0.94, 1 };
pub const warning_color: [4]f32 = .{ 1, 0.72, 0.28, 1 };

pub fn label(view: clock.View, starting: bool, buffer: []u8) []const u8 {
    if (starting) return "Simulation starting...";
    return switch (view.state) {
        .controlled => "Simulation time: controlled",
        .paused => "Simulation paused",
        .warming => "Simulation speed: measuring...",
        .running => std.fmt.bufPrint(buffer, "Simulation speed: {d}%", .{(@as(u16, view.measured_per_mille) + 5) / 10}) catch unreachable,
    };
}

pub const Placement = struct {
    height: f32,
    top: f32,
    right: f32,
};

/// Returns the chip placement so other HUD elements can clear it.
/// The persistent warning itself announces one episode; no timed notification or
/// render-owned edge detector can re-announce a probe, pause or missed frame.
pub fn draw(view: clock.View, starting: bool) ?Placement {
    const screen = zgui.io.getDisplaySize();
    if (screen[0] <= 0 or screen[1] <= 0) return null;
    const scale = zgui.getStyle().font_scale_dpi;
    const margin = @min(16 * scale, screen[0] * 0.05);
    const padding: [2]f32 = .{ 10 * scale, 8 * scale };
    const max_width = @max(1, screen[0] - 2 * (margin + padding[0]));
    zgui.pushFont(null, 14);
    defer zgui.popFont();
    var buffer: [96]u8 = undefined;
    const message = label(view, starting, &buffer);
    const size = zgui.calcTextSize(message, .{ .wrap_width = max_width });
    const show_warning = view.overloaded and !starting;
    const warning_size = if (show_warning) zgui.calcTextSize(warning, .{ .wrap_width = max_width }) else [2]f32{ 0, 0 };
    const gap: f32 = if (show_warning) 4 * scale else 0;
    const width = @min(max_width, @max(size[0], warning_size[0])) + 2 * padding[0];
    const height = size[1] + warning_size[1] + gap + 2 * padding[1];
    zgui.setNextWindowPos(.{ .x = margin, .y = screen[1] - margin, .pivot_y = 1 });
    zgui.setNextWindowSize(.{ .w = width, .h = height });
    zgui.pushStyleVar2f(.{ .idx = .window_padding, .v = padding });
    zgui.pushStyleVar2f(.{ .idx = .window_min_size, .v = .{ 0, 0 } });
    zgui.pushStyleVar2f(.{ .idx = .item_spacing, .v = .{ 0, gap } });
    zgui.pushStyleVar1f(.{ .idx = .window_rounding, .v = 6 * scale });
    zgui.pushStyleVar1f(.{ .idx = .window_border_size, .v = 0 });
    defer zgui.popStyleVar(.{ .count = 5 });
    zgui.pushStyleColor4f(.{ .idx = .window_bg, .c = .{ 0.04, 0.06, 0.08, 0.72 } });
    defer zgui.popStyleColor(.{});
    const visible = zgui.begin("##simulation-speed", .{ .flags = .{
        .no_title_bar = true,
        .no_resize = true,
        .no_move = true,
        .no_scrollbar = true,
        .no_scroll_with_mouse = true,
        .no_collapse = true,
        .no_saved_settings = true,
        .no_mouse_inputs = true,
        .no_nav_inputs = true,
        .no_nav_focus = true,
        .no_focus_on_appearing = true,
        .no_bring_to_front_on_focus = true,
    } });
    defer zgui.end();
    if (visible) {
        zgui.pushTextWrapPos(padding[0] + max_width);
        defer zgui.popTextWrapPos();
        zgui.textUnformattedColored(text_color, message);
        if (show_warning) zgui.textUnformattedColored(warning_color, warning);
    }
    return .{ .height = height, .top = screen[1] - margin - height, .right = margin + width };
}

test "simulation HUD uses measured speed and simple lifecycle labels" {
    var buffer: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Simulation speed: 75%", label(.{ .state = .running, .measured_per_mille = 750 }, false, &buffer));
    try std.testing.expectEqualStrings("Simulation speed: 100%", label(.{ .state = .running, .measured_per_mille = 1_000, .overloaded = true }, false, &buffer));
    try std.testing.expectEqualStrings("Simulation paused", label(.{ .state = .paused, .overloaded = true }, false, &buffer));
    try std.testing.expectEqualStrings("Simulation speed: measuring...", label(.{ .state = .warming }, false, &buffer));
    try std.testing.expectEqualStrings("Simulation starting...", label(.{ .state = .paused }, true, &buffer));
    try std.testing.expectEqualStrings("Simulation time: controlled", label(.{}, false, &buffer));
}
