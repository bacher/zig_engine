//! Simulation-owned, one-time cutting assignments. A box selects roots without
//! claiming terrain. Only pending targets and accepted cuts retain claims.
const std = @import("std");
const extraction = @import("extraction_zone.zig");
const ownership = @import("tree_ownership.zig");
const Time = @import("world_clock.zig").Time;
const DeadlineQueue = @import("deadline_queue.zig");

pub const Id = u64;
pub const Cell = extraction.Cell;
pub const max_targets = 4096;
pub const food_cost = 150;
pub const duration_ms: u64 = @intFromFloat(@import("extraction_timing.zig").npc_felling_seconds * std.time.ms_per_s);
const Rank = u12;
pub const max_next_id: Id = @as(Id, 1) << (64 - @bitSizeOf(Rank));

pub const Selection = struct {
    bounds: extraction.Bounds,
    first: [2]u32,

    pub fn fromCorners(world_size: Cell, first: Cell, end: [3]i64) !Selection {
        var bounds = try extraction.Bounds.fromFootprint(world_size, first, end[0], end[1], 1);
        const last_z: u32 = @intCast(std.math.clamp(end[2], 0, @as(i64, world_size[2]) - 1));
        bounds.min[2] = @min(first[2], last_z);
        bounds.size[2] = @max(first[2], last_z) - bounds.min[2] + 1;
        return .{ .bounds = bounds, .first = .{ first[0], first[1] } };
    }

    pub fn validate(self: Selection, world_size: Cell, budgets: extraction.Budgets) !void {
        try self.bounds.validate(world_size, budgets);
        const last = self.lastXY(world_size[0]);
        for (self.first, last, self.bounds.min[0..2]) |a, b, minimum| {
            if (a != minimum and a != b) return error.InvalidFirstCorner;
        }
    }

    fn lastXY(self: Selection, width: u32) [2]u32 {
        return .{
            @intCast((@as(u64, self.bounds.min[0]) + self.bounds.size[0] - 1) % width),
            self.bounds.min[1] + self.bounds.size[1] - 1,
        };
    }

    fn sweepKey(self: Selection, width: u32, root: Cell) [3]u64 {
        const x: u32 = @intCast(@mod(@as(i64, root[0]) - self.bounds.min[0], width));
        const y = root[1] - self.bounds.min[1];
        const u = if (self.first[0] == self.bounds.min[0]) x else self.bounds.size[0] - 1 - x;
        const v = if (self.first[1] == self.bounds.min[1]) y else self.bounds.size[1] - 1 - y;
        return .{ @as(u64, u) + v, v, root[2] };
    }

    pub fn before(self: Selection, width: u32, a: ownership.Instance, b: ownership.Instance) bool {
        return switch (std.mem.order(u64, &self.sweepKey(width, a.root), &self.sweepKey(width, b.root))) {
            .lt => true,
            .eq => a.lifetime < b.lifetime,
            .gt => false,
        };
    }

    pub fn workerLimit(self: Selection) u64 {
        const area = @as(u64, self.bounds.size[0]) * self.bounds.size[1];
        // u32 dimensions put 32 * area^3 below 2^197. Candidate powers may
        // exceed u256 for unconstrained arguments, in which case they fail.
        const rhs = 32 * @as(u256, area) * area * area;
        var lower: u64 = 0;
        var upper = area;
        while (lower < upper) {
            const candidate = lower + (upper - lower) / 2 + 1;
            const fifth = std.math.powi(u256, candidate, 5) catch {
                upper = candidate - 1;
                continue;
            };
            const lhs = std.math.mul(u256, 3125, fifth) catch {
                upper = candidate - 1;
                continue;
            };
            if (lhs <= rhs) lower = candidate else upper = candidate - 1;
        }
        return @max(1, lower);
    }
};

pub const Mode = enum(u8) { enabled, stopped, canceled };
pub const Timing = struct {
    start: Time,
    deadline: Time,

    pub fn at(start: Time) !Timing {
        if (!start.isValid()) return error.InvalidCutTime;
        return .{
            .start = start,
            .deadline = .{ .milliseconds = try std.math.add(u64, start.milliseconds, duration_ms), .sub_ms_ns = start.sub_ms_ns },
        };
    }

    pub fn validate(self: Timing, now: Time) !void {
        const expected = Timing.at(self.start) catch return error.InvalidCutTime;
        if (Time.order(self.start, now) == .gt or Time.order(self.deadline, expected.deadline) != .eq) return error.InvalidCutTime;
    }
};

pub const Status = union(enum) {
    pending,
    paid: Timing,
    resolved,
};

pub const Target = struct {
    instance: ownership.Instance,
    status: Status = .pending,
    waiting_for_food: bool = false,
    retry_read: ?ReadRetry = null,
};

pub const ReadRetry = struct { chunk: u32, working_set: u32, failure: anyerror };

pub const Ref = struct {
    order: Id,
    rank: Rank,

    pub fn deadlineId(self: Ref) u64 {
        return (self.order << @bitSizeOf(Rank)) | @as(u64, self.rank);
    }

    pub fn fromDeadlineId(value: u64) Ref {
        return .{ .order = value >> @bitSizeOf(Rank), .rank = @truncate(value) };
    }
};

pub const PaidCut = struct {
    ref: Ref,
    instance: ownership.Instance,
    timing: Timing,
};

pub const Order = struct {
    id: Id,
    selection: Selection,
    mode: Mode = .enabled,
    targets: []Target,
    limit: u64,
    pending: usize,
    active: usize = 0,
    /// Skip the already processed prefix when a scheduler revisits food-blocked work.
    first_pending: usize = 0,
    ready_targets: std.DynamicBitSetUnmanaged = .{},
    food_waiters: usize = 0,
    start_queued: bool = false,
    start_previous: ?Id = null,
    start_next: ?Id = null,

    pub fn remaining(self: Order) usize {
        return self.pending + self.active;
    }

    pub fn canStart(self: Order) bool {
        return self.mode == .enabled and self.pending != 0 and self.active < self.limit;
    }

    pub fn nextTarget(self: Order) ?Ref {
        if (!self.canStart()) return null;
        return .{ .order = self.id, .rank = @intCast(self.ready_targets.findFirstSet() orelse return null) };
    }

    pub const ActiveCuts = struct {
        order: Id,
        targets: []const Target,
        rank: usize = 0,

        pub fn next(self: *ActiveCuts) ?PaidCut {
            while (self.rank < self.targets.len) {
                const rank = self.rank;
                self.rank += 1;
                const target = self.targets[rank];
                if (target.status == .paid) return .{
                    .ref = .{ .order = self.order, .rank = @intCast(rank) },
                    .instance = target.instance,
                    .timing = target.status.paid,
                };
            }
            return null;
        }
    };

    pub fn activeCuts(self: Order) ActiveCuts {
        return .{ .order = self.id, .targets = self.targets };
    }

    fn pileSlots(pending: usize, active: usize) usize {
        // The last paid cut can trade the retiring order for its pile.
        return active - @intFromBool(pending == 0 and active != 0);
    }

    pub fn reservedPiles(self: Order) usize {
        return pileSlots(self.pending, self.active);
    }

    pub fn extraPilesForStart(self: Order) usize {
        return pileSlots(self.pending - 1, self.active + 1) - self.reservedPiles();
    }

    pub fn releasedPilesForResolution(self: Order, paid: bool) usize {
        return self.reservedPiles() - pileSlots(self.pending - @intFromBool(!paid), self.active - @intFromBool(paid));
    }

    fn reservedSlots(self: Order) usize {
        return @min(self.limit, self.targets.len);
    }

    fn advancePending(self: *Order) void {
        while (self.first_pending < self.targets.len and self.targets[self.first_pending].status != .pending) {
            self.first_pending += 1;
        }
    }

    fn removePendingTarget(self: *Order, rank: Rank) void {
        const target = &self.targets[rank];
        if (target.waiting_for_food) self.food_waiters -= 1;
        target.waiting_for_food = false;
        self.ready_targets.unset(rank);
    }
};

pub const State = struct {
    world_size: Cell = @splat(0),
    orders: std.AutoHashMapUnmanaged(Id, Order) = .empty,
    roots: std.AutoHashMapUnmanaged(Cell, Ref) = .empty,
    deadlines: DeadlineQueue = .{},
    // A failed attempt waits off the runnable queues. These timestamps are
    // executor retry times and do not change the scheduled world deadline.
    start_retries: DeadlineQueue = .{},
    completion_retries: DeadlineQueue = .{},
    first_start: ?Id = null,
    last_start: ?Id = null,
    start_count: usize = 0,
    next_id: Id = 1,
    revision: u64 = 0,
    snapshot_targets: usize = 0,
    deadline_slots: usize = 0,
    reserved_piles: usize = 0,

    pub fn init(world_size: Cell) State {
        return .{ .world_size = world_size };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var values = self.orders.valueIterator();
        while (values.next()) |order| {
            order.ready_targets.deinit(allocator);
            allocator.free(order.targets);
        }
        self.orders.deinit(allocator);
        self.roots.deinit(allocator);
        self.deadlines.deinit(allocator);
        self.start_retries.deinit(allocator);
        self.completion_retries.deinit(allocator);
    }

    pub fn get(self: *const State, id: Id) ?Order {
        return self.orders.get(id);
    }

    pub fn claim(self: *const State, instance: ownership.Instance) ?Ref {
        const ref = self.roots.get(instance.root) orelse return null;
        const target = self.orders.get(ref.order).?.targets[ref.rank];
        return if (target.instance.eql(instance)) ref else null;
    }

    pub fn eligible(self: *const State, selection: Selection, record: ownership.Record) bool {
        return switch (record.descriptor.variant.shape_id) {
            .sapling, .young => false,
            else => selection.bounds.contains(self.world_size[0], record.descriptor.root) and !self.roots.contains(record.descriptor.root),
        };
    }

    /// Candidates come from the authoritative discovery pass. Confirm in the
    /// same executor turn as its final terrain revalidation.
    pub fn prepareConfirmation(self: *const State, allocator: std.mem.Allocator, selection: Selection, budgets: extraction.Budgets, discovered: []const ownership.Record, next_tree_id: u64) !Order {
        try selection.validate(self.world_size, budgets);
        if (self.next_id == max_next_id) return error.CutOrderIdsExhausted;
        var targets: std.ArrayList(Target) = .empty;
        defer targets.deinit(allocator);
        for (discovered) |record| {
            if (!self.eligible(selection, record)) continue;
            const instance = record.instance();
            if (instance.lifetime >= next_tree_id or instance.root[2] == 0) return error.InvalidCutTarget;
            if (targets.items.len == max_targets) return error.TooManyCutTargets;
            try targets.append(allocator, .{ .instance = instance });
        }
        if (targets.items.len == 0) return error.NoEligibleTrees;
        const Sweep = struct {
            selection: Selection,
            width: u32,

            fn before(ctx: @This(), a: Target, b: Target) bool {
                return ctx.selection.before(ctx.width, a.instance, b.instance);
            }
        };
        std.mem.sortUnstable(Target, targets.items, Sweep{ .selection = selection, .width = self.world_size[0] }, Sweep.before);
        for (targets.items[1..], targets.items[0 .. targets.items.len - 1]) |target, prior| {
            if (std.mem.eql(u32, &target.instance.root, &prior.instance.root)) return error.DuplicateCutTarget;
        }
        const owned = try targets.toOwnedSlice(allocator);
        return .{ .id = self.next_id, .selection = selection, .targets = owned, .limit = selection.workerLimit(), .pending = owned.len };
    }

    /// Takes ownership of a prepared order on success.
    pub fn confirm(self: *State, allocator: std.mem.Allocator, order: Order) !Id {
        std.debug.assert(order.id == self.next_id and order.mode == .enabled and order.pending == order.targets.len);
        try self.insert(allocator, order);
        self.next_id += 1;
        self.revision +%= 1;
        return order.id;
    }

    /// Restore derives counts, the cursor, claims and the deadline heap from the snapshot.
    /// The codec validates row structure before calling this method.
    pub fn insert(self: *State, allocator: std.mem.Allocator, record: Order) !void {
        var order = record;
        order.advancePending();
        for (order.targets) |target| {
            if (target.status != .resolved and self.roots.contains(target.instance.root)) return error.DuplicateCutTarget;
        }
        try self.orders.ensureUnusedCapacity(allocator, 1);
        try self.roots.ensureUnusedCapacity(allocator, @intCast(order.remaining()));
        try self.deadlines.ensureTotalCapacity(allocator, self.deadline_slots + order.reservedSlots());
        try self.completion_retries.ensureTotalCapacity(allocator, self.deadline_slots + order.reservedSlots());
        try self.start_retries.ensureTotalCapacity(allocator, self.orders.count() + 1);
        order.ready_targets = try .initEmpty(allocator, order.targets.len);
        self.orders.putAssumeCapacityNoClobber(order.id, order);
        const stored = self.orders.getPtr(order.id).?;
        for (stored.targets, 0..) |target, i| {
            if (target.status == .resolved) continue;
            const ref: Ref = .{ .order = order.id, .rank = @intCast(i) };
            self.roots.putAssumeCapacityNoClobber(target.instance.root, ref);
            if (target.status == .paid) {
                self.deadlines.setAssumeCapacity(.{ .id = ref.deadlineId(), .deadline = target.status.paid.deadline });
            } else stored.ready_targets.set(i);
        }
        self.deadline_slots += order.reservedSlots();
        self.snapshot_targets += order.targets.len;
        self.reserved_piles += order.reservedPiles();
        self.enqueueStart(order.id);
    }

    pub fn enqueueStart(self: *State, id: Id) void {
        const order = self.orders.getPtr(id) orelse return;
        if (order.start_queued or order.nextTarget() == null or self.start_retries.deadline(id) != null) return;
        order.start_queued = true;
        order.start_previous = self.last_start;
        if (self.last_start) |last| self.orders.getPtr(last).?.start_next = id else self.first_start = id;
        self.last_start = id;
        self.start_count += 1;
    }

    fn removeStart(self: *State, order: *Order) void {
        if (!order.start_queued) return;
        if (order.start_previous) |before| self.orders.getPtr(before).?.start_next = order.start_next else self.first_start = order.start_next;
        if (order.start_next) |after| self.orders.getPtr(after).?.start_previous = order.start_previous else self.last_start = order.start_previous;
        order.start_queued = false;
        order.start_previous = null;
        order.start_next = null;
        self.start_count -= 1;
    }

    pub fn popStart(self: *State) ?Id {
        const id = self.first_start orelse return null;
        self.removeStart(self.orders.getPtr(id).?);
        return id;
    }

    pub fn waitForFood(self: *State, ref: Ref) void {
        const order = self.orders.getPtr(ref.order).?;
        const target = &order.targets[ref.rank];
        std.debug.assert(target.status == .pending and !target.waiting_for_food);
        target.waiting_for_food = true;
        order.food_waiters += 1;
        order.ready_targets.unset(ref.rank);
    }

    pub fn foodChanged(self: *State, ref: Ref) bool {
        const order = self.orders.getPtr(ref.order) orelse return false;
        const target = &order.targets[ref.rank];
        if (!target.waiting_for_food) return false;
        target.waiting_for_food = false;
        order.food_waiters -= 1;
        order.ready_targets.set(ref.rank);
        return true;
    }

    pub fn fixtureFoodChanged(self: *State) void {
        var orders = self.orders.valueIterator();
        while (orders.next()) |order| {
            if (order.food_waiters == 0) continue;
            for (order.targets, 0..) |target, rank| {
                if (target.waiting_for_food) _ = self.foodChanged(.{ .order = order.id, .rank = @intCast(rank) });
            }
            self.enqueueStart(order.id);
        }
    }

    pub fn deferStart(self: *State, id: Id, retry: Time) void {
        self.removeStart(self.orders.getPtr(id).?);
        self.start_retries.setAssumeCapacity(.{ .id = id, .deadline = retry });
    }

    pub fn resumeStarts(self: *State, now: Time, budget: usize) void {
        for (0..budget) |_| {
            const event = self.start_retries.first() orelse return;
            if (Time.order(event.deadline, now) == .gt) return;
            self.start_retries.remove(event.id);
            self.enqueueStart(event.id);
        }
    }

    pub fn setStopped(self: *State, id: Id, stopped: bool) bool {
        const order = self.orders.getPtr(id) orelse return false;
        const desired: Mode = if (stopped) .stopped else .enabled;
        if (order.mode == .canceled or order.mode == desired) return false;
        order.mode = desired;
        if (stopped) {
            self.removeStart(order);
            self.start_retries.remove(id);
        } else self.enqueueStart(id);
        self.revision +%= 1;
        return true;
    }

    pub fn cancel(self: *State, allocator: std.mem.Allocator, id: Id) bool {
        const order = self.orders.getPtr(id) orelse return false;
        if (order.mode == .canceled) return false;
        const reserved = order.reservedPiles();
        order.mode = .canceled;
        self.removeStart(order);
        self.start_retries.remove(id);
        for (order.targets[order.first_pending..]) |*target| {
            if (target.status != .pending) continue;
            _ = self.roots.remove(target.instance.root);
            target.status = .resolved;
            target.waiting_for_food = false;
        }
        order.ready_targets.unsetAll();
        order.food_waiters = 0;
        order.first_pending = order.targets.len;
        order.pending = 0;
        self.reserved_piles -= reserved - order.reservedPiles();
        self.retireIfDone(allocator, order);
        self.revision +%= 1;
        return true;
    }

    pub fn manualClaim(self: *const State, instance: ownership.Instance) !?Ref {
        const ref = self.claim(instance) orelse return null;
        if (self.orders.get(ref.order).?.targets[ref.rank].status == .paid) return error.TreeCutPaid;
        return ref;
    }

    pub fn resolveManual(self: *State, allocator: std.mem.Allocator, instance: ownership.Instance) !bool {
        const ref = (try self.manualClaim(instance)) orelse return false;
        self.resolve(allocator, self.orders.getPtr(ref.order).?, ref.rank);
        return true;
    }

    pub fn preparePaid(self: *const State, id: Id, instance: ownership.Instance, now: Time) !PaidCut {
        const ref = self.claim(instance) orelse return error.StaleCutTarget;
        if (ref.order != id) return error.StaleCutTarget;
        const order = self.orders.get(id).?;
        if (order.targets[ref.rank].status != .pending) return error.StaleCutTarget;
        if (!order.canStart()) return error.NoCutSlot;
        return .{ .ref = ref, .instance = instance, .timing = try .at(now) };
    }

    /// Commit in one executor turn with preparePaid and the caller's payment.
    pub fn commitPaid(self: *State, paid: PaidCut) void {
        const order = self.orders.getPtr(paid.ref.order).?;
        const target = &order.targets[paid.ref.rank];
        std.debug.assert(order.canStart() and target.status == .pending and target.instance.eql(paid.instance));
        self.reserved_piles += order.extraPilesForStart();
        order.removePendingTarget(paid.ref.rank);
        target.status = .{ .paid = paid.timing };
        order.pending -= 1;
        order.active += 1;
        order.advancePending();
        self.updateStart(order);
        self.deadlines.setAssumeCapacity(.{ .id = paid.ref.deadlineId(), .deadline = paid.timing.deadline });
        self.revision +%= 1;
    }

    pub fn nextPaid(self: *const State) ?PaidCut {
        return self.paidAt((self.deadlines.first() orelse return null).id);
    }

    fn paidAt(self: *const State, deadline_id: u64) PaidCut {
        const ref = Ref.fromDeadlineId(deadline_id);
        const target = self.orders.get(ref.order).?.targets[ref.rank];
        return .{ .ref = ref, .instance = target.instance, .timing = target.status.paid };
    }

    pub fn deferCompletion(self: *State, job: PaidCut, retry: ?Time, read: ?ReadRetry) void {
        const id = job.ref.deadlineId();
        self.deadlines.remove(id);
        self.orders.getPtr(job.ref.order).?.targets[job.ref.rank].retry_read = read;
        if (retry) |when| self.completion_retries.setAssumeCapacity(.{ .id = id, .deadline = when });
    }

    pub fn resumeCompletion(self: *State, now: Time) ?struct { job: PaidCut, read: ?ReadRetry } {
        const event = self.completion_retries.first() orelse return null;
        if (Time.order(event.deadline, now) == .gt) return null;
        self.completion_retries.remove(event.id);
        const job = self.paidAt(event.id);
        self.deadlines.setAssumeCapacity(.{ .id = event.id, .deadline = job.timing.deadline });
        const target = &self.orders.getPtr(job.ref.order).?.targets[job.ref.rank];
        const read = target.retry_read;
        target.retry_read = null;
        return .{ .job = job, .read = read };
    }

    pub fn validateFinish(self: *const State, paid: PaidCut, now: Time) !void {
        const ref = self.claim(paid.instance) orelse return error.StalePaidCut;
        if (!std.meta.eql(ref, paid.ref)) return error.StalePaidCut;
        const target = self.orders.get(ref.order).?.targets[ref.rank];
        if (target.status != .paid or !std.meta.eql(target.status.paid, paid.timing)) return error.StalePaidCut;
        if (Time.order(now, paid.timing.deadline) == .lt) return error.CutNotDue;
    }

    pub fn finishPaid(self: *State, allocator: std.mem.Allocator, paid: PaidCut, now: Time) !void {
        try self.validateFinish(paid, now);
        self.resolve(allocator, self.orders.getPtr(paid.ref.order).?, paid.ref.rank);
    }

    fn resolve(self: *State, allocator: std.mem.Allocator, order: *Order, rank: Rank) void {
        const target = &order.targets[rank];
        self.reserved_piles -= order.releasedPilesForResolution(target.status == .paid);
        switch (target.status) {
            .pending => {
                order.removePendingTarget(rank);
                order.pending -= 1;
            },
            .paid => {
                const id = (Ref{ .order = order.id, .rank = rank }).deadlineId();
                self.deadlines.remove(id);
                self.completion_retries.remove(id);
                order.active -= 1;
            },
            .resolved => unreachable,
        }
        _ = self.roots.remove(target.instance.root);
        target.status = .resolved;
        target.retry_read = null;
        order.advancePending();
        self.updateStart(order);
        self.retireIfDone(allocator, order);
        self.revision +%= 1;
    }

    fn updateStart(self: *State, order: *Order) void {
        if (order.nextTarget() != null) self.enqueueStart(order.id) else self.removeStart(order);
    }

    fn retireIfDone(self: *State, allocator: std.mem.Allocator, order: *Order) void {
        if (order.remaining() != 0) return;
        self.start_retries.remove(order.id);
        self.deadline_slots -= order.reservedSlots();
        self.snapshot_targets -= order.targets.len;
        order.ready_targets.deinit(allocator);
        allocator.free(order.targets);
        _ = self.orders.remove(order.id);
    }
};

fn adult(root: Cell) ownership.Record {
    return .generated(.{ .root = root, .variant = .{ .shape_id = .compact, .quarter_turns = 0 } });
}

test "tree cut order worker limits use the exact inclusive XY area" {
    for ([_]struct { x: u32, y: u32, workers: u64 }{
        .{ .x = 1, .y = 1, .workers = 1 },
        .{ .x = 2, .y = 2, .workers = 1 },
        .{ .x = 1, .y = 5, .workers = 1 },
        .{ .x = 3, .y = 5, .workers = 2 },
        .{ .x = 10, .y = 10, .workers = 6 },
        .{ .x = 25, .y = 124, .workers = 49 },
        .{ .x = 25, .y = 125, .workers = 50 },
    }) |example| {
        const selection: Selection = .{ .bounds = .{ .min = @splat(1), .size = .{ example.x, example.y, 65 } }, .first = .{ 1, 1 } };
        try std.testing.expectEqual(example.workers, selection.workerLimit());
    }
}

test "tree cut order traverses wrapped diagonals from the first corner and filters stages and height" {
    const a = std.testing.allocator;
    const world_size: Cell = @splat(128);
    const from = try Selection.fromCorners(world_size, .{ 126, 10, 70 }, .{ 128, 11, 60 });
    const back = try Selection.fromCorners(world_size, .{ 0, 11, 60 }, .{ -2, 10, 70 });
    try std.testing.expectEqual(from.bounds, back.bounds);
    try std.testing.expectError(error.AmbiguousX, Selection.fromCorners(world_size, .{ 126, 10, 60 }, .{ 62, 11, 70 }));
    try std.testing.expectError(error.CellBudget, from.validate(world_size, .{ .max_cells = 65 }));
    try std.testing.expectError(error.ChunkBudget, from.validate(world_size, .{ .max_source_chunks = 3 }));
    const forward = [_]Cell{
        .{ 126, 10, 60 }, .{ 126, 10, 70 }, .{ 127, 10, 60 }, .{ 126, 11, 60 },
        .{ 0, 10, 60 },   .{ 127, 11, 60 }, .{ 0, 11, 60 },
    };
    const reverse = [_]Cell{
        .{ 0, 11, 60 },   .{ 127, 11, 60 }, .{ 0, 10, 60 },   .{ 126, 11, 60 },
        .{ 127, 10, 60 }, .{ 126, 10, 60 }, .{ 126, 10, 70 },
    };
    const discovered = [_]ownership.Record{
        adult(forward[2]),     adult(forward[6]),     adult(forward[0]),                                                                                adult(forward[1]),
        adult(forward[5]),     adult(forward[4]),     adult(forward[3]),                                                                                adult(.{ 126, 10, 59 }),
        adult(.{ 0, 11, 71 }), adult(.{ 1, 11, 60 }), .planted(.{ .root = .{ 0, 11, 62 }, .variant = .{ .shape_id = .young, .quarter_turns = 0 } }, 1),
    };
    var state = State.init(world_size);
    defer state.deinit(a);
    for ([_]Selection{ from, back }, [_][]const Cell{ &forward, &reverse }) |selection, roots| {
        const order = try state.prepareConfirmation(a, selection, .{}, &discovered, 2);
        defer a.free(order.targets);
        try std.testing.expectEqual(roots.len, order.pending);
        for (order.targets, roots) |target, root| try std.testing.expectEqual(root, target.instance.root);
    }
}

test "tree cut orders claim exactly 4096 targets and reject excess before admission" {
    const a = std.testing.allocator;
    var state = State.init(@splat(256));
    defer state.deinit(a);
    const selection = try Selection.fromCorners(state.world_size, .{ 0, 0, 5 }, .{ 63, 64, 5 });
    const candidates = try a.alloc(ownership.Record, max_targets + 1);
    defer a.free(candidates);
    for (candidates, 0..) |*record, i| record.* = adult(.{ @intCast(i % 64), @intCast(i / 64), 5 });
    try std.testing.expectError(error.TooManyCutTargets, state.prepareConfirmation(a, selection, .{}, candidates, 1));
    try std.testing.expectEqual(0, state.roots.count());
    const order = try state.prepareConfirmation(a, selection, .{}, candidates[0..max_targets], 1);
    _ = try state.confirm(a, order);
    try std.testing.expectEqual(max_targets, state.roots.count());
    try std.testing.expectEqual(std.math.maxInt(Rank), state.claim(candidates[max_targets - 1].instance()).?.rank);
    try std.testing.expectError(error.NoEligibleTrees, state.prepareConfirmation(a, selection, .{}, candidates[0..max_targets], 1));
    try std.testing.expect(state.cancel(a, order.id));
    try std.testing.expectEqual(0, state.roots.count());
    try std.testing.expectEqual(0, state.deadline_slots);
}

test "tree cut order lifecycle releases manual and canceled targets while accepted work finishes once" {
    const a = std.testing.allocator;
    var state = State.init(@splat(128));
    defer state.deinit(a);
    const first = adult(.{ 127, 20, 20 });
    const second = adult(.{ 0, 20, 20 });
    const third = adult(.{ 1, 20, 20 });
    const selection = try Selection.fromCorners(state.world_size, first.instance().root, .{ 1, 20, 20 });
    const candidates = [_]ownership.Record{ third, first, second };
    const id = try state.confirm(a, try state.prepareConfirmation(a, selection, .{}, &candidates, 1));
    const start: Time = .{ .milliseconds = 17, .sub_ms_ns = 421 };
    const paid = try state.preparePaid(id, second.instance(), start);
    state.commitPaid(paid);
    try std.testing.expectEqual(3, state.get(id).?.remaining());
    try std.testing.expectEqual(paid, state.nextPaid().?);
    try std.testing.expectEqual(Time{ .milliseconds = 30_017, .sub_ms_ns = 421 }, paid.timing.deadline);
    try std.testing.expectError(error.NoCutSlot, state.preparePaid(id, first.instance(), start));
    try std.testing.expectError(error.TreeCutPaid, state.resolveManual(a, second.instance()));
    try std.testing.expect(state.setStopped(id, true));
    try std.testing.expect(try state.resolveManual(a, first.instance()));
    try std.testing.expectEqual(2, state.get(id).?.remaining());
    try std.testing.expectError(error.NoCutSlot, state.preparePaid(id, third.instance(), start));
    try std.testing.expect(state.cancel(a, id));
    try std.testing.expect(!state.setStopped(id, false));
    try std.testing.expectEqual(1, state.get(id).?.remaining());
    try std.testing.expectEqual(null, state.claim(third.instance()));
    const next = try state.confirm(a, try state.prepareConfirmation(a, selection, .{}, &.{ third, second }, 1));
    try std.testing.expectEqual(1, state.get(next).?.pending);
    try std.testing.expectEqual(third.instance(), state.get(next).?.targets[0].instance);
    try std.testing.expectError(error.CutNotDue, state.finishPaid(a, paid, .{ .milliseconds = 30_017, .sub_ms_ns = 420 }));
    try state.finishPaid(a, paid, paid.timing.deadline);
    try std.testing.expectError(error.StalePaidCut, state.finishPaid(a, paid, paid.timing.deadline));
    try std.testing.expectEqual(null, state.get(id));
    try std.testing.expectEqual(null, state.nextPaid());
}
