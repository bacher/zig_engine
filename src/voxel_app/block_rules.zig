//! Shared structural checks for client previews and authoritative edits.
const std = @import("std");
const engine = @import("engine");
pub const BlockType = engine.voxel_chunk.BlockType;
pub const MiningPolicy = engine.voxel_chunk.MiningPolicy;
pub const Cell = @Vector(3, i64);
pub const Limits = struct {
    pub const wood_height: u32 = 12;
    pub const mineral_height: u32 = 20;
    pub const crushed_column: u32 = 6;
    pub const plank_span: u32 = 2;
    pub const plain_concrete_span: u32 = 1;
    pub const reinforced_span: u32 = 4;
    pub const support_radius: u32 = 28;
    pub const maximum_span: u32 = @max(plank_span, reinforced_span);
};
/// The centered foundation shared by structural rules, blueprint certification,
/// and physical destination admission. Soil/sand footprints are a separate rule.
pub const Platform = struct {
    pub const xy_radius: u32 = 1;
    pub const width: u32 = 2 * xy_radius + 1;
    pub const depth: u32 = 3;
    pub const cell_count: u32 = width * width * depth;
};
const horizontal_search_radius = Limits.maximum_span + 1;
const horizontal_search_width = 2 * horizontal_search_radius + 1;
const horizontal_search_capacity = horizontal_search_width * horizontal_search_width;
pub const Reason = enum {
    material_not_placeable,
    missing_data,
    earth_footprint,
    earth_requires_stable_platform,
    incompatible_support,
    missing_foundation,
    horizontal_span,
    wood_height,
    mineral_height,
    crushed_column,
    would_remove_support,
    would_invalidate_structure,
    support_search_limit,
    road_support,
    sand_footprint,
    mining_forbidden,
    immutable_cell,
    warehouse_claim,
    workbench_claim,
    extraction_zone_claim,
    earth_missing_center,
    earth_split_gaps,
    gatherer_claim,
    out_of_reach,
    player_overlap,
};

/// Target-relative coordinates remain continuous across the wrapped x seam.
pub fn displacement(layout: *const engine.WorldLayout, cell: Cell, center: Cell) Cell {
    var delta = cell - center;
    if (comptime engine.WorldLayout.wrap_x) {
        const width: i64 = layout.size_in_blocks[0];
        delta[0] = @mod(delta[0] + @divExact(width, 2), width) - @divExact(width, 2);
    }
    return delta;
}

pub fn distance(layout: *const engine.WorldLayout, cell: Cell, center: Cell) u64 {
    return @reduce(.Max, @abs(displacement(layout, cell, center)));
}

/// Value-owned diagnostics survive asynchronous replies. Coordinates are storage-space
/// cells (including missing cells at world edges), consumed by placement hints.
pub const Failure = struct {
    reason: Reason,
    cause: ?Reason = null,
    subject: Cell,
    actual: u32 = 0,
    limit: u32 = 0,
    involved: [32]Cell = @splat(@splat(0)),
    involved_count: u6 = 0,
    truncated: bool = false,

    fn add(self: *Failure, cell: Cell) void {
        for (self.involved[0..self.involved_count]) |previous| {
            if (@reduce(.And, previous == cell)) return;
        }
        if (self.involved_count == self.involved.len) {
            self.truncated = true;
            return;
        }
        self.involved[self.involved_count] = cell;
        self.involved_count += 1;
    }
};

pub const Reader = struct {
    pub const SupportAir = struct {
        context: *const anyopaque,
        contains: *const fn (*const anyopaque, [3]u32) ?bool,
        /// Optional conservative index lookup. Unknown discovery returns true.
        chunk_may_contain: ?*const fn (*const anyopaque, u32) bool = null,
        /// Value-owned bounds for an internal root's surviving-quarry view.
        /// Missing discovery is distinct from a known unclaimed cell.
        quarry_at: ?*const fn (*const anyopaque, [3]u32) error{MissingData}!?@import("extraction_zone.zig").Bounds = null,
    };

    layout: *const engine.WorldLayout,
    /// Detached recipes are finite local geometry, even in a wrapped application.
    periodic_x: bool = engine.WorldLayout.wrap_x,
    context: *anyopaque,
    block_at: *const fn (*anyopaque, [3]u32) ?BlockType,
    custom_shape_at: ?*const fn (*anyopaque, [3]u32) ?engine.voxel_chunk.custom_block.Shape = null,
    /// Playable worlds supply the canonical generator floor, independently of residency.
    immutable_at: ?*const fn (*anyopaque, [3]u32) bool = null,
    /// Owner-specific guards are consulted for every prepared runtime write,
    /// including indirect road/soil mutations. Reads still expose real material.
    mutation_allowed: ?*const fn (*anyopaque, [3]u32, BlockType) ?Failure = null,
    /// Outside support checks use this virtual-air mask. Keep its context
    /// independent: completed-world readers wrap the physical context.
    /// Unknown claim discovery is missing support data, never permission.
    support_air: ?SupportAir = null,
    /// Reserved polar rows, measured in storage blocks at each finite Y edge.
    playable_y_inset: u32 = 0,

    pub fn normalize(self: Reader, cell: Cell) ?Cell {
        var result = cell;
        if (self.periodic_x) result[0] = @mod(result[0], self.layout.size_in_blocks[0]);
        inline for (0..3) |axis| {
            if (result[axis] < 0 or result[axis] >= self.layout.size_in_blocks[axis]) return null;
        }
        return result;
    }

    pub fn get(self: Reader, cell: Cell) ?BlockType {
        const normalized = self.normalize(cell) orelse return .none;
        return self.block_at(self.context, .{ @intCast(normalized[0]), @intCast(normalized[1]), @intCast(normalized[2]) });
    }

    /// Callers must normalize and bound this support probe first. Physical
    /// occupancy readers remain independent of the virtual-air mask.
    pub fn getSupport(self: Reader, block: [3]u32) ?BlockType {
        if (self.support_air) |air| {
            if (air.contains(air.context, block) orelse return null) return .none;
        }
        return self.block_at(self.context, block);
    }

    pub fn displacement(self: Reader, cell: Cell, center: Cell) Cell {
        var delta = cell - center;
        if (self.periodic_x) {
            const width: i64 = self.layout.size_in_blocks[0];
            delta[0] = @mod(delta[0] + @divExact(width, 2), width) - @divExact(width, 2);
        }
        return delta;
    }

    pub fn distance(self: Reader, cell: Cell, center: Cell) u64 {
        return @reduce(.Max, @abs(self.displacement(cell, center)));
    }

    pub fn isImmutable(self: Reader, cell: Cell) bool {
        const normalized = self.normalize(cell) orelse return false;
        if (self.immutable_at) |check| if (check(self.context, .{ @intCast(normalized[0]), @intCast(normalized[1]), @intCast(normalized[2]) })) return true;
        return self.get(normalized) == .deeprock;
    }
};

/// Road support is independent of full-cube collision.
pub fn supportsRoad(material: BlockType) bool {
    return material != .none and !material.providesNoStructuralSupport() and material != .sand and material != .packed_dirt;
}

/// Ordinary stone needs a complete platform; other geological foundations
/// retain their single-block support. Crushed bridge sides use their own rule.
fn isSingleRockFoundation(material: BlockType) bool {
    return material != .stone and material.isNaturalRock();
}

const State = struct { wood: u32 = 0, mineral: u32 = 0 };
const Evaluation = union(enum) { supported: State, rejected: Failure };
/// Every consulted cell, including absent neighbors and diagonal/platform probes,
/// participates in reuse eligibility. Coordinates are relative to one cache center.
const ReadBounds = struct {
    low: Cell,
    high: Cell,

    fn include(self: *ReadBounds, cell: Cell) void {
        self.low = @min(self.low, cell);
        self.high = @max(self.high, cell);
    }

    fn fits(self: ReadBounds, reader: Reader, center: Cell) bool {
        const radius: i64 = Limits.support_radius;
        inline for (1..3) |axis| {
            if (self.low[axis] < center[axis] - radius or self.high[axis] > center[axis] + radius) return false;
        }
        if (self.low[0] >= center[0] - radius and self.high[0] <= center[0] + radius) return true;
        if (reader.periodic_x) {
            const width: i64 = reader.layout.size_in_blocks[0];
            // Require the whole interval to fit one periodic window. Checking just
            // the wrapped endpoints could miss excluded cells between them.
            for ([_]i64{ center[0] - width, center[0] + width }) |wrapped| {
                if (self.low[0] >= wrapped - radius and self.high[0] <= wrapped + radius) return true;
            }
        }
        return false;
    }
};

const Evidence = struct {
    bounds: ReadBounds,
    /// A clipped or missing-data search can find support without finding its lowest
    /// height. Such results are reusable only in their original root window.
    complete: bool = true,

    fn merge(self: *Evidence, other: Evidence) void {
        self.bounds.include(other.bounds.low);
        self.bounds.include(other.bounds.high);
        self.complete = self.complete and other.complete;
    }
};

// Successful cells do not retain a 32-coordinate Failure. Rejection details
// live in a separately bounded pool and are reusable only in their root scope.
const CacheEntry = struct { state: State, failure_index: ?u32 = null, evidence: Evidence, scope: u64 };
const Cache = std.AutoHashMapUnmanaged(Cell, CacheEntry);
const ReadError = error{ MissingData, SupportWindowExceeded };

fn rememberError(previous: *?ReadError, next: ReadError) void {
    if (previous.* == null or next == error.SupportWindowExceeded) previous.* = next;
}

pub const Validator = struct {
    allocator: std.mem.Allocator,
    reader: Reader,
    /// Select once per validator; caches certify exactly this support view.
    /// Outside placements and the extra outside-removal pass select virtual_air.
    support_view: enum { physical, virtual_air } = .physical,
    /// Hypothetical edited contents; validation never mutates the world.
    edit: ?struct { cell: Cell, material: BlockType } = null,
    cache: Cache = .empty,
    /// A helper may bound retained cache memory independently from recipe size.
    cache_limit: usize = std.math.maxInt(usize),
    failures: std.ArrayList(Failure) = .empty,
    failure_cache_limit: usize = 1024,
    cancel: ?*const std.atomic.Value(bool) = null,
    allocation_failed: bool = false,
    depth: u16 = 0,
    /// Recursive support searches never recenter on intermediate blocks.
    root: ?Cell = null,
    outside: ?struct { cell: Cell, center: Cell } = null,
    missing: ?Cell = null,
    /// All cache state belongs to this hypothetical edit, never to world metadata.
    cache_center: ?Cell = null,
    scope: u64 = 0,
    evidence: ?Evidence = null,
    /// Includes unsuccessful alternative routes hidden by a material diagnostic.
    check_complete: bool = true,

    pub fn deinit(self: *Validator) void {
        self.cache.deinit(self.allocator);
        self.failures.deinit(self.allocator);
    }

    /// Call whenever detached input changes; entries certify one immutable view.
    pub fn invalidate(self: *Validator) void {
        self.cache.clearRetainingCapacity();
        self.failures.clearRetainingCapacity();
        self.root = null;
        self.cache_center = null;
        self.evidence = null;
    }

    fn bound(self: *Validator, cell: Cell, center: Cell) ReadError!void {
        if (self.reader.distance(cell, center) > Limits.support_radius) {
            if (self.outside == null) self.outside = .{ .cell = cell, .center = center };
            return error.SupportWindowExceeded;
        }
    }

    fn get(self: *Validator, cell: Cell) ReadError!BlockType {
        if (self.cancel) |token| if (token.load(.acquire)) return error.MissingData;
        if (self.evidence) |*evidence| evidence.bounds.include(self.reader.displacement(cell, self.cache_center.?));
        if (self.edit) |edit| self.bound(cell, edit.cell) catch |err| {
            self.markIncomplete();
            return err;
        };
        if (self.root) |root| self.bound(cell, root) catch |err| {
            self.markIncomplete();
            return err;
        };
        const normalized = self.reader.normalize(cell) orelse return .none;
        if (self.edit) |edit| {
            if (@reduce(.And, normalized == edit.cell)) return edit.material;
        }
        const block: [3]u32 = .{ @intCast(normalized[0]), @intCast(normalized[1]), @intCast(normalized[2]) };
        return (if (self.support_view == .virtual_air) self.reader.getSupport(block) else self.reader.block_at(self.reader.context, block)) orelse {
            if (self.missing == null) self.missing = normalized;
            self.markIncomplete();
            return error.MissingData;
        };
    }

    fn markIncomplete(self: *Validator) void {
        self.check_complete = false;
        if (self.evidence) |*evidence| evidence.complete = false;
    }

    fn mergeEvidence(self: *Validator, evidence: Evidence) void {
        self.check_complete = self.check_complete and evidence.complete;
        if (self.evidence) |*current| current.merge(evidence);
    }

    fn beginCheck(self: *Validator, cell: Cell) void {
        if (self.root) |root| if (@reduce(.And, root == cell)) return;
        self.root = cell;
        if (self.cache_center == null) self.cache_center = if (self.edit) |edit| edit.cell else cell;
        self.scope += 1;
        self.failures.clearRetainingCapacity();
        self.outside = null;
        self.missing = null;
        self.check_complete = true;
    }

    fn readFailure(self: *Validator, err: ReadError, cell: Cell) Evaluation {
        if (err == error.MissingData) {
            var result = failure(.missing_data, cell, 0, 0);
            if (self.missing) |missing| result.rejected.add(missing);
            return result;
        }
        var result = failure(.support_search_limit, cell, Limits.support_radius + 1, Limits.support_radius);
        if (self.outside) |outside| {
            result.rejected.actual = @intCast(self.reader.distance(outside.cell, outside.center));
            result.rejected.add(outside.cell);
        }
        return result;
    }

    fn failure(reason: Reason, cell: Cell, actual: u32, limit: u32) Evaluation {
        var result: Failure = .{ .reason = reason, .subject = cell, .actual = actual, .limit = limit };
        result.add(cell);
        return .{ .rejected = result };
    }

    /// The cube occupies z-1 through z-3, centered directly beneath this cell.
    pub fn stablePlatform(self: *Validator, cell: Cell) ReadError!bool {
        var unresolved: ?ReadError = null;
        var incomplete = false;
        for (1..Platform.depth + 1) |depth| {
            for (0..Platform.width) |y| {
                for (0..Platform.width) |x| {
                    const block = self.get(cell + Cell{ @as(i64, @intCast(x)) - Platform.xy_radius, @as(i64, @intCast(y)) - Platform.xy_radius, -@as(i64, @intCast(depth)) }) catch |err| {
                        rememberError(&unresolved, err);
                        continue;
                    };
                    incomplete = incomplete or !block.isStablePlatformMaterial();
                }
            }
        }
        if (incomplete) return false;
        if (unresolved) |err| return err;
        return true;
    }

    fn platformFailure(self: *Validator, reason: Reason, cell: Cell) Evaluation {
        var result: Failure = .{ .reason = reason, .subject = cell, .limit = Platform.cell_count };
        for (1..Platform.depth + 1) |depth| {
            for (0..Platform.width) |y| {
                for (0..Platform.width) |x| {
                    const position = cell + Cell{ @as(i64, @intCast(x)) - Platform.xy_radius, @as(i64, @intCast(y)) - Platform.xy_radius, -@as(i64, @intCast(depth)) };
                    const block = self.get(position) catch {
                        result.add(position);
                        continue;
                    };
                    if (block.isStablePlatformMaterial()) result.actual += 1 else result.add(position);
                }
            }
        }
        return .{ .rejected = result };
    }

    fn footprint(self: *Validator, cell: Cell, material: BlockType) ReadError!Evaluation {
        const sand = material == .sand;
        var result: Failure = .{ .reason = if (sand) .sand_footprint else .earth_footprint, .subject = cell, .limit = if (sand) 9 else 6 };
        var full_rows = @as([3]bool, @splat(true));
        var full_columns = @as([3]bool, @splat(true));
        var center_supported = true;
        for (0..3) |y| {
            for (0..3) |x| {
                const below = cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -1 };
                const support = try self.get(below);
                if (support.isStructural() or support == .sand) {
                    result.actual += 1;
                } else {
                    full_rows[y] = false;
                    full_columns[x] = false;
                    if (x == 1 and y == 1) center_supported = false;
                    result.add(below);
                }
            }
        }
        if (result.actual < result.limit) return .{ .rejected = result };

        // Two adjacent full rows or columns leave room for gaps on one outer edge.
        const adjacent_rows = full_rows[1] and (full_rows[0] or full_rows[2]);
        const adjacent_columns = full_columns[1] and (full_columns[0] or full_columns[2]);
        if (adjacent_rows or adjacent_columns) return .{ .supported = .{} };

        result.reason = if (center_supported) .earth_split_gaps else .earth_missing_center;
        result.limit = 0;
        return .{ .rejected = result };
    }

    fn height(cell: Cell, material: BlockType, base: State) Evaluation {
        const state: State = if (material.isWood()) .{ .wood = base.wood + 1 } else .{ .mineral = base.mineral + 1 };
        if (state.wood > Limits.wood_height) return failure(.wood_height, cell, state.wood, Limits.wood_height);
        if (state.mineral > Limits.mineral_height) return failure(.mineral_height, cell, state.mineral, Limits.mineral_height);
        return .{ .supported = state };
    }

    /// Vertical support always decreases z; horizontal searches use only these direct
    /// sources, so same-level loops cannot create their own support.
    fn direct(self: *Validator, cell: Cell, material: BlockType) ReadError!Evaluation {
        const below_cell = cell - Cell{ 0, 0, 1 };
        const below = try self.get(below_cell);
        if (below == .none) {
            var result = failure(.missing_foundation, cell, 0, 1);
            result.rejected.add(below_cell);
            return result;
        }
        // These foundations already give the minimum height without inspecting an unused cube.
        if (isSingleRockFoundation(below) or (material.isWood() and below.isMineralConstruction()))
            return height(cell, material, .{});
        var unresolved: ?ReadError = null;
        const platform = below.isStablePlatformMaterial() and (self.stablePlatform(cell) catch |err| blk: {
            rememberError(&unresolved, err);
            break :blk false;
        });
        if (platform) return height(cell, material, .{});
        const vertical_result = self.vertical(cell, material, below) catch |err| {
            rememberError(&unresolved, err);
            return unresolved.?;
        };
        if (vertical_result == .supported) return vertical_result;
        if (unresolved) |err| return err;
        return vertical_result;
    }

    fn vertical(self: *Validator, cell: Cell, material: BlockType, below: BlockType) ReadError!Evaluation {
        const below_cell = cell - Cell{ 0, 0, 1 };
        if (below.isEarth() or below == .clay) return self.platformFailure(.earth_requires_stable_platform, cell);
        if (below == .stone) return self.platformFailure(.missing_foundation, cell);
        if (material.isWood()) {
            if (!below.isStructural()) return failure(.incompatible_support, below_cell, 0, 0);
            if (!below.isWood()) return height(cell, material, .{});
        } else if (material == .crushed_stone) {
            if (isSingleRockFoundation(below)) return height(cell, material, .{});
            if (below != .crushed_stone) return failure(.incompatible_support, below_cell, 0, 0);
        } else {
            if (isSingleRockFoundation(below)) return height(cell, material, .{});
            if (!below.isReinforced() and below != .plain_concrete) return self.platformFailure(.missing_foundation, cell);
        }
        return switch (try self.evaluate(below_cell, below)) {
            .supported => |base| blk: {
                var result = height(cell, material, base);
                if (result == .rejected) result.rejected.add(below_cell);
                break :blk result;
            },
            .rejected => |reason| .{ .rejected = reason },
        };
    }

    fn sameHorizontalFamily(material: BlockType, neighbor: BlockType) bool {
        return if (material.isReinforced()) neighbor.isReinforced() else material == neighbor;
    }

    fn immediateFoundation(self: *Validator, cell: Cell, material: BlockType) ReadError!bool {
        const below = try self.get(cell - Cell{ 0, 0, 1 });
        if (isSingleRockFoundation(below) or (material.isWood() and below.isMineralConstruction())) return true;
        return below.isStablePlatformMaterial() and try self.stablePlatform(cell);
    }

    fn horizontal(self: *Validator, cell: Cell, material: BlockType, limit: u32) ReadError!Evaluation {
        const Node = struct { cell: Cell, distance: u32 };
        // Search one extra shell to report an exceeded span, rather than a generic failure.
        std.debug.assert(limit <= Limits.maximum_span);
        var nodes: [horizontal_search_capacity]Node = undefined;
        nodes[0] = .{ .cell = cell, .distance = 0 };
        var count: usize = 1;
        var cursor: usize = 0;
        var best: ?State = null;
        var rejected = failure(.horizontal_span, cell, limit + 1, limit);
        var unresolved: ?ReadError = null;
        while (cursor < count) : (cursor += 1) {
            const node = nodes[cursor];
            const immediate = self.immediateFoundation(node.cell, material) catch |err| blk: {
                rememberError(&unresolved, err);
                break :blk false;
            };
            // Search nearby reset routes before descending a tall direct chain.
            // This is the same route set and the same minimum height; it avoids
            // repeatedly exploring clipped lower chains beside a full platform.
            if (immediate and node.distance <= limit) {
                return height(node.cell, material, .{});
            }
            if (node.distance >= limit + 1) continue;
            for (0..3) |y| {
                for (0..3) |x| {
                    const dx = @as(i64, @intCast(x)) - 1;
                    const dy = @as(i64, @intCast(y)) - 1;
                    if (dx == 0 and dy == 0) continue;
                    const next = self.reader.normalize(node.cell + Cell{ dx, dy, 0 }) orelse continue;
                    const neighbor = self.get(next) catch |err| {
                        rememberError(&unresolved, err);
                        continue;
                    };
                    if (!sameHorizontalFamily(material, neighbor)) continue;
                    if (dx != 0 and dy != 0) {
                        // Both intermediate cells must fill the corner: corner-only chains
                        // do not transmit support even though diagonals cost one step.
                        const a = self.get(node.cell + Cell{ dx, 0, 0 }) catch |err| {
                            rememberError(&unresolved, err);
                            continue;
                        };
                        const b = self.get(node.cell + Cell{ 0, dy, 0 }) catch |err| {
                            rememberError(&unresolved, err);
                            continue;
                        };
                        if (!sameHorizontalFamily(material, a) or !sameHorizontalFamily(material, b)) continue;
                    }
                    var visited = false;
                    for (nodes[0..count]) |previous| visited = visited or @reduce(.And, previous.cell == next);
                    if (visited) continue;
                    std.debug.assert(count < nodes.len);
                    nodes[count] = .{ .cell = next, .distance = node.distance + 1 };
                    count += 1;
                }
            }
        }
        for (nodes[0..count]) |node| {
            const source = self.direct(node.cell, material) catch |err| blk: {
                rememberError(&unresolved, err);
                break :blk self.readFailure(err, node.cell);
            };
            switch (source) {
                .supported => |state| {
                    if (node.distance <= limit) {
                        if (state.wood + state.mineral == 1) return .{ .supported = state };
                        if (best == null or state.wood + state.mineral < best.?.wood + best.?.mineral) best = state;
                    } else rejected.rejected.add(node.cell);
                },
                .rejected => |reason| {
                    if (reason.reason == .wood_height or reason.reason == .mineral_height) rejected = source;
                    if (reason.reason == .missing_data) rememberError(&unresolved, error.MissingData);
                    if (reason.reason == .support_search_limit) rememberError(&unresolved, error.SupportWindowExceeded);
                },
            }
        }
        if (best) |state| return .{ .supported = state };
        if (unresolved) |err| return err;
        if (rejected.rejected.reason == .horizontal_span) {
            for (nodes[0..count]) |node| rejected.rejected.add(node.cell);
        }
        return rejected;
    }

    fn crushedBridgeSide(self: *Validator, side: Cell) ReadError!Evaluation {
        const neighbor = try self.get(side);
        if (!neighbor.isNaturalRock() and neighbor != .crushed_stone)
            return failure(.missing_foundation, side, 0, 1);
        // Another unsupported bridge cannot extend the one-cell exception.
        if (neighbor == .crushed_stone) return self.direct(side, neighbor);
        if (!(try self.get(side - Cell{ 0, 0, 1 })).isStablePlatformMaterial())
            return failure(.missing_foundation, side, 0, 1);
        return .{ .supported = .{} };
    }

    fn crushedBridge(self: *Validator, cell: Cell) ReadError!Evaluation {
        var pending: ?ReadError = null;
        var best: ?State = null;
        for ([_]Cell{ .{ 1, 0, 0 }, .{ 0, 1, 0 } }) |direction| {
            var states: [2]State = undefined;
            var valid = true;
            var unresolved: ?ReadError = null;
            for ([_]Cell{ cell - direction, cell + direction }, 0..) |side, i| {
                const state = self.crushedBridgeSide(side) catch |err| {
                    rememberError(&unresolved, err);
                    continue;
                };
                switch (state) {
                    .supported => |value| states[i] = value,
                    .rejected => |reason| {
                        if (reason.reason == .missing_data) {
                            rememberError(&unresolved, error.MissingData);
                        } else if (reason.reason == .support_search_limit) {
                            rememberError(&unresolved, error.SupportWindowExceeded);
                        } else {
                            valid = false;
                            break;
                        }
                    },
                }
            }
            if (!valid) continue;
            if (unresolved) |err| {
                rememberError(&pending, err);
                continue;
            }
            const state: State = .{ .mineral = @max(1, @min(states[0].mineral, states[1].mineral)) };
            if (state.mineral == 1) return .{ .supported = state };
            if (best == null or state.mineral < best.?.mineral) best = state;
        }
        if (best) |state| return .{ .supported = state };
        if (pending) |err| return err;
        var result = failure(.missing_foundation, cell, 0, 2);
        for ([_]Cell{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 } }) |direction| {
            result.rejected.add(cell + direction);
            result.rejected.add(cell + direction - Cell{ 0, 0, 1 });
        }
        return result;
    }

    /// The run is a geometric constraint independent of the minimum-height route.
    /// A known short run needs no extra side probes. Longer or unavailable lower
    /// columns can still end at an independently supported one-cell bridge.
    fn crushedColumn(self: *Validator, cell: Cell) ReadError!?Evaluation {
        var run: u32 = 0;
        var below = cell;
        var unresolved: ?ReadError = null;
        var column_unresolved = false;
        column: while (true) : (below[2] -= 1) {
            const material = self.get(below) catch |err| {
                rememberError(&unresolved, err);
                column_unresolved = true;
                break;
            };
            if (material != .crushed_stone) break;
            run += 1;
            if (run > Limits.crushed_column) break;
            const foundation = self.get(below - Cell{ 0, 0, 1 }) catch |err| {
                rememberError(&unresolved, err);
                column_unresolved = true;
                break :column;
            };
            if (isSingleRockFoundation(foundation)) return null;
            const platform = self.stablePlatform(below) catch |err| blk: {
                rememberError(&unresolved, err);
                break :blk false;
            };
            if (platform) return null;
        }
        if (run <= Limits.crushed_column and !column_unresolved) return null;
        // Side sources use direct support, whose recursive evaluation is strictly
        // below the bridge. Same-level bridges cannot support one another.
        for (0..@min(run, Limits.crushed_column)) |depth| {
            const bridge = self.crushedBridge(cell - Cell{ 0, 0, @intCast(depth) }) catch |err| {
                rememberError(&unresolved, err);
                continue;
            };
            if (bridge == .supported) return null;
        }
        if (unresolved) |err| return err;
        var result = failure(.crushed_column, cell, run, Limits.crushed_column);
        for (1..run) |depth| result.rejected.add(cell - Cell{ 0, 0, @intCast(depth) });
        return result;
    }

    fn evaluate(self: *Validator, cell: Cell, material: BlockType) ReadError!Evaluation {
        if (self.cache.get(cell)) |cached| {
            const reusable = cached.scope == self.scope or
                (cached.failure_index == null and cached.evidence.complete and
                    cached.evidence.bounds.fits(self.reader, self.reader.displacement(self.root.?, self.cache_center.?)));
            if (reusable) {
                self.mergeEvidence(cached.evidence);
                return if (cached.failure_index) |index| .{ .rejected = self.failures.items[index] } else .{ .supported = cached.state };
            }
        }
        if (self.depth >= 256) {
            self.markIncomplete();
            return failure(.missing_foundation, cell, 0, 1);
        }
        const outer_evidence = self.evidence;
        const relative = self.reader.displacement(cell, self.cache_center.?);
        self.evidence = .{ .bounds = .{ .low = relative, .high = relative } };
        self.depth += 1;
        defer {
            const evidence = self.evidence.?;
            self.evidence = outer_evidence;
            self.mergeEvidence(evidence);
            self.depth -= 1;
        }
        const result = try self.evaluateUncached(cell, material);
        var failure_index: ?u32 = null;
        if (result == .rejected and self.failures.items.len < self.failure_cache_limit) {
            if (self.failures.items.len == self.failures.capacity) {
                self.failures.ensureTotalCapacityPrecise(self.allocator, @min(self.failure_cache_limit, self.failures.capacity * 2 + 8)) catch {
                    self.allocation_failed = true;
                };
            }
            if (self.failures.items.len < self.failures.capacity) {
                failure_index = @intCast(self.failures.items.len);
                self.failures.appendAssumeCapacity(result.rejected);
            }
        }
        if ((result == .supported or failure_index != null) and self.cache_limit > 0) {
            if (self.cache.count() >= self.cache_limit) self.cache.clearRetainingCapacity();
            self.cache.put(self.allocator, cell, .{ .state = if (result == .supported) result.supported else .{}, .failure_index = failure_index, .evidence = self.evidence.?, .scope = self.scope }) catch {
                self.allocation_failed = true;
            };
        }
        return result;
    }

    fn evaluateUncached(self: *Validator, cell: Cell, material: BlockType) ReadError!Evaluation {
        if (material.requiresDirectFloor()) {
            const below_cell = cell - Cell{ 0, 0, 1 };
            const below = try self.get(below_cell);
            if (below.canSupportPallet()) return .{ .supported = .{} };
            var result = failure(.incompatible_support, cell, 0, 1);
            result.rejected.add(below_cell);
            return result;
        }
        if (material.isRoad()) {
            const below_cell = cell - Cell{ 0, 0, 1 };
            const below = try self.get(below_cell);
            if (supportsRoad(below)) return .{ .supported = .{} };
            var result = failure(.road_support, cell, 0, 1);
            result.rejected.add(below_cell);
            return result;
        }
        if (material.isEarth() or material == .sand) return self.footprint(cell, material);
        if (!material.isWood() and !material.isMineralConstruction()) return .{ .supported = .{} };
        if (material == .crushed_stone) if (try self.crushedColumn(cell)) |rejected| return rejected;
        const lateral_limit: ?u32 = switch (material) {
            .planks => Limits.plank_span,
            .plain_concrete => Limits.plain_concrete_span,
            .rebar, .reinforced_concrete => Limits.reinforced_span,
            else => null,
        };
        if (lateral_limit) |limit| {
            const lateral = self.horizontal(cell, material, limit) catch |err| self.readFailure(err, cell);
            if (lateral == .supported) return lateral;
            const direct_result = self.direct(cell, material) catch |err| self.readFailure(err, cell);
            // Keep the useful direct-material diagnostic when no lateral route exists.
            if (direct_result == .rejected and lateral.rejected.reason == .horizontal_span and
                (direct_result.rejected.reason != .missing_foundation or direct_result.rejected.limit == Platform.cell_count)) return direct_result;
            return lateral;
        }
        const direct_result = self.direct(cell, material) catch |err| self.readFailure(err, cell);
        if (direct_result == .supported and direct_result.supported.wood + direct_result.supported.mineral == 1)
            return direct_result;
        if (material == .crushed_stone) {
            const bridge = self.crushedBridge(cell) catch |err| self.readFailure(err, cell);
            if (bridge == .supported) {
                if (direct_result == .supported and direct_result.supported.mineral <= bridge.supported.mineral)
                    return direct_result;
                return bridge;
            }
            const below = try self.get(cell - Cell{ 0, 0, 1 });
            if (below == .none) return bridge;
        }
        return direct_result;
    }

    /// Capture-only normalization can replace this immediate crushed support,
    /// provided no currently legal platform or independent lateral route exists.
    /// This query changes neither the material hierarchy nor the input reader.
    pub fn reinforcedSupportConflict(self: *Validator, cell: Cell) ?Cell {
        self.beginCheck(cell);
        const material = self.get(cell) catch return null;
        if (!material.isReinforced()) return null;
        const below = cell - Cell{ 0, 0, 1 };
        if ((self.get(below) catch return null) != .crushed_stone) return null;
        if (self.stablePlatform(cell) catch return null) return null;
        if (self.checkExisting(cell) == null) return null;
        return below;
    }

    pub fn cacheEntrySize() usize {
        return @sizeOf(CacheEntry);
    }

    pub fn checkExisting(self: *Validator, cell: Cell) ?Failure {
        self.beginCheck(cell);
        const material = self.get(cell) catch |err| return self.readFailure(err, cell).rejected;
        if (material == .none) return null;
        const result = self.evaluate(cell, material) catch |err| return self.readFailure(err, cell).rejected;
        return switch (result) {
            .supported => null,
            .rejected => |reason| if (self.outside != null and (reason.reason == .wood_height or reason.reason == .mineral_height or reason.reason == .horizontal_span or reason.reason == .missing_foundation))
                self.readFailure(error.SupportWindowExceeded, cell).rejected
            else
                reason,
        };
    }

    /// Target support reads stay within XY +/-28 and Z [-28, 0] of this cell.
    /// Support searches never recenter or read above the target. Dependent checks
    /// are a separate operation and retain their own intersected windows.
    pub fn checkPlacement(self: *Validator, cell: Cell, material: BlockType) ?Failure {
        if (!material.isPlaceable()) return failure(.material_not_placeable, cell, 0, 0).rejected;
        return self.checkExisting(cell);
    }

    /// A conservative downward support envelope, computed without a dependency index.
    /// Each lower level can add a horizontal search shell and an off-center platform cell.
    /// Soil reads only its immediate footprint. Wrapped x distances must follow the seam.
    fn mayDependOnEdit(self: *Validator, cell: Cell) ReadError!bool {
        const edit = self.edit orelse return true;
        if (self.reader.distance(cell, edit.cell) > Limits.support_radius) return false;
        const depth = cell[2] - edit.cell[2];
        if (depth < 0) return false;
        self.beginCheck(cell);
        const material = try self.get(cell);
        if (material.isRoad() or material.requiresDirectFloor()) {
            const delta = self.reader.displacement(cell, edit.cell);
            return depth == 1 and delta[0] == 0 and delta[1] == 0;
        }
        const radius: u64 = if (material.isEarth() or material == .sand) blk: {
            if (depth != 1) return false;
            break :blk 1;
        } else if (material.isWood() or material.isMineralConstruction())
            @intCast((depth + 1) * (horizontal_search_radius + 1))
        else
            return false;
        const delta = self.reader.displacement(cell, edit.cell);
        return @abs(delta[0]) <= radius and @abs(delta[1]) <= radius;
    }

    /// Revalidate potentially affected constructions; unrelated missing support data
    /// must not veto an edit. Generated cells are not subjected to construction rules.
    pub fn checkDependents(self: *Validator, cells: []const Cell, removal: bool) ?Failure {
        return self.checkDependentsCompared(cells, removal, null);
    }

    /// An additional hypothetical support view may already contain legacy
    /// defects. Reject new support loss, while leaving known-invalid baselines
    /// alone. Both validators retain the same edit and root window bounds.
    pub fn checkDependentsPreservingBaseline(self: *Validator, cells: []const Cell, baseline: *Validator) ?Failure {
        return self.checkDependentsCompared(cells, true, baseline);
    }

    /// Proof consumers must retain unresolved alternatives even when an ordinary
    /// material diagnostic describes the failed route more precisely.
    pub fn incompleteFailure(self: *Validator, cell: Cell) Failure {
        // An in-window unknown may resolve to a legal route even when another
        // branch clips. Keep that retryable diagnostic in either comparison.
        return self.readFailure(if (self.missing != null) error.MissingData else error.SupportWindowExceeded, cell).rejected;
    }

    fn checkDependentsCompared(self: *Validator, cells: []const Cell, removal: bool, baseline: ?*Validator) ?Failure {
        for (cells) |cell| {
            if (self.edit) |edit| if (@reduce(.And, edit.cell == cell)) continue;
            if (!(self.mayDependOnEdit(cell) catch |err| return self.readFailure(err, cell).rejected)) continue;
            if (self.checkExisting(cell)) |reason| {
                var result = reason;
                if (baseline) |before| {
                    // Missing or clipped evidence cannot establish an existing
                    // defect. A definite unsupported result in both views can.
                    if (!self.check_complete) {
                        result = self.incompleteFailure(cell);
                    } else if (reason.reason != .missing_data) if (before.checkExisting(cell)) |previous| {
                        if (!before.check_complete) {
                            result = before.incompleteFailure(cell);
                        } else if (previous.reason == .missing_data or previous.reason == .support_search_limit) {
                            result = previous;
                        } else if (reason.reason != .support_search_limit) continue;
                    };
                }
                result.cause = result.reason;
                result.reason = if (result.reason == .missing_data) .missing_data else if (removal) .would_remove_support else .would_invalidate_structure;
                result.subject = cell;
                result.add(reason.subject);
                result.add(cell);
                if (self.edit) |edit| result.add(edit.cell);
                return result;
            }
        }
        return null;
    }
};

const Fixture = struct {
    layout: engine.WorldLayout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 8 } }) catch unreachable,
    blocks: std.AutoHashMapUnmanaged(Cell, BlockType) = .empty,
    constructed: std.ArrayList(Cell) = .empty,
    missing: ?Cell = null,
    read_center: ?Cell = null,
    outside_reads: usize = 0,
    read_calls: usize = 0,
    maximum_read_distance: u64 = 0,
    minimum_read_dz: i64 = 0,
    maximum_read_dz: i64 = 0,

    fn deinit(self: *Fixture) void {
        self.blocks.deinit(std.testing.allocator);
        self.constructed.deinit(std.testing.allocator);
    }

    fn read(context: *anyopaque, block: [3]u32) ?BlockType {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.read_calls += 1;
        const cell: Cell = .{ block[0], block[1], block[2] };
        if (self.read_center) |center| {
            const dz = cell[2] - center[2];
            self.minimum_read_dz = @min(self.minimum_read_dz, dz);
            self.maximum_read_dz = @max(self.maximum_read_dz, dz);
            const reach = distance(&self.layout, cell, center);
            self.maximum_read_distance = @max(self.maximum_read_distance, reach);
            if (reach > Limits.support_radius) {
                self.outside_reads += 1;
                return null;
            }
        }
        if (self.missing) |missing| if (@reduce(.And, cell == missing)) return null;
        return self.blocks.get(cell) orelse if (cell[2] < 4) BlockType.stone else BlockType.none;
    }

    fn check(self: *Fixture, cell: Cell, material: BlockType) ?Failure {
        const reader: Reader = .{ .layout = &self.layout, .context = self, .block_at = read };
        const normalized = reader.normalize(cell) orelse return Validator.failure(.missing_foundation, cell, 0, 1).rejected;
        if (self.read_center != null) self.read_center = normalized;
        var validator: Validator = .{
            .allocator = std.testing.allocator,
            .reader = reader,
            .edit = .{ .cell = normalized, .material = material },
        };
        defer validator.deinit();
        if (material != .none) if (validator.checkPlacement(normalized, material)) |reason| return reason;
        return validator.checkDependents(self.constructed.items, material == .none);
    }

    fn put(self: *Fixture, cell: Cell, material: BlockType) !void {
        if (self.check(cell, material)) |reason| {
            std.debug.print("unexpected {s} at {any}, {d}/{d}\n", .{ @tagName(reason.reason), cell, reason.actual, reason.limit });
            return error.TestUnexpectedResult;
        }
        try self.blocks.put(std.testing.allocator, cell, material);
        try self.constructed.append(std.testing.allocator, cell);
    }

    fn raw(self: *Fixture, cell: Cell, material: BlockType) !void {
        const reader: Reader = .{ .layout = &self.layout, .context = self, .block_at = read };
        try self.blocks.put(std.testing.allocator, reader.normalize(cell) orelse return error.TestUnexpectedResult, material);
    }

    /// Stage a construction without depending on the edit admission path. The
    /// insertion contract helper independently validates the whole starting world.
    fn existing(self: *Fixture, cell: Cell, material: BlockType) !void {
        const reader: Reader = .{ .layout = &self.layout, .context = self, .block_at = read };
        const normalized = reader.normalize(cell) orelse return error.TestUnexpectedResult;
        try self.raw(normalized, material);
        try self.constructed.append(std.testing.allocator, normalized);
    }

    // Only own-root support checks use this asymmetric envelope. Removal checks
    // and generic window probes may intentionally read above their edit/center.
    fn expectSupportReadEnvelope(self: *const Fixture) !void {
        try std.testing.expectEqual(0, self.outside_reads);
        try std.testing.expect(self.maximum_read_distance <= Limits.support_radius);
        try std.testing.expect(self.minimum_read_dz >= -@as(i64, Limits.support_radius));
        try std.testing.expectEqual(0, self.maximum_read_dz);
    }

    fn expectAllExistingValid(self: *Fixture) !void {
        const previous_center = self.read_center;
        defer self.read_center = previous_center;
        const reader: Reader = .{ .layout = &self.layout, .context = self, .block_at = read };
        var shared: Validator = .{ .allocator = std.testing.allocator, .reader = reader };
        defer shared.deinit();
        for ([_]bool{ false, true }) |reverse| {
            for (0..self.constructed.items.len) |index| {
                const ordered = if (reverse) self.constructed.items.len - 1 - index else index;
                const cell = self.constructed.items[ordered];
                self.read_center = cell;
                var fresh: Validator = .{ .allocator = std.testing.allocator, .reader = reader };
                defer fresh.deinit();
                for ([_]*Validator{ &fresh, &shared }) |validator| {
                    if (validator.checkExisting(cell)) |reason| {
                        std.debug.print("existing cell {any} failed with {s}, {d}/{d}\n", .{ cell, @tagName(reason.reason), reason.actual, reason.limit });
                        return error.TestUnexpectedResult;
                    }
                    try self.expectSupportReadEnvelope();
                }
            }
        }
    }

    fn expectLegalInsertionPreservesAllExisting(self: *Fixture, cell: Cell, material: BlockType) !void {
        try self.expectAllExistingValid();
        const reader: Reader = .{ .layout = &self.layout, .context = self, .block_at = read };
        const normalized = reader.normalize(cell) orelse return error.TestUnexpectedResult;
        const previous_center = self.read_center;
        defer self.read_center = previous_center;
        self.read_center = normalized;
        try std.testing.expectEqual(BlockType.none, reader.get(normalized).?);
        {
            var placement: Validator = .{
                .allocator = std.testing.allocator,
                .reader = reader,
                .edit = .{ .cell = normalized, .material = material },
            };
            defer placement.deinit();
            // Establish legality using only the target. A dependent check here
            // would make preservation an admission precondition and a tautology.
            if (placement.checkPlacement(normalized, material)) |reason| {
                std.debug.print("insertion at {any} failed with {s}\n", .{ normalized, @tagName(reason.reason) });
                return error.TestUnexpectedResult;
            }
        }
        try self.expectSupportReadEnvelope();
        try self.raw(normalized, material);
        // These validators belong to the new immutable world view. Cache entries
        // from before the mutation never participate in these checks.
        try self.expectAllExistingValid();
    }

    /// Alternating gaps keep every vertical run short without forming a 3x3
    /// platform. At level n, each existing block inherits mineral height n+1.
    fn crushedBraid(self: *Fixture, origin: Cell, direction: Cell, levels: u32) !void {
        for (0..levels) |level| {
            const radius: i64 = @intCast(3 + (levels - 1) / 2 - level / 2);
            var offset = -radius;
            while (offset <= radius) : (offset += 1) {
                if (level % 2 == 0 and @mod(offset, 2) != @as(i64, @intCast((level / 2) % 2))) continue;
                try self.raw(origin + direction * @as(Cell, @splat(offset)) + Cell{ 0, 0, @intCast(level) }, .crushed_stone);
            }
        }
    }

    fn staircase(self: *Fixture, origin: Cell, direction: Cell, reach: u32, foundation: BlockType) !Cell {
        for (1..4) |depth| {
            for (0..3) |y| {
                for (0..3) |x| try self.raw(origin + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, foundation);
            }
        }
        try self.raw(origin, .rebar);
        var progress: u32 = 0;
        var level: i64 = 0;
        while (progress < reach) {
            const length = @min(Limits.reinforced_span, reach - progress);
            level += 1;
            const start = origin + direction * @as(Cell, @splat(progress)) + Cell{ 0, 0, level };
            for (0..length + 1) |offset| try self.raw(start + direction * @as(Cell, @splat(@intCast(offset))), .rebar);
            progress += length;
        }
        const reader: Reader = .{ .layout = &self.layout, .context = self, .block_at = read };
        const target = reader.normalize(origin + direction * @as(Cell, @splat(reach)) + Cell{ 0, 0, level }).?;
        try self.raw(target, .none);
        return target;
    }
};

test "soil accepts a line of gaps at world edges and still requires loaded support data" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.put(.{ 0, 10, 4 }, .dirt);
    const wrapped_support: Cell = .{ fixture.layout.size_in_blocks[0] - 1, 10, 3 };
    try std.testing.expect(fixture.check(wrapped_support, .none) == null);
    try fixture.raw(.{ 0, 11, 3 }, .none);
    const seam_removal = fixture.check(wrapped_support, .none).?;
    try std.testing.expectEqual(Reason.would_remove_support, seam_removal.reason);
    try std.testing.expectEqual(Reason.earth_split_gaps, seam_removal.cause.?);
    try std.testing.expect(fixture.check(.{ 20, 0, 4 }, .dirt) == null);
    const cell: Cell = .{ 20, 20, 4 };
    const center = cell - Cell{ 0, 0, 1 };
    const last_corner = cell + Cell{ 1, 1, -1 };
    for ([_]Cell{ center, last_corner }) |unloaded| {
        fixture.missing = unloaded;
        const missing = fixture.check(cell, .dirt).?;
        try std.testing.expectEqual(Reason.missing_data, missing.reason);
        try std.testing.expectEqualDeep(unloaded, missing.involved[1]);
    }
    fixture.missing = null;
    try fixture.raw(center, .none);
    const failure_result = fixture.check(cell, .dirt).?;
    try std.testing.expectEqual(Reason.earth_missing_center, failure_result.reason);
    try std.testing.expectEqual(8, failure_result.actual);
    try std.testing.expectEqual(0, failure_result.limit);
    try std.testing.expectEqual(1, failure_result.involved_count);
}

test "soil and sand footprint rules match every 3x3 gap pattern" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 20, 20, 4 };
    const outer_edges = [_]u9{
        0b000_000_111, // First row.
        0b111_000_000, // Last row.
        0b001_001_001, // First column.
        0b100_100_100, // Last column.
    };
    for (0..512) |pattern| {
        const gaps: u9 = @intCast(pattern);
        errdefer std.debug.print("unexpected footprint result for gap mask {b}\n", .{gaps});
        for (0..9) |index| {
            const x: i64 = @intCast(index % 3);
            const y: i64 = @intCast(index / 3);
            const gap = gaps & (@as(u9, 1) << @intCast(index)) != 0;
            try fixture.raw(cell + Cell{ x - 1, y - 1, -1 }, if (gap) .none else .stone);
        }
        var valid_soil = false;
        for (outer_edges) |edge| valid_soil = valid_soil or (gaps & ~edge == 0);
        try std.testing.expectEqual(valid_soil, fixture.check(cell, .dirt) == null);
        try std.testing.expectEqual(gaps == 0, fixture.check(cell, .sand) == null);
    }
}

test "floor-dependent fixtures require exactly one eligible real floor and supply no construction support" {
    for ([_]BlockType{ .pallet, .toolbox, .cement, .basket, .food_crate }) |fixture_material| {
        const cell: Cell = .{ 20, 20, 20 };
        for (std.enums.values(BlockType)) |floor| {
            var fixture: Fixture = .{};
            defer fixture.deinit();
            try fixture.raw(cell - Cell{ 0, 0, 1 }, floor);
            fixture.read_calls = 0;
            try std.testing.expectEqual(floor.canSupportPallet(), fixture.check(cell, fixture_material) == null);
            try std.testing.expectEqual(@as(usize, 1), fixture.read_calls);
        }
        try std.testing.expect(!fixture_material.isStructural());
        try std.testing.expect(!fixture_material.isStablePlatformMaterial());
        try std.testing.expect(!supportsRoad(fixture_material));
        var fixture: Fixture = .{};
        defer fixture.deinit();
        fixture.missing = cell - Cell{ 0, 0, 1 };
        try std.testing.expectEqual(Reason.missing_data, fixture.check(cell, fixture_material).?.reason);
    }
}

test "cement protects its plank floor from an ineligible replacement" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const floor: Cell = .{ 10, 10, 4 };
    try fixture.put(floor, .planks);
    try fixture.put(floor + Cell{ 0, 0, 1 }, .cement);
    const rejected = fixture.check(floor, .snow).?;
    try std.testing.expectEqual(Reason.would_invalidate_structure, rejected.reason);
    try std.testing.expectEqual(Reason.incompatible_support, rejected.cause.?);
    try std.testing.expect(fixture.check(floor, .plain_concrete) == null);
}

test "loose pallet ordinary dependency survives unregister and protects direct support" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const pallet: Cell = .{ 10, 10, 4 };
    try fixture.put(pallet, .pallet);
    try std.testing.expectEqual(Reason.would_remove_support, fixture.check(pallet - Cell{ 0, 0, 1 }, .none).?.reason);
    try std.testing.expectEqual(Reason.would_invalidate_structure, fixture.check(pallet - Cell{ 0, 0, 1 }, .sand).?.reason);
    try std.testing.expect(fixture.check(pallet + Cell{ 0, 0, 1 }, .pallet) != null);
    try std.testing.expect(fixture.check(pallet + Cell{ 0, 0, 1 }, .country_road_solid) != null);
    try std.testing.expect(fixture.check(pallet + Cell{ 0, 0, 1 }, .planks) != null);
}

test "bare and grassy soil support other materials through the same centered three-layer platform" {
    for ([_]BlockType{ .dirt, .grass }) |soil| {
        var fixture: Fixture = .{};
        defer fixture.deinit();
        try fixture.raw(.{ 10, 10, 4 }, soil);
        try std.testing.expectEqual(Reason.earth_requires_stable_platform, fixture.check(.{ 10, 10, 5 }, .planks).?.reason);
        // Soil can support the next layer immediately, while each placed cell
        // continues to require its own footprint.
        for (0..3) |layer| {
            const radius: i64 = 3 - @as(i64, @intCast(layer));
            var y: i64 = -radius;
            while (y <= radius) : (y += 1) {
                var x: i64 = -radius;
                while (x <= radius) : (x += 1) {
                    const cell = Cell{ 30 + x, 30 + y, 4 + @as(i64, @intCast(layer)) };
                    try fixture.put(cell, .dirt);
                    try fixture.raw(cell, soil);
                }
            }
        }
        try fixture.put(.{ 30, 30, 7 }, .reinforced_concrete);
        try std.testing.expect(fixture.check(.{ 33, 30, 7 }, .tree_trunk) != null);
    }
}

test "bare and grassy soil fill footprints platforms and road foundations equally" {
    const cell: Cell = .{ 20, 20, 12 };
    const corner = cell + Cell{ 1, 1, -3 };
    for ([_]BlockType{ .dirt, .grass }) |soil| {
        var fixture: Fixture = .{};
        defer fixture.deinit();
        for (1..4) |depth| for (0..3) |y| for (0..3) |x| {
            try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, soil);
        };
        for ([_]BlockType{ .dirt, .sand, .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive }) |material| {
            try std.testing.expect(fixture.check(cell, material) == null);
        }
        try fixture.raw(corner, .none);
        for ([_]BlockType{ .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete }) |material| {
            try std.testing.expect(fixture.check(cell, material) != null);
        }
    }
}

test "grass cover does not change soil's six-cell footprint requirement" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 20, 20, 4 };
    const corner = cell + Cell{ 1, 1, -1 };
    for ([_]i64{ -1, 0, 1 }) |dx| try fixture.raw(cell + Cell{ dx, -1, -1 }, .none);
    for ([_]BlockType{ .stone, .sand, .grass, .clay, .dirt, .none }) |support| {
        try fixture.raw(corner, support);
        for ([_]BlockType{ .dirt, .grass }) |material| {
            try fixture.raw(cell, material);
            var validator: Validator = .{ .allocator = std.testing.allocator, .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read } };
            defer validator.deinit();
            const rejected = validator.checkExisting(cell);
            if (support == .none) {
                try std.testing.expectEqual(Reason.earth_footprint, rejected.?.reason);
                try std.testing.expectEqual(@as(u32, 5), rejected.?.actual);
            } else try std.testing.expect(rejected == null);
        }
    }
}

test "clearing and growing grass preserves lateral towers at their maximum height" {
    const origin: Cell = .{ 20, 20, 7 };
    for ([_]BlockType{ .planks, .rebar, .reinforced_concrete }) |material| {
        var fixture: Fixture = .{};
        defer fixture.deinit();
        try fixture.raw(origin - Cell{ 2, 0, 1 }, .metal_ore);
        for (0..3) |offset| try fixture.existing(origin - Cell{ @intCast(offset), 0, 0 }, material);
        const height_limit = if (material.isWood()) Limits.wood_height else Limits.mineral_height;
        for (1..height_limit) |level| try fixture.existing(origin + Cell{ 0, 0, @intCast(level) }, material);
        for ([_]BlockType{ .grass, .dirt }) |soil| {
            for (1..4) |depth| for (0..3) |y| for (0..3) |x| {
                try fixture.raw(origin + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, soil);
                try fixture.expectAllExistingValid();
            };
        }
    }
}

test "ordinary stone supports wood and minerals only through a complete qualifying platform" {
    const cell: Cell = .{ 20, 20, 12 };
    const corner = cell + Cell{ 1, 1, -3 };
    for ([_]BlockType{ .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete }) |material| {
        var fixture: Fixture = .{ .read_center = cell };
        defer fixture.deinit();
        try fixture.raw(cell - Cell{ 0, 0, 1 }, .stone);
        const isolated = fixture.check(cell, material).?;
        try std.testing.expectEqual(Reason.missing_foundation, isolated.reason);
        try std.testing.expectEqual(1, isolated.actual);
        try std.testing.expectEqual(27, isolated.limit);
        for (1..4) |depth| for (0..3) |y| for (0..3) |x| {
            try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, .stone);
        };
        try std.testing.expect(fixture.check(cell, material) == null);
        try fixture.raw(corner, .none);
        const incomplete = fixture.check(cell, material).?;
        try std.testing.expectEqual(Reason.missing_foundation, incomplete.reason);
        try std.testing.expectEqual(26, incomplete.actual);
        try std.testing.expectEqual(27, incomplete.limit);
        try std.testing.expectEqual(1, incomplete.involved_count);
        try std.testing.expectEqualDeep(corner, incomplete.involved[0]);
        // Every qualifying soil-platform material can also fill a stone platform corner.
        for ([_]BlockType{ .dirt, .grass, .clay, .metal_ore, .limestone, .coal, .deeprock, .crushed_stone, .rebar, .reinforced_concrete }) |qualifying| {
            try fixture.raw(corner, qualifying);
            try std.testing.expect(fixture.check(cell, material) == null);
        }
        fixture.missing = corner;
        try std.testing.expectEqual(Reason.missing_data, fixture.check(cell, material).?.reason);
        fixture.missing = null;
        try fixture.raw(cell, material);
        try fixture.constructed.append(std.testing.allocator, cell);
        const removal = fixture.check(corner, .none).?;
        try std.testing.expectEqual(Reason.would_remove_support, removal.reason);
        try std.testing.expectEqual(Reason.missing_foundation, removal.cause.?);
        try std.testing.expectEqual(0, fixture.outside_reads);
    }
}

test "stone provides soil and sand footprint cells and one-cell road support" {
    const cell: Cell = .{ 20, 20, 12 };
    var fixture: Fixture = .{ .read_center = cell };
    defer fixture.deinit();
    try fixture.raw(cell - Cell{ 0, 0, 1 }, .stone);
    for ([_]BlockType{ .country_road_solid, .country_road_adaptive }) |road| {
        try std.testing.expect(fixture.check(cell, road) == null);
    }
    for ([_]BlockType{ .dirt, .sand }) |material| {
        const incomplete = fixture.check(cell, material).?;
        try std.testing.expectEqual(if (material == .sand) Reason.sand_footprint else Reason.earth_footprint, incomplete.reason);
        try std.testing.expectEqual(1, incomplete.actual);
        try std.testing.expectEqual(if (material == .sand) @as(u32, 9) else 6, incomplete.limit);
    }
    for (0..3) |y| for (0..3) |x| {
        try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -1 }, .stone);
    };
    // These materials need no second or third layer beneath the footprint.
    fixture.missing = cell + Cell{ 1, 1, -3 };
    for ([_]BlockType{ .dirt, .sand, .country_road_solid, .country_road_adaptive }) |material| {
        try std.testing.expect(fixture.check(cell, material) == null);
    }
    try fixture.expectSupportReadEnvelope();
}

test "geological resource foundations retain single-cell support with unavailable platform neighbors" {
    const cell: Cell = .{ 20, 20, 12 };
    for ([_]BlockType{ .metal_ore, .limestone, .coal, .deeprock }) |foundation| {
        var fixture: Fixture = .{ .read_center = cell, .missing = cell + Cell{ 1, 1, -3 } };
        defer fixture.deinit();
        try fixture.raw(cell - Cell{ 0, 0, 1 }, foundation);
        for ([_]BlockType{ .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete }) |material| {
            try std.testing.expect(fixture.check(cell, material) == null);
        }
        try fixture.expectSupportReadEnvelope();
    }
}

test "unsuitable occupied support cannot veto a legal independent lateral route" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for ([_]BlockType{ .dirt, .grass, .sand, .stone }) |below| {
        try fixture.raw(.{ 10, 10, 4 }, .tree_trunk);
        try fixture.raw(.{ 10, 10, 5 }, .planks);
        try fixture.raw(.{ 11, 10, 4 }, below);
        try std.testing.expect(fixture.check(.{ 11, 10, 5 }, .planks) == null);
        try std.testing.expect(fixture.check(.{ 11, 10, 5 }, .tree_trunk) != null);
        try fixture.raw(.{ 10, 10, 5 }, .none);
        try std.testing.expect(fixture.check(.{ 11, 10, 5 }, .planks) != null);
    }
    try fixture.raw(.{ 10, 10, 4 }, .rebar);
    try fixture.raw(.{ 10, 10, 5 }, .rebar);
    for ([_]BlockType{ .crushed_stone, .stone }) |below| {
        try fixture.raw(.{ 10, 10, 5 }, .rebar);
        try fixture.raw(.{ 11, 10, 4 }, below);
        try std.testing.expect(fixture.check(.{ 11, 10, 5 }, .reinforced_concrete) == null);
        try fixture.raw(.{ 10, 10, 5 }, .none);
        try std.testing.expect(fixture.check(.{ 11, 10, 5 }, .reinforced_concrete) != null);
    }
    // Missing direct data supplies no support, but cannot hide a fully known
    // independently supported plank route that does not use that data.
    try fixture.raw(.{ 10, 10, 5 }, .planks);
    fixture.missing = .{ 11, 10, 4 };
    try std.testing.expect(fixture.check(.{ 11, 10, 5 }, .planks) == null);
    try fixture.raw(.{ 10, 10, 5 }, .none);
    try std.testing.expectEqual(Reason.missing_data, fixture.check(.{ 11, 10, 5 }, .planks).?.reason);
}

test "independent crushed bridges reset an otherwise overlong column" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const target: Cell = .{ 20, 20, 12 };
    try fixture.raw(target - Cell{ 0, 0, 1 }, .tree_trunk);
    for ([_]i64{ -1, 1 }) |x| {
        try fixture.raw(target + Cell{ x, 0, 0 }, .stone);
        try fixture.raw(target + Cell{ x, 0, -1 }, .stone);
    }
    try std.testing.expect(fixture.check(target, .crushed_stone) == null);
    try fixture.raw(target + Cell{ 1, 0, -1 }, .none);
    try std.testing.expect(fixture.check(target, .crushed_stone) != null);
    try fixture.raw(target + Cell{ 1, 0, -1 }, .stone);
    for (1..7) |depth| try fixture.raw(target - Cell{ 0, 0, @intCast(depth) }, .crushed_stone);
    try std.testing.expect(fixture.check(target, .crushed_stone) == null);
    try fixture.raw(target + Cell{ 1, 0, -1 }, .none);
    try std.testing.expectEqual(Reason.crushed_column, fixture.check(target, .crushed_stone).?.reason);
}

test "water and snow remain valid when sand is placed beneath them" {
    for ([_]BlockType{ .water, .snow }) |material| {
        var fixture: Fixture = .{};
        defer fixture.deinit();
        try fixture.put(.{ 10, 10, 5 }, material);
        try fixture.put(.{ 10, 10, 4 }, .sand);
        try std.testing.expect(fixture.check(.{ 10, 10, 5 }, material) == null);
    }
}

test "a bridge preserves every higher crushed block after any legal material fills the gap below" {
    const translated_x: i64 = if (engine.WorldLayout.wrap_x) 63 else 40;
    for ([_]Cell{ .{ 20, 20, 5 }, .{ translated_x, 20, 5 } }) |bottom| {
        for ([_]Cell{ .{ 1, 0, 0 }, .{ 0, 1, 0 } }) |direction| {
            for (1..Limits.crushed_column + 1) |height_count| {
                for (std.enums.values(BlockType)) |material| {
                    if (!material.isPlaceable()) continue;
                    var fixture: Fixture = .{};
                    defer fixture.deinit();
                    for ([_]i64{ -1, 1 }) |sign| {
                        const side = bottom + direction * @as(Cell, @splat(sign));
                        try fixture.raw(side, .stone);
                        try fixture.raw(side - Cell{ 0, 0, 1 }, .stone);
                    }
                    for (0..height_count) |level| try fixture.put(bottom + Cell{ 0, 0, @intCast(level) }, .crushed_stone);
                    try fixture.expectLegalInsertionPreservesAllExisting(bottom - Cell{ 0, 0, 1 }, material);
                    // A bridge starts a new run; it does not remove the six-cell cap.
                    if (height_count == Limits.crushed_column) {
                        const overlong = fixture.check(bottom + Cell{ 0, 0, Limits.crushed_column }, .crushed_stone).?;
                        try std.testing.expectEqual(Reason.crushed_column, overlong.reason);
                    }
                }
            }
        }
    }
}

test "a newly completed crushed bridge orientation preserves the lower existing route" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.crushedBraid(.{ 32, 20, 4 }, .{ 1, 0, 0 }, 19);
    const target: Cell = .{ 32, 20, 22 };
    const addition = target - Cell{ 1, 0, 0 };
    try fixture.raw(addition, .none);
    for ([_]i64{ -1, 1 }) |side| {
        try fixture.raw(target + Cell{ 0, side, 0 }, .stone);
        try fixture.raw(target + Cell{ 0, side, -1 }, .stone);
    }
    // The y bridge gives height one. Completing the x bridge later gives height
    // nineteen, so choosing the first orientation would reject the top at 21.
    for (0..3) |level| try fixture.put(target + Cell{ 0, 0, @intCast(level) }, .crushed_stone);
    try fixture.put(addition, .crushed_stone);
    var validator: Validator = .{
        .allocator = std.testing.allocator,
        .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read },
    };
    defer validator.deinit();
    const top = target + Cell{ 0, 0, 2 };
    try std.testing.expect(validator.checkExisting(top) == null);
    try std.testing.expectEqual(3, validator.cache.get(top).?.state.mineral);
}

test "a newly completed crushed bridge preserves the lower direct route" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for ([_]i64{ 31, 33 }) |x| try fixture.crushedBraid(.{ x, 20, 4 }, .{ 0, 1, 0 }, 19);
    const target: Cell = .{ 32, 20, 22 };
    const addition = target - Cell{ 1, 0, 0 };
    try fixture.raw(target + Cell{ 1, 0, 0 }, .crushed_stone);
    try fixture.raw(target - Cell{ 0, 0, 2 }, .limestone);
    try fixture.put(target - Cell{ 0, 0, 1 }, .crushed_stone);
    // The direct route gives height two. The new bridge has height nineteen.
    for (0..3) |level| try fixture.put(target + Cell{ 0, 0, @intCast(level) }, .crushed_stone);
    try fixture.put(addition, .crushed_stone);
    var validator: Validator = .{
        .allocator = std.testing.allocator,
        .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read },
    };
    defer validator.deinit();
    const top = target + Cell{ 0, 0, 2 };
    try std.testing.expect(validator.checkExisting(top) == null);
    try std.testing.expectEqual(4, validator.cache.get(top).?.state.mineral);
}

test "legal plank insertion preserves horizontal spans and all lower and higher constructions" {
    const translated_x: i64 = if (engine.WorldLayout.wrap_x) 63 else 40;
    for ([_]Cell{ .{ 20, 20, 6 }, .{ translated_x, 35, 6 } }) |origin| {
        for ([_]Cell{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 } }) |direction| {
            var fixture: Fixture = .{};
            defer fixture.deinit();
            const column_height = Limits.wood_height - 2;
            try fixture.raw(origin - Cell{ 0, 0, 1 }, .limestone);
            for (0..column_height - 1) |level| try fixture.existing(origin + Cell{ 0, 0, @intCast(level) }, .tree_trunk);
            const floor = origin + Cell{ 0, 0, column_height - 1 };
            // The end of the old floor already uses the full plank span. Its
            // upper column reaches the wood height limit before the insertion.
            for (0..Limits.plank_span + 1) |offset| try fixture.existing(floor + direction * @as(Cell, @splat(@intCast(offset))), .planks);
            const end = floor + direction * @as(Cell, @splat(Limits.plank_span));
            for (1..3) |level| try fixture.existing(end + Cell{ 0, 0, @intCast(level) }, .planks);
            const addition = floor + direction * @as(Cell, @splat(Limits.plank_span + 1));
            // Its new, closer direct source has height twelve. It must not
            // replace the old height-ten route used by the two upper cells.
            for (1..Limits.wood_height) |depth| try fixture.existing(addition - Cell{ 0, 0, @intCast(depth) }, .tree_trunk);
            try fixture.expectLegalInsertionPreservesAllExisting(addition, .planks);
        }
    }
}

test "legal mixed reinforced insertion preserves horizontal spans and every construction level" {
    const translated_x: i64 = if (engine.WorldLayout.wrap_x) 63 else 40;
    for ([_]Cell{ .{ 20, 20, 6 }, .{ translated_x, 35, 6 } }) |origin| {
        for ([_]Cell{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 } }) |direction| {
            for ([_]BlockType{ .rebar, .reinforced_concrete }) |material| {
                var fixture: Fixture = .{};
                defer fixture.deinit();
                const column_height = Limits.mineral_height - 2;
                try fixture.raw(origin - Cell{ 0, 0, 1 }, .limestone);
                for (0..column_height - 1) |level| try fixture.existing(origin + Cell{ 0, 0, @intCast(level) }, if (level % 2 == 0) .rebar else .reinforced_concrete);
                const floor = origin + Cell{ 0, 0, column_height - 1 };
                for (0..Limits.reinforced_span + 1) |offset| try fixture.existing(floor + direction * @as(Cell, @splat(@intCast(offset))), if (offset % 2 == 0) .reinforced_concrete else .rebar);
                const end = floor + direction * @as(Cell, @splat(Limits.reinforced_span));
                try fixture.existing(end + Cell{ 0, 0, 1 }, .rebar);
                try fixture.existing(end + Cell{ 0, 0, 2 }, .reinforced_concrete);
                const addition = floor + direction * @as(Cell, @splat(Limits.reinforced_span + 1));
                // The completed new source reaches height twenty, while the
                // original mixed floor supplies height eighteen to its tower.
                for (1..Limits.mineral_height) |depth| try fixture.existing(addition - Cell{ 0, 0, @intCast(depth) }, if (depth % 2 == 0) .reinforced_concrete else .rebar);
                try fixture.expectLegalInsertionPreservesAllExisting(addition, material);
            }
        }
    }
}

test "legal crushed insertion preserves same-level bridge routes and all lower and higher cells" {
    const translated_x: i64 = if (engine.WorldLayout.wrap_x) 63 else 40;
    for ([_]Cell{ .{ 20, 20, 9 }, .{ translated_x, 35, 9 } }) |center| {
        for ([_]Cell{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 } }) |direction| {
            var fixture: Fixture = .{};
            defer fixture.deinit();
            const perpendicular: Cell = .{ -direction[1], direction[0], 0 };
            for ([_]i64{ -1, 1 }) |side| {
                const natural_side = center + perpendicular * @as(Cell, @splat(side));
                try fixture.raw(natural_side, .stone);
                try fixture.raw(natural_side - Cell{ 0, 0, 1 }, .stone);
                // Filling the last gap completes a second bridge whose side
                // columns are taller than the existing natural-rock route.
                for (0..Limits.crushed_column) |level| {
                    if (side == -1 and level == Limits.crushed_column - 1) continue;
                    try fixture.existing(center + direction * @as(Cell, @splat(side)) + Cell{ 0, 0, @as(i64, @intCast(level)) - Limits.crushed_column + 1 }, .crushed_stone);
                }
            }
            for (0..Limits.crushed_column) |level| try fixture.existing(center + Cell{ 0, 0, @intCast(level) }, .crushed_stone);
            try fixture.expectLegalInsertionPreservesAllExisting(center - direction, .crushed_stone);
        }
    }
}

test "known independent crushed bridges do not require unavailable lower columns" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const target: Cell = .{ 20, 20, 12 };
    for ([_]i64{ -1, 1 }) |side| {
        try fixture.raw(target + Cell{ side, 0, 0 }, .stone);
        try fixture.raw(target + Cell{ side, 0, -1 }, .stone);
    }
    fixture.missing = target - Cell{ 0, 0, 1 };
    try std.testing.expect(fixture.check(target, .crushed_stone) == null);
    try fixture.raw(target + Cell{ 1, 0, 0 }, .none);
    try std.testing.expectEqual(Reason.missing_data, fixture.check(target, .crushed_stone).?.reason);
}

test "wood and reinforced spans count diagonal steps only through filled corners" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.put(.{ 10, 10, 4 }, .tree_trunk);
    try fixture.put(.{ 10, 10, 5 }, .planks);
    try std.testing.expect(fixture.check(.{ 11, 11, 5 }, .planks) != null);
    try fixture.put(.{ 11, 10, 5 }, .planks);
    // One intermediate face permits a two-step path, but not a one-step diagonal.
    try std.testing.expect(fixture.check(.{ 11, 11, 5 }, .planks) == null);
    try fixture.put(.{ 11, 11, 5 }, .planks);
    try std.testing.expect(fixture.check(.{ 12, 11, 5 }, .planks) != null);
    try fixture.put(.{ 12, 10, 5 }, .planks);
    try fixture.put(.{ 12, 11, 5 }, .planks);
    try fixture.put(.{ 10, 11, 5 }, .planks);
    const wood_span = fixture.check(.{ 13, 10, 5 }, .planks).?;
    try std.testing.expectEqual(Reason.horizontal_span, wood_span.reason);
    try std.testing.expectEqual(3, wood_span.actual);
    try std.testing.expectEqual(2, wood_span.limit);
    try std.testing.expect(wood_span.involved_count > 2);
    try fixture.put(.{ 30, 30, 4 }, .rebar);
    for (0..5) |offset| try fixture.put(.{ 30 + @as(i64, @intCast(offset)), 30, 5 }, if (offset % 2 == 0) .rebar else .reinforced_concrete);
    const concrete_span = fixture.check(.{ 35, 30, 5 }, .rebar).?;
    try std.testing.expectEqual(Reason.horizontal_span, concrete_span.reason);
    try std.testing.expectEqual(4, concrete_span.limit);
}

test "wood inherits height across a cantilever and gets a fresh group above stone" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for (4..16) |z| try fixture.put(.{ 10, 10, @intCast(z) }, .planks);
    try fixture.put(.{ 11, 10, 15 }, .planks);
    const reason = fixture.check(.{ 11, 10, 16 }, .tree_trunk).?;
    try std.testing.expectEqual(Reason.wood_height, reason.reason);
    try std.testing.expectEqual(13, reason.actual);
    try std.testing.expectEqualDeep(Cell{ 11, 10, 15 }, reason.involved[1]);
    for (4..10) |z| try fixture.put(.{ 30, 30, @intCast(z) }, .crushed_stone);
    for (10..22) |z| try fixture.put(.{ 30, 30, @intCast(z) }, .tree_trunk);
    try std.testing.expectEqual(Reason.wood_height, fixture.check(.{ 30, 30, 22 }, .tree_trunk).?.reason);
}

test "mineral materials share twenty levels and crushed stone has a separate six-cell run" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for (4..24) |z| try fixture.put(.{ 10, 10, @intCast(z) }, if (z % 2 == 0) .rebar else .reinforced_concrete);
    const reason = fixture.check(.{ 10, 10, 24 }, .rebar).?;
    try std.testing.expectEqual(Reason.mineral_height, reason.reason);
    try std.testing.expectEqual(21, reason.actual);
    for (4..10) |z| try fixture.put(.{ 30, 30, @intCast(z) }, .crushed_stone);
    const crushed = fixture.check(.{ 30, 30, 10 }, .crushed_stone).?;
    try std.testing.expectEqual(Reason.crushed_column, crushed.reason);
    try std.testing.expectEqual(7, crushed.involved_count);
    try std.testing.expectEqualDeep(Cell{ 30, 30, 4 }, crushed.involved[6]);
    try std.testing.expectEqual(Reason.incompatible_support, fixture.check(.{ 10, 10, 24 }, .crushed_stone).?.reason);
}

test "plain and mixed concrete columns share the mineral limit and reset on a full platform" {
    for ([_]bool{ false, true }) |mixed| {
        var fixture: Fixture = .{};
        defer fixture.deinit();
        for (4..24) |z| try fixture.put(.{ 10, 10, @intCast(z) }, if (mixed and z % 2 == 0) .reinforced_concrete else .plain_concrete);
        const top: Cell = .{ 10, 10, 24 };
        for ([_]BlockType{ .plain_concrete, .reinforced_concrete }) |material| {
            const rejected = fixture.check(top, material).?;
            try std.testing.expectEqual(Reason.mineral_height, rejected.reason);
            try std.testing.expectEqual(21, rejected.actual);
        }
        for (21..24) |z| for (9..12) |y| for (9..12) |x| {
            if (x == 10 and y == 10) continue;
            try fixture.raw(.{ @intCast(x), @intCast(y), @intCast(z) }, .plain_concrete);
        };
        try fixture.put(top, .plain_concrete);
    }
}

test "plain concrete spans one step while a reinforced slab bears on its wall for four" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.put(.{ 10, 10, 4 }, .plain_concrete);
    try fixture.put(.{ 10, 10, 5 }, .plain_concrete);
    try fixture.put(.{ 10, 11, 5 }, .plain_concrete);
    const plain = fixture.check(.{ 10, 12, 5 }, .plain_concrete).?;
    try std.testing.expectEqual(Reason.horizontal_span, plain.reason);
    try std.testing.expectEqual(1, plain.limit);
    for (10..15) |x| try fixture.put(.{ @intCast(x), 10, 6 }, .reinforced_concrete);
    const reinforced = fixture.check(.{ 15, 10, 6 }, .reinforced_concrete).?;
    try std.testing.expectEqual(Reason.horizontal_span, reinforced.reason);
    try std.testing.expectEqual(4, reinforced.limit);
    try std.testing.expect(fixture.check(.{ 15, 10, 6 }, .plain_concrete) != null);
}

test "a stable platform also restarts the crushed-stone run counter" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for (4..7) |z| {
        for (29..32) |y| {
            for (29..32) |x| try fixture.raw(.{ @intCast(x), @intCast(y), @intCast(z) }, .crushed_stone);
        }
    }
    for (7..13) |z| try fixture.put(.{ 30, 30, @intCast(z) }, .crushed_stone);
    try std.testing.expectEqual(Reason.crushed_column, fixture.check(.{ 30, 30, 13 }, .crushed_stone).?.reason);
}

test "a platform resets height and removing its off-center cell can invalidate the tower" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for (4..24) |z| try fixture.put(.{ 30, 30, @intCast(z) }, .rebar);
    try std.testing.expect(fixture.check(.{ 30, 30, 24 }, .rebar) != null);
    for (21..24) |z| {
        // Fill face neighbors before corners, preserving a legal construction order.
        for (0..2) |phase| {
            for (29..32) |y| {
                for (29..32) |x| {
                    if (x == 30 and y == 30) continue;
                    const diagonal = x != 30 and y != 30;
                    if (diagonal != (phase == 1)) continue;
                    try fixture.put(.{ @intCast(x), @intCast(y), @intCast(z) }, .reinforced_concrete);
                }
            }
        }
    }
    try fixture.put(.{ 30, 30, 24 }, .rebar);
    const reason = fixture.check(.{ 29, 29, 21 }, .none).?;
    try std.testing.expectEqual(Reason.would_remove_support, reason.reason);
    try std.testing.expectEqual(Reason.mineral_height, reason.cause);
}

test "dependent diagnostics identify the affected construction and its incompatible support" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const trunk: Cell = .{ 10, 10, 4 };
    const support: Cell = .{ 10, 10, 3 };
    try fixture.put(trunk, .tree_trunk);
    // Raw validation deliberately bypasses the occupied-cell edit precondition.
    const rejected = fixture.check(support, .sand).?;
    try std.testing.expectEqual(Reason.would_invalidate_structure, rejected.reason);
    try std.testing.expectEqual(Reason.incompatible_support, rejected.cause.?);
    try std.testing.expectEqualDeep(trunk, rejected.subject);
    try std.testing.expectEqualDeep(support, rejected.involved[0]);
}

test "filled wooden and reinforced platforms reach square corners at their respective limits" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for ([_]struct { center: i64, radius: i64, material: BlockType }{
        .{ .center = 10, .radius = 2, .material = .planks },
        .{ .center = 30, .radius = 4, .material = .rebar },
    }) |platform| {
        try fixture.put(.{ platform.center, platform.center, 4 }, platform.material);
        var y: i64 = -platform.radius;
        while (y <= platform.radius) : (y += 1) {
            var x: i64 = -platform.radius;
            while (x <= platform.radius) : (x += 1)
                try fixture.raw(.{ platform.center + x, platform.center + y, 5 }, platform.material);
        }
        y = -platform.radius;
        while (y <= platform.radius) : (y += 1) {
            var x: i64 = -platform.radius;
            while (x <= platform.radius) : (x += 1)
                try std.testing.expect(fixture.check(.{ platform.center + x, platform.center + y, 5 }, platform.material) == null);
        }
        try std.testing.expect(fixture.check(.{ platform.center + platform.radius + 1, platform.center, 5 }, platform.material) != null);
    }
}

test "crushed stone bridges one cell between opposed vertically supported stone sides" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.put(.{ 9, 10, 4 }, .crushed_stone);
    try fixture.put(.{ 9, 10, 5 }, .crushed_stone);
    try fixture.put(.{ 11, 10, 4 }, .crushed_stone);
    try fixture.put(.{ 11, 10, 5 }, .crushed_stone);
    try fixture.put(.{ 10, 10, 5 }, .crushed_stone);
    const reason = fixture.check(.{ 9, 10, 4 }, .none).?;
    try std.testing.expectEqual(Reason.would_remove_support, reason.reason);
    try fixture.raw(.{ 11, 10, 4 }, .none);
    try std.testing.expect(fixture.check(.{ 10, 10, 6 }, .crushed_stone) != null);
    try std.testing.expectEqual(Reason.material_not_placeable, fixture.check(.{ 20, 20, 4 }, .stone).?.reason);
}

test "planks and reinforced blocks inherit the lowest height across vertical and horizontal routes" {
    for ([_]struct { material: BlockType, above: BlockType, height: u32 }{
        .{ .material = .planks, .above = .tree_trunk, .height = Limits.wood_height },
        .{ .material = .reinforced_concrete, .above = .rebar, .height = Limits.mineral_height },
    }) |construction| {
        var fixture: Fixture = .{};
        defer fixture.deinit();
        const top: i64 = 3 + construction.height;
        for (4..@as(usize, @intCast(top + 1))) |z| try fixture.put(.{ 10, 10, @intCast(z) }, construction.material);
        try std.testing.expect(fixture.check(.{ 10, 10, top + 1 }, construction.above) != null);
        // The existing top cell can inherit height one from this nearby natural ledge.
        try fixture.raw(.{ 11, 10, top - 1 }, .limestone);
        try fixture.put(.{ 11, 10, top }, construction.material);
        try fixture.put(.{ 10, 10, top + 1 }, construction.above);
        const removed = fixture.check(.{ 11, 10, top - 1 }, .none).?;
        try std.testing.expectEqual(Reason.would_remove_support, removed.reason);
        try std.testing.expectEqual(if (construction.material.isWood()) Reason.wood_height else Reason.mineral_height, removed.cause.?);
        // The sand supplies no support; the independent natural-ledge route remains legal.
        try fixture.raw(.{ 10, 10, top - 1 }, .sand);
        try std.testing.expect(fixture.check(.{ 10, 10, top }, construction.material) == null);
    }
}

test "a known bridge orientation remains valid despite missing alternative neighbors" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for ([_]i64{ 9, 11 }) |y| {
        try fixture.put(.{ 10, y, 4 }, .crushed_stone);
        try fixture.put(.{ 10, y, 5 }, .crushed_stone);
    }
    try std.testing.expect(fixture.check(.{ 10, 10, 5 }, .crushed_stone) == null);
    fixture.missing = .{ 9, 10, 5 };
    try std.testing.expect(fixture.check(.{ 10, 10, 5 }, .crushed_stone) == null);
    // An unavailable x side cannot matter when its opposite side is known to be air.
    try fixture.raw(.{ 10, 11, 5 }, .none);
    try std.testing.expectEqual(Reason.missing_foundation, fixture.check(.{ 10, 10, 5 }, .crushed_stone).?.reason);
    // Now the missing x side could complete a valid pair, so its data is required.
    try fixture.raw(.{ 11, 10, 4 }, .crushed_stone);
    try fixture.raw(.{ 11, 10, 5 }, .crushed_stone);
    try std.testing.expectEqual(Reason.missing_data, fixture.check(.{ 10, 10, 5 }, .crushed_stone).?.reason);
}

test "dependent filtering follows supports through successive offset floors" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.put(.{ 10, 10, 4 }, .planks);
    for (1..4) |level| {
        const origin: Cell = .{ 10 + 2 * @as(i64, @intCast(level - 1)), 10, 4 + @as(i64, @intCast(level)) };
        for (0..3) |offset| try fixture.put(origin + Cell{ @intCast(offset), 0, 0 }, .planks);
    }
    // Isolate the highest construction: its foundation is six cells away horizontally.
    fixture.constructed.clearRetainingCapacity();
    try fixture.constructed.append(std.testing.allocator, .{ 16, 10, 7 });
    try std.testing.expectEqual(Reason.would_remove_support, fixture.check(.{ 10, 10, 3 }, .none).?.reason);
}

test "the inclusive read window bounds every axis before querying blocks, including the wrapped seam" {
    var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = .{ 0, 128, 128 } };
    defer fixture.deinit();
    const center = fixture.read_center.?;
    var validator: Validator = .{
        .allocator = std.testing.allocator,
        .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read },
        .edit = .{ .cell = center, .material = .rebar },
    };
    defer validator.deinit();
    inline for (0..3) |axis| {
        for ([_]i64{ -1, 1 }) |sign| {
            var cell = center;
            cell[axis] += sign * Limits.support_radius;
            try std.testing.expectEqual(BlockType.none, try validator.get(cell));
            cell[axis] += sign;
            try std.testing.expectError(error.SupportWindowExceeded, validator.get(cell));
        }
    }
    const diagnostic = validator.readFailure(error.SupportWindowExceeded, center).rejected;
    try std.testing.expectEqual(Reason.support_search_limit, diagnostic.reason);
    try std.testing.expectEqual(29, diagnostic.actual);
    try std.testing.expectEqual(28, diagnostic.limit);
    try std.testing.expectEqual(0, fixture.outside_reads);
    try std.testing.expectEqual(28, fixture.maximum_read_distance);
    // A positive control: the generic cube allows both directions, and the
    // observer must distinguish these from a target's downward support reads.
    try std.testing.expectEqual(-28, fixture.minimum_read_dz);
    try std.testing.expectEqual(28, fixture.maximum_read_dz);
}

test "stacked overhangs keep one 28-cell window under translations, directions, and wrapping" {
    for ([_]Cell{ .{ 80, 80, 64 }, .{ 95, 95, 95 }, .{ 252, 128, 95 } }) |origin| {
        for ([_]Cell{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 } }) |direction| {
            for ([_]u32{ 28, 29 }) |reach| {
                var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = origin };
                defer fixture.deinit();
                const target = try fixture.staircase(origin, direction, reach, .limestone);
                const result = fixture.check(target, .rebar);
                if (reach == 28) {
                    try std.testing.expect(result == null);
                } else {
                    try std.testing.expectEqual(Reason.support_search_limit, result.?.reason);
                    try std.testing.expectEqual(28, result.?.limit);
                }
                try std.testing.expectEqual(0, fixture.outside_reads);
                try std.testing.expect(fixture.maximum_read_distance <= 28);
            }
        }
    }
}

test "a stable platform must fit wholly inside the window and a known closer route still suffices" {
    for ([_]BlockType{ .stone, .dirt }) |foundation| {
        for ([_]u32{ 27, 28 }) |reach| {
            var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = .{ 96, 96, 64 } };
            defer fixture.deinit();
            const target = try fixture.staircase(.{ 96, 96, 64 }, .{ 1, 0, 0 }, reach, foundation);
            const result = fixture.check(target, .rebar);
            if (reach == 27) {
                try std.testing.expect(result == null);
            } else {
                try std.testing.expectEqual(Reason.support_search_limit, result.?.reason);
                // A valid nearby side foundation makes the unresolved remote route unnecessary.
                try fixture.raw(target + Cell{ 0, 1, -1 }, .limestone);
                try fixture.raw(target + Cell{ 0, 1, 0 }, .reinforced_concrete);
                try std.testing.expect(fixture.check(target, .rebar) == null);
            }
            try std.testing.expectEqual(0, fixture.outside_reads);
        }
    }
}

test "removal conservatively rejects a dependent whose remaining foundation is outside the edit window" {
    const origin: Cell = .{ 80, 80, 64 };
    var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = origin };
    defer fixture.deinit();
    const end = try fixture.staircase(origin, .{ 1, 0, 0 }, 28, .limestone);
    try fixture.raw(end, .rebar);
    // This taller fallback column keeps the offset floors legal after removing the
    // original foundation, but cannot support the last two levels of the tower.
    try fixture.raw(.{ 81, 80, 52 }, .limestone);
    for (53..65) |z| try fixture.raw(.{ 81, 80, @intCast(z) }, .rebar);
    try fixture.raw(end + Cell{ 0, 0, 1 }, .rebar);
    const top = end + Cell{ 0, 0, 2 };
    try fixture.raw(top, .rebar);
    // The tower has another legal, low foundation within its own window, but this
    // route is beyond x=108, the removal's inclusive boundary.
    for (1..5) |offset| try fixture.raw(end + Cell{ @intCast(offset), 0, 0 }, .rebar);
    try fixture.raw(end + Cell{ 4, 0, -1 }, .limestone);
    var validator: Validator = .{
        .allocator = std.testing.allocator,
        .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read },
        .edit = .{ .cell = origin, .material = .none },
    };
    defer validator.deinit();
    // All constructions remain valid when checked using their own windows.
    fixture.read_center = null;
    var iterator = fixture.blocks.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .rebar) continue;
        try fixture.constructed.append(std.testing.allocator, entry.key_ptr.*);
        var independent: Validator = .{ .allocator = std.testing.allocator, .reader = validator.reader, .edit = validator.edit };
        defer independent.deinit();
        independent.edit = null;
        try std.testing.expect(independent.checkExisting(entry.key_ptr.*) == null);
    }
    // The near floors can still prove their height from the fallback column.
    fixture.read_center = origin;
    fixture.maximum_read_distance = 0;
    try std.testing.expect(validator.checkExisting(end) == null);
    const failure_result = validator.checkDependents(&.{top}, true).?;
    try std.testing.expectEqual(Reason.would_remove_support, failure_result.reason);
    try std.testing.expectEqual(Reason.support_search_limit, failure_result.cause.?);
    const all_dependents = fixture.check(origin, .none).?;
    try std.testing.expectEqual(Reason.would_remove_support, all_dependents.reason);
    try std.testing.expectEqual(Reason.support_search_limit, all_dependents.cause.?);
    try std.testing.expectEqual(0, fixture.outside_reads);
    try std.testing.expect(fixture.maximum_read_distance <= 28);
}

test "dependent windows intersect the edit window and never reuse another root's cached support" {
    const origin: Cell = .{ 80, 80, 64 };
    const edit: Cell = .{ 94, 80, 67 };
    var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = edit };
    defer fixture.deinit();
    const near = try fixture.staircase(origin, .{ 1, 0, 0 }, 28, .limestone);
    try fixture.raw(near, .rebar);
    const far = near + Cell{ 1, 0, 0 };
    try fixture.raw(far, .rebar);
    var validator: Validator = .{
        .allocator = std.testing.allocator,
        .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read },
        .edit = .{ .cell = edit, .material = .none },
    };
    defer validator.deinit();
    try std.testing.expect(validator.checkExisting(near) == null);
    try std.testing.expectEqual(Reason.support_search_limit, validator.checkExisting(far).?.reason);
    try std.testing.expect(validator.checkExisting(near) == null);
    for ([_][2]Cell{ .{ near, far }, .{ far, near } }) |order| {
        const failure_result = validator.checkDependents(&order, true).?;
        try std.testing.expectEqual(Reason.support_search_limit, failure_result.cause.?);
        try std.testing.expectEqualDeep(far, failure_result.subject);
    }
    // The foundation is within the edit window, but outside the far block's own window.
    try std.testing.expectEqual(0, fixture.outside_reads);
    try std.testing.expect(fixture.maximum_read_distance <= 28);
}

test "short crushed columns retain resource shortcuts while stone platforms stay inside the edit window" {
    const edit: Cell = .{ 80, 80, 64 };
    const dependent: Cell = .{ 108, 80, 80 };
    for ([_]BlockType{ .limestone, .stone }) |foundation| {
        var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = edit };
        defer fixture.deinit();
        // The full platform fits the dependent's own window, but crosses the edit's.
        for (1..4) |depth| for (0..3) |y| for (0..3) |x| {
            try fixture.raw(dependent + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, foundation);
        };
        try fixture.raw(dependent, .crushed_stone);
        try fixture.constructed.append(std.testing.allocator, dependent);
        const result = fixture.check(edit, .none);
        if (foundation == .limestone) {
            // The resource's single-cell reset and short run are completely known.
            try std.testing.expect(result == null);
        } else {
            try std.testing.expectEqual(Reason.would_remove_support, result.?.reason);
            try std.testing.expectEqual(Reason.support_search_limit, result.?.cause.?);
        }
        try std.testing.expectEqual(0, fixture.outside_reads);
        try std.testing.expect(fixture.maximum_read_distance <= 28);
    }
}

test "nested unknown foundations retain their diagnostic while a known horizontal route can still succeed" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    for (4..7) |z| try fixture.raw(.{ 10, 10, @intCast(z) }, .tree_trunk);
    try fixture.raw(.{ 10, 10, 7 }, .planks);
    try fixture.raw(.{ 11, 10, 7 }, .planks);
    fixture.missing = .{ 10, 10, 4 };
    try std.testing.expectEqual(Reason.missing_data, fixture.check(.{ 12, 10, 7 }, .planks).?.reason);
    try fixture.raw(.{ 12, 11, 6 }, .limestone);
    try fixture.raw(.{ 12, 11, 7 }, .planks);
    try std.testing.expect(fixture.check(.{ 12, 10, 7 }, .planks) == null);
}

test "an adjacent edit reuses overlapping searches in a 200-block plank building" {
    // The second position crosses chunk boundaries and puts the edit on the x seam.
    for ([_]Cell{ .{ 20, 20, 4 }, .{ 59, 27, 4 } }) |origin| {
        const target = origin + Cell{ 5, 2, 0 };
        var fixture: Fixture = .{ .read_center = target };
        defer fixture.deinit();
        for (0..8) |z| {
            for (0..5) |y| {
                for (0..5) |x| {
                    const cell = origin + Cell{ @intCast(x), @intCast(y), @intCast(z) };
                    try fixture.raw(cell, .planks);
                    try fixture.constructed.append(std.testing.allocator, cell);
                }
            }
        }
        try std.testing.expect(fixture.check(target, .planks) == null);
        // Count work instead of asserting a machine-dependent elapsed time. The version
        // rebuilding each dependent's graph takes 2,840,990 reads at the first position.
        if (fixture.read_calls > 200_000) std.debug.print("placement validation used {d} reader calls\n", .{fixture.read_calls});
        try std.testing.expect(fixture.read_calls <= 200_000);
        try std.testing.expectEqual(0, fixture.outside_reads);
    }
}

test "a clipped successful search is recomputed when another root admits a lower foundation" {
    const origin: Cell = .{ 108, 80, 64 };
    const edit: Cell = .{ 94, 80, 67 };
    var fixture: Fixture = .{ .layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } }) catch unreachable, .read_center = edit };
    defer fixture.deinit();
    const first = try fixture.staircase(origin, .{ -1, 0, 0 }, 28, .stone);
    try fixture.raw(first, .rebar);
    try fixture.raw(.{ 108, 80, 52 }, .limestone);
    for (53..65) |z| try fixture.raw(.{ 108, 80, @intCast(z) }, .rebar);
    // The first root's window ends at x=108. It can use the tall column, but
    // cannot see the lower foundation and platform corners at x=109.
    try fixture.raw(.{ 109, 80, 64 }, .rebar);
    const second = first + Cell{ 1, 0, 2 };
    try fixture.raw(second - Cell{ 0, 0, 1 }, .rebar);
    try fixture.raw(second, .rebar);
    var validator: Validator = .{
        .allocator = std.testing.allocator,
        .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read },
        .edit = .{ .cell = edit, .material = .none },
    };
    defer validator.deinit();
    try std.testing.expect(validator.checkExisting(first) == null);
    try std.testing.expectEqual(19, validator.cache.get(first).?.state.mineral);
    try std.testing.expect(!validator.cache.get(first).?.evidence.complete);
    // Reusing the higher, incomplete result would reject this tower at height 21.
    // The shifted root admits the complete platform and proves height 10 instead.
    try std.testing.expect(validator.checkExisting(second) == null);
    try std.testing.expectEqual(10, validator.cache.get(second).?.state.mineral);
    try std.testing.expectEqual(0, fixture.outside_reads);
}

test "cached read bounds fit whole periodic intervals rather than just their wrapped endpoints" {
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const reader: Reader = .{ .layout = &layout, .context = undefined, .block_at = Fixture.read };
    const crossing: ReadBounds = .{ .low = .{ -28, 0, 0 }, .high = .{ 0, 0, 0 } };
    // Both endpoints fit, but an intermediate read at x=-4 is 32 cells away.
    try std.testing.expect(distance(&layout, crossing.low, .{ 28, 0, 0 }) <= 28);
    try std.testing.expect(distance(&layout, crossing.high, .{ 28, 0, 0 }) <= 28);
    try std.testing.expect(!crossing.fits(reader, .{ 28, 0, 0 }));
    const left: ReadBounds = .{ .low = .{ -31, -1, -1 }, .high = .{ -29, 1, 1 } };
    const right: ReadBounds = .{ .low = .{ 29, -1, -1 }, .high = .{ 31, 1, 1 } };
    try std.testing.expect(left.fits(reader, .{ 28, 0, 0 }));
    try std.testing.expect(right.fits(reader, .{ -28, 0, 0 }));
    try std.testing.expect(!left.fits(reader, .{ 28, 30, 0 }));
    try std.testing.expect(!right.fits(reader, .{ -28, 0, 30 }));
}

test "sand retains a wrapped nine-cell footprint and rejects nonstructural supports" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 0, 12, 4 };
    const corner: Cell = .{ fixture.layout.size_in_blocks[0] - 1, 11, 3 };
    for ([_]BlockType{ .none, .water, .snow, .leaves, .living_trunk }) |unsupported| {
        try fixture.raw(corner, unsupported);
        const rejected = fixture.check(cell, .sand).?;
        try std.testing.expectEqual(Reason.sand_footprint, rejected.reason);
        try std.testing.expectEqual(@as(u32, 8), rejected.actual);
    }
    try fixture.raw(corner, .sand);
    try fixture.put(cell, .sand);
    const dependent = fixture.check(corner, .none).?;
    try std.testing.expectEqual(Reason.would_remove_support, dependent.reason);
    try std.testing.expectEqual(Reason.sand_footprint, dependent.cause.?);
    fixture.missing = corner;
    try std.testing.expectEqual(Reason.missing_data, fixture.check(cell, .sand).?.reason);
}

test "road geometry does not change structural support or material families" {
    const Geometry = struct {
        fn read(_: *anyopaque, _: [3]u32) ?engine.voxel_chunk.custom_block.Shape {
            @panic("structural validation must not query road geometry");
        }
    };
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 12, 12, 12 };
    for ([_]BlockType{ .country_road_solid, .country_road_adaptive, .custom }) |support| {
        for (0..3) |y| for (0..3) |x| {
            try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -1 }, support);
        };
        for ([_]BlockType{ .country_road_solid, .country_road_adaptive, .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete, .dirt, .sand }) |material| {
            var validator: Validator = .{
                .allocator = std.testing.allocator,
                .reader = .{ .layout = &fixture.layout, .context = &fixture, .block_at = Fixture.read, .custom_shape_at = Geometry.read },
                .edit = .{ .cell = cell, .material = material },
            };
            defer validator.deinit();
            try std.testing.expectEqual(material.isRoad(), validator.checkPlacement(cell, material) == null);
        }
    }
}

test "sand, leaves, and living wood cannot directly support construction or either road" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 12, 12, 5 };
    for ([_]BlockType{ .sand, .leaves, .living_trunk }) |support| {
        try fixture.raw(cell - Cell{ 0, 0, 1 }, support);
        for ([_]BlockType{ .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .pallet, .toolbox }) |material| {
            try std.testing.expect(fixture.check(cell, material) != null);
        }
    }
}

test "a complete soil platform over remaining sand restarts construction support" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 12, 12, 8 };
    for (1..4) |depth| for (0..3) |y| for (0..3) |x| {
        try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, .dirt);
    };
    for (0..3) |y| for (0..3) |x| {
        try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -4 }, .sand);
    };
    try std.testing.expect(fixture.check(cell, .planks) == null);
    try std.testing.expect(fixture.check(cell, .reinforced_concrete) == null);
}

test "one deeprock top supports construction without platform or below-floor reads" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 12, 12, 1 };
    try fixture.raw(cell - Cell{ 0, 0, 1 }, .deeprock);
    // Any box probe would encounter this unknown neighboring floor cell.
    fixture.missing = .{ 11, 11, 0 };
    for ([_]BlockType{ .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive }) |material| {
        try std.testing.expect(fixture.check(cell, material) == null);
    }
    try std.testing.expectEqual(Reason.missing_data, fixture.check(cell, .dirt).?.reason);
    try std.testing.expectEqual(Reason.missing_data, fixture.check(cell, .sand).?.reason);
}

test "mining policies explicitly preserve usable results and distinguish no-item removal" {
    for (std.enums.values(BlockType)) |material| {
        switch (material.miningPolicy()) {
            .yields => |item| try std.testing.expect(item.canCarryInInventory()),
            .remove_without_item => try std.testing.expectEqual(BlockType.leaves, material),
            .forbidden => {},
        }
    }
    for ([_]BlockType{ .deeprock, .none }) |material|
        try std.testing.expect(material.miningPolicy() == .forbidden);
    for ([_]BlockType{ .metal_ore, .limestone, .clay, .coal }) |material| {
        try std.testing.expectEqual(material, material.minedType().?);
        try std.testing.expect(material.canCarryInInventory());
        try std.testing.expect(material.canStoreInWarehouse());
    }
    try std.testing.expectEqual(BlockType.dirt, BlockType.grass.minedType().?);
    try std.testing.expect(BlockType.packed_dirt.miningPolicy() == .forbidden);
    try std.testing.expectEqual(BlockType.crushed_stone, BlockType.stone.minedType().?);
    try std.testing.expectEqual(BlockType.sand, BlockType.sand.minedType().?);
    try std.testing.expectEqual(BlockType.tree_trunk, BlockType.tree_trunk.minedType().?);
    try std.testing.expectEqual(BlockType.country_road_adaptive, BlockType.custom.minedType().?);
    try std.testing.expect(BlockType.leaves.miningPolicy() == .remove_without_item);
    try std.testing.expectEqual(@as(?BlockType, null), BlockType.leaves.minedType());
}

test "clay uses soil platforms while other geological hosts support directly" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const cell: Cell = .{ 12, 12, 5 };
    try fixture.raw(cell - Cell{ 0, 0, 1 }, .clay);
    try std.testing.expectEqual(Reason.earth_requires_stable_platform, fixture.check(cell, .planks).?.reason);
    for (1..4) |depth| for (0..3) |y| for (0..3) |x| {
        try fixture.raw(cell + Cell{ @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1, -@as(i64, @intCast(depth)) }, .clay);
    };
    try std.testing.expect(fixture.check(cell, .planks) == null);
    try std.testing.expect(fixture.check(cell, .reinforced_concrete) == null);
    try std.testing.expect(fixture.check(cell, .dirt) == null);
    try std.testing.expect(!BlockType.clay.isEarth());
    fixture.missing = .{ 11, 11, 4 };
    for ([_]BlockType{ .metal_ore, .limestone, .coal }) |resource| {
        try fixture.raw(cell - Cell{ 0, 0, 1 }, resource);
        try std.testing.expect(fixture.check(cell, .planks) == null);
        try std.testing.expect(fixture.check(cell, .reinforced_concrete) == null);
    }
}

test "32-layer natural stone shaft preserves the rim and floor" {
    var fixture: Fixture = .{};
    defer fixture.deinit();

    const floor_z = 20;
    const depth = 32;
    const surface_z = floor_z + depth;
    const pallet_floor: Cell = .{ 9, 12, surface_z };
    for (floor_z..surface_z + 1) |z| for (9..16) |y| for (9..16) |x| {
        try fixture.raw(.{ @intCast(x), @intCast(y), @intCast(z) }, .stone);
    };
    try fixture.put(pallet_floor + Cell{ 0, 0, 1 }, .pallet);

    for (0..depth) |layer| for (10..15) |y| for (10..15) |x| {
        const cell: Cell = .{ @intCast(x), @intCast(y), @intCast(surface_z - layer) };
        try std.testing.expectEqual(BlockType.crushed_stone, fixture.blocks.get(cell).?.minedType().?);
        try std.testing.expect(fixture.check(cell, .none) == null);
        try fixture.raw(cell, .none);
    };

    for (floor_z..surface_z + 1) |z| for (9..16) |y| for (9..16) |x| {
        const cell: Cell = .{ @intCast(x), @intCast(y), @intCast(z) };
        const wall_or_floor = x == 9 or x == 15 or y == 9 or y == 15 or z == floor_z;
        const expected: BlockType = if (wall_or_floor) .stone else .none;
        try std.testing.expectEqual(expected, fixture.blocks.get(cell).?);
    };
    try std.testing.expectEqual(Reason.would_remove_support, fixture.check(pallet_floor, .none).?.reason);
}
