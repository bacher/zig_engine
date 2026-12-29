const std = @import("std");
const zgui = @import("zgui");
const Engine = @import("engine.zig").Engine;
const lighting_preset = @import("lighting_preset.zig");
const preset_store = @import("preset_store.zig");
const Selection = preset_store.Selection;
const Store = preset_store.Store;

const Name = [preset_store.max_name_len:0]u8;

fn selectionName(selection: Selection) []const u8 {
    return switch (selection) {
        .builtin => |builtin| builtin.label(),
        .named => |name| name,
    };
}

pub const State = struct {
    name: Name = @splat(0),
    saved_names: ?[][]u8 = null,
    pending_name: ?Name = null,
    status_buffer: [224]u8 = undefined,
    status_len: usize = 0,

    pub fn deinit(state: *State, allocator: std.mem.Allocator) void {
        if (state.saved_names) |names| {
            for (names) |name| allocator.free(name);
            allocator.free(names);
        }
        state.saved_names = null;
    }

    fn status(state: *State, comptime format: []const u8, args: anytype) void {
        const message = std.fmt.bufPrint(&state.status_buffer, format, args) catch unreachable;
        state.status_len = message.len;
    }

    fn apply(state: *State, engine: *Engine, name: []const u8, preset: lighting_preset.Preset) bool {
        engine.applyLightingPreset(preset) catch |err| {
            state.status("Could not apply {s} ({s}).", .{ name, @errorName(err) });
            return false;
        };
        return true;
    }

    fn load(state: *State, engine: *Engine, store: Store, name: []const u8) bool {
        const preset = store.load(engine.allocator, name) catch |err| {
            state.status("Could not load {s} ({s}).", .{ name, @errorName(err) });
            return false;
        };
        if (!state.apply(engine, name, preset)) return false;
        state.pending_name = null;
        @memset(&state.name, 0);
        @memcpy(state.name[0..name.len], name);
        return true;
    }

    fn remember(state: *State, store: ?Store, selection: Selection, action: []const u8) void {
        const name = selectionName(selection);
        const available = store orelse {
            state.status("{s} {s}. Could not remember the selection.", .{ action, name });
            return;
        };
        available.saveSelection(selection) catch |err| {
            state.status("{s} {s}. Could not remember the selection ({s}).", .{ action, name, @errorName(err) });
            return;
        };
        state.status("{s} {s}.", .{ action, name });
    }

    pub fn restore(state: *State, engine: *Engine, store: Store) void {
        const selection = (store.loadSelection(engine.allocator) catch |err| {
            state.status("Could not read the last lighting preset ({s}).", .{@errorName(err)});
            std.log.warn("{s}", .{state.status_buffer[0..state.status_len]});
            return;
        }) orelse return;
        defer selection.deinit(engine.allocator);
        const restored = switch (selection) {
            .builtin => |builtin| state.apply(engine, builtin.label(), builtin.preset()),
            .named => |name| state.load(engine, store, name),
        };
        if (restored) {
            state.status("Restored {s}.", .{selectionName(selection)});
        } else {
            std.log.warn("{s}", .{state.status_buffer[0..state.status_len]});
        }
    }

    fn save(state: *State, engine: *Engine, store: Store, requested_name: Name, overwrite: bool) void {
        const preset = engine.captureLightingPreset() catch |err| {
            state.status("Could not capture lighting ({s}).", .{@errorName(err)});
            return;
        };
        const name = std.mem.sliceTo(&requested_name, 0);
        store.save(name, preset, overwrite) catch |err| {
            switch (err) {
                error.PathAlreadyExists => if (!overwrite) {
                    state.pending_name = requested_name;
                    state.status_len = 0;
                    return;
                },
                error.InvalidName => {
                    state.status("Use a name up to {d} bytes with letters, numbers, spaces, hyphens or underscores.", .{preset_store.max_name_len});
                    return;
                },
                else => {},
            }
            state.status("Could not save {s} ({s}).", .{ name, @errorName(err) });
            return;
        };
        state.remember(store, .{ .named = name }, "Saved");
    }

    fn drawSavedList(state: *State, engine: *Engine, store: Store) void {
        if (!zgui.beginCombo("##SavedLightingPresets", .{
            .preview_value = "Load saved preset",
            .flags = .{ .height_small = true },
        })) return;
        defer zgui.endCombo();
        if (!engine.debug_panels_interactive) {
            zgui.closeCurrentPopup();
            return;
        }
        if (zgui.isWindowAppearing()) {
            state.deinit(engine.allocator);
            state.saved_names = store.list(engine.allocator) catch |err| names: {
                state.status("Could not list presets ({s}).", .{@errorName(err)});
                break :names null;
            };
        }
        const names = state.saved_names orelse {
            zgui.textUnformatted("Cannot read saved presets.");
            return;
        };
        if (names.len == 0) zgui.textUnformatted("No saved presets.");
        for (names) |name| {
            var label: Name = @splat(0);
            @memcpy(label[0..name.len], name);
            if (zgui.selectable(label[0..name.len :0], .{}) and state.load(engine, store, name))
                state.remember(store, .{ .named = name }, "Applied");
        }
    }

    pub fn draw(state: *State, engine: *Engine, directory: ?std.Io.Dir, item_width: f32) void {
        if (!zgui.collapsingHeader("Presets", .{ .default_open = true })) return;
        const scale = zgui.getStyle().font_scale_dpi;
        const split_buttons = zgui.io.getDisplaySize()[0] < 330 * scale;
        const store: ?Store = if (directory) |dir| .init(engine.io, dir) else null;
        for (std.enums.values(lighting_preset.Builtin), 0..) |builtin, i| {
            if (i != 0 and !(split_buttons and i == 2)) zgui.sameLine(.{});
            if (zgui.button(builtin.label(), .{}) and state.apply(engine, builtin.label(), builtin.preset())) {
                state.pending_name = null;
                state.remember(store, .{ .builtin = builtin }, "Applied");
            }
            switch (builtin) {
                .natural => zgui.setItemTooltip("Restore default lighting and grading.", .{}),
                .cozy => zgui.setItemTooltip("Soft, warm light with wrapped diffuse.", .{}),
                .stylized => zgui.setItemTooltip("Cool light with violet shadows and smooth toon bands.", .{}),
                .graphic => zgui.setItemTooltip("Punchy colors with sharp toon bands.", .{}),
            }
        }

        if (store) |available| {
            state.drawSavedList(engine, available);
            zgui.setNextItemWidth(@min(item_width, 155 * scale));
            if (zgui.inputTextWithHint("##LightingPresetName", .{ .hint = "Preset name", .buf = &state.name }) and state.pending_name != null) {
                state.pending_name = null;
                state.status_len = 0;
            }
            zgui.sameLine(.{});
            if (zgui.button("Save preset", .{})) {
                state.pending_name = null;
                state.save(engine, available, state.name, false);
            }
        } else {
            zgui.textUnformatted("Cannot access the launch directory.");
        }

        zgui.pushTextWrapPos(zgui.getCursorPosX() + @min(272 * scale, item_width + 68 * scale));
        defer zgui.popTextWrapPos();
        if (state.status_len != 0) zgui.textWrapped("{s}", .{state.status_buffer[0..state.status_len]});
        if (state.pending_name) |name| {
            const available = store orelse return;
            zgui.textWrapped("Replace the saved preset {s}?", .{std.mem.sliceTo(&name, 0)});
            if (zgui.button("Overwrite", .{})) {
                state.pending_name = null;
                state.save(engine, available, name, true);
            }
            zgui.sameLine(.{});
            if (zgui.button("Cancel##OverwritePreset", .{})) {
                state.pending_name = null;
                state.status("Save cancelled.", .{});
            }
        }
    }
};

const PresetUiTest = struct {
    const item_width = 190;
    engine: *Engine,
    state: State = .{},
    directory: std.Io.Dir,
    origin: [2]f32 = undefined,
    overwrite: [2]f32 = undefined,
    cancel: [2]f32 = undefined,

    fn frame(fixture: *PresetUiTest, mouse: [2]f32, down: bool) void {
        zgui.io.addMousePositionEvent(mouse[0], mouse[1]);
        zgui.io.addMouseButtonEvent(.left, down);
        zgui.newFrame();
        zgui.setNextWindowPos(.{ .x = 10, .y = 10 });
        zgui.setNextWindowSize(.{ .w = 340, .h = 290 });
        if (zgui.begin("Preset controls test", .{ .flags = .{ .no_title_bar = true } })) {
            fixture.origin = zgui.getCursorScreenPos();
            fixture.state.draw(fixture.engine, fixture.directory, item_width);
            if (fixture.state.pending_name != null) {
                const min = zgui.getItemRectMin();
                const max = zgui.getItemRectMax();
                fixture.cancel = .{ (min[0] + max[0]) / 2, (min[1] + max[1]) / 2 };
                fixture.overwrite = .{ min[0] - zgui.getStyle().item_spacing[0] - 12, fixture.cancel[1] };
            }
        }
        zgui.end();
        zgui.render();
    }

    fn click(fixture: *PresetUiTest, position: [2]f32) void {
        fixture.frame(position, false);
        fixture.frame(position, true);
        fixture.frame(position, false);
    }

    fn row(fixture: *const PresetUiTest, index: f32, x_offset: f32) [2]f32 {
        return .{
            fixture.origin[0] + x_offset,
            fixture.origin[1] + zgui.getFrameHeightWithSpacing() * index + zgui.getFrameHeight() * 0.5,
        };
    }
};

fn expectSelection(store: Store, expected: Selection) !void {
    const selection = (try store.loadSelection(std.testing.allocator)) orelse return error.NoSelection;
    defer selection.deinit(std.testing.allocator);
    try std.testing.expectEqualDeep(expected, selection);
}

test "preset widgets apply a look, save and browse it, and require overwrite confirmation" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDeltaTime(1.0 / 60.0);
    zgui.io.setDisplaySize(360, 310);

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var scene: @import("scene.zig").Scene = undefined;
    scene.directional_light = .init(@import("light.zig").default_directional_light);
    scene.ambient_light = .{};
    var engine: Engine = undefined;
    engine.io = std.testing.io;
    engine.allocator = std.testing.allocator;
    engine.active_scene = &scene;
    engine.state = .{ .lighting_view = .ambient };
    engine.exposure_ev = 0;
    engine.color_grading = .defaults;
    engine.debug_panels_interactive = true;

    var fixture: PresetUiTest = .{ .engine = &engine, .directory = temp.dir };
    defer fixture.state.deinit(engine.allocator);
    const store = Store.init(engine.io, temp.dir);
    const cozy = lighting_preset.Builtin.cozy.preset();
    const natural = lighting_preset.Builtin.natural.preset();
    fixture.frame(.{ 0, 0 }, false);
    const natural_button = fixture.row(1, 15);
    const cozy_button = fixture.row(1, zgui.calcTextSize("Natural", .{})[0] + 2 * zgui.getStyle().frame_padding[0] +
        zgui.getStyle().item_spacing[0] + 15);
    fixture.click(cozy_button);
    try std.testing.expectEqualDeep(cozy, try engine.captureLightingPreset());
    try std.testing.expectEqual(.final, engine.state.lighting_view);
    try expectSelection(store, .{ .builtin = .cozy });

    const name_field = fixture.row(3, 25);
    fixture.click(name_field);
    zgui.io.addInputCharactersUTF8("Field");
    fixture.frame(name_field, false);
    try std.testing.expectEqualStrings("Field", std.mem.sliceTo(&fixture.state.name, 0));
    const save_button = fixture.row(3, 155 + zgui.getStyle().item_spacing[0] + 22);
    fixture.click(save_button);
    try std.testing.expectEqualDeep(cozy, try store.load(engine.allocator, "Field"));
    try expectSelection(store, .{ .named = "Field" });

    fixture.click(natural_button);
    try std.testing.expectEqualDeep(natural, try engine.captureLightingPreset());
    try expectSelection(store, .{ .builtin = .natural });
    const load_list = fixture.row(2, 26);
    fixture.click(load_list);
    try std.testing.expectEqualStrings("Field", fixture.state.saved_names.?[0]);
    fixture.click(.{ load_list[0], load_list[1] + zgui.getFrameHeightWithSpacing() });
    try std.testing.expectEqualDeep(cozy, try engine.captureLightingPreset());
    try expectSelection(store, .{ .named = "Field" });

    fixture.click(natural_button);
    fixture.click(save_button);
    try std.testing.expect(fixture.state.pending_name != null);
    try std.testing.expectEqualDeep(cozy, try store.load(engine.allocator, "Field"));
    try expectSelection(store, .{ .builtin = .natural });
    fixture.click(fixture.cancel);
    try std.testing.expect(fixture.state.pending_name == null);
    try std.testing.expectEqualDeep(cozy, try store.load(engine.allocator, "Field"));
    engine.color_grading.temperature = 0.5;
    fixture.click(save_button);
    try std.testing.expect(fixture.state.pending_name != null);
    engine.exposure_ev = 1.25;
    engine.resetColorGrading();
    const current = try engine.captureLightingPreset();
    fixture.click(fixture.overwrite);
    try std.testing.expect(fixture.state.pending_name == null);
    try std.testing.expectEqualDeep(current, try store.load(engine.allocator, "Field"));
    try expectSelection(store, .{ .named = "Field" });

    fixture.click(save_button);
    try std.testing.expect(fixture.state.pending_name != null);
    engine.exposure_ev = 7;
    fixture.click(fixture.overwrite);
    try std.testing.expect(fixture.state.pending_name == null);
    try std.testing.expectEqualStrings("Could not capture lighting (InvalidPreset).", fixture.state.status_buffer[0..fixture.state.status_len]);
    try std.testing.expectEqualDeep(current, try store.load(engine.allocator, "Field"));
}

test "startup restores the last built-in or named preset in Debug" {
    const Builtin = lighting_preset.Builtin;
    var scene: @import("scene.zig").Scene = undefined;
    scene.directional_light = .init(@import("light.zig").default_directional_light);
    scene.ambient_light = .{};
    var engine: Engine = undefined;
    engine.active_scene = &scene;
    engine.state = .{};
    engine.exposure_ev = 0;
    engine.color_grading = .defaults;

    if (@import("builtin").mode != .debug) {
        engine.restoreLightingPreset();
        try std.testing.expectEqualDeep(Builtin.natural.preset(), try engine.captureLightingPreset());
        return;
    }

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    engine.io = std.testing.io;
    engine.allocator = std.testing.allocator;
    engine.lighting_preset_dir = temp.dir;
    engine.lighting_presets = .{};
    const store = Store.init(engine.io, temp.dir);

    engine.restoreLightingPreset();
    try std.testing.expectEqual(null, try store.loadSelection(engine.allocator));
    try std.testing.expectEqualDeep(Builtin.natural.preset(), try engine.captureLightingPreset());
    try store.saveSelection(.{ .builtin = .stylized });
    engine.restoreLightingPreset();
    try std.testing.expectEqualDeep(Builtin.stylized.preset(), try engine.captureLightingPreset());

    const saved = Builtin.cozy.preset();
    try store.save("Field", saved, false);
    try store.saveSelection(.{ .named = "Field" });
    engine.restoreLightingPreset();
    try std.testing.expectEqualDeep(saved, try engine.captureLightingPreset());

    try engine.applyLightingPreset(Builtin.natural.preset());
    try store.saveSelection(.{ .named = "Missing look" });
    engine.restoreLightingPreset();
    try std.testing.expectEqualDeep(Builtin.natural.preset(), try engine.captureLightingPreset());
    try expectSelection(store, .{ .named = "Missing look" });
    const state = &engine.lighting_presets;
    try std.testing.expectEqualStrings("Could not load Missing look (FileNotFound).", state.status_buffer[0..state.status_len]);
}
