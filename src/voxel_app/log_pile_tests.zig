const std = @import("std");
const piles = @import("log_pile.zig");
const shapes = @import("tree_shapes.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Cell = piles.Cell;
const size: Cell = .{ 128, 128, 128 };
const root: Cell = .{ 32, 32, 31 };
const west: Cell = .{ 31, 32, 31 };
const east: Cell = .{ 33, 32, 31 };
const south: Cell = .{ 32, 31, 31 };
const north: Cell = .{ 32, 33, 31 };

const Fixture = struct {
    const Fact = struct { cell: Cell, space: piles.Space = .blocked, kind: piles.Check = .cargo };

    facts: []const Fact = &.{},
    existing: ?piles.Record = null,
    world_size: Cell = size,
    fail_at: ?Cell = null,
    cargo_reads: usize = 0,
    floor_reads: usize = 0,

    fn read(context: *anyopaque, cell: Cell, kind: piles.Check) !piles.Space {
        const self: *Fixture = @ptrCast(@alignCast(context));
        for (cell, self.world_size) |coordinate, limit| try expect(coordinate < limit);
        switch (kind) {
            .cargo => self.cargo_reads += 1,
            .floor => self.floor_reads += 1,
        }
        if (self.fail_at) |location| if (std.meta.eql(location, cell)) return error.OutOfMemory;
        for (self.facts) |fact| {
            if (fact.kind == kind and std.meta.eql(fact.cell, cell)) return fact.space;
        }
        if (self.existing) |pile| {
            if (pile.occupies(self.world_size, cell)) return .blocked;
        }
        return .available;
    }

    fn plan(self: *Fixture, cell: Cell, id: shapes.ShapeId, turn: u2, lifetime: u64) !piles.Record {
        return piles.planPlacement(
            self.world_size,
            .{ .root = cell, .variant = .{ .shape_id = id, .quarter_turns = turn } },
            lifetime,
            .{ .context = self, .check = read },
        );
    }
};

fn above(cell: Cell, level: u32) Cell {
    return .{ cell[0], cell[1], cell[2] + level };
}

fn floor(cell: Cell) Cell {
    return .{ cell[0], cell[1], cell[2] - 1 };
}

test "log pile uses every catalog trunk and queries only the chosen height" {
    const forms = [_]shapes.ShapeId{ .young, .compact, .fork, .broad, .spreading, .tall };
    for (forms, [_]u8{ 2, 7, 8, 9, 10, 10 }) |id, logs| {
        for (0..4) |turn| {
            var fixture: Fixture = .{};
            const pile = try fixture.plan(root, id, @intCast(turn), 1);
            const root_height = logs / 2 + logs % 2;
            const young = id == .young;
            try pile.validate(size, 0);
            try expectEqual(logs, pile.stock);
            try expectEqual(if (young) logs else root_height, pile.root_height);
            try expectEqual(if (young) null else piles.Direction.west, pile.neighbor);
            try expectEqual(logs, fixture.cargo_reads);
            try expectEqual(@as(usize, if (young) 1 else 2), fixture.floor_reads);
            for (0..pile.stock) |index| {
                const cell = pile.slotAt(size, @intCast(index)).?;
                const expected = if (index < pile.root_height) above(root, @intCast(index)) else above(west, @intCast(index - pile.root_height));
                try expectEqual(expected, cell);
                try expect(pile.occupies(size, cell));
            }
            try expectEqual(null, pile.slotAt(size, pile.stock));
            try expect(!pile.occupies(size, above(root, pile.root_height)));
            try expect(!pile.occupies(size, east));
            try expect(pile.protectsSupport(size, floor(root)));
            try expectEqual(!young, pile.protectsSupport(size, floor(west)));
            try expect(!pile.protectsSupport(size, floor(east)));
        }
    }
    var fixture: Fixture = .{};
    try expectError(error.InvalidYield, fixture.plan(root, .sapling, 0, 1));
    try expectEqual(@as(usize, 0), fixture.cargo_reads);
}

test "log pile tests every direction at the balanced split before increasing the root" {
    const directions = [_]piles.Direction{ .west, .east, .south, .north };
    const cells = [_]Cell{ west, east, south, north };
    for (directions, cells, 0..) |direction, cell, clear| {
        var facts: [4]Fixture.Fact = undefined;
        for (&facts, cells, 0..) |*fact, neighbor, index| {
            fact.* = .{ .cell = above(neighbor, if (index == clear) 5 else 4) };
        }
        var fixture: Fixture = .{ .facts = &facts };
        const pile = try fixture.plan(root, .tall, 0, 1);
        try expectEqual(direction, pile.neighbor.?);
        try expectEqual(piles.Column{ .base = root, .height = 5 }, pile.occupiedColumn(size, .root).?);
        try expectEqual(piles.Column{ .base = cell, .height = 5 }, pile.occupiedColumn(size, .neighbor).?);
    }

    var fixture: Fixture = .{ .facts = &.{
        .{ .cell = above(west, 4) }, .{ .cell = east }, .{ .cell = south }, .{ .cell = north },
    } };
    const pile = try fixture.plan(root, .spreading, 2, 1);
    try expectEqual(@as(u8, 10), pile.stock);
    try expectEqual(piles.Column{ .base = root, .height = 6 }, pile.occupiedColumn(size, .root).?);
    try expectEqual(piles.Column{ .base = west, .height = 4 }, pile.occupiedColumn(size, .neighbor).?);
}

test "log pile keeps six at the root when quarry floor or clearance blocks all neighbors" {
    var fixture: Fixture = .{
        .facts = &.{
            .{ .cell = floor(west), .kind = .floor }, // Solid terrain claimed by a quarry.
            .{ .cell = floor(east), .kind = .floor }, // No level support here.
            .{ .cell = above(south, 3) },
            .{ .cell = north },
        },
    };
    const pile = try fixture.plan(root, .tall, 0, 1);
    try pile.validate(size, 0);
    try expectEqual(@as(u8, 6), pile.stock);
    try expectEqual(null, pile.neighbor);
    try expect(!pile.protectsSupport(size, floor(west)));
    try expect(!pile.occupies(size, west));
}

test "log pile defers unknown cells and propagates read failures before committing loss" {
    var fixture: Fixture = .{ .facts = &.{
        .{ .cell = floor(west), .space = .unknown, .kind = .floor },
        .{ .cell = east },
        .{ .cell = south },
        .{ .cell = north },
    } };
    try expectError(error.MissingData, fixture.plan(root, .tall, 0, 1));
    fixture.facts = &.{.{ .cell = above(west, 4), .space = .unknown }};
    try expectError(error.MissingData, fixture.plan(root, .tall, 0, 1));
    fixture.facts = &.{ .{ .cell = west, .space = .unknown }, .{ .cell = above(west, 2) } };
    try expectEqual(piles.Direction.east, (try fixture.plan(root, .tall, 0, 1)).neighbor.?);
    fixture.facts = &.{.{ .cell = root, .space = .unknown }};
    try expectError(error.MissingData, fixture.plan(root, .young, 0, 1));
    fixture.facts = &.{.{ .cell = floor(root), .kind = .floor }};
    try expectError(error.BlockedRoot, fixture.plan(root, .tall, 0, 1));
    fixture.facts = &.{};
    fixture.fail_at = west;
    try expectError(error.OutOfMemory, fixture.plan(root, .tall, 0, 1));
}

test "log pile wraps X and skips finite edges independently of warehouse envelopes" {
    var fixture: Fixture = .{};
    const seam: Cell = .{ 0, 0, 123 };
    const pile = try fixture.plan(seam, .tall, 0, 1);
    try pile.validate(size, 0);
    try expectEqual(piles.Direction.west, pile.neighbor.?);
    try expectEqual(@as(Cell, .{ 127, 0, 127 }), pile.slotAt(size, 9).?);
    try expect(pile.occupies(size, .{ 127, 0, 127 }));
    try expect(!pile.occupies(size, .{ 128, 0, 127 }));
    fixture.facts = &.{ .{ .cell = .{ 127, 0, 123 } }, .{ .cell = .{ 1, 0, 123 } } };
    try expectEqual(piles.Direction.north, (try fixture.plan(seam, .tall, 0, 1)).neighbor.?);
    fixture.facts = &.{ .{ .cell = .{ 126, 127, 123 } }, .{ .cell = .{ 0, 127, 123 } } };
    try expectEqual(piles.Direction.south, (try fixture.plan(.{ 127, 127, 123 }, .tall, 0, 1)).neighbor.?);
    fixture.facts = &.{ .{ .cell = .{ 126, 127, 122 } }, .{ .cell = .{ 0, 127, 122 } }, .{ .cell = .{ 127, 126, 122 } } };
    try expectEqual(null, (try fixture.plan(.{ 127, 127, 122 }, .tall, 0, 1)).neighbor);
}

test "log pile respects claims from the first cut when planning the second" {
    const second_root: Cell = .{ 34, 32, 31 };
    var fixture: Fixture = .{ .facts = &.{
        .{ .cell = west },            .{ .cell = south },           .{ .cell = north },
        .{ .cell = .{ 35, 32, 31 } }, .{ .cell = .{ 34, 31, 31 } }, .{ .cell = .{ 34, 33, 31 } },
    } };
    try expectEqual(piles.Direction.west, (try fixture.plan(second_root, .tall, 0, 2)).neighbor.?);
    const first = try fixture.plan(root, .tall, 0, 1);
    try expectEqual(piles.Direction.east, first.neighbor.?);
    fixture.existing = first;
    const second = try fixture.plan(second_root, .tall, 0, 2);
    try expectEqual(@as(u8, 6), second.stock);
    try expectEqual(null, second.neighbor);
    try expect(first.occupies(size, east));
    try expect(!second.occupies(size, east));
}

test "log pile takes release exact slots and floor and retire the last log once" {
    var fixture: Fixture = .{};
    var pile = try fixture.plan(root, .tall, 0, 1);
    const identity = pile.identity;
    for (0..10) |index| {
        const base = if (index < 5) west else root;
        const level: u32 = @intCast(4 - index % 5);
        const taken = try pile.take(size, identity, .manual);
        try expectEqual(above(base, level), taken.vacated_slot);
        try expectEqual(if (level == 0) floor(base) else null, taken.released_support);
        try expectEqual(index == 9, taken.retired);
        try expect(!pile.occupies(size, taken.vacated_slot));
        try expectEqual(index < 4, pile.protectsSupport(size, floor(west)));
        try expectEqual(index < 9, pile.protectsSupport(size, floor(root)));
        if (index == 4) {
            try pile.validate(size, 0);
            try expectEqual(piles.Direction.west, pile.neighbor.?);
            try expectEqual(null, pile.occupiedColumn(size, .neighbor));
            try expectEqual(piles.Column{ .base = root, .height = 5 }, pile.occupiedColumn(size, .root).?);
            fixture.existing = pile;
            const reuse = try fixture.plan(west, .young, 0, 3);
            try expect(reuse.protectsSupport(size, floor(west)));
            fixture.existing = null;
        }
    }
    try expectError(error.EmptyPile, pile.take(size, identity, .{ .automatic = 0 }));
    try expect(!pile.canDispatch(0));
    pile = try fixture.plan(root, .young, 0, 2);
    try expectError(error.StalePile, pile.take(size, identity, .manual));
    try expectError(error.StalePile, pile.take(size, .{ .root = west, .lifetime = 2 }, .manual));
    try expectEqual(@as(u8, 2), pile.stock);

    _ = try pile.take(size, pile.identity, .manual);
    try expect((try pile.take(size, pile.identity, .{ .automatic = 0 })).retired);
    try expectError(error.EmptyPile, pile.take(size, pile.identity, .manual));
}

test "log pile shares a durable automatic deadline and manual takes leave it intact" {
    var fixture: Fixture = .{};
    var pile = try fixture.plan(root, .tall, 0, 1);
    var independent = try fixture.plan(east, .young, 0, 2);
    try expect(pile.canDispatch(1000));
    try expectEqual(above(west, 4), (try pile.take(size, pile.identity, .{ .automatic = 1000 })).vacated_slot);
    try expectEqual(@as(u64, 2000), pile.next_dispatch_ms);

    // Reopen at world time 1300 ms with 700 ms of cooldown left.
    var restored = pile;
    try restored.validate(size, 1300);
    try expectError(error.DispatchCooldown, restored.take(size, restored.identity, .{ .automatic = 1500 }));
    try expect(independent.canDispatch(1500));
    _ = try independent.take(size, independent.identity, .{ .automatic = 1500 });
    try expectEqual(@as(u8, 9), restored.stock);
    try expectEqual(above(west, 3), (try restored.take(size, restored.identity, .manual)).vacated_slot);
    try expectEqual(@as(u64, 2000), restored.next_dispatch_ms);
    try expect(!restored.canDispatch(1999));
    try expect(restored.canDispatch(2000));
    _ = try restored.take(size, restored.identity, .{ .automatic = 2000 });
    try expectEqual(@as(u64, 3000), restored.next_dispatch_ms);
    _ = try restored.take(size, restored.identity, .{ .automatic = 10_000 });
    try expectError(error.DispatchCooldown, restored.take(size, restored.identity, .{ .automatic = 10_000 }));

    const before_overflow = restored;
    try expectError(error.Overflow, restored.take(size, restored.identity, .{ .automatic = std.math.maxInt(u64) }));
    try expectEqual(before_overflow, restored);
}

test "log pile validates restored layout identity stock and time" {
    var fixture: Fixture = .{};
    const pile = try fixture.plan(root, .tall, 0, 1);
    var malformed = pile;
    malformed.identity.lifetime = 0;
    try expectError(error.InvalidPileLifetime, malformed.validate(size, 0));
    malformed = pile;
    malformed.identity.root[0] = size[0];
    try expectError(error.OutOfBounds, malformed.validate(size, 0));
    malformed.identity.root = .{ 0, 0, 1 };
    malformed.neighbor = .south;
    try expectError(error.OutOfBounds, malformed.validate(size, 0));
    malformed = pile;
    malformed.neighbor = null;
    try expectError(error.InvalidPileLayout, malformed.validate(size, 0));
    malformed = pile;
    malformed.root_height = 3;
    try expectError(error.InvalidPileLayout, malformed.validate(size, 0));
    malformed = pile;
    malformed.stock = 11;
    try expectError(error.InvalidPileStock, malformed.validate(size, 0));
    malformed.stock = 0;
    try expectError(error.InvalidPileStock, malformed.validate(size, 0));
    malformed.stock = 8;
    malformed.next_dispatch_ms = 999;
    try expectError(error.InvalidDispatchDeadline, malformed.validate(size, 0));
    malformed.next_dispatch_ms = 5001;
    try expectError(error.InvalidDispatchDeadline, malformed.validate(size, 4000));
    malformed.next_dispatch_ms = 5000;
    try malformed.validate(size, 4000);
    try malformed.validate(size, 8000);
}
