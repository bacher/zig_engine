//! Durable cutting snapshots, including accepted work and monotonic order IDs.
const std = @import("std");
const format = @import("format.zig");
const orders = @import("../tree_cut_orders.zig");
const ownership = @import("../tree_ownership.zig");
const Budgets = @import("../extraction_zone.zig").Budgets;
const Time = format.WorldTime;

pub const kind = 3;
pub const version = 1;
pub const header_size = 8 + 4 + 4;
pub const order_size = 8 + 3 * 4 + 3 * 4 + 2 * 4 + 1 + 2;
pub const target_size = 8 + 3 * 4 + 1 + 2 * (8 + 4);
const identity_size = 8 + 3 * 4;

pub const Snapshot = struct {
    next_id: orders.Id = 1,
    order_count: u32 = 0,
    target_count: u32 = 0,
    records: []const u8 = &.{},
};

pub fn snapshot(bytes: []const u8) format.Error!Snapshot {
    var reader: format.Reader = .{ .bytes = bytes };
    const next_id = try reader.int(u64);
    const order_count = try reader.int(u32);
    const target_count = try reader.int(u32);
    const records = bytes[reader.pos..];
    if (next_id <= order_count or next_id > orders.max_next_id or order_count > target_count or
        target_count > @as(u64, order_count) * orders.max_targets or
        records.len != @as(u64, order_count) * order_size + @as(u64, target_count) * target_size) return error.InvalidFormat;
    return .{ .next_id = next_id, .order_count = order_count, .target_count = target_count, .records = records };
}

pub fn size(order_count: usize, target_count: usize) usize {
    return header_size + order_count * order_size + target_count * target_size;
}

pub fn validationScratch(target_count: usize) usize {
    return if (target_count > 1) target_count * @sizeOf(ownership.Instance) else 0;
}

fn writeTime(out: []u8, pos: *usize, time: Time) void {
    format.put(u64, out, pos, time.milliseconds);
    format.put(u32, out, pos, time.sub_ms_ns);
}

fn readTime(reader: *format.Reader) !Time {
    return .{ .milliseconds = try reader.int(u64), .sub_ms_ns = try reader.int(u32) };
}

const Tag = enum(u8) { pending, paid, resolved };

pub fn write(allocator: std.mem.Allocator, out: []u8, pos: *usize, state: *const orders.State) !void {
    format.put(u64, out, pos, state.next_id);
    format.put(u32, out, pos, state.orders.count());
    format.put(u32, out, pos, @intCast(state.snapshot_targets));
    const ordered = try allocator.alloc(orders.Id, state.orders.count());
    defer allocator.free(ordered);
    var keys = state.orders.keyIterator();
    for (ordered) |*id| id.* = keys.next().?.*;
    std.mem.sortUnstable(orders.Id, ordered, {}, std.sort.asc(orders.Id));
    for (ordered) |id| {
        const order = state.get(id).?;
        format.put(u64, out, pos, id);
        for (order.selection.bounds.min) |coordinate| format.put(u32, out, pos, coordinate);
        for (order.selection.bounds.size) |dimension| format.put(u32, out, pos, dimension);
        for (order.selection.first) |coordinate| format.put(u32, out, pos, coordinate);
        format.put(u8, out, pos, @backingInt(order.mode));
        format.put(u16, out, pos, @intCast(order.targets.len));
        for (order.targets) |target| {
            format.put(u64, out, pos, target.instance.lifetime);
            for (target.instance.root) |coordinate| format.put(u32, out, pos, coordinate);
            switch (target.status) {
                .pending, .resolved => {
                    format.put(u8, out, pos, @backingInt(if (target.status == .pending) Tag.pending else Tag.resolved));
                    writeTime(out, pos, .{});
                    writeTime(out, pos, .{});
                },
                .paid => |paid| {
                    format.put(u8, out, pos, @backingInt(Tag.paid));
                    writeTime(out, pos, paid.start);
                    writeTime(out, pos, paid.deadline);
                },
            }
        }
    }
}

const Row = struct {
    id: orders.Id,
    selection: orders.Selection,
    mode: orders.Mode,
    targets: []const u8,
};

const Rows = struct {
    reader: format.Reader,
    previous: orders.Id = 0,
    next_id: orders.Id,
    remaining_orders: u32,
    remaining_targets: u32,

    fn init(saved: Snapshot) Rows {
        return .{
            .reader = .{ .bytes = saved.records },
            .next_id = saved.next_id,
            .remaining_orders = saved.order_count,
            .remaining_targets = saved.target_count,
        };
    }

    fn next(self: *Rows) !?Row {
        if (self.remaining_orders == 0) {
            if (self.remaining_targets != 0) return error.InvalidCutOrder;
            try self.reader.done();
            return null;
        }
        const r = &self.reader;
        const id = try r.int(u64);
        if (id <= self.previous or id >= self.next_id) return error.InvalidCutOrder;
        self.previous = id;
        const selection: orders.Selection = .{
            .bounds = .{
                .min = .{ try r.int(u32), try r.int(u32), try r.int(u32) },
                .size = .{ try r.int(u32), try r.int(u32), try r.int(u32) },
            },
            .first = .{ try r.int(u32), try r.int(u32) },
        };
        const mode = std.enums.fromInt(orders.Mode, try r.int(u8)) orelse return error.InvalidCutOrder;
        const count = try r.int(u16);
        if (count == 0 or count > orders.max_targets or count > self.remaining_targets) return error.InvalidCutOrder;
        self.remaining_orders -= 1;
        self.remaining_targets -= count;
        return .{ .id = id, .selection = selection, .mode = mode, .targets = try r.take(@as(usize, count) * target_size) };
    }
};

const Targets = struct {
    row: Row,
    reader: format.Reader,
    width: u32,
    previous: ?ownership.Instance = null,
    pending: usize = 0,
    active: usize = 0,
    limit: u64,

    fn init(row: Row, world_size: orders.Cell, budgets: Budgets) !Targets {
        try row.selection.validate(world_size, budgets);
        return .{ .row = row, .reader = .{ .bytes = row.targets }, .width = world_size[0], .limit = row.selection.workerLimit() };
    }

    fn next(self: *Targets, now: Time, next_tree_id: u64) !?orders.Target {
        const r = &self.reader;
        if (r.pos == r.bytes.len) {
            if ((self.pending == 0 and self.active == 0) or self.active > self.limit) return error.InvalidCutOrder;
            return null;
        }
        const lifetime = try r.int(u64);
        const root: orders.Cell = .{ try r.int(u32), try r.int(u32), try r.int(u32) };
        const instance: ownership.Instance = .{ .root = root, .lifetime = lifetime };
        if (lifetime >= next_tree_id or root[2] == 0 or !self.row.selection.bounds.contains(self.width, root)) return error.InvalidCutTarget;
        if (self.previous) |previous| {
            if (std.mem.eql(u32, &root, &previous.root)) return error.DuplicateCutTarget;
            if (!self.row.selection.before(self.width, previous, instance)) return error.InvalidCutTargetOrder;
        }
        self.previous = instance;
        const tag = std.enums.fromInt(Tag, try r.int(u8)) orelse return error.InvalidCutTarget;
        const timing: orders.Timing = .{ .start = try readTime(r), .deadline = try readTime(r) };
        if (tag != .paid and !std.meta.eql(timing, orders.Timing{ .start = .{}, .deadline = .{} })) return error.InvalidCutTime;
        switch (tag) {
            .pending => {
                if (self.row.mode == .canceled) return error.InvalidCutOrder;
                self.pending += 1;
                return .{ .instance = instance };
            },
            .paid => {
                try timing.validate(now);
                self.active += 1;
                return .{ .instance = instance, .status = .{ .paid = timing } };
            },
            .resolved => return .{ .instance = instance, .status = .resolved },
        }
    }
};

/// Clock-only commits retain already validated claims byte for byte.
pub fn validateRows(saved: Snapshot, world_size: orders.Cell, budgets: Budgets, now: Time, next_tree_id: u64) !void {
    var rows = Rows.init(saved);
    while (try rows.next()) |row| {
        var targets = try Targets.init(row, world_size, budgets);
        while (try targets.next(now, next_tree_id) != null) {}
    }
}

pub fn validate(allocator: std.mem.Allocator, saved: Snapshot, world_size: orders.Cell, budgets: Budgets, now: Time, next_tree_id: u64) !void {
    if (saved.target_count <= 1) return validateRows(saved, world_size, budgets, now, next_tree_id);
    const claimed = try allocator.alloc(ownership.Instance, saved.target_count);
    defer allocator.free(claimed);
    var count: usize = 0;
    var rows = Rows.init(saved);
    while (try rows.next()) |row| {
        var targets = try Targets.init(row, world_size, budgets);
        while (try targets.next(now, next_tree_id)) |target| {
            if (target.status == .resolved) continue;
            claimed[count] = target.instance;
            count += 1;
        }
    }
    if (count <= 1) return;
    const By = struct {
        fn root(_: void, a: ownership.Instance, b: ownership.Instance) bool {
            return std.mem.order(u32, &a.root, &b.root) == .lt;
        }

        fn lifetime(_: void, a: ownership.Instance, b: ownership.Instance) bool {
            return a.lifetime < b.lifetime;
        }
    };
    const active = claimed[0..count];
    std.mem.sortUnstable(ownership.Instance, active, {}, By.root);
    for (active[1..], active[0 .. count - 1]) |target, previous| {
        if (std.mem.eql(u32, &target.root, &previous.root)) return error.DuplicateCutTarget;
    }
    std.mem.sortUnstable(ownership.Instance, active, {}, By.lifetime);
    for (active[1..], active[0 .. count - 1]) |target, previous| {
        if (target.lifetime != 0 and target.lifetime == previous.lifetime) return error.DuplicateCutTarget;
    }
}

pub fn restore(allocator: std.mem.Allocator, saved: Snapshot, world_size: orders.Cell, budgets: Budgets, now: Time, next_tree_id: u64) !orders.State {
    var state = orders.State.init(world_size);
    errdefer state.deinit(allocator);
    var rows = Rows.init(saved);
    while (try rows.next()) |row| {
        var targets = try Targets.init(row, world_size, budgets);
        const owned = try allocator.alloc(orders.Target, row.targets.len / target_size);
        errdefer allocator.free(owned);
        for (owned) |*target| target.* = (try targets.next(now, next_tree_id)).?;
        if (try targets.next(now, next_tree_id) != null) unreachable;
        try state.insert(allocator, .{
            .id = row.id,
            .selection = row.selection,
            .mode = row.mode,
            .targets = owned,
            .limit = targets.limit,
            .pending = targets.pending,
            .active = targets.active,
        });
    }
    state.next_id = saved.next_id;
    return state;
}

fn validatePaidResolution(target: []const u8, now: Time) !Time {
    const deadline_offset = identity_size + 1 + 8 + 4;
    var reader: format.Reader = .{ .bytes = target[deadline_offset..] };
    const deadline = try readTime(&reader);
    if (Time.order(now, deadline) == .lt) return error.InvalidCutOrderTransition;
    return deadline;
}

fn validatePaidStart(target: []const u8, previous_time: Time) !Time {
    const start_offset = identity_size + 1;
    var reader: format.Reader = .{ .bytes = target[start_offset..] };
    const start = try readTime(&reader);
    if (Time.order(start, previous_time) == .lt) return error.InvalidCutOrderTransition;
    return start;
}

fn validateRetirement(row: Row, now: Time) !void {
    var i: usize = 0;
    while (i < row.targets.len) : (i += target_size) {
        const target = row.targets[i..][0..target_size];
        if (target[identity_size] == @backingInt(Tag.paid)) _ = try validatePaidResolution(target, now);
    }
}

const PaidChange = struct {
    time: Time,
    starts: bool,

    fn before(_: void, a: PaidChange, b: PaidChange) bool {
        return switch (Time.order(a.time, b.time)) {
            .lt => true,
            .eq => !a.starts and b.starts,
            .gt => false,
        };
    }
};

fn validateSurvivingOrder(prior: Row, new: Row, previous_time: Time, now: Time) !void {
    if (!std.meta.eql(prior.selection, new.selection) or prior.targets.len != new.targets.len or
        (prior.mode == .canceled and new.mode != .canceled)) return error.InvalidCutOrderTransition;
    if (std.mem.eql(u8, prior.targets, new.targets)) return;

    var buffer: [orders.max_targets]PaidChange = undefined;
    var changes = std.ArrayList(PaidChange).initBuffer(&buffer);
    var active: usize = 0;
    var starts: usize = 0;
    var i: usize = 0;
    while (i < new.targets.len) : (i += target_size) {
        const old_target = prior.targets[i..][0..target_size];
        const new_target = new.targets[i..][0..target_size];
        if (!std.mem.eql(u8, old_target[0..identity_size], new_target[0..identity_size])) return error.InvalidCutOrderTransition;
        const next_status: Tag = @fromBackingInt(@intCast(new_target[identity_size]));
        switch (@as(Tag, @fromBackingInt(@intCast(old_target[identity_size])))) {
            .pending => if (next_status == .paid) {
                changes.appendAssumeCapacity(.{ .time = try validatePaidStart(new_target, previous_time), .starts = true });
                starts += 1;
            },
            .paid => {
                active += 1;
                if (next_status == .resolved) {
                    changes.appendAssumeCapacity(.{ .time = try validatePaidResolution(old_target, now), .starts = false });
                } else if (!std.mem.eql(u8, old_target, new_target)) return error.InvalidCutOrderTransition;
            },
            .resolved => if (next_status != .resolved) return error.InvalidCutOrderTransition,
        }
    }
    if (starts == 0) return;
    const limit = new.selection.workerLimit();
    if (active + starts <= limit) return;

    // Place observed finishes at their earliest legal times. Any overflow
    // even with those early finishes was impossible for the authority.
    std.mem.sortUnstable(PaidChange, changes.items, {}, PaidChange.before);
    for (changes.items) |change| {
        if (change.starts) {
            active += 1;
            if (active > limit) return error.InvalidCutOrderTransition;
        } else active -= 1;
    }
}

/// Both snapshots have passed validation. Old IDs cannot be recycled and
/// surviving orders retain their geometry, target identities and paid terms.
pub fn validateAdvance(previous: Snapshot, current: Snapshot, previous_time: Time, now: Time) !void {
    if (current.next_id < previous.next_id) return error.InvalidCutOrderLifetime;
    if (std.mem.eql(u8, previous.records, current.records)) return;
    var older = Rows.init(previous);
    var newer = Rows.init(current);
    var old = try older.next();
    while (try newer.next()) |new| {
        if (new.id >= previous.next_id) {
            var i: usize = 0;
            while (i < new.targets.len) : (i += target_size) {
                const target = new.targets[i..][0..target_size];
                if (target[identity_size] == @backingInt(Tag.paid)) _ = try validatePaidStart(target, previous_time);
            }
            continue;
        }
        while (old != null and old.?.id < new.id) {
            try validateRetirement(old.?, now);
            old = try older.next();
        }
        const prior = old orelse return error.InvalidCutOrderLifetime;
        if (prior.id != new.id) return error.InvalidCutOrderLifetime;
        try validateSurvivingOrder(prior, new, previous_time, now);
        old = try older.next();
    }
    while (old) |retired| {
        try validateRetirement(retired, now);
        old = try older.next();
    }
}

const test_world: orders.Cell = @splat(128);

fn adult(root: orders.Cell) ownership.Record {
    return .generated(.{ .root = root, .variant = .{ .shape_id = .compact, .quarter_turns = 0 } });
}

fn expectRestoredCanceled(allocator: std.mem.Allocator, saved: Snapshot, now: Time, paid: [6]orders.PaidCut, leftover: ownership.Instance) !void {
    var restored = try restore(allocator, saved, test_world, .{}, now, 1);
    defer restored.deinit(allocator);
    const first = restored.get(1).?;
    try std.testing.expectEqual(.canceled, first.mode);
    try std.testing.expectEqual(6, first.limit);
    try std.testing.expectEqual(6, first.active);
    try std.testing.expectEqual(0, first.pending);
    try std.testing.expectEqual(2, restored.claim(leftover).?.order);
    for (paid) |job| {
        try std.testing.expectEqual(job, restored.nextPaid().?);
        try std.testing.expectError(error.TreeCutPaid, restored.manualClaim(job.instance));
        try std.testing.expectError(error.CutNotDue, restored.finishPaid(allocator, job, now));
        try restored.finishPaid(allocator, job, job.timing.deadline);
        try std.testing.expectError(error.StalePaidCut, restored.finishPaid(allocator, job, job.timing.deadline));
    }
    try std.testing.expectEqual(null, restored.get(1));
    try std.testing.expectEqual(3, restored.next_id);
}

test "tree cut order wire preserves six paid deadlines and cancellation with reissued pending claims" {
    const allocator = std.testing.allocator;
    var state = orders.State.init(test_world);
    defer state.deinit(allocator);
    const selection = try orders.Selection.fromCorners(test_world, .{ 3, 29, 50 }, .{ -6, 20, 60 });
    var discovered: [7]ownership.Record = undefined;
    for (&discovered, 0..) |*record, i| record.* = adult(.{ @intCast((131 - i) % 128), 29, 54 });
    const first = try state.confirm(allocator, try state.prepareConfirmation(allocator, selection, .{}, &discovered, 1));
    var paid: [6]orders.PaidCut = undefined;
    for (&paid, discovered[0..6], 0..) |*job, record, i| {
        job.* = try state.preparePaid(first, record.instance(), .{ .milliseconds = 100 + i, .sub_ms_ns = 891 });
        state.commitPaid(job.*);
    }
    const leftover = discovered[6].instance();
    try std.testing.expectError(error.NoCutSlot, state.preparePaid(first, leftover, .{ .milliseconds = 107 }));
    try std.testing.expect(state.cancel(allocator, first));
    _ = try state.confirm(allocator, try state.prepareConfirmation(allocator, selection, .{}, &discovered, 1));

    const now: Time = .{ .milliseconds = 12_300 };
    var bytes: [header_size + 2 * order_size + 8 * target_size]u8 = undefined;
    var pos: usize = 0;
    try write(allocator, &bytes, &pos, &state);
    try std.testing.expectEqual(bytes.len, pos);
    const saved = try snapshot(&bytes);
    try validate(allocator, saved, test_world, .{}, now, 1);
    try std.testing.checkAllAllocationFailures(allocator, expectRestoredCanceled, .{ saved, now, paid, leftover });

    const first_target = header_size + order_size;
    for ([_]struct { offset: usize, value: u8, err: anyerror }{
        .{ .offset = header_size, .value = 0, .err = error.InvalidCutOrder },
        .{ .offset = header_size + 32, .value = 2, .err = error.InvalidFirstCorner },
        .{ .offset = first_target, .value = 1, .err = error.InvalidCutTarget },
        .{ .offset = first_target + identity_size, .value = 0, .err = error.InvalidCutTime },
        .{ .offset = first_target + identity_size + 1 + 12, .value = 8, .err = error.InvalidCutTime },
        .{ .offset = first_target + 7 * target_size + 40, .value = 9, .err = error.InvalidCutOrder },
    }) |edit| {
        var corrupt = bytes;
        corrupt[edit.offset] = edit.value;
        try std.testing.expectError(edit.err, validate(allocator, try snapshot(&corrupt), test_world, .{}, now, 1));
    }
    try std.testing.expectError(error.InvalidFormat, snapshot(bytes[0 .. bytes.len - 1]));

    var duplicate = bytes;
    const second_order_target = bytes.len - target_size;
    @memcpy(duplicate[second_order_target..][0..identity_size], bytes[first_target..][0..identity_size]);
    try std.testing.expectError(error.DuplicateCutTarget, validate(allocator, try snapshot(&duplicate), test_world, .{}, now, 1));
}
