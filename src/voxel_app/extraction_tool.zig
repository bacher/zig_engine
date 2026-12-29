//! Shared box selection for quarry designation and tree cutting orders.
const std = @import("std");
const zone = @import("extraction_zone.zig");
const cuts = @import("tree_cut_orders.zig");

pub const Draft = struct {
    pub const Kind = enum { quarry, cut_trees };
    pub const Stage = enum { inactive, anchor, footprint, depth, ready, confirmation };
    pub const Issue = enum {
        no_anchor,
        no_endpoint,
        ambiguous_x,
        invalid_bounds,
        cell_budget,
        chunk_budget,
        overflow,

        pub fn message(self: Issue) []const u8 {
            return switch (self) {
                .no_anchor => "Aim at a surface block to choose the first corner.",
                .no_endpoint => "Aim at the ground or across the selection plane.",
                .ambiguous_x => "The selection cannot span exactly half the world.",
                .invalid_bounds => "The extraction box extends outside the world.",
                .cell_budget => "The extraction box exceeds the cell limit.",
                .chunk_budget => "The extraction box exceeds the source chunk limit.",
                .overflow => "The extraction box dimensions are too large to count.",
            };
        }
    };

    pub const pixels_per_block = 12;
    kind: Kind = .quarry,
    stage: Stage = .inactive,
    generation: u64 = 0,
    budgets: zone.Budgets = .{},
    issue: ?Issue = null,
    target: ?[3]u32 = null,
    anchor: ?[3]u32 = null,
    bounds: ?zone.Bounds = null,
    height_offset: f64 = 0,

    pub fn enter(self: *Draft, kind: Kind) void {
        self.* = .{ .kind = kind, .stage = .anchor, .generation = self.generation +% 1, .budgets = self.budgets, .issue = .no_anchor };
    }

    pub fn leave(self: *Draft) void {
        self.* = .{ .generation = self.generation, .budgets = self.budgets };
    }

    pub fn active(self: Draft) bool {
        return self.stage != .inactive;
    }

    pub fn aims(self: Draft) bool {
        return self.stage == .anchor or self.stage == .footprint;
    }

    pub fn updateAnchor(self: *Draft, target: ?[3]u32) void {
        self.target = target;
        self.issue = if (target == null) .no_anchor else null;
    }

    pub fn updateFootprint(self: *Draft, world_size: [3]u32, endpoint: ?[2]i64) void {
        const xy = endpoint orelse {
            self.issue = .no_endpoint;
            return;
        };
        const bounds = zone.Bounds.fromFootprint(world_size, self.anchor.?, xy[0], xy[1], 1) catch |err| {
            self.issue = if (err == error.AmbiguousX) .ambiguous_x else .invalid_bounds;
            return;
        };
        self.issue = budgetIssue(bounds, world_size, self.budgets);
        if (self.issue == null) self.bounds = bounds;
    }

    pub fn adjustHeight(self: *Draft, world_size: [3]u32, vertical_pixels: f64) void {
        const anchor_z = self.anchor.?[2];
        const below: f64 = @floatFromInt(anchor_z);
        const above: f64 = if (self.kind == .cut_trees) @floatFromInt(world_size[2] - 1 - anchor_z) else 0;
        if (std.math.isFinite(vertical_pixels)) self.height_offset = std.math.clamp(self.height_offset - vertical_pixels / pixels_per_block, -below, above);
        const opposite_z: u32 = @intCast(@as(i64, anchor_z) + @as(i64, @intFromFloat(@round(self.height_offset))));
        const bottom = @min(anchor_z, opposite_z);
        self.bounds.?.min[2] = bottom;
        self.bounds.?.size[2] = @max(anchor_z, opposite_z) - bottom + 1;
        self.checkBudget(world_size);
    }

    pub fn cutSelection(self: Draft) ?cuts.Selection {
        if (self.kind != .cut_trees or self.issue != null) return null;
        switch (self.stage) {
            .depth, .ready, .confirmation => {},
            else => return null,
        }
        const anchor = self.anchor orelse return null;
        const bounds = self.bounds orelse return null;
        return .{ .bounds = bounds, .first = .{ anchor[0], anchor[1] } };
    }

    pub fn confirmClick(self: *Draft, world_size: [3]u32) void {
        if (self.issue != null) return;
        switch (self.stage) {
            .anchor => {
                const anchor = self.target orelse return;
                self.anchor = anchor;
                self.stage = .footprint;
                self.updateFootprint(world_size, .{ anchor[0], anchor[1] });
            },
            .footprint => self.stage = .depth,
            .depth => self.stage = .ready,
            else => {},
        }
    }

    pub fn openConfirmation(self: *Draft, world_size: [3]u32) bool {
        if (self.stage != .ready) return false;
        self.checkBudget(world_size);
        if (self.issue != null) return false;
        self.stage = .confirmation;
        return true;
    }

    pub fn checkBudget(self: *Draft, world_size: [3]u32) void {
        const bounds = self.bounds orelse return;
        self.issue = budgetIssue(bounds, world_size, self.budgets);
    }

    fn budgetIssue(bounds: zone.Bounds, world_size: [3]u32, budgets: zone.Budgets) ?Issue {
        bounds.validate(world_size, budgets) catch |err| {
            return switch (err) {
                error.InvalidBounds => .invalid_bounds,
                error.CellBudget => .cell_budget,
                error.ChunkBudget => .chunk_budget,
                error.Overflow => .overflow,
            };
        };
        return null;
    }

    pub fn canSubmit(self: Draft) bool {
        return self.stage == .confirmation and self.issue == null;
    }
};

test "extraction draft selects both XY directions and adjusts buried depth without a target" {
    const world_size = [3]u32{ 128, 128, 96 };
    var draft: Draft = .{};
    draft.enter(.quarry);
    draft.updateAnchor(.{ 15, 13, 18 });
    draft.confirmClick(world_size);
    draft.updateFootprint(world_size, .{ 11, 17 });
    draft.confirmClick(world_size);
    try std.testing.expectEqual(.depth, draft.stage);
    try std.testing.expectEqualDeep(zone.Bounds{ .min = .{ 11, 13, 18 }, .size = .{ 5, 5, 1 } }, draft.bounds.?);
    draft.adjustHeight(world_size, 7 * Draft.pixels_per_block);
    try std.testing.expectEqualDeep(zone.Bounds{ .min = .{ 11, 13, 11 }, .size = .{ 5, 5, 8 } }, draft.bounds.?);
    draft.adjustHeight(world_size, -7 * Draft.pixels_per_block);
    try std.testing.expectEqual(@as(u32, 1), draft.bounds.?.size[2]);
    draft.adjustHeight(world_size, 1000);
    try std.testing.expectEqualDeep(zone.Bounds{ .min = .{ 11, 13, 0 }, .size = .{ 5, 5, 19 } }, draft.bounds.?);
}

test "extraction draft retains its previous bounds on a half-period tie" {
    const world_size = [3]u32{ 128, 96, 96 };
    var draft: Draft = .{};
    draft.enter(.quarry);
    draft.updateAnchor(.{ 127, 20, 30 });
    draft.confirmClick(world_size);
    draft.updateFootprint(world_size, .{ 0, 20 });
    const across_seam = zone.Bounds{ .min = .{ 127, 20, 30 }, .size = .{ 2, 1, 1 } };
    try std.testing.expectEqualDeep(across_seam, draft.bounds.?);
    draft.updateFootprint(world_size, .{ 63, 20 });
    try std.testing.expectEqual(.ambiguous_x, draft.issue.?);
    try std.testing.expectEqualDeep(across_seam, draft.bounds.?);
    draft.confirmClick(world_size);
    try std.testing.expectEqual(.footprint, draft.stage);
    draft.updateFootprint(world_size, .{ 0, 20 });
    draft.confirmClick(world_size);
    try std.testing.expectEqual(.depth, draft.stage);
}

test "extraction draft checks cell and aligned chunk budgets before opening confirmation" {
    const world_size = [3]u32{ 128, 96, 96 };
    var draft: Draft = .{ .budgets = .{ .max_cells = 2, .max_source_chunks = 2 } };
    draft.enter(.quarry);
    draft.updateAnchor(.{ 31, 20, 30 });
    draft.confirmClick(world_size);
    draft.budgets.max_source_chunks = 1;
    draft.updateFootprint(world_size, .{ 32, 20 });
    try std.testing.expectEqual(.chunk_budget, draft.issue.?);
    draft.budgets.max_source_chunks = 2;
    draft.updateFootprint(world_size, .{ 33, 20 });
    try std.testing.expectEqual(.cell_budget, draft.issue.?);
    draft.updateFootprint(world_size, .{ 32, 20 });
    try std.testing.expectEqual(null, draft.issue);
    draft.confirmClick(world_size);
    draft.confirmClick(world_size);
    try std.testing.expect(draft.openConfirmation(world_size));
    try std.testing.expect(draft.canSubmit());
}

test "cutting draft wraps inclusive XY and clamps either signed height endpoint" {
    const world_size = [3]u32{ 128, 96, 96 };
    var draft: Draft = .{};
    draft.enter(.cut_trees);
    draft.updateAnchor(.{ 0, 20, 75 });
    draft.confirmClick(world_size);
    draft.updateFootprint(world_size, .{ 127, 21 });
    draft.confirmClick(world_size);
    const one_layer = draft.cutSelection().?;
    try std.testing.expectEqualDeep(zone.Bounds{ .min = .{ 127, 20, 75 }, .size = .{ 2, 2, 1 } }, one_layer.bounds);
    try std.testing.expectEqual([2]u32{ 0, 20 }, one_layer.first);
    try std.testing.expect(!draft.openConfirmation(world_size));
    draft.adjustHeight(world_size, -10000);
    try std.testing.expectEqualDeep(zone.Bounds{ .min = .{ 127, 20, 75 }, .size = .{ 2, 2, 21 } }, draft.bounds.?);
    draft.adjustHeight(world_size, 10000);
    try std.testing.expectEqualDeep(zone.Bounds{ .min = .{ 127, 20, 0 }, .size = .{ 2, 2, 76 } }, draft.bounds.?);
    try std.testing.expectEqual(1, draft.cutSelection().?.workerLimit());
    draft.adjustHeight(world_size, -75 * Draft.pixels_per_block);
    draft.confirmClick(world_size);
    try std.testing.expect(draft.openConfirmation(world_size));
    try std.testing.expectEqualDeep(one_layer, draft.cutSelection().?);
}
