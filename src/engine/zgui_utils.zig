const std = @import("std");
const zgui = @import("zgui");
const zglfw = @import("zglfw");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const Engine = @import("./engine.zig").Engine;
const Scene = @import("scene.zig").Scene;
const SunAngles = @import("light.zig").SunAngles;
const DirectionalDiffuse = @import("light.zig").DirectionalDiffuse;
const lighting_preset = @import("lighting_preset.zig");

pub const DpiScaling = struct {
    base_style: zgui.Style,
    scale: f32 = 0,

    pub fn init() DpiScaling {
        var style = zgui.getStyle().*;
        style.font_size_base = 16;
        return .{ .base_style = style };
    }

    pub fn update(self: *DpiScaling, content_scale: [2]f32) void {
        const scale = @max(content_scale[0], content_scale[1]);
        if (scale == self.scale) return;
        // Restore unscaled dimensions so monitor changes cannot accumulate rounding.
        const style = zgui.getStyle();
        style.* = self.base_style;
        style.scaleAllSizes(scale);
        style.font_scale_dpi = scale;
        self.scale = scale;
    }
};

// zgui owns a single context shared by the engine and application overlays.
var dpi_scaling: DpiScaling = undefined;

// Retain GLFW's matching display size, framebuffer density, and mouse units on Retina.
extern fn ImGui_ImplWGPU_NewFrame() void;
extern fn ImGui_ImplGlfw_NewFrame() void;

fn layoutScale(content_scale: [2]f32, window_size: [2]c_int, framebuffer_size: [2]c_int) [2]f32 {
    if (window_size[0] <= 0 or window_size[1] <= 0 or framebuffer_size[0] <= 0 or framebuffer_size[1] <= 0) return .{ 1, 1 };
    return .{
        content_scale[0] * @as(f32, @floatFromInt(window_size[0])) / @as(f32, @floatFromInt(framebuffer_size[0])),
        content_scale[1] * @as(f32, @floatFromInt(window_size[1])) / @as(f32, @floatFromInt(framebuffer_size[1])),
    };
}

fn updateDpi(window: *zglfw.Window) void {
    const content_scale = window.getContentScale();
    dpi_scaling.update(if (@import("builtin").os.tag == .macos)
        layoutScale(content_scale, window.getSize(), window.getFramebufferSize())
    else
        content_scale);
}

pub fn zguiInit(
    allocator: std.mem.Allocator,
    window: *zglfw.Window,
    device: wgpu.Device,
    content_dir: []const u8,
) void {
    zgui.init(allocator);
    errdefer zgui.deinit();

    const font_path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ content_dir, "Roboto-Medium.ttf" }, 0) catch @panic("OOM");
    defer allocator.free(font_path);

    _ = zgui.io.addFontFromFile(font_path, 16);

    zgui.backend.init(
        window,
        device,
        @backingInt(zgpu.GraphicsContext.swapchain_format),
        @backingInt(wgpu.TextureFormat.undef),
    );
    errdefer zgui.backend.deinit();

    dpi_scaling = DpiScaling.init();
    updateDpi(window);
}

pub fn zguiDeinit() void {
    zgui.backend.deinit();
    zgui.deinit();
}

pub fn beginFrame(window: *zglfw.Window) void {
    updateDpi(window);
    if (@import("builtin").os.tag == .macos) {
        // zgui.backend.newFrame(fb_width, fb_height) prepares WGPU and GLFW, then
        // overwrites GLFW's DisplaySize with framebuffer pixels and forces
        // DisplayFramebufferScale to 1 before starting the core ImGui frame.
        // On Retina, GLFW mouse positions are in logical window units: e.g.
        // a 1280x820 window has a 2560x1640 framebuffer but its mouse center is
        // (640, 410). The overwrite makes rendered widgets and hit tests disagree.
        // Prepare both backends directly to retain GLFW's logical display size
        // and 2x framebuffer scale. zgui.newFrame() starts only the core ImGui
        // frame, so it must follow the two backend calls rather than replace them.
        ImGui_ImplWGPU_NewFrame();
        ImGui_ImplGlfw_NewFrame();
        zgui.newFrame();
    } else {
        // This existing path does not fix zgui's separate content-scale mouse
        // multiplication on Windows; Retina framebuffer density is a different issue.
        const size = window.getFramebufferSize();
        zgui.backend.newFrame(@intCast(@max(0, size[0])), @intCast(@max(0, size[1])));
    }
    // zgui.showDemoWindow(null);
}

pub fn drawDiagnostics(engine: *Engine) void {
    const scene = engine.active_scene orelse return;
    drawDebugWindow(engine, scene);
    if (@import("builtin").mode == .debug) {
        drawLightingWindow(engine, scene);
        drawColorGradingWindow(engine);
    }
}

const DiagnosticPanel = enum { debug, lighting, color_grading };

fn beginDiagnosticWindow(panel: DiagnosticPanel, engine: *Engine) bool {
    const interactive = engine.debug_panels_interactive;
    const scale = zgui.getStyle().font_scale_dpi;
    const margin = 14 * scale;
    const screen = zgui.io.getDisplaySize();
    const lighting_x = @min(486 * scale, @max(margin, screen[0] - 350 * scale));
    const lighting_y = if (screen[0] < 400 * scale) 44 * scale else margin;
    const grading_x = @min(850 * scale, @max(margin, screen[0] - 350 * scale));
    const grading_y = if (grading_x < lighting_x + 350 * scale) lighting_y + 30 * scale else margin;
    const position: [2]f32 = switch (panel) {
        .debug => .{ margin, margin },
        .lighting => .{ lighting_x, lighting_y },
        .color_grading => .{ grading_x, grading_y },
    };
    const window_y: ?*?f32 = switch (panel) {
        .debug => null,
        .lighting => &engine.lighting_window_y,
        .color_grading => &engine.color_grading_window_y,
    };
    zgui.setNextWindowPos(.{ .x = position[0], .y = position[1], .cond = .once });
    if (window_y) |y| {
        zgui.setNextWindowCollapsed(.{ .collapsed = true, .cond = .once });
        // Bound the panel on short viewports so its controls can scroll.
        const available = screen[1] - (y.* orelse position[1]) - margin;
        const auto_height = if (panel == .lighting) 760 * scale else 380 * scale;
        if (available < auto_height) {
            zgui.setNextWindowSize(.{ .w = 0, .h = @max(60 * scale, available) });
        }
    }
    const expanded = zgui.begin(switch (panel) {
        .debug => "Debug",
        .lighting => "Lighting",
        .color_grading => "Color Grading",
    }, .{
        .flags = .{
            .always_auto_resize = true,
            .no_saved_settings = true,
            .no_focus_on_appearing = true,
            .no_mouse_inputs = !interactive,
            .no_nav_inputs = !interactive,
            .no_nav_focus = !interactive,
            .no_move = !interactive,
            .no_resize = true,
        },
    });
    if (window_y) |y| y.* = zgui.getWindowPos()[1];
    return expanded;
}

fn drawDebugWindow(engine: *Engine, scene: *const Scene) void {
    const expanded = beginDiagnosticWindow(.debug, engine);
    defer zgui.end();
    if (!expanded) return;

    zgui.text("camera: {d:2.2}, {d:2.2}, {d:2.2}", .{
        scene.camera.position[0],
        scene.camera.position[1],
        scene.camera.position[2],
    });

    const stats = &engine.gctx.stats;

    zgui.beginGroup();
    zgui.text("Frame stats", .{});
    zgui.text("time: {d:.1}s", .{stats.time});
    zgui.text("fps: {d:.1}", .{stats.fps});
    zgui.text("frame time: {d:.1}ms", .{stats.delta_time * 1000});
    zgui.text("cpu time (avg): {d:.1}", .{stats.average_cpu_time});
    // zgui.text("fps_counter: {d}", .{stats.fps_counter});
    // zgui.text("fps_refresh_time: {d}", .{stats.fps_refresh_time});
    // zgui.text("cpu_frame_number: {d}", .{stats.cpu_frame_number});
    // zgui.text("gpu_frame_number: {d}", .{stats.gpu_frame_number});
    zgui.text("objects drawn: {d}", .{engine.frame_stats.game_objects_drawn_count});
    zgui.text("shadow map pass time taken: {d:.3}ms", .{engine.frame_stats.shadow_map_pass_time_taken});
    for (engine.frame_stats.shadows, 0..) |stats_layer, layer| {
        zgui.text("shadow {d}  {d} objects  {d} chunk layers  {d} triangles", .{ layer, stats_layer.objects, stats_layer.chunk_layers, stats_layer.triangles });
    }
    zgui.text("main pass time taken: {d:.3}ms", .{engine.frame_stats.main_pass_time_taken});
    zgui.text("object candidates (4 passes): {d}", .{engine.frame_stats.object_visibility.candidates});
    zgui.text("object bounds tests (4 passes): {d}", .{engine.frame_stats.object_visibility.exact_tests});
    zgui.text("object hierarchy tests (4 passes): {d}", .{engine.frame_stats.object_visibility.node_tests});
    zgui.text("instances written: {d}", .{engine.frame_stats.instances_written_count});
    zgui.endGroup();
}

fn diagnosticCombo(
    label: [:0]const u8,
    selected: anytype,
    labels: std.EnumArray(std.meta.Child(@TypeOf(selected)), [:0]const u8),
    interactive: bool,
) void {
    if (!zgui.beginCombo(label, .{ .preview_value = labels.get(selected.*) })) return;
    defer zgui.endCombo();
    if (!interactive) {
        zgui.closeCurrentPopup();
        return;
    }
    for (std.enums.values(std.meta.Child(@TypeOf(selected)))) |option| {
        const current = selected.* == option;
        if (zgui.selectable(labels.get(option), .{ .selected = current })) selected.* = option;
        if (current) zgui.setItemDefaultFocus();
    }
}

fn drawLightingWindow(engine: *Engine, scene: *Scene) void {
    const expanded = beginDiagnosticWindow(.lighting, engine);
    defer zgui.end();
    if (!expanded) return;
    drawLightingControls(engine, scene);
}

fn drawLightingControls(engine: *Engine, scene: *Scene) void {
    const item_width = tuningItemWidth();
    zgui.pushItemWidth(item_width);
    defer zgui.popItemWidth();
    zgui.beginDisabled(.{ .disabled = !engine.debug_panels_interactive });
    defer zgui.endDisabled();

    if (@import("builtin").mode == .debug)
        engine.lighting_presets.draw(engine, engine.lighting_preset_dir, item_width);

    if (scene.directional_light) |*sun| {
        zgui.separatorText("Sun");
        var angles = SunAngles.fromDirection(sun.params.direction);
        const azimuth_changed = tuningSlider("Azimuth (deg)", &angles.azimuth, SunAngles.min_azimuth, SunAngles.max_azimuth);
        const elevation_changed = tuningSlider("Elevation (deg)", &angles.elevation, SunAngles.min_elevation, SunAngles.max_elevation);
        if (azimuth_changed or elevation_changed) sun.params.direction = angles.direction();
        editLinearColor("Sun color", sun.params.color[0..3]);
        _ = tuningSlider("Sun intensity", &sun.params.intensity, 0, lighting_preset.max_sun_intensity);
        drawDirectionalDiffuseControls(&sun.params.diffuse, engine.debug_panels_interactive);
    }

    zgui.separatorText("Hemisphere");
    editLinearColor("Sky color", &scene.ambient_light.sky);
    _ = tuningSlider("Sky intensity", &scene.ambient_light.sky_intensity, 0, lighting_preset.max_ambient_intensity);
    editLinearColor("Ground color", &scene.ambient_light.ground);
    _ = tuningSlider("Ground intensity", &scene.ambient_light.ground_intensity, 0, lighting_preset.max_ambient_intensity);

    zgui.separatorText("SSAO");
    _ = zgui.checkbox("Enabled", .{ .v = &engine.state.ssao_enabled });
    zgui.sameLine(.{});
    _ = zgui.checkbox("Blur", .{ .v = &engine.state.ssao_blur_enabled });
    _ = tuningSlider("Strength", &engine.state.ssao_strength, 0, lighting_preset.max_ssao_strength);

    zgui.separatorText("Exposure");
    _ = tuningSlider("Exposure (EV)", &engine.exposure_ev, -lighting_preset.max_exposure_ev, lighting_preset.max_exposure_ev);
    diagnosticCombo("Tone mapper", &engine.state.tone_mapper, .init(.{
        .pbr_neutral = "Khronos PBR Neutral",
        .agx = "AgX (approximation)",
        .aces = "ACES (approximation)",
    }), engine.debug_panels_interactive);

    zgui.separator();
    diagnosticCombo("View", &engine.state.lighting_view, .init(.{
        .final = "Final",
        .albedo = "Albedo",
        .normal = "View-space normals",
        .shadow_visibility = "CSM visibility",
        .ambient_occlusion = "SSAO",
        .direct = "Direct lighting",
        .ambient = "Ambient lighting",
    }), engine.debug_panels_interactive);
    if (zgui.button("Reset lighting defaults", .{})) engine.resetLighting();
}

fn drawColorGradingWindow(engine: *Engine) void {
    const expanded = beginDiagnosticWindow(.color_grading, engine);
    defer zgui.end();
    if (expanded) drawColorGradingControls(engine);
}

fn drawColorGradingControls(engine: *Engine) void {
    zgui.pushItemWidth(tuningItemWidth());
    defer zgui.popItemWidth();
    zgui.beginDisabled(.{ .disabled = !engine.debug_panels_interactive });
    defer zgui.endDisabled();

    const grading = &engine.color_grading;
    _ = zgui.checkbox("Enabled", .{ .v = &grading.enabled });
    zgui.setItemTooltip("Toggle grading while keeping your settings.", .{});

    zgui.separatorText("White balance");
    _ = tuningSlider("Temperature", &grading.temperature, -1, 1);
    zgui.setItemTooltip("Cool to warm.", .{});
    _ = tuningSlider("Tint", &grading.tint, -1, 1);
    zgui.setItemTooltip("Green to magenta.", .{});

    zgui.separatorText("Color");
    _ = tuningSlider("Contrast", &grading.contrast, 0, 2);
    _ = tuningSlider("Saturation", &grading.saturation, 0, 2);
    _ = tuningSlider("Vibrance", &grading.vibrance, -1, 1);
    zgui.setItemTooltip("Adjusts less saturated colors more strongly.", .{});

    zgui.separatorText("Split Toning");
    editLinearColor("Shadows", &grading.split_toning.shadows);
    editLinearColor("Highlights", &grading.split_toning.highlights);
    _ = tuningSlider("Strength", &grading.split_toning.strength, 0, 1);
    _ = tuningSlider("Balance", &grading.split_toning.balance, -1, 1);
    zgui.setItemTooltip("Favor the shadow tint or the highlight tint.", .{});

    if (zgui.button("Reset grading", .{})) engine.resetColorGrading();
}

fn drawDirectionalDiffuseControls(settings: *DirectionalDiffuse, interactive: bool) void {
    const initial = settings.clamped();
    var diffuse = initial;
    diagnosticCombo("Diffuse model", &diffuse.model, .init(.{
        .lambert = "Lambert",
        .half_lambert = "Half-Lambert",
        .wrap = "Wrap",
        .toon = "Toon",
        .smooth_toon = "Smooth Toon",
    }), interactive);
    if (diffuse.model != .lambert) {
        _ = tuningSlider("Model strength", &diffuse.strength, 0, 1);
        zgui.setItemTooltip("0 gives Lambert, 1 gives the full selected response.", .{});
    }
    switch (diffuse.model) {
        .wrap => _ = tuningSlider("Wrap amount", &diffuse.wrap, 0, DirectionalDiffuse.max_wrap),
        .toon, .smooth_toon => {
            diagnosticCombo("Toon bands", &diffuse.bands, .init(.{ .two = "2", .three = "3" }), interactive);
            diffuse = diffuse.clamped();
            const max_lower = if (diffuse.bands == .three) diffuse.upper_threshold - DirectionalDiffuse.min_band_gap else DirectionalDiffuse.max_threshold;
            _ = tuningSlider("First threshold", &diffuse.lower_threshold, DirectionalDiffuse.min_threshold, max_lower);
            if (diffuse.bands == .three) {
                _ = tuningSlider("Second threshold", &diffuse.upper_threshold, diffuse.lower_threshold + DirectionalDiffuse.min_band_gap, DirectionalDiffuse.max_threshold);
            }
            if (diffuse.model == .smooth_toon) {
                _ = tuningSlider("Band softness", &diffuse.softness, 0, DirectionalDiffuse.max_softness);
                zgui.setItemTooltip("Transition half-width. Nearby bands limit the effective width.", .{});
            }
        },
        else => {},
    }
    if (!std.meta.eql(initial, diffuse)) settings.* = diffuse.clamped();
}

fn tuningItemWidth() f32 {
    const scale = zgui.getStyle().font_scale_dpi;
    return std.math.clamp(zgui.io.getDisplaySize()[0] - 178 * scale, 76 * scale, 190 * scale);
}

fn tuningSlider(label: [:0]const u8, value: *f32, min: f32, max: f32) bool {
    return zgui.sliderFloat(label, .{ .v = value, .min = min, .max = max, .cfmt = "%.2f", .flags = .{ .always_clamp = true } });
}

fn editLinearColor(label: [:0]const u8, linear: *[3]f32) void {
    var display: [3]f32 = undefined;
    for (&display, linear) |*channel, value| {
        const clipped = std.math.clamp(value, 0, 1);
        channel.* = if (clipped <= 0.0031308) 12.92 * clipped else 1.055 * std.math.pow(f32, clipped, 1.0 / 2.4) - 0.055;
    }
    if (zgui.colorEdit3(label, .{ .col = &display, .flags = .{ .no_picker = true, .no_options = true } })) {
        for (linear, display) |*channel, value| {
            const clipped = std.math.clamp(value, 0, 1);
            channel.* = if (clipped <= 0.04045) clipped / 12.92 else std.math.pow(f32, (clipped + 0.055) / 1.055, 2.4);
        }
    }
}

pub fn endFrame(pass: wgpu.RenderPassEncoder) void {
    zgui.backend.draw(pass);
}

test "GUI layout scale accounts for framebuffer density on Retina and scaled desktops" {
    try std.testing.expectEqualDeep([2]f32{ 1, 1 }, layoutScale(.{ 2, 2 }, .{ 1280, 800 }, .{ 2560, 1600 }));
    try std.testing.expectEqualDeep([2]f32{ 2, 2 }, layoutScale(.{ 2, 2 }, .{ 1280, 800 }, .{ 1280, 800 }));
    try std.testing.expectEqualDeep([2]f32{ 1, 1 }, layoutScale(.{ 1, 1 }, .{ 1280, 800 }, .{ 1280, 800 }));
    try std.testing.expectEqualDeep([2]f32{ 1, 1 }, layoutScale(.{ 2, 2 }, .{ 0, 0 }, .{ 0, 0 }));
}

const DiagnosticPanelTest = struct {
    const Window = struct {
        position: [2]f32,
        size: [2]f32,
        title_height: f32,
        collapsed: bool,
        scroll: f32,
        scroll_limit: f32,

        fn title(window: Window, x_offset: f32) [2]f32 {
            return .{ window.position[0] + x_offset, window.position[1] + window.title_height * 0.5 };
        }
    };

    engine: Engine = undefined,
    scene: Scene = undefined,
    reset_center: [2]f32 = undefined,
    grading_enabled_center: [2]f32 = undefined,
    grading_reset_center: [2]f32 = undefined,

    fn init(fixture: *DiagnosticPanelTest, directory: ?std.Io.Dir) void {
        fixture.engine.debug_panels_interactive = false;
        fixture.engine.lighting_window_y = null;
        fixture.engine.color_grading_window_y = null;
        fixture.engine.io = std.testing.io;
        fixture.engine.allocator = std.testing.allocator;
        fixture.engine.active_scene = &fixture.scene;
        fixture.engine.state = .{};
        fixture.engine.exposure_ev = 0;
        fixture.engine.color_grading = .defaults;
        fixture.scene.directional_light = .init(@import("light.zig").default_directional_light);
        fixture.scene.ambient_light = .{};
        if (@import("builtin").mode == .debug) {
            fixture.engine.lighting_presets = .{};
            fixture.engine.lighting_preset_dir = directory;
        }
    }

    fn deinit(fixture: *DiagnosticPanelTest) void {
        if (@import("builtin").mode == .debug) fixture.engine.lighting_presets.deinit(fixture.engine.allocator);
    }

    fn frame(fixture: *DiagnosticPanelTest, mouse: [2]f32, down: bool) [std.enums.values(DiagnosticPanel).len]Window {
        zgui.io.addMousePositionEvent(mouse[0], mouse[1]);
        zgui.io.addMouseButtonEvent(.left, down);
        zgui.newFrame();
        var windows: [std.enums.values(DiagnosticPanel).len]Window = undefined;
        for (std.enums.values(DiagnosticPanel), &windows) |panel, *window| {
            const expanded = beginDiagnosticWindow(panel, &fixture.engine);
            defer zgui.end();
            if (expanded) switch (panel) {
                .debug => zgui.textUnformatted("shadow 2  0 objects  0 chunk layers  0 triangles"),
                .lighting => {
                    drawLightingControls(&fixture.engine, &fixture.scene);
                    fixture.reset_center = lastItemCenter();
                },
                .color_grading => {
                    const cursor = zgui.getCursorScreenPos();
                    const half_height = zgui.getFrameHeight() * 0.5;
                    fixture.grading_enabled_center = .{ cursor[0] + half_height, cursor[1] + half_height };
                    drawColorGradingControls(&fixture.engine);
                    fixture.grading_reset_center = lastItemCenter();
                },
            };
            window.* = .{
                .position = zgui.getWindowPos(),
                .size = zgui.getWindowSize(),
                .title_height = zgui.getFrameHeight(),
                .collapsed = zgui.isWindowCollapsed(),
                .scroll = zgui.getScrollY(),
                .scroll_limit = zgui.getScrollMaxY(),
            };
        }
        zgui.render();
        return windows;
    }

    fn lastItemCenter() [2]f32 {
        const min = zgui.getItemRectMin();
        const max = zgui.getItemRectMax();
        return .{ (min[0] + max[0]) * 0.5, (min[1] + max[1]) * 0.5 };
    }

    fn click(fixture: *DiagnosticPanelTest, position: [2]f32) void {
        _ = fixture.frame(position, false);
        _ = fixture.frame(position, true);
        _ = fixture.frame(position, false);
    }
};

test "diagnostic panels drag and collapse independently in logical mouse units on Retina" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(1280, 820);
    zgui.io.setDisplayFramebufferScale(2, 2);
    zgui.io.setDeltaTime(1.0 / 60.0);
    var dpi = DpiScaling.init();
    dpi.update(layoutScale(.{ 2, 2 }, .{ 1280, 820 }, .{ 2560, 1640 }));

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var fixture: DiagnosticPanelTest = .{};
    fixture.init(temp.dir);
    defer fixture.deinit();
    const grading: @import("color_grading.zig").ColorGrading = .{ .tint = 0.3, .vibrance = 0.15 };
    fixture.engine.color_grading = grading;
    _ = fixture.frame(.{ 0, 0 }, false);
    const initial = fixture.frame(.{ 0, 0 }, false);
    try std.testing.expect(!initial[0].collapsed and initial[1].collapsed);
    try std.testing.expect(initial[0].position[0] + initial[0].size[0] < initial[1].position[0]);
    try std.testing.expectEqual(initial[0].position[1], initial[1].position[1]);

    // Another UI owns the mouse while diagnostics are passive.
    const passive_start = initial[0].title(30);
    _ = fixture.frame(passive_start, false);
    try std.testing.expect(!zgui.io.getWantCaptureMouse());
    _ = fixture.frame(passive_start, true);
    _ = fixture.frame(.{ 240, 130 }, true);
    try std.testing.expectEqual(initial[0].position, fixture.frame(.{ 240, 130 }, false)[0].position);

    fixture.engine.debug_panels_interactive = true;
    var windows = initial;
    for (0..2) |i| {
        const start = windows[i].title(60);
        const end = [2]f32{ start[0] + 74, start[1] + 102 };
        _ = fixture.frame(start, false);
        _ = fixture.frame(start, true);
        _ = fixture.frame(end, true);
        windows = fixture.frame(end, false);
        try std.testing.expectEqual([2]f32{ initial[i].position[0] + 74, initial[i].position[1] + 102 }, windows[i].position);
        try std.testing.expectEqual(initial[i].collapsed, windows[i].collapsed);

        const collapse = windows[i].title(zgui.getStyle().frame_padding[0] + 8);
        _ = fixture.frame(collapse, false);
        _ = fixture.frame(collapse, true);
        _ = fixture.frame(collapse, false);
        windows = fixture.frame(collapse, false);
        try std.testing.expectEqual(!initial[i].collapsed, windows[i].collapsed);
    }
    try std.testing.expect(windows[0].collapsed and !windows[1].collapsed);
    try std.testing.expectEqual([2]f32{ initial[0].position[0] + 74, initial[0].position[1] + 102 }, windows[0].position);
    try std.testing.expect(windows[1].position[1] + windows[1].size[1] < 820);

    fixture.engine.exposure_ev = 2;
    fixture.engine.state.tone_mapper = .agx;
    fixture.scene.directional_light.?.params.intensity = 4;
    fixture.scene.directional_light.?.params.diffuse = .{ .model = .smooth_toon, .strength = 0.25, .softness = 0.18 };
    _ = fixture.frame(.{ 0, 0 }, false);
    const smooth_toon_window = fixture.frame(.{ 0, 0 }, false)[1];
    try std.testing.expect(smooth_toon_window.position[1] + smooth_toon_window.size[1] < 820);
    if (smooth_toon_window.scroll_limit > 0) {
        const wheel = [2]f32{ smooth_toon_window.position[0] + 60, smooth_toon_window.position[1] + 50 };
        _ = fixture.frame(wheel, false);
        zgui.io.addMouseWheelEvent(0, -24);
        _ = fixture.frame(wheel, false);
    }
    fixture.click(fixture.reset_center);
    try std.testing.expectEqual(@as(f32, 0), fixture.engine.exposure_ev);
    try std.testing.expectEqual(.pbr_neutral, fixture.engine.state.tone_mapper);
    try std.testing.expectEqual(@as(f32, 1.1), fixture.scene.directional_light.?.params.intensity);
    try std.testing.expectEqualDeep(DirectionalDiffuse.defaults, fixture.scene.directional_light.?.params.diffuse);
    try std.testing.expectEqualDeep(grading, fixture.engine.color_grading);

    zgui.io.setDisplaySize(1280, 320);
    _ = fixture.frame(.{ 0, 0 }, false);
    const small = fixture.frame(.{ 0, 0 }, false);
    try std.testing.expectEqual(windows[1].position, small[1].position);
    try std.testing.expect(small[1].position[1] + small[1].size[1] <= 320);
    try std.testing.expect(small[1].scroll_limit > 0);
    const wheel = [2]f32{ small[1].position[0] + 60, small[1].position[1] + 50 };
    _ = fixture.frame(wheel, false);
    zgui.io.addMouseWheelEvent(0, -24);
    const scrolled = fixture.frame(wheel, false);
    try std.testing.expectEqual(scrolled[1].scroll_limit, scrolled[1].scroll);
    try std.testing.expect(fixture.reset_center[1] < 320);
}

test "color grading panel moves independently and bypass and reset preserve lighting" {
    const ColorGrading = @import("color_grading.zig").ColorGrading;
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(1280, 820);
    zgui.io.setDisplayFramebufferScale(2, 2);
    zgui.io.setDeltaTime(1.0 / 60.0);
    var dpi = DpiScaling.init();
    dpi.update(.{ 1, 1 });

    var fixture: DiagnosticPanelTest = .{};
    fixture.init(null);
    defer fixture.deinit();
    fixture.engine.debug_panels_interactive = true;
    fixture.engine.exposure_ev = 1.5;
    fixture.engine.state = .{ .tone_mapper = .agx, .ssao_enabled = false, .ssao_strength = 0.72 };
    const lighting = fixture.engine.state;
    const original: ColorGrading = .{ .temperature = -0.35, .saturation = 0.7, .split_toning = .{ .strength = 0.5 } };
    fixture.engine.color_grading = original;

    _ = fixture.frame(.{ 0, 0 }, false);
    const initial = fixture.frame(.{ 0, 0 }, false);
    try std.testing.expect(initial[1].collapsed and initial[2].collapsed);
    try std.testing.expect(initial[1].position[0] + initial[1].size[0] < initial[2].position[0]);
    fixture.click(initial[2].title(zgui.getStyle().frame_padding[0] + 8));
    const opened = fixture.frame(.{ 0, 0 }, false);
    try std.testing.expect(opened[1].collapsed and !opened[2].collapsed);

    const drag_from = opened[2].title(60);
    const drag_to = [2]f32{ drag_from[0] - 36, drag_from[1] + 78 };
    _ = fixture.frame(drag_from, false);
    _ = fixture.frame(drag_from, true);
    _ = fixture.frame(drag_to, true);
    const moved = fixture.frame(drag_to, false);
    try std.testing.expectEqual(opened[0].position, moved[0].position);
    try std.testing.expectEqual(opened[1].position, moved[1].position);
    try std.testing.expectEqual([2]f32{ opened[2].position[0] - 36, opened[2].position[1] + 78 }, moved[2].position);

    fixture.engine.debug_panels_interactive = false;
    fixture.click(fixture.grading_enabled_center);
    try std.testing.expectEqualDeep(original, fixture.engine.color_grading);
    fixture.engine.debug_panels_interactive = true;
    fixture.click(fixture.grading_enabled_center);
    var bypassed = original;
    bypassed.enabled = false;
    try std.testing.expectEqualDeep(bypassed, fixture.engine.color_grading);
    try std.testing.expectEqual(@as(u32, 0), fixture.engine.displaySettings().grading.flags);
    fixture.click(fixture.grading_enabled_center);
    try std.testing.expectEqualDeep(original, fixture.engine.color_grading);
    try std.testing.expect(fixture.engine.displaySettings().grading.flags != 0);

    zgui.io.setDisplaySize(1280, 320);
    _ = fixture.frame(.{ 0, 0 }, false);
    const compact = fixture.frame(.{ 0, 0 }, false)[2];
    try std.testing.expect(compact.position[1] + compact.size[1] <= 320);
    try std.testing.expect(compact.scroll_limit > 0);
    const wheel = [2]f32{ compact.position[0] + 60, compact.position[1] + 50 };
    _ = fixture.frame(wheel, false);
    zgui.io.addMouseWheelEvent(0, -24);
    const scrolled = fixture.frame(wheel, false)[2];
    try std.testing.expectEqual(scrolled.scroll_limit, scrolled.scroll);
    fixture.click(fixture.grading_reset_center);
    try std.testing.expectEqualDeep(ColorGrading.defaults, fixture.engine.color_grading);
    try std.testing.expectEqual(@as(f32, 1.5), fixture.engine.exposure_ev);
    try std.testing.expectEqualDeep(lighting, fixture.engine.state);
}
