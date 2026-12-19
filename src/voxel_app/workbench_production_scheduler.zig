//! Transient indexes over stable workbench entries. Batch timing lives in the record.
const std = @import("std");
const Time = @import("world_clock.zig").Time;
const Entry = @import("workbench_registration.zig").Entry;
const production = @import("workbench_production.zig");
const Record = @import("workbench_registration.zig").Record;

pub const ArrivalTiming = union(enum) {
    none,
    eligible_since: Time,
    delivered: Time,

    pub fn applies(record: *const Record) bool {
        const id = record.production.recipe orelse return false;
        return record.phase == .enabled and record.production.batch == null and id.recipe().hasSingleInputUnit();
    }
};

pub const Scheduler = struct {
    const Candidates = struct {
        entries: std.DoublyLinkedList = .{},
        affordable_since_ns: i96 = std.math.minInt(i96),
        food_generation: u64 = 0,
    };

    pub const Ready = struct { entry: *Entry, since_ns: i96, arrival_due: ?Time };

    deadlines: std.ArrayList(*Entry) = .empty,
    candidates: std.EnumArray(production.RecipeId, Candidates) = .initFill(.{}),
    configured_count: usize = 0,

    pub fn deinit(self: *Scheduler, allocator: std.mem.Allocator) void {
        self.deadlines.deinit(allocator);
    }

    /// Reserve a slot for every configured bench before the recipe is committed.
    /// Starting a batch and publishing a paid batch never allocate.
    pub fn addConfigured(self: *Scheduler, allocator: std.mem.Allocator) !void {
        try self.deadlines.ensureTotalCapacity(allocator, self.configured_count + 1);
        self.configured_count += 1;
    }

    pub fn removeConfigured(self: *Scheduler) void {
        self.configured_count -= 1;
    }

    pub fn enqueue(self: *Scheduler, entry: *Entry, now_ns: i96) void {
        std.debug.assert(entry.ready_since_ns == null);
        entry.ready_since_ns = now_ns;
        self.candidates.getPtr(entry.record.production.recipe.?).entries.append(&entry.ready_node);
    }

    pub fn removeReady(self: *Scheduler, entry: *Entry) void {
        if (entry.ready_since_ns == null) return;
        if (!entry.ready_food_wait) self.candidates.getPtr(entry.record.production.recipe.?).entries.remove(&entry.ready_node);
        entry.ready_node = .{};
        entry.ready_since_ns = null;
        entry.ready_arrival = null;
        entry.ready_food_wait = false;
    }

    pub fn parkFood(self: *Scheduler, entry: *Entry, shortage: bool) void {
        if (entry.ready_since_ns == null) return;
        if (shortage) entry.ready_arrival = null;
        if (entry.ready_food_wait) return;
        self.candidates.getPtr(entry.record.production.recipe.?).entries.remove(&entry.ready_node);
        entry.ready_node = .{};
        entry.ready_food_wait = true;
    }

    pub fn wakeFood(self: *Scheduler, entry: *Entry) void {
        if (!entry.ready_food_wait) return;
        entry.ready_food_wait = false;
        self.candidates.getPtr(entry.record.production.recipe.?).entries.append(&entry.ready_node);
    }

    /// A single delivered ingredient can set the timing of an idle bench. An
    /// intervening food shortfall invalidates that predecessor for the queue.
    pub fn recordReadyArrival(self: *const Scheduler, entry: *Entry, due: Time, food: production.Food) void {
        if (entry.ready_since_ns == null) return;
        const id = entry.record.production.recipe.?;
        const recipe = id.recipe();
        if (!recipe.hasSingleInputUnit() or !food.canPay(recipe.npc_food) or
            Time.order(due, entry.arrival_eligible_since) == .lt) return;
        entry.ready_arrival = .{ .due = due, .food_generation = self.candidates.getPtrConst(id).food_generation };
    }

    fn readyArrival(entry: *const Entry, candidates: *const Candidates) ?Time {
        const arrival = entry.ready_arrival orelse return null;
        return if (arrival.food_generation == candidates.food_generation) arrival.due else null;
    }

    pub fn captureArrival(self: *const Scheduler, entry: *const Entry) ArrivalTiming {
        // A running batch supplies a new eligibility boundary when it releases.
        if (!ArrivalTiming.applies(&entry.record)) return .none;
        if (readyArrival(entry, self.candidates.getPtrConst(entry.record.production.recipe.?))) |due| return .{ .delivered = due };
        if (entry.record.production.input.len == 0 and Time.order(entry.arrival_eligible_since, .{}) != .eq) {
            return .{ .eligible_since = entry.arrival_eligible_since };
        }
        return .none;
    }

    pub fn foodChanged(self: *Scheduler, previous: production.Food, current: production.Food, now_ns: i96) void {
        for (std.enums.values(production.RecipeId)) |id| {
            const cost = id.recipe().npc_food;
            const candidates = self.candidates.getPtr(id);
            if (!previous.canPay(cost) and current.canPay(cost)) {
                candidates.affordable_since_ns = now_ns;
            } else if (previous.canPay(cost) and !current.canPay(cost)) {
                candidates.food_generation +%= 1;
            }
        }
    }

    /// An idle bench with ingredients stays in its recipe queue through a food
    /// shortfall. Replenishment exposes affordable heads to bounded admission.
    pub fn firstReady(self: *const Scheduler, food: production.Food) ?Ready {
        var oldest: ?Ready = null;
        for (std.enums.values(production.RecipeId)) |id| {
            const candidates = self.candidates.getPtrConst(id);
            const node = candidates.entries.first orelse continue;
            if (!food.canPay(id.recipe().npc_food)) continue;
            const entry: *Entry = @alignCast(@fieldParentPtr("ready_node", node));
            const since_ns = @max(entry.ready_since_ns.?, candidates.affordable_since_ns);
            if (oldest) |ready| if (since_ns > ready.since_ns or
                (since_ns == ready.since_ns and entry.ready_since_ns.? >= ready.entry.ready_since_ns.?)) continue;
            oldest = .{ .entry = entry, .since_ns = since_ns, .arrival_due = readyArrival(entry, candidates) };
        }
        return oldest;
    }

    pub fn firstDeadline(self: *const Scheduler) ?*Entry {
        return if (self.deadlines.items.len == 0) null else self.deadlines.items[0];
    }

    pub fn addDeadline(self: *Scheduler, entry: *Entry) void {
        std.debug.assert(entry.deadline_index == null);
        entry.deadline_index = self.deadlines.items.len;
        self.deadlines.appendAssumeCapacity(entry);
        _ = self.siftUp(entry.deadline_index.?);
    }

    pub fn removeDeadline(self: *Scheduler, entry: *Entry) void {
        const index = entry.deadline_index orelse return;
        _ = self.deadlines.swapRemove(index);
        entry.deadline_index = null;
        if (index == self.deadlines.items.len) return;
        self.deadlines.items[index].deadline_index = index;
        self.siftDown(self.siftUp(index));
    }

    fn before(a: *const Entry, b: *const Entry) bool {
        const order = Time.order(a.record.production.deadline().?, b.record.production.deadline().?);
        return order == .lt or (order == .eq and a.record.id < b.record.id);
    }

    fn swap(self: *Scheduler, a: usize, b: usize) void {
        const items = self.deadlines.items;
        std.mem.swap(*Entry, &items[a], &items[b]);
        items[a].deadline_index = a;
        items[b].deadline_index = b;
    }

    fn siftUp(self: *Scheduler, start: usize) usize {
        var index = start;
        const items = self.deadlines.items;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!before(items[index], items[parent])) break;
            self.swap(index, parent);
            index = parent;
        }
        return index;
    }

    fn siftDown(self: *Scheduler, start: usize) void {
        var index = start;
        const items = self.deadlines.items;
        while (index * 2 + 1 < items.len) {
            var child = index * 2 + 1;
            if (child + 1 < items.len and before(items[child + 1], items[child])) child += 1;
            if (!before(items[child], items[index])) break;
            self.swap(index, child);
            index = child;
        }
    }
};
