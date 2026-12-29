const std = @import("std");
const lighting_preset = @import("lighting_preset.zig");
const Preset = lighting_preset.Preset;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const directory_name = "lighting-presets";
pub const max_name_len = 64;
const extension = ".zon";
const max_file_size = 4 * 1024;
const format_version = 1;
const selection_filename = ".last-selected";
const max_selection_size = 256;
const selection_version = 1;

const Header = struct { version: u32 };
const Version1 = struct { version: u32, preset: RequiredFields(Preset) };
const SelectionFile = struct { version: u32, selection: Selection };

pub const Selection = union(enum) {
    builtin: lighting_preset.Builtin,
    named: []const u8,

    /// Frees a selection returned by Store.loadSelection.
    pub fn deinit(self: Selection, allocator: Allocator) void {
        if (self == .named) allocator.free(self.named);
    }
};

pub const Store = struct {
    io: Io,
    root: Io.Dir,

    pub fn init(io: Io, root: Io.Dir) Store {
        return .{ .io = io, .root = root };
    }

    /// Returns sorted file stems. The caller owns the slice and each name.
    pub fn list(self: Store, allocator: Allocator) ![][]u8 {
        const dir = self.root.openDir(self.io, directory_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return allocator.alloc([]u8, 0),
            else => return err,
        };
        defer dir.close(self.io);

        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |name| allocator.free(name);
            names.deinit(allocator);
        }
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, extension)) continue;
            const name = entry.name[0 .. entry.name.len - extension.len];
            validateName(name) catch continue;
            const kind = if (entry.kind == .unknown) blk: {
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :blk stat.kind;
            } else entry.kind;
            if (kind != .file) continue;
            try names.ensureUnusedCapacity(allocator, 1);
            names.appendAssumeCapacity(try allocator.dupe(u8, name));
        }
        std.mem.sortUnstable([]u8, names.items, {}, nameLessThan);
        return names.toOwnedSlice(allocator);
    }

    pub fn load(self: Store, allocator: Allocator, name: []const u8) !Preset {
        var filename: [max_name_len + extension.len]u8 = undefined;
        const path = try fileName(&filename, name);
        const dir = try self.root.openDir(self.io, directory_name, .{ .follow_symlinks = false });
        defer dir.close(self.io);

        var contents: [max_file_size + 1]u8 = undefined;
        const source = try readDocument(self.io, dir, path, &contents);

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var ast = try std.zig.Ast.parse(allocator, source, .{ .mode = .zon });
        defer ast.deinit(allocator);
        var zoir = try std.zig.ZonGen.generate(allocator, ast, .{ .parse_str_lits = false });
        defer zoir.deinit(allocator);
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        var options: std.zon.parse.FromZoirOptions = .{
            .arena = arena.allocator(),
            .ast = &ast,
            .zoir = &zoir,
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        };
        const header = try std.zon.parse.fromZoirNoAlloc(Header, options);
        if (header.version != format_version) return error.UnsupportedVersion;
        options.ignore_unknown_fields = false;
        const document = try std.zon.parse.fromZoirNoAlloc(Version1, options);
        const preset = copyFields(Preset, document.preset);
        try preset.validate();
        return preset;
    }

    /// A new file requires an unused name. Pass overwrite after confirmation.
    pub fn save(self: Store, name: []const u8, preset: Preset, overwrite: bool) !void {
        var filename: [max_name_len + extension.len]u8 = undefined;
        const path = try fileName(&filename, name);
        try preset.validate();

        var contents: [max_file_size]u8 = undefined;
        const document: Version1 = .{ .version = format_version, .preset = copyFields(RequiredFields(Preset), preset) };
        try self.saveDocument(path, document, &contents, overwrite);
    }

    /// Returns null if the user has no remembered selection.
    /// The caller owns a named result and releases it with Selection.deinit.
    pub fn loadSelection(self: Store, allocator: Allocator) !?Selection {
        const dir = self.root.openDir(self.io, directory_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(self.io);
        var contents: [max_selection_size + 1]u8 = undefined;
        const source = readDocument(self.io, dir, selection_filename, &contents) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const document = try std.zon.parse.fromSlice(SelectionFile, .{
            .gpa = allocator,
            .arena = arena.allocator(),
            .source = source,
            .diagnostics = &diagnostics,
        });
        if (document.version != selection_version) return error.UnsupportedVersion;
        return switch (document.selection) {
            .builtin => |builtin| .{ .builtin = builtin },
            .named => |name| named: {
                try validateName(name);
                break :named .{ .named = try allocator.dupe(u8, name) };
            },
        };
    }

    pub fn saveSelection(self: Store, selection: Selection) !void {
        if (selection == .named) try validateName(selection.named);
        var contents: [max_selection_size]u8 = undefined;
        const document: SelectionFile = .{ .version = selection_version, .selection = selection };
        try self.saveDocument(selection_filename, document, &contents, true);
    }

    fn saveDocument(self: Store, path: []const u8, document: anytype, contents: []u8, overwrite: bool) !void {
        var writer = Io.Writer.fixed(contents);
        std.zon.stringify.serialize(document, .{}, &writer) catch return error.PresetTooLarge;
        writer.writeByte('\n') catch return error.PresetTooLarge;

        self.root.createDir(self.io, directory_name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const dir = try self.root.openDir(self.io, directory_name, .{ .follow_symlinks = false });
        defer dir.close(self.io);
        if (overwrite) {
            const existing = dir.statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (existing) |stat| if (stat.kind != .file) return error.InvalidPresetFile;
        }

        var file = try dir.createFileAtomic(self.io, path, .{ .replace = overwrite });
        defer file.deinit(self.io);
        try file.file.writePositionalAll(self.io, writer.buffered(), 0);
        try file.file.sync(self.io);
        if (overwrite) try file.replace(self.io) else try file.link(self.io);
    }
};

fn readDocument(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8) ![:0]const u8 {
    // Read one extra byte to detect growth after stat and leave room for the ZON sentinel.
    const limit = buffer.len - 1;
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidPresetFile;
    if (stat.size > limit) return error.PresetTooLarge;
    const file = try dir.openFile(io, path, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const len = reader.interface.readSliceShort(buffer) catch return reader.err orelse error.ReadFailed;
    if (len > limit) return error.PresetTooLarge;
    buffer[len] = 0;
    const source = buffer[0..len :0];
    try validateSyntaxLimits(source);
    return source;
}

pub fn validateName(name: []const u8) error{InvalidName}!void {
    if (name.len == 0 or name.len > max_name_len) return error.InvalidName;
    if (!validNameEnd(name[0]) or !validNameEnd(name[name.len - 1])) return error.InvalidName;
    const view = std.unicode.Utf8View.init(name) catch return error.InvalidName;
    var codepoints = view.iterator();
    while (codepoints.nextCodepoint()) |codepoint| {
        if (codepoint < 0x80) {
            const byte: u8 = @intCast(codepoint);
            if (!std.ascii.isAlphanumeric(byte) and byte != ' ' and byte != '_' and byte != '-') return error.InvalidName;
            continue;
        }
        // Exclude Unicode space, control and invisible formatting characters.
        switch (codepoint) {
            0x80...0xA0, 0xAD, 0x61C, 0x1680, 0x180E, 0x2000...0x200F, 0x2028...0x202F, 0x205F...0x206F, 0x3000, 0xFEFF => return error.InvalidName,
            else => {},
        }
    }
    if (reservedDeviceName(name)) return error.InvalidName;
}

fn validNameEnd(byte: u8) bool {
    return byte >= 0x80 or std.ascii.isAlphanumeric(byte);
}

fn reservedDeviceName(name: []const u8) bool {
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    if (name.len <= 3 or !(std.ascii.eqlIgnoreCase(name[0..3], "COM") or std.ascii.eqlIgnoreCase(name[0..3], "LPT"))) return false;
    const suffix = name[3..];
    if (suffix.len == 1) return std.ascii.isDigit(suffix[0]);
    for ([_][]const u8{ "¹", "²", "³" }) |digit| {
        if (std.mem.eql(u8, suffix, digit)) return true;
    }
    return false;
}

fn fileName(buffer: *[max_name_len + extension.len]u8, name: []const u8) ![]const u8 {
    try validateName(name);
    return std.fmt.bufPrint(buffer, "{s}" ++ extension, .{name}) catch unreachable;
}

fn nameLessThan(_: void, lhs: []u8, rhs: []u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn validateSyntaxLimits(source: [:0]const u8) !void {
    if (std.mem.findScalar(u8, source, 0) != null) return error.ParseZon;
    // Keep arbitrary Zig expressions out of the recursive ZON parser. Settings
    // use only container literals, field names and scalar values.
    var tokens = std.zig.Tokenizer.init(source);
    var depth: usize = 0;
    while (true) {
        switch (tokens.next().tag) {
            .eof => {
                if (depth != 0) return error.ParseZon;
                return;
            },
            .l_brace => {
                if (depth == 16) return error.ParseZon;
                depth += 1;
            },
            .r_brace => {
                if (depth == 0) return error.ParseZon;
                depth -= 1;
            },
            .minus => if (tokens.next().tag != .number_literal) return error.ParseZon,
            .identifier, .string_literal, .multiline_string_literal_line, .char_literal, .number_literal, .period, .equal, .comma => {},
            else => return error.ParseZon,
        }
    }
}

// Scenes have defaults for individual controls. Require every control in a
// saved preset so a partial file cannot silently pick up different settings.
fn RequiredFields(comptime T: type) type {
    const fields = @typeInfo(T).@"struct";
    var field_types: [fields.field_types.len]type = undefined;
    for (fields.field_types, &field_types) |field_type, *required| {
        required.* = if (@typeInfo(field_type) == .@"struct") RequiredFields(field_type) else field_type;
    }
    return @Struct(.auto, null, fields.field_names, &field_types, &@splat(.{}));
}

fn copyFields(comptime T: type, value: anytype) T {
    if (T == @TypeOf(value)) return value;
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        @field(result, field) = copyFields(@FieldType(T, field), @field(value, field));
    }
    return result;
}

test "preset store round trips named presets and requires overwrite confirmation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const store = Store.init(io, temporary.dir);

    const empty = try store.list(allocator);
    defer allocator.free(empty);
    try std.testing.expectEqual(0, empty.len);
    try std.testing.expectError(error.FileNotFound, store.load(allocator, "Cozy night"));

    const cozy = lighting_preset.Builtin.cozy.preset();
    const graphic = lighting_preset.Builtin.graphic.preset();
    try store.save("Тёплый свет", cozy, false);
    try store.save("Cozy night", graphic, false);
    try std.testing.expectEqualDeep(cozy, try store.load(allocator, "Тёплый свет"));
    try std.testing.expectError(error.PathAlreadyExists, store.save("Cozy night", cozy, false));
    try std.testing.expectEqualDeep(graphic, try store.load(allocator, "Cozy night"));

    var replacement = cozy;
    replacement.grading.enabled = false;
    try store.save("Cozy night", replacement, true);
    try std.testing.expectEqualDeep(replacement, try store.load(allocator, "Cozy night"));

    const dir = try temporary.dir.openDir(io, directory_name, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "note.txt", .data = "ignore" });
    try dir.writeFile(io, .{ .sub_path = ".hidden.zon", .data = "ignore" });
    try dir.createDir(io, "Folder.zon", .default_dir);
    const names = try store.list(allocator);
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expectEqual(2, names.len);
    try std.testing.expectEqualStrings("Cozy night", names[0]);
    try std.testing.expectEqualStrings("Тёплый свет", names[1]);
}

test "preset store rejects unsafe names" {
    const longest: [max_name_len]u8 = @splat('a');
    const too_long: [max_name_len + 1]u8 = @splat('a');
    for ([_][]const u8{
        "",        "../world", "nested/name", "nested\\name", ".hidden",    "name.zon", " leading", "trailing ",
        "a\nb",    "a\x00b",   "a\xffb",      "a##b",         "a\u{200B}b", "CON",      "prn",      "com7",
        "LPT²",
        &too_long,
    }) |name| try std.testing.expectError(error.InvalidName, validateName(name));
    try validateName(&longest);
    try validateName("Тёплый свет-2");
}

test "preset store remembers built-in and named selections" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const store = Store.init(io, temporary.dir);
    try std.testing.expect((try store.loadSelection(allocator)) == null);

    const cozy = lighting_preset.Builtin.cozy.preset();
    const preset_name = "СветТениСветТениСветТениСветТени";
    try std.testing.expectEqual(max_name_len, preset_name.len);
    try store.save(preset_name, cozy, false);
    try std.testing.expect((try store.loadSelection(allocator)) == null);

    try store.saveSelection(.{ .builtin = .stylized });
    const builtin = (try store.loadSelection(allocator)).?;
    defer builtin.deinit(allocator);
    try std.testing.expectEqual(lighting_preset.Builtin.stylized, builtin.builtin);

    try store.saveSelection(.{ .named = preset_name });
    try std.testing.expectError(error.InvalidName, store.saveSelection(.{ .named = "../saves" }));
    const named = (try store.loadSelection(allocator)).?;
    defer named.deinit(allocator);
    try std.testing.expectEqualStrings(preset_name, named.named);
    try std.testing.expectEqualDeep(cozy, try store.load(allocator, named.named));

    const names = try store.list(allocator);
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expectEqual(1, names.len);
    try std.testing.expectEqualStrings(named.named, names[0]);
}

test "preset store rejects a malformed remembered selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const store = Store.init(io, temporary.dir);
    try store.saveSelection(.{ .builtin = .natural });
    const dir = try temporary.dir.openDir(io, directory_name, .{});
    defer dir.close(io);

    try dir.writeFile(io, .{ .sub_path = selection_filename, .data = ".{ .version = 1" });
    try std.testing.expectError(error.ParseZon, store.loadSelection(allocator));
    try dir.writeFile(io, .{
        .sub_path = selection_filename,
        .data = ".{ .version = 1, .selection = .{ .named = \"../saves\" } }",
    });
    try std.testing.expectError(error.InvalidName, store.loadSelection(allocator));
    try dir.writeFile(io, .{
        .sub_path = selection_filename,
        .data = ".{ .version = 2, .selection = .{ .builtin = .natural } }",
    });
    try std.testing.expectError(error.UnsupportedVersion, store.loadSelection(allocator));
    const too_large: [max_selection_size + 1]u8 = @splat(' ');
    try dir.writeFile(io, .{ .sub_path = selection_filename, .data = &too_large });
    try std.testing.expectError(error.PresetTooLarge, store.loadSelection(allocator));
}

test "preset store does not follow or replace a file symlink" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const store = Store.init(io, temporary.dir);
    try temporary.dir.createDir(io, directory_name, .default_dir);
    const dir = try temporary.dir.openDir(io, directory_name, .{});
    defer dir.close(io);
    try temporary.dir.writeFile(io, .{ .sub_path = "outside.zon", .data = "keep this" });
    try dir.symLink(io, "../outside.zon", "Linked.zon", .{});

    const preset = lighting_preset.Builtin.natural.preset();
    try std.testing.expectError(error.InvalidPresetFile, store.load(allocator, "Linked"));
    try std.testing.expectError(error.PathAlreadyExists, store.save("Linked", preset, false));
    try std.testing.expectError(error.InvalidPresetFile, store.save("Linked", preset, true));
    const outside = try temporary.dir.readFileAlloc(io, "outside.zon", allocator, .limited(32));
    defer allocator.free(outside);
    try std.testing.expectEqualStrings("keep this", outside);
}

test "preset store rejects malformed data, incomplete snapshots, and unsupported versions" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const store = Store.init(io, temporary.dir);
    try temporary.dir.createDir(io, directory_name, .default_dir);
    const dir = try temporary.dir.openDir(io, directory_name, .{});
    defer dir.close(io);

    try dir.writeFile(io, .{ .sub_path = "Broken.zon", .data = ".{ not ZON }" });
    try std.testing.expectError(error.ParseZon, store.load(allocator, "Broken"));
    var deep: [3 * 20]u8 = undefined;
    for (0..20) |index| {
        deep[index * 2 ..][0..2].* = ".{".*;
        deep[40 + index] = '}';
    }
    try dir.writeFile(io, .{ .sub_path = "Broken.zon", .data = &deep });
    try std.testing.expectError(error.ParseZon, store.load(allocator, "Broken"));
    try dir.writeFile(io, .{ .sub_path = "Future.zon", .data = ".{ .version = 2, .new_data = .{} }" });
    try std.testing.expectError(error.UnsupportedVersion, store.load(allocator, "Future"));
    const large: [max_file_size + 1]u8 = @splat(' ');
    try dir.writeFile(io, .{ .sub_path = "Large.zon", .data = &large });
    try std.testing.expectError(error.PresetTooLarge, store.load(allocator, "Large"));

    var preset = lighting_preset.Builtin.natural.preset();
    preset.exposure_ev = 9;
    try std.testing.expectError(error.InvalidPreset, store.save("Invalid", preset, false));
    var contents: [max_file_size]u8 = undefined;
    var writer = Io.Writer.fixed(&contents);
    try std.zon.stringify.serialize(Version1{ .version = format_version, .preset = copyFields(RequiredFields(Preset), preset) }, .{}, &writer);
    try dir.writeFile(io, .{ .sub_path = "Invalid.zon", .data = writer.buffered() });
    try std.testing.expectError(error.InvalidPreset, store.load(allocator, "Invalid"));

    preset = lighting_preset.Builtin.natural.preset();
    const document: Version1 = .{ .version = format_version, .preset = copyFields(RequiredFields(Preset), preset) };
    writer = Io.Writer.fixed(&contents);
    try std.zon.stringify.serialize(document, .{}, &writer);
    const serialized = writer.buffered();
    const start = std.mem.find(u8, serialized, ".ground_intensity = ") orelse return error.TestUnexpectedResult;
    const end = (std.mem.findScalarPos(u8, serialized, start, ',') orelse return error.TestUnexpectedResult) + 1;
    const shorter_len = serialized.len - (end - start);
    @memmove(serialized[start..shorter_len], serialized[end..]);
    try dir.writeFile(io, .{ .sub_path = "Incomplete.zon", .data = serialized[0..shorter_len] });
    try std.testing.expectError(error.ParseZon, store.load(allocator, "Incomplete"));
}
