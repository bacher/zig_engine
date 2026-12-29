//! Player presentation of bounded, value-only tree inspection replies.
const std = @import("std");
const engine = @import("engine");
const edits = @import("tree_edits.zig");
const growth = @import("tree_growth.zig");
const ownership = @import("tree_ownership.zig");
const World = @import("world.zig").World;
const Client = @import("world_data_service.zig").Client;
const preview = @import("placement_preview.zig");

pub const aim_at_soil = "Aim at the top of a soil block to plant a sapling.";

const refresh_s = 0.25;
const max_age_s = 1;

pub const Inspector = struct {
    reply: ?edits.Inspection = null,
    submitted_at: f64 = 0,
    observed_at: f64 = 0,
    next_request_at: f64 = 0,

    pub fn update(self: *Inspector, client: *Client, target: ?edits.InspectionTarget, now: f64) void {
        if (self.reply) |*reply| {
            if (target == null or !std.meta.eql(target.?, reply.target) or now - self.observed_at > max_age_s) self.reply = null;
        }
        if (client.pollTreeInspection()) |reply| {
            if (target != null and std.meta.eql(target.?, reply.target) and now - self.submitted_at <= max_age_s) {
                self.reply = reply;
                self.observed_at = self.submitted_at;
            }
        }
        if (target == null or now < self.next_request_at) return;
        client.tryInspectTree(target.?) catch return;
        self.submitted_at = now;
        self.next_request_at = now + refresh_s;
    }
};

pub const Focus = union(enum) {
    invalid_face,
    planting: [3]u32,
    growing: struct { instance: ownership.Instance, stage: growth.Stage },
    adult,

    pub fn tree(record: ownership.Record) Focus {
        return switch (record.descriptor.variant.shape_id) {
            .sapling => .{ .growing = .{ .instance = record.instance(), .stage = .sapling } },
            .young => .{ .growing = .{ .instance = record.instance(), .stage = .young } },
            else => .adult,
        };
    }

    pub fn target(self: Focus) ?edits.InspectionTarget {
        return switch (self) {
            .planting => |root| .{ .planting = root },
            .growing => |plant| .{ .growth = .{ .instance = plant.instance, .stage = plant.stage } },
            .adult, .invalid_face => null,
        };
    }

    pub fn overlays(self: Focus, reply: ?*const edits.Inspection, world: *const World) engine.block_outline.Overlays {
        var result: engine.block_outline.Overlays = .{};
        comptime std.debug.assert(@import("tree_shapes.zig").max_transition_cells + 1 <= engine.block_outline.Overlays.capacity);
        if (self == .planting) {
            const site = if (reply != null and reply.?.result == .planting) reply.?.result.planting else null;
            result.add(.{
                .cell = @intCast(@as(@Vector(3, u32), self.planting)),
                .color = if (site) |check| switch (check) {
                    .allowed => preview.allowed_color,
                    .blocked => preview.rejected_color,
                } else preview.problem_color,
            });
            if (site != null and site.? == .blocked) addBlocker(&result, site.?.blocked, world);
        }
        if (reply) |value| {
            for (value.blockers[0..value.blocker_count]) |blocker| addBlocker(&result, blocker, world);
        }
        return result;
    }

    pub fn message(self: Focus, reply: ?*const edits.Inspection, now_ms: u64, buffer: []u8) []const u8 {
        return switch (self) {
            .adult => "Adult tree",
            .invalid_face => aim_at_soil,
            .planting => if (reply != null and reply.?.result == .planting) switch (reply.?.result.planting) {
                .allowed => |site| blk: {
                    const shape = switch (site.adult.variant.shape_id) {
                        .compact => "Compact",
                        .fork => "Forked",
                        .broad => "Broad",
                        .spreading => "Spreading",
                        .tall => "Tall",
                        .sapling, .young => unreachable,
                    };
                    const warning = if (site.future.first_blocker != null)
                        " · Growth may be blocked"
                    else if (site.future.missing_chunk != null)
                        " · Checking future space"
                    else
                        "";
                    break :blk std.fmt.bufPrint(buffer, "{s} adult shape ({d}°){s}", .{ shape, @as(u16, site.adult.variant.quarter_turns) * 90, warning }) catch "Plant sapling";
                },
                .blocked => |blocker| blockerMessage(blocker, buffer),
            } else "Checking planting site…",
            .growing => |plant| blk: {
                const stage = if (plant.stage == .sapling) "Sapling" else "Young tree";
                const inspection = reply orelse break :blk stage;
                if (inspection.result != .growth) break :blk stage;
                const check = inspection.result.growth;
                const due = check.record.due.milliseconds +| @intFromBool(check.record.due.sub_ms_ns != 0);
                const ms_left = due -| now_ms;
                const seconds = (ms_left +| 999) / 1000;
                var reason_buffer: [120]u8 = undefined;
                const status = if (seconds > 0) " to grow" else if (check.masks.first_blocker) |blocker|
                    blockerMessage(blocker, &reason_buffer)
                else if (check.masks.missing_chunk != null)
                    "Waiting for world data."
                else
                    "Checking growth…";
                break :blk std.fmt.bufPrint(buffer, "{s} · {d}:{d:0>2}{s}{s}", .{ stage, seconds / 60, seconds % 60, if (seconds == 0) " · " else "", status }) catch stage;
            },
        };
    }
};

fn addBlocker(result: *engine.block_outline.Overlays, blocker: edits.Blocker, world: *const World) void {
    const cell = blocker.cell orelse return;
    result.add(.{
        .cell = @intCast(@as(@Vector(3, u32), cell)),
        .color = preview.problem_color,
        .occupied = world.logPileAt(cell) != null or (world.isBlockSolid(cell) catch false),
    });
}

pub fn blockerMessage(blocker: edits.Blocker, buffer: []u8) []const u8 {
    return switch (blocker.reason) {
        .out_of_bounds => "The planting site is outside the playable world.",
        .no_fitting_variant => "No adult shape fits this close to the world edge.",
        .climate => |climate| if (climate == .desert) "Trees cannot grow in the desert." else "Trees cannot grow in the frozen region.",
        .invalid_soil => "A sapling needs bare or grassy soil beneath it.",
        .occupied => |material| switch (material) {
            .water => "Water blocks the tree.",
            .living_trunk, .leaves, .sapling => "Another tree blocks this space.",
            else => "Terrain or a placed block is in the way.",
        },
        .claimed => |claim| std.fmt.bufPrint(buffer, "A {s} claims this space.", .{switch (claim) {
            .quarry => "quarry",
            .blueprint => "blueprint",
            .warehouse => "warehouse",
            .workbench => "workbench",
            .gatherer => "gatherer",
            .log_pile => "log pile",
        }}) catch "This space is claimed.",
        .player => "A player is in the way.",
    };
}
