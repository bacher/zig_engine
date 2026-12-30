//! Executor-local tree validation and spatial rules.
const std = @import("std");
const WorldLayout = @import("engine").WorldLayout;
const coordinates = @import("block_coordinates.zig");
const collision = @import("block_collision.zig");
const terrain_collision = @import("terrain_collision.zig");
const CHUNK_SIZE = @import("consts.zig").CHUNK_SIZE;
const log_pile = @import("log_pile.zig");
const SpaceQueries = @import("space_queries.zig").SpaceQueries;
const edits = @import("tree_edits.zig");
const felling = @import("tree_felling.zig");
const growth = @import("tree_growth.zig");
const ownership = @import("tree_ownership.zig");
const shapes = @import("tree_shapes.zig");
const warehouse_layout = @import("warehouse_layout.zig");
const world_change = @import("world_change.zig");
const Time = @import("world_clock.zig").Time;
const PreparedWorldGenerator = @import("world_generator.zig").PreparedWorldGenerator;

/// The reader supplies physical blocks, chunk images and missing-read status.
/// Bodies supplies overlap checks against the positions used for this edit.
/// Both are specialized at compile time for the per-cell mask walk.
pub fn Site(comptime Reader: type, comptime Bodies: type) type {
    return struct {
        space: SpaceQueries,
        generator: *const PreparedWorldGenerator,
        read: *Reader,
        bodies: Bodies,

        const Self = @This();

        pub fn checkSupport(self: *const Self, root: shapes.WorldCell) !void {
            for (root, @as(shapes.WorldCell, self.space.layout.size_in_blocks)) |coordinate, size| {
                if (coordinate >= size) return error.OutOfBounds;
            }
            if (try self.soilBlocker(root)) |blocker| {
                return if (blocker.reason == .claimed) error.ConflictingClaim else error.InvalidSupport;
            }
        }

        fn soilBlocker(self: *const Self, root: shapes.WorldCell) !?edits.Blocker {
            if (root[2] == 0) return .{ .cell = root, .reason = .invalid_soil };
            const floor: shapes.WorldCell = .{ root[0], root[1], root[2] - 1 };
            if (self.space.treeClaim(floor)) |claim| return .{ .cell = floor, .reason = .{ .claimed = claim } };
            const material = try self.read.tryRead(floor) orelse return error.MissingData;
            return if (material.isEarth()) null else .{ .cell = floor, .reason = .invalid_soil };
        }

        fn cellBlocker(self: *const Self, cell: shapes.WorldCell, outgoing: *const felling.Removals, incoming: ?shapes.Role) !?edits.Blocker {
            if (self.space.treeClaim(cell)) |claim| return .{ .cell = cell, .reason = .{ .claimed = claim } };
            const before = try self.read.tryRead(cell) orelse return error.MissingData;
            if (before != .none and !outgoing.contains(cell)) return .{ .cell = cell, .reason = .{ .occupied = before } };
            if (incoming != null and collision.movementCollision(edits.memberMaterial(incoming.?)) != .none and
                collision.movementCollision(before) == .none and self.bodies.overlaps(self.space.layout, cell))
            {
                return .{ .cell = cell, .reason = .player };
            }
            return null;
        }

        fn checkMasks(
            self: *const Self,
            next: shapes.Descriptor,
            adult: shapes.Descriptor,
            outgoing: *const felling.Removals,
            blockers: ?*std.ArrayList(edits.Blocker),
        ) !edits.MaskCheck {
            var result: edits.MaskCheck = .{};
            const size = self.space.layout.size_in_blocks;
            for ([_]shapes.Descriptor{ next, adult }, 0..) |shape, index| {
                for (shape.variant.geometry().cells) |member| {
                    const cell = shape.worldCell(size, member.offset).?;
                    if (index != 0 and next.roleAt(size, cell[0], cell[1], cell[2]) != null) continue;
                    const blocking = self.cellBlocker(cell, outgoing, if (index == 0) member.role else null) catch |err| switch (err) {
                        error.DependencyPending => {
                            if (self.read.missingChunkFailure()) |failure| return failure;
                            if (result.missing_chunk == null) result.missing_chunk = self.read.missing_chunk;
                            if (blockers == null) return result;
                            continue;
                        },
                        else => return err,
                    };
                    if (blocking) |blocker| {
                        if (result.first_blocker == null) result.first_blocker = blocker;
                        if (blockers) |list| try list.append(self.read.allocator, blocker) else return result;
                    }
                }
            }
            return result;
        }

        /// Planting only requires clearance for the sapling. Inspection can
        /// additionally report conflicts for the young and adult masks.
        pub fn checkPlantingSite(self: *const Self, position: [3]i64) !edits.PlantingCheck {
            const layout = self.space.layout;
            const root = coordinates.fromStorage(layout, position) orelse return .{ .blocked = .{ .cell = null, .reason = .out_of_bounds } };
            if (!coordinates.isPlayableY(layout, root[1], self.generator.playableYInset())) return .{ .blocked = .{ .cell = root, .reason = .out_of_bounds } };
            const adult = shapes.choosePlantedAdult(self.generator.seed(), position, layout.size_in_blocks) orelse
                return .{ .blocked = .{ .cell = root, .reason = .no_fitting_variant } };
            const climate = self.generator.climateAt(root[0], root[1]);
            if (climate == .frozen or climate == .desert) return .{ .blocked = .{ .cell = root, .reason = .{ .climate = climate } } };
            if (try self.soilBlocker(root)) |blocker| return .{ .blocked = blocker };
            if (try self.cellBlocker(root, &.empty, .sapling)) |blocker| return .{ .blocked = blocker };
            return .{ .allowed = .{ .adult = adult } };
        }

        pub fn checkPlanting(self: *const Self, position: [3]i64, blockers: ?*std.ArrayList(edits.Blocker)) !edits.PlantingCheck {
            var result = try self.checkPlantingSite(position);
            if (result == .allowed) {
                const adult = result.allowed.adult;
                const young: shapes.Descriptor = .{ .root = adult.root, .variant = .{ .shape_id = .young, .quarter_turns = adult.variant.quarter_turns } };
                result.allowed.future = try self.checkMasks(young, adult, &.empty, blockers);
            }
            return result;
        }

        pub fn checkGrowth(
            self: *const Self,
            active: growth.Record,
            outgoing: *felling.Removals,
            blockers: ?*std.ArrayList(edits.Blocker),
        ) !edits.MaskCheck {
            felling.collectOutgoing(self.space.layout, self.read, active.current(), outgoing) catch |err| switch (err) {
                error.DependencyPending => {
                    if (self.read.missingChunkFailure()) |failure| return failure;
                    return .{ .missing_chunk = self.read.missing_chunk.? };
                },
                else => return err,
            };
            return self.checkMasks(active.next().descriptor, active.adultDescriptor(), outgoing, blockers);
        }

        pub fn inspect(self: *const Self, state: *const growth.State, now: Time, reply: *edits.Inspection) !void {
            // Every cell occurs at most once in the mask walk. The response
            // has enough space for the largest pair in the versioned catalog.
            var blockers = std.ArrayList(edits.Blocker).initBuffer(&reply.blockers);
            switch (reply.target) {
                .planting => |root| reply.result = .{ .planting = try self.checkPlanting(.{ root[0], root[1], root[2] }, &blockers) },
                .growth => |target| {
                    const active = currentStage(state, target.instance, target.stage) orelse return error.StaleTree;
                    var result: edits.GrowthCheck = .{ .record = active, .masks = .{} };
                    if (Time.order(now, active.due) != .lt) {
                        var outgoing: felling.Removals = .empty;
                        defer outgoing.deinit(self.read.allocator);
                        result.masks = try self.checkGrowth(active, &outgoing, &blockers);
                    }
                    reply.result = .{ .growth = result };
                },
            }
            reply.blocker_count = blockers.items.len;
        }

        pub fn planPile(self: *const Self, target: felling.Target, next_id: u64, removed: *const felling.Removals) !log_pile.Record {
            const layout = self.space.layout;
            var view: PileView = .{ .site = self, .removed = removed, .root = target.instance.root };
            return log_pile.planPlacement(layout.size_in_blocks, target.descriptor(), next_id, .{ .context = &view, .check = PileView.check }) catch |err| {
                return if (err == error.BlockedRoot and view.root_player_conflict) error.PlayerInPile else err;
            };
        }

        const PileView = struct {
            site: *const Self,
            removed: *const felling.Removals,
            root: log_pile.Cell,
            root_player_conflict: bool = false,

            fn check(raw: *anyopaque, cell: log_pile.Cell, kind: log_pile.Check) !log_pile.Space {
                const self: *PileView = @ptrCast(@alignCast(raw));
                const site = self.site;
                const layout = site.space.layout;
                if (!coordinates.isPlayableY(layout, cell[1], site.generator.playableYInset())) return .blocked;
                if (site.space.treeClaim(cell) != null) return .blocked;
                const material = try site.read.tryRead(cell) orelse return error.MissingData;
                if (kind == .floor) return if (material.canSupportPallet()) .available else .blocked;
                if (material != .none and !self.removed.contains(cell)) return .blocked;
                if (site.bodies.overlaps(layout, cell)) {
                    if (cell[0] == self.root[0] and cell[1] == self.root[1]) self.root_player_conflict = true;
                    return .blocked;
                }
                return .available;
            }
        };
    };
}

pub fn currentStage(state: *const growth.State, instance: ownership.Instance, stage: ?growth.Stage) ?growth.Record {
    const active = state.get(instance.lifetime) orelse return null;
    if (!active.instance.eql(instance)) return null;
    if (stage) |expected| if (active.stage != expected) return null;
    return active;
}

pub fn notifyCell(state: *growth.State, cell: shapes.WorldCell) void {
    state.notify(.{ .cell = cell });
    state.notify(.{ .food_expiry = cell });
}

pub fn notifyOccupancy(state: *growth.State, layout: *const WorldLayout, release: world_change.OccupancyRelease) void {
    switch (release) {
        .blueprint => |id| state.notify(.{ .blueprint = id }),
        .gatherer => |cell| {
            notifyCell(state, cell);
            if (cell[2] != 0) notifyCell(state, .{ cell[0], cell[1], cell[2] - 1 });
        },
        .log_pile => |withdrawal| {
            notifyCell(state, withdrawal.vacated_slot);
            if (withdrawal.released_support) |floor| notifyCell(state, floor);
        },
        .player_body => |body| notifyBody(state, layout, body.before, body.after),
        .warehouse => |geometry| notifyWarehouse(state, layout, geometry),
        .workbench => |geometry| {
            if (state.parked.count() == 0) return;
            const width = layout.size_in_blocks[0];
            var cells = geometry.bounds(layout).?.cells(width);
            while (cells.next()) |cell| if (geometry.requirement(width, cell) != null) {
                notifyCell(state, cell);
            };
        },
    }
}

fn notifyWarehouse(state: *growth.State, layout: *const WorldLayout, geometry: warehouse_layout.Geometry) void {
    if (state.parked.count() == 0) return;
    var z: i8 = 0;
    while (z < warehouse_layout.levels) : (z += 1) {
        var y = geometry.bounds.ymin - 1;
        while (y <= geometry.bounds.ymax + 1) : (y += 1) {
            var x = geometry.bounds.xmin - 1;
            while (x <= geometry.bounds.xmax + 1) : (x += 1) {
                notifyCell(state, geometry.worldCell(layout.size_in_blocks, .{ x, y, z }).?);
            }
        }
    }
}

fn notifyBody(state: *growth.State, layout: *const WorldLayout, old_feet: [3]f64, new_feet: ?[3]f64) void {
    if (state.parked.count() == 0) return;
    const body: terrain_collision.Body = .{};
    var feet = old_feet;
    for (feet) |coordinate| if (!std.math.isFinite(coordinate)) return;
    // Wrap before converting to integer cells. Feet arbitrarily far past
    // the finite axes cannot intersect any growth cell.
    feet[0] = @mod(feet[0], @as(f64, @floatFromInt(layout.size_in_blocks[0])));
    inline for (1..3) |axis| {
        const origin: f64 = @floatFromInt(@as(i64, layout.origin_chunk[axis]) * CHUNK_SIZE);
        const coordinate = feet[axis] + origin;
        if (coordinate < -body.height or coordinate >= @as(f64, @floatFromInt(layout.size_in_blocks[axis])) + body.half_width) return;
    }
    const bounds = body.bounds(feet);
    const lo = bounds.firstCell();
    const hi = bounds.lastCell();
    var z = lo[2];
    while (z <= hi[2]) : (z += 1) {
        var y = lo[1];
        while (y <= hi[1]) : (y += 1) {
            var x = lo[0];
            while (x <= hi[0]) : (x += 1) {
                const cell = coordinates.fromWorld(layout, .{ x, y, z }) orelse continue;
                if (new_feet) |next| if (terrain_collision.overlapsBlock(body, next, layout, cell)) continue;
                state.notify(.{ .body = cell });
            }
        }
    }
}
