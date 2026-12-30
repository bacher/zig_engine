//! Shared admission policy for one executor turn. Individual schedulers still
//! discover opportunities and recheck the requirements for committing work.
const std = @import("std");
const save_lifecycle = @import("persistence/save_lifecycle.zig");

pub const Class = enum {
    quarry,
    construction,
    warehouse_haul,
    workbench_batch,
    workbench_freight,
    food_freight,
    direct_workbench,
    log_pile,
    tree_cut,
};

pub const Readiness = std.EnumArray(Class, bool);
pub const food_wake_budget = 128;

pub const Budget = struct {
    examinations: usize = 256,
    starts: usize = 16,
};

pub const Turn = struct {
    const Share = struct { class: Class, budget: Budget };

    readiness: Readiness,
    width: usize,
    first: usize,
    offset: usize = 0,
    ready_left: usize,
    budget_left: Budget = .{},

    pub inline fn begin(readiness: Readiness, cursor: *u8) Turn {
        // Keep quarry, construction and warehouse haul in the rotation even
        // when idle. Later classes extend the rotation through the last ready
        // class. Advance the first position even on an empty turn.
        const last_ready = std.mem.lastIndexOfScalar(bool, &readiness.values, true) orelse 0;
        const width = @max(@backingInt(Class.warehouse_haul) + 1, last_ready + 1);
        var ready_left: usize = 0;
        for (readiness.values[0..width]) |ready| ready_left += @intFromBool(ready);
        const first = cursor.* % width;
        cursor.* = @intCast((first + 1) % width);
        return .{ .readiness = readiness, .width = width, .first = first, .ready_left = ready_left };
    }

    pub inline fn next(self: *Turn) ?Share {
        while (self.offset < self.width) {
            const index = (self.first + self.offset) % self.width;
            self.offset += 1;
            if (!self.readiness.values[index]) continue;

            // Divide the unassigned budget among the remaining ready classes.
            // A class's unused share is spent for the purposes of this turn.
            const budget: Budget = .{
                .examinations = self.budget_left.examinations / self.ready_left,
                .starts = self.budget_left.starts / self.ready_left,
            };
            self.budget_left.examinations -= budget.examinations;
            self.budget_left.starts -= budget.starts;
            self.ready_left -= 1;
            return .{ .class = Readiness.Indexer.keyForIndex(index), .budget = budget };
        }
        return null;
    }
};

/// Borrow the live pause, shutdown and final-save checks. The executor adds
/// authority and capture checks where required by each kind of work.
pub const Gate = struct {
    starts_paused: *const std.atomic.Value(bool),
    shutting_down: *const std.atomic.Value(bool),
    saves: *const save_lifecycle.Lifecycle,

    pub inline fn allows(self: Gate) bool {
        return !self.starts_paused.load(.acquire) and self.allowsUnpaused();
    }

    /// The caller already holds the clock mutex and reads the driver directly.
    pub inline fn allowsWithClockLocked(self: Gate, clock_paused: bool) bool {
        return !clock_paused and self.allowsUnpaused();
    }

    inline fn allowsUnpaused(self: Gate) bool {
        return !self.shutting_down.load(.acquire) and !self.saves.finalPolicy();
    }
};

test "automatic work rotates legacy positions after empty turns and trims and expands the rotation" {
    var cursor: u8 = @backingInt(Class.tree_cut);
    var ready: Readiness = .initFill(false);
    var turn = Turn.begin(ready, &cursor);
    try std.testing.expectEqual(0, cursor);
    try std.testing.expectEqual(null, turn.next());

    ready.set(.warehouse_haul, true);
    ready.set(.tree_cut, true);
    turn = Turn.begin(ready, &cursor);
    try std.testing.expectEqual(.warehouse_haul, turn.next().?.class);
    try std.testing.expectEqual(.tree_cut, turn.next().?.class);
    try std.testing.expectEqual(null, turn.next());
    try std.testing.expectEqual(1, cursor);

    ready.set(.tree_cut, false);
    turn = Turn.begin(ready, &cursor);
    try std.testing.expectEqual(.warehouse_haul, turn.next().?.class);
    try std.testing.expectEqual(2, cursor);
    turn = Turn.begin(ready, &cursor);
    try std.testing.expectEqual(.warehouse_haul, turn.next().?.class);
    try std.testing.expectEqual(0, cursor);
}

test "automatic work divides the whole turn in rotating order despite idle gaps" {
    var cursor: u8 = @backingInt(Class.warehouse_haul);
    const ready: Readiness = .initDefault(false, .{ .quarry = true, .warehouse_haul = true, .log_pile = true });
    var turn = Turn.begin(ready, &cursor);
    try std.testing.expectEqual(testShare(.warehouse_haul, 85, 5), turn.next().?);
    try std.testing.expectEqual(testShare(.log_pile, 85, 5), turn.next().?);
    try std.testing.expectEqual(testShare(.quarry, 86, 6), turn.next().?);
    try std.testing.expectEqual(null, turn.next());

    turn = Turn.begin(ready, &cursor);
    try std.testing.expectEqual(testShare(.log_pile, 85, 5), turn.next().?);
    try std.testing.expectEqual(testShare(.quarry, 85, 5), turn.next().?);
    try std.testing.expectEqual(testShare(.warehouse_haul, 86, 6), turn.next().?);
    try std.testing.expectEqual(null, turn.next());
}

fn testShare(class: Class, examinations: usize, starts: usize) Turn.Share {
    return .{ .class = class, .budget = .{ .examinations = examinations, .starts = starts } };
}

test "automatic work uses the live pause and shutdown facts at each check" {
    var paused = std.atomic.Value(bool).init(false);
    var stopping = std.atomic.Value(bool).init(false);
    var saves: save_lifecycle.Lifecycle = .{};
    const gate: Gate = .{ .starts_paused = &paused, .shutting_down = &stopping, .saves = &saves };
    try std.testing.expect(gate.allows());
    try std.testing.expect(!gate.allowsWithClockLocked(true));
    paused.store(true, .release);
    try std.testing.expect(!gate.allows());
    paused.store(false, .release);
    stopping.store(true, .release);
    try std.testing.expect(!gate.allowsWithClockLocked(false));
    stopping.store(false, .release);
    saves.active = .{ .intent = .{ .id = 1, .final = true }, .epoch = 1, .stage = .capturing, .started_ns = 0, .final_policy = true };
    try std.testing.expect(!gate.allows());
    try std.testing.expect(!gate.allowsWithClockLocked(false));
}
