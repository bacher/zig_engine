//! Disposable, executor-owned quarry opportunities. No terrain generation, clock reads,
//! reservations or persistence live here: every acceptance uses the owner's real
//! start transaction. Idle opportunities are retained until a relevant wake.
const std = @import("std");
const zones = @import("extraction_zone_state.zig");
const warehouses = @import("warehouse_state.zig");
const supply = @import("quarry_supply.zig");
const jobs = @import("quarry_jobs.zig");
const outcome = @import("quarry_outcome.zig");
const Material = warehouses.BlockType;
const materials = std.meta.tags(Material);
const material_count = materials.len;
const Materials = std.StaticBitSet(material_count);
const nil = std.math.maxInt(u32);

fn materialIndex(material: Material) usize {
    inline for (materials, 0..) |value, index| if (material == value) return index;
    unreachable;
}

pub const Budget = struct {
    /// Includes empty cells, stale sources, graph pairs, fanout and queue visits.
    examinations: usize = 256,
    starts: usize = 16,
};

pub const Stats = struct {
    idle: bool = true,
    examinations: u64 = 0,
    layer_cells: u64 = 0,
    graph_pairs: u64 = 0,
    wake_visits: u64 = 0,
    quarry_turns: u64 = 0,
    attempts: u64 = 0,
    starts: u64 = 0,
    /// Bounded reverse-edge visits made by another ready admission class.
    offer_examinations: u64 = 0,
    arrival_lookup_examinations: u64 = 0,
    max_turn_arrival_lookup_examinations: usize = 0,
    read_blocks: u64 = 0,
    capacity_blocks: u64 = 0,
    failures: u64 = 0,
    outstanding_failures: usize = 0,
    max_turn_examinations: usize = 0,
    max_turn_starts: usize = 0,
};

/// Failed source preparation owns no resource and cannot block its healthy peers.
pub const Attempt = union(enum) {
    accepted,
    no_destination,
    source_changed,
    no_slot,
    stopped,
    paused,
    /// A bounded arrival-time preference query has more known peers to visit.
    arrival_pending,
    /// Another ready supplier accepted the contested unit in this callback.
    arrival_dispatched,
    no_food,
    food_pending,
    read,
    retry: anyerror,
    capacity,
    failed: anyerror,
};
pub const Wait = enum(u8) { idle, ready, read, retry, capacity, failed, food };
pub const OfferQuery = struct { destination: warehouses.Identity, cursor: usize = 0 };
pub const OfferStep = union(enum) { candidate: jobs.Start, skipped, done };
const wait_count = @typeInfo(Wait).@"enum".field_names.len;
const Queue = struct { head: u32 = nil, tail: u32 = nil };
const Link = struct { linked: bool = false, previous: u32 = nil, next: u32 = nil };
const Source = struct {
    cell: zones.Cell,
    material: usize,
    next: u32 = nil,
    wait_serial: u64 = 0,
    failure: ?anyerror = null,
    failure_previous: u32 = nil,
    failure_next: u32 = nil,
};

const Quarry = struct {
    layer: ?u32 = null,
    scan: u64 = 0,
    scanned: bool = false,
    index_retry: bool = false,
    index_retry_epoch: u64 = 0,
    sources: std.ArrayList(Source) = .empty,
    heads: [material_count]u32 = @splat(nil),
    tails: [material_count]u32 = @splat(nil),
    seen: Materials = .empty,
    awake: Materials = .empty,
    material_cursor: usize = 0,
    queue: Wait = .idle,
    ready_stamp_ms: u64 = 0,
    previous: u32 = nil,
    next: u32 = nil,
    wait_serial: u64 = 0,
    source_heads: [wait_count]u32 = @splat(nil),
    source_tails: [wait_count]u32 = @splat(nil),
    source_links: [wait_count]Link = @splat(.{}),
    source_wake_links: [wait_count]Link = @splat(.{}),
    force_sources_through: u64 = 0,
    food_sources_through: u64 = 0,
    failure_head: u32 = nil,
    failure_tail: u32 = nil,
    failure_count: usize = 0,
    failure_link: Link = .{},

    fn resetLayer(self: *Quarry, layer: ?u32) void {
        self.layer = layer;
        self.scan = 0;
        self.scanned = layer == null;
        self.index_retry = false;
        self.sources.clearRetainingCapacity();
        self.heads = @splat(nil);
        self.tails = @splat(nil);
        self.seen = .empty;
        self.awake = .empty;
    }

    fn append(self: *Quarry, a: std.mem.Allocator, cell: zones.Cell, material: Material) !void {
        const slot = materialIndex(material);
        const index = std.math.cast(u32, self.sources.items.len) orelse return error.OutOfMemory;
        if (index == nil) return error.OutOfMemory;
        try self.sources.append(a, .{ .cell = cell, .material = slot });
        self.appendIndex(index);
        // One initial check per material/layer, even while discovery continues.
        if (!self.seen.isSet(slot)) self.awake.set(slot);
        self.seen.set(slot);
    }

    fn appendIndex(self: *Quarry, index: u32) void {
        const slot = self.sources.items[index].material;
        self.sources.items[index].next = nil;
        if (self.tails[slot] != nil) self.sources.items[self.tails[slot]].next = index else self.heads[slot] = index;
        self.tails[slot] = index;
    }

    fn popSource(self: *Quarry, material: usize) void {
        const index = self.heads[material];
        self.heads[material] = self.sources.items[index].next;
        if (self.heads[material] == nil) self.tails[material] = nil;
    }

    fn nextMaterial(self: *Quarry) ?usize {
        for (0..material_count) |_| {
            const material = self.material_cursor;
            self.material_cursor = (material + 1) % material_count;
            if (self.awake.isSet(material) and self.heads[material] != nil) return material;
        }
        return null;
    }

    fn hasSource(self: *const Quarry) bool {
        for (self.heads, 0..) |head, material| if (head != nil and self.awake.isSet(material)) return true;
        return false;
    }

    fn forcedSource(self: *const Quarry) ?usize {
        for (self.source_heads, 0..) |head, reason| {
            const through = if (reason == @backingInt(Wait.food)) @max(self.force_sources_through, self.food_sources_through) else self.force_sources_through;
            if (head != nil and self.sources.items[head].wait_serial <= through) return reason;
        }
        return null;
    }
};

const DestinationQueue = enum { idle, ready, retry };
const Destination = struct {
    record: ?warehouses.Record = null,
    /// Reverse whole-object supply edges. A stock change visits only these quarries.
    quarries: std.ArrayList(zones.Id) = .empty,
    linked_through: usize = 0,
    wake_cursor: usize = 0,
    wake_until: usize = 0,
    wake_again: bool = false,
    graph_next: bool = true,
    queue: DestinationQueue = .idle,
    ready_stamp_ms: u64 = 0,
    previous: u32 = nil,
    next: u32 = nil,
    wait_serial: u64 = 0,

    fn available(self: *const Destination) bool {
        const record = self.record orelse return false;
        return record.enabled and record.demand() != 0 and record.canAdd(1);
    }
};

pub const Scheduler = struct {
    quarries: std.ArrayList(Quarry) = .empty,
    queues: [wait_count]Queue = @splat(.{}),
    source_queues: [wait_count]Queue = @splat(.{}),
    source_wake_queues: [wait_count]Queue = @splat(.{}),
    source_quarry_counts: [wait_count]usize = @splat(0),
    source_seed_remaining: [wait_count]usize = @splat(0),
    seed_next: bool = true,
    failure_quarries: Queue = .{},
    wait_serial: u64 = 0,
    wake_through: [wait_count]u64 = @splat(0),
    wait_cursor: usize = 0,
    destinations: []Destination = &.{},
    by_destination: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    free_destinations: std.ArrayList(u32) = .empty,
    destination_ready: Queue = .{},
    destination_retry: Queue = .{},
    destination_retry_through: u64 = 0,
    /// Adding a quarry requests a bounded pass over the registered destinations.
    sweep_cursor: ?usize = null,
    sweep_again: bool = false,
    bootstrap_retry: bool = false,
    retry_epoch: u64 = 0,
    retry_requested: bool = false,
    stage: u8 = 0,
    stats: Stats = .{},
    /// A coarse caller-supplied awake-clock stamp. Enqueues need no clock read,
    /// lock or per-object timer. Only the two FIFO heads are sampled for overload.
    ready_stamp_ms: u64 = 0,
    /// Ordinary quarry selection retains its existing indivisible warm lookup;
    /// charge it separately and yield before starting another large lookup.
    arrival_lookup_examinations: usize = 0,

    /// Prepare bounded metadata capacity before starting the authority. Afterwards
    /// stock/lifecycle notifications allocate nothing, including at saturation.
    pub fn init(a: std.mem.Allocator, destination_limit: usize) !Scheduler {
        var self: Scheduler = .{};
        errdefer self.deinit(a);
        self.destinations = try a.alloc(Destination, destination_limit);
        @memset(self.destinations, .{});
        try self.by_destination.ensureTotalCapacity(a, @intCast(destination_limit));
        try self.free_destinations.ensureTotalCapacity(a, destination_limit);
        var index = destination_limit;
        while (index != 0) {
            index -= 1;
            self.free_destinations.appendAssumeCapacity(@intCast(index));
        }
        return self;
    }

    pub fn deinit(self: *Scheduler, a: std.mem.Allocator) void {
        for (self.quarries.items) |*quarry| quarry.sources.deinit(a);
        self.quarries.deinit(a);
        for (self.destinations) |*destination| destination.quarries.deinit(a);
        a.free(self.destinations);
        self.by_destination.deinit(a);
        self.free_destinations.deinit(a);
        self.* = .{};
    }

    pub fn warehouseChanged(self: *Scheduler, record: warehouses.Record) void {
        // Direct CPU authority fixtures need no scheduling metadata.
        if (self.destinations.len == 0) return;
        const slot = self.by_destination.get(record.identity.id) orelse slot: {
            const free = self.free_destinations.pop() orelse unreachable;
            self.by_destination.putAssumeCapacityNoClobber(record.identity.id, free);
            break :slot free;
        };
        const destination = &self.destinations[slot];
        const before = destination.record;
        const was_available = destination.available();
        destination.record = record;
        if (before == null or !std.meta.eql(before.?.geometry, record.geometry)) {
            destination.quarries.clearRetainingCapacity();
            destination.linked_through = 0;
            destination.wake_cursor = 0;
            destination.wake_until = 0;
            destination.wake_again = false;
        }
        if (destination.available() and (!was_available or before.?.material != record.material or
            @as(u32, record.stock) + record.incoming < @as(u32, before.?.stock) + before.?.incoming or record.active > before.?.active))
        {
            // Never restart a partial fanout: a hot destination cannot starve its
            // last neighbor. Coalesce changes into at most one following pass.
            if (destination.wake_cursor < destination.wake_until) destination.wake_again = true else {
                destination.wake_cursor = 0;
                destination.wake_until = destination.quarries.items.len;
            }
        }
        if (destination.linked_through < self.quarries.items.len or destination.wake_cursor < destination.wake_until)
            self.moveDestination(slot, .ready);
    }

    pub fn warehouseRemoved(self: *Scheduler, identity: warehouses.Identity) void {
        const slot = self.by_destination.fetchRemove(identity.id) orelse return;
        self.moveDestination(slot.value, .idle);
        const destination = &self.destinations[slot.value];
        destination.record = null;
        destination.quarries.clearRetainingCapacity();
        destination.linked_through = 0;
        self.free_destinations.appendAssumeCapacity(slot.value);
        self.wakeWaiters(.capacity);
    }

    /// Source removal/top changes, a slot release, and Enable are local wakes.
    /// Enable also clears old material/read/failure waits.
    pub fn wakeQuarry(self: *Scheduler, id: zones.Id, all_materials: bool) void {
        if (id == 0 or id > self.quarries.items.len) return; // Bootstrap owns it.
        const slot: u32 = @intCast(id - 1);
        if (all_materials) {
            self.quarries.items[slot].awake = .full;
            self.quarries.items[slot].force_sources_through = self.wait_serial;
        }
        self.moveQuarry(slot, .ready);
    }

    pub fn wakeFood(self: *Scheduler, id: zones.Id) void {
        if (id == 0 or id > self.quarries.items.len) return;
        const slot: u32 = @intCast(id - 1);
        const quarry = &self.quarries.items[slot];
        if (quarry.queue != .food and quarry.source_heads[@backingInt(Wait.food)] == nil) return;
        quarry.food_sources_through = self.wait_serial;
        self.moveQuarry(slot, .ready);
    }

    fn wakeMaterial(self: *Scheduler, id: zones.Id, material: Material) void {
        const slot: u32 = @intCast(id - 1);
        const quarry = &self.quarries.items[slot];
        const index = materialIndex(material);
        quarry.awake.set(index);
        quarry.force_sources_through = self.wait_serial;
        if (!quarry.scanned or quarry.heads[index] != nil or quarry.forcedSource() != null) self.moveQuarry(slot, .ready);
    }

    pub fn wakeWaiters(self: *Scheduler, wait: Wait) void {
        const reason = @backingInt(wait);
        self.wake_through[reason] = self.wait_serial;
        self.source_seed_remaining[reason] = self.source_quarry_counts[reason];
    }

    pub fn retryFailures(self: *Scheduler) void {
        self.retry_epoch +%= 1;
        self.bootstrap_retry = false;
        self.destination_retry_through = self.wait_serial;
        self.wakeWaiters(.retry);
    }

    fn waitingWakeReady(self: *const Scheduler) bool {
        for (self.queues, 0..) |queue, index| {
            if (index <= @backingInt(Wait.ready) or queue.head == nil) continue;
            if (self.quarries.items[queue.head].wait_serial <= self.wake_through[index]) return true;
        }
        for (self.source_wake_queues, 0..) |queue, reason| {
            if (queue.head != nil or self.source_seed_remaining[reason] != 0) return true;
        }
        return false;
    }

    pub fn currentError(self: *const Scheduler) ?anyerror {
        if (self.failure_quarries.head == nil) return null;
        const quarry = &self.quarries.items[self.failure_quarries.head];
        return quarry.sources.items[quarry.failure_head].failure;
    }

    pub fn ready(self: *const Scheduler, state: *const zones.State) bool {
        return (!self.bootstrap_retry and self.quarries.items.len < state.records.items.len) or self.sweep_cursor != null or
            self.destination_ready.head != nil or self.destinationRetryReady() or
            self.queues[@backingInt(Wait.ready)].head != nil or self.waitingWakeReady();
    }

    pub fn oldestReadyStamp(self: *const Scheduler) ?u64 {
        const quarry = self.queues[@backingInt(Wait.ready)].head;
        const destination = self.destination_ready.head;
        const first: ?u64 = if (quarry == nil) null else self.quarries.items[quarry].ready_stamp_ms;
        const second: ?u64 = if (destination == nil) null else self.destinations[destination].ready_stamp_ms;
        return if (first) |value| @min(value, second orelse value) else second;
    }

    /// One retained local edge per step, without discovery, allocation, terrain
    /// preparation or a reservation. Only a concrete awake FIFO source can be
    /// offered. The owner still checks its ordinary chosen destination, warm
    /// geometry, physical readiness and admission headroom before acceptance.
    pub fn readyOfferStep(self: *Scheduler, state: *const zones.State, storage: *const warehouses.State, query: *OfferQuery) OfferStep {
        const destination = storage.get(query.destination) orelse return .done;
        if (destination.role != .normal or !destination.enabled or destination.demand() != 1 or !destination.canAdd(1) or
            storage.delivery_state.records.count() >= storage.delivery_state.record_limit) return .done;
        const destination_slot = self.by_destination.get(query.destination.id) orelse return .done;
        const retained = &self.destinations[destination_slot];
        if (retained.record == null or !retained.record.?.identity.eql(query.destination) or query.cursor >= retained.quarries.items.len) return .done;
        const id = retained.quarries.items[query.cursor];
        query.cursor += 1;
        self.stats.offer_examinations +|= 1;
        if (id == 0 or id > self.quarries.items.len) return .skipped;
        const quarry = &self.quarries.items[@intCast(id - 1)];
        const material = materialIndex(destination.material);
        const source_index = quarry.heads[material];
        if (source_index == nil) return .skipped;
        const cell = quarry.sources.items[source_index].cell;
        const start: jobs.Start = .{ .id = storage.delivery_state.next_id, .quarry = id, .cell = cell };
        return if (self.readyOffer(state, storage, start, query.destination)) .{ .candidate = start } else .skipped;
    }

    /// Revalidate a borrowed offer in constant time after a resumable lookup.
    /// A source that parked, changed FIFO position/layer or lost its slot no
    /// longer competes with another ready supplier.
    pub fn readyOffer(self: *const Scheduler, state: *const zones.State, storage: *const warehouses.State, start: jobs.Start, destination_id: warehouses.Identity) bool {
        const destination = storage.get(destination_id) orelse return false;
        if (destination.role != .normal or !destination.enabled or destination.demand() != 1 or !destination.canAdd(1) or
            storage.delivery_state.records.count() >= storage.delivery_state.record_limit or start.quarry == 0 or start.quarry > self.quarries.items.len) return false;
        const quarry = &self.quarries.items[@intCast(start.quarry - 1)];
        if (quarry.queue != .ready or quarry.layer == null) return false;
        const record = state.get(start.quarry) orelse return false;
        if (!record.enabled or state.highestOccupiedLayer(record.id) != quarry.layer or
            storage.quarry_work.get(record.id).extracting >= jobs.slotLimit(record.bounds)) return false;
        const material = materialIndex(destination.material);
        const source_index = quarry.heads[material];
        if (!quarry.awake.isSet(material) or source_index == nil or !std.meta.eql(quarry.sources.items[source_index].cell, start.cell)) return false;
        const source = state.cellAt(start.cell) orelse return false;
        const yielded = outcome.forSource(source.material) orelse return false;
        return start.cell[2] == quarry.layer.? and yielded.material == destination.material;
    }

    /// A real failed claim may park one FIFO head and expose a healthy peer in
    /// this same quarry. Revisit only its just-consumed local edge, and only
    /// after the concrete source changed. An unchanged paused/capacity/slot
    /// wait cannot rewind the pass or repeatedly offer the same blocked cell.
    pub fn revisitAdvancedOffer(self: *const Scheduler, state: *const zones.State, storage: *const warehouses.State, query: *OfferQuery, previous: jobs.Start) bool {
        if (query.cursor == 0 or previous.quarry == 0 or previous.quarry > self.quarries.items.len) return false;
        const slot = self.by_destination.get(query.destination.id) orelse return false;
        const retained = &self.destinations[slot];
        if (retained.record == null or !retained.record.?.identity.eql(query.destination) or query.cursor > retained.quarries.items.len or
            retained.quarries.items[query.cursor - 1] != previous.quarry) return false;
        const destination = storage.get(query.destination) orelse return false;
        const quarry = &self.quarries.items[@intCast(previous.quarry - 1)];
        const source_index = quarry.heads[materialIndex(destination.material)];
        if (source_index == nil) return false;
        const cell = quarry.sources.items[source_index].cell;
        if (std.meta.eql(cell, previous.cell) or
            !self.readyOffer(state, storage, .{ .id = storage.delivery_state.next_id, .quarry = previous.quarry, .cell = cell }, query.destination)) return false;
        query.cursor -= 1;
        return true;
    }

    pub fn chargeArrivalLookup(self: *Scheduler, work: usize) void {
        self.arrival_lookup_examinations +|= work;
    }

    /// An externally selected quarry still owns its ordinary source and wait
    /// queues. Apply the real admission result once, including read/failure
    /// parking, so an unsuccessful faster offer releases healthy alternatives.
    pub fn applyOfferAttempt(self: *Scheduler, a: std.mem.Allocator, state: *const zones.State, start: jobs.Start, result: Attempt) bool {
        if (start.quarry == 0 or start.quarry > self.quarries.items.len) return false;
        const slot: u32 = @intCast(start.quarry - 1);
        const quarry = &self.quarries.items[slot];
        for (quarry.heads, 0..) |source_index, material| {
            if (source_index == nil or !std.meta.eql(quarry.sources.items[source_index].cell, start.cell)) continue;
            const layer = quarry.layer orelse return false;
            self.moveQuarry(slot, .idle);
            quarry.material_cursor = (material + 1) % material_count;
            self.stats.quarry_turns +|= 1;
            self.stats.attempts +|= 1;
            self.finishAttempt(a, state, slot, source_index, material, layer, result);
            return true;
        }
        return false;
    }

    /// Both discovery and acceptance yield to the owner after a bounded turn.
    /// The owner runs due obligations and client commands between these turns.
    pub fn run(self: *Scheduler, a: std.mem.Allocator, state: *const zones.State, storage: *const warehouses.State, budget: Budget, context: anytype, comptime start: anytype) bool {
        var examinations: usize = 0;
        var starts: usize = 0;
        var retry = false;
        self.retry_requested = false;
        self.arrival_lookup_examinations = 0;
        var empty_stages: u8 = 0;
        while (examinations < budget.examinations and self.arrival_lookup_examinations < budget.examinations and empty_stages < 4) {
            const stage = self.stage;
            self.stage = (self.stage + 1) % 4;
            var progressed = false;
            switch (stage) {
                0 => {
                    if (!self.bootstrap_retry and self.quarries.items.len < state.records.items.len) {
                        const slot: u32 = @intCast(self.quarries.items.len);
                        self.quarries.append(a, .{}) catch {
                            self.bootstrap_retry = true;
                            retry = true;
                            examinations += 1;
                            empty_stages = 0;
                            continue;
                        };
                        self.moveQuarry(slot, .ready);
                        if (self.by_destination.count() != 0) {
                            if (self.sweep_cursor != null) self.sweep_again = true else self.sweep_cursor = 0;
                        }
                        progressed = true;
                    } else if (self.sweep_cursor) |cursor| {
                        if (cursor < self.destinations.len) {
                            if (self.destinations[cursor].record != null and self.destinations[cursor].linked_through < self.quarries.items.len)
                                self.moveDestination(@intCast(cursor), .ready);
                            self.sweep_cursor = cursor + 1;
                        } else if (self.sweep_again) {
                            self.sweep_again = false;
                            self.sweep_cursor = 0;
                        } else self.sweep_cursor = null;
                        progressed = true;
                    }
                },
                1 => if (self.destination_ready.head != nil) {
                    const slot = self.destination_ready.head;
                    self.moveDestination(slot, .idle);
                    self.stepDestination(a, state, slot) catch {
                        self.moveDestination(slot, .retry);
                        retry = true;
                    };
                    progressed = true;
                },
                2 => {
                    if (self.destinationRetryReady()) {
                        self.moveDestination(self.destination_retry.head, .ready);
                        progressed = true;
                    } else {
                        for (0..wait_count) |_| {
                            const index = self.wait_cursor;
                            self.wait_cursor = (index + 1) % wait_count;
                            if (index <= @backingInt(Wait.ready)) continue;
                            const active = self.source_wake_queues[index].head;
                            if (self.source_seed_remaining[index] != 0 and (active == nil or self.seed_next)) {
                                self.source_seed_remaining[index] -= 1;
                                const source_head = self.source_queues[index].head;
                                if (source_head != nil) {
                                    self.linkSourceQuarry(source_head, index, true);
                                    const quarry = &self.quarries.items[source_head];
                                    if (quarry.sources.items[quarry.source_heads[index]].wait_serial <= self.wake_through[index]) self.linkSourceWake(source_head, index, true);
                                } else self.source_seed_remaining[index] = 0;
                                self.seed_next = false;
                                progressed = true;
                                break;
                            } else if (active != nil) {
                                self.activateSource(active, index);
                                const quarry = &self.quarries.items[active];
                                const head = quarry.source_heads[index];
                                self.linkSourceWake(active, index, head != nil and quarry.sources.items[head].wait_serial <= self.wake_through[index]);
                                self.seed_next = true;
                                progressed = true;
                                break;
                            }
                            const head = self.queues[index].head;
                            if (head != nil and self.quarries.items[head].wait_serial <= self.wake_through[index]) {
                                self.moveQuarry(head, .ready);
                                progressed = true;
                                break;
                            }
                        }
                    }
                },
                3 => if (self.queues[@backingInt(Wait.ready)].head != nil and starts < budget.starts) {
                    const slot = self.queues[@backingInt(Wait.ready)].head;
                    self.moveQuarry(slot, .idle);
                    self.stats.quarry_turns +|= 1;
                    const result = self.stepQuarry(a, state, storage, slot, &examinations, budget.examinations, context, start) catch {
                        self.moveQuarry(slot, .retry);
                        retry = true;
                        examinations += 1;
                        empty_stages = 0;
                        continue;
                    };
                    if (result) |attempt| switch (attempt) {
                        .accepted, .arrival_dispatched => starts += 1,
                        .retry => retry = true,
                        else => {},
                    };
                    progressed = true;
                },
                else => unreachable,
            }
            if (progressed) {
                examinations += 1;
                empty_stages = 0;
            } else empty_stages += 1;
        }
        self.stats.examinations +|= examinations;
        self.stats.arrival_lookup_examinations +|= self.arrival_lookup_examinations;
        self.stats.max_turn_arrival_lookup_examinations = @max(self.stats.max_turn_arrival_lookup_examinations, self.arrival_lookup_examinations);
        self.stats.max_turn_examinations = @max(self.stats.max_turn_examinations, examinations);
        self.stats.max_turn_starts = @max(self.stats.max_turn_starts, starts);
        return retry or self.retry_requested;
    }

    fn destinationRetryReady(self: *const Scheduler) bool {
        const head = self.destination_retry.head;
        return head != nil and self.destinations[head].wait_serial <= self.destination_retry_through;
    }

    fn stepDestination(self: *Scheduler, a: std.mem.Allocator, state: *const zones.State, slot: u32) !void {
        const destination = &self.destinations[slot];
        const record = destination.record orelse return;
        const link = destination.linked_through < self.quarries.items.len;
        const wake = destination.wake_cursor < destination.wake_until;
        if (link and (!wake or destination.graph_next)) {
            const quarry = state.records.items[destination.linked_through];
            self.stats.graph_pairs +|= 1;
            if (supply.inSupplyRange(state.world_size, quarry.bounds, record.geometry)) {
                try destination.quarries.append(a, quarry.id);
                if (destination.available()) self.wakeMaterial(quarry.id, record.material);
            }
            destination.linked_through += 1;
            destination.graph_next = false;
        } else if (wake) {
            const id = destination.quarries.items[destination.wake_cursor];
            destination.wake_cursor += 1;
            self.stats.wake_visits +|= 1;
            if (destination.available()) self.wakeMaterial(id, record.material);
            destination.graph_next = true;
            if (destination.wake_cursor == destination.wake_until and destination.wake_again) {
                destination.wake_again = false;
                destination.wake_cursor = 0;
                destination.wake_until = destination.quarries.items.len;
            }
        }
        if (destination.linked_through < self.quarries.items.len or destination.wake_cursor < destination.wake_until)
            self.moveDestination(slot, .ready);
    }

    fn stepQuarry(self: *Scheduler, a: std.mem.Allocator, state: *const zones.State, storage: *const warehouses.State, slot: u32, examinations: *usize, limit: usize, context: anytype, comptime start: anytype) !?Attempt {
        const quarry = &self.quarries.items[slot];
        const record = state.records.items[slot];
        const layer = state.highestOccupiedLayer(record.id);
        if (layer != quarry.layer or (layer == null and !quarry.scanned)) self.resetLayer(a, slot, layer);
        if (quarry.index_retry and quarry.index_retry_epoch != self.retry_epoch) quarry.index_retry = false;
        if (!record.enabled) return null;
        if (layer == null or storage.quarry_work.get(record.id).extracting >= jobs.slotLimit(record.bounds)) return null;
        if (quarry.forcedSource()) |reason| {
            if (examinations.* + 1 >= limit) {
                self.moveQuarry(slot, .ready);
                return null;
            }
            self.activateSource(slot, reason);
            examinations.* += 1;
        }
        // Small quanta prevent a broad, cold layer from delaying small ready sites.
        var scanned: usize = 0;
        const area = @as(u64, record.bounds.size[0]) * record.bounds.size[1];
        while (!quarry.scanned and !quarry.index_retry and scanned < 8 and examinations.* + 1 < limit) : (scanned += 1) {
            const cell: zones.Cell = .{
                @intCast((record.bounds.min[0] + quarry.scan % record.bounds.size[0]) % state.world_size[0]),
                @intCast(record.bounds.min[1] + quarry.scan / record.bounds.size[0]),
                layer.?,
            };
            examinations.* += 1;
            self.stats.layer_cells +|= 1;
            if (state.cellAt(cell)) |value| if (outcome.forSource(value.material)) |yielded| {
                quarry.append(a, cell, yielded.material) catch {
                    // Index growth can wait while already retained healthy cells
                    // still receive admission turns under allocator pressure.
                    quarry.index_retry = true;
                    quarry.index_retry_epoch = self.retry_epoch;
                    self.retry_requested = true;
                    break;
                };
            };
            quarry.scan += 1;
            quarry.scanned = quarry.scan == area;
        }
        if (examinations.* + 1 >= limit) {
            self.moveQuarry(slot, .ready);
            return null;
        }
        const material = quarry.nextMaterial() orelse {
            if (quarry.forcedSource() != null or (!quarry.scanned and !quarry.index_retry)) self.moveQuarry(slot, .ready) else if (quarry.index_retry) self.moveQuarry(slot, .retry);
            return null;
        };
        const source_index = quarry.heads[material];
        const cell = quarry.sources.items[source_index].cell;
        const current = state.cellAt(cell);
        if (current == null or cell[2] != layer.? or outcome.forSource(current.?.material) == null or
            outcome.forSource(current.?.material).?.material != materials[material])
        {
            self.clearSourceFailure(slot, source_index);
            quarry.popSource(material);
            self.moveQuarry(slot, .ready);
            return .source_changed;
        }
        self.stats.attempts +|= 1;
        const result: Attempt = start(context, jobs.Start{ .id = storage.delivery_state.next_id, .quarry = record.id, .cell = cell });
        self.finishAttempt(a, state, slot, source_index, material, layer.?, result);
        return result;
    }

    fn finishAttempt(self: *Scheduler, a: std.mem.Allocator, state: *const zones.State, slot: u32, source_index: u32, material: usize, layer: u32, result: Attempt) void {
        const quarry = &self.quarries.items[slot];
        switch (result) {
            .accepted => {
                self.stats.starts +|= 1;
                self.clearSourceFailure(slot, source_index);
                quarry.popSource(material);
            },
            .source_changed => {
                self.clearSourceFailure(slot, source_index);
                quarry.popSource(material);
            },
            .no_destination => quarry.awake.unset(material),
            .no_food => {
                quarry.popSource(material);
                self.waitSource(slot, source_index, .food);
            },
            .food_pending => {
                self.moveQuarry(slot, .food);
                return;
            },
            .read => {
                self.stats.read_blocks +|= 1;
                quarry.popSource(material);
                self.waitSource(slot, source_index, .read);
            },
            .retry => |err| {
                self.stats.failures +|= 1;
                self.recordSourceFailure(slot, source_index, err);
                quarry.popSource(material);
                self.waitSource(slot, source_index, .retry);
            },
            .capacity => {
                self.stats.capacity_blocks +|= 1;
                self.moveQuarry(slot, .capacity);
            },
            .failed => |err| {
                self.stats.failures +|= 1;
                self.recordSourceFailure(slot, source_index, err);
                quarry.popSource(material);
                self.waitSource(slot, source_index, .failed);
            },
            .no_slot, .stopped => {},
            .paused, .arrival_pending, .arrival_dispatched => self.moveQuarry(slot, .ready),
        }
        if (result != .capacity and result != .stopped and result != .no_slot and result != .paused and result != .arrival_pending and result != .arrival_dispatched) {
            const highest = state.highestOccupiedLayer(@as(zones.Id, slot) + 1);
            if (highest == null) {
                self.resetLayer(a, slot, null);
                self.moveQuarry(slot, .idle);
            } else if (highest != layer or (!quarry.scanned and !quarry.index_retry) or quarry.hasSource() or quarry.forcedSource() != null) self.moveQuarry(slot, .ready) else if (quarry.index_retry) self.moveQuarry(slot, .retry);
        }
    }

    fn resetLayer(self: *Scheduler, a: std.mem.Allocator, slot: u32, layer: ?u32) void {
        const quarry = &self.quarries.items[slot];
        for (0..wait_count) |reason| {
            self.linkSourceQuarry(slot, reason, false);
            self.linkSourceWake(slot, reason, false);
        }
        self.stats.outstanding_failures -= quarry.failure_count;
        self.linkFailureQuarry(slot, false);
        quarry.failure_head = nil;
        quarry.failure_tail = nil;
        quarry.failure_count = 0;
        quarry.source_heads = @splat(nil);
        quarry.source_tails = @splat(nil);
        quarry.force_sources_through = 0;
        quarry.food_sources_through = 0;
        if (layer == null) {
            quarry.sources.deinit(a);
            quarry.sources = .empty;
        }
        quarry.resetLayer(layer);
    }

    fn waitSource(self: *Scheduler, slot: u32, source_index: u32, wait: Wait) void {
        const quarry = &self.quarries.items[slot];
        const reason = @backingInt(wait);
        const source = &quarry.sources.items[source_index];
        self.wait_serial +|= 1;
        source.wait_serial = self.wait_serial;
        source.next = nil;
        if (quarry.source_tails[reason] != nil) quarry.sources.items[quarry.source_tails[reason]].next = source_index else quarry.source_heads[reason] = source_index;
        quarry.source_tails[reason] = source_index;
        if (!quarry.source_links[reason].linked) self.linkSourceQuarry(slot, reason, true);
    }

    fn activateSource(self: *Scheduler, slot: u32, reason: usize) void {
        const quarry = &self.quarries.items[slot];
        const source_index = quarry.source_heads[reason];
        quarry.source_heads[reason] = quarry.sources.items[source_index].next;
        if (quarry.source_heads[reason] == nil) quarry.source_tails[reason] = nil;
        // Rotate blocked owners independently of their ordinary ready queue.
        self.linkSourceQuarry(slot, reason, quarry.source_heads[reason] != nil);
        const head = quarry.source_heads[reason];
        if (head == nil or quarry.sources.items[head].wait_serial > self.wake_through[reason]) self.linkSourceWake(slot, reason, false);
        quarry.appendIndex(source_index);
        quarry.awake.set(quarry.sources.items[source_index].material);
        self.moveQuarry(slot, .ready);
    }

    fn linkSourceQuarry(self: *Scheduler, slot: u32, reason: usize, linked: bool) void {
        const was_linked = self.quarries.items[slot].source_links[reason].linked;
        if (was_linked and !linked) self.source_quarry_counts[reason] -= 1;
        if (!was_linked and linked) self.source_quarry_counts[reason] += 1;
        self.linkAuxiliary(slot, reason, "source_links", &self.source_queues[reason], linked);
    }

    fn linkSourceWake(self: *Scheduler, slot: u32, reason: usize, linked: bool) void {
        self.linkAuxiliary(slot, reason, "source_wake_links", &self.source_wake_queues[reason], linked);
    }

    fn linkAuxiliary(self: *Scheduler, slot: u32, reason: usize, comptime field: []const u8, queue: *Queue, linked: bool) void {
        const link = &@field(self.quarries.items[slot], field)[reason];
        if (link.linked) {
            if (link.previous != nil) @field(self.quarries.items[link.previous], field)[reason].next = link.next else queue.head = link.next;
            if (link.next != nil) @field(self.quarries.items[link.next], field)[reason].previous = link.previous else queue.tail = link.previous;
        }
        link.* = .{};
        if (!linked) return;
        link.* = .{ .linked = true, .previous = queue.tail };
        if (queue.tail != nil) @field(self.quarries.items[queue.tail], field)[reason].next = slot else queue.head = slot;
        queue.tail = slot;
    }

    fn recordSourceFailure(self: *Scheduler, slot: u32, source_index: u32, err: anyerror) void {
        const quarry = &self.quarries.items[slot];
        const source = &quarry.sources.items[source_index];
        if (source.failure == null) {
            source.failure_previous = quarry.failure_tail;
            if (quarry.failure_tail != nil) quarry.sources.items[quarry.failure_tail].failure_next = source_index else quarry.failure_head = source_index;
            quarry.failure_tail = source_index;
            quarry.failure_count += 1;
            self.stats.outstanding_failures += 1;
            if (!quarry.failure_link.linked) self.linkFailureQuarry(slot, true);
        }
        source.failure = err;
    }

    fn clearSourceFailure(self: *Scheduler, slot: u32, source_index: u32) void {
        const quarry = &self.quarries.items[slot];
        const source = &quarry.sources.items[source_index];
        if (source.failure == null) return;
        if (source.failure_previous != nil) quarry.sources.items[source.failure_previous].failure_next = source.failure_next else quarry.failure_head = source.failure_next;
        if (source.failure_next != nil) quarry.sources.items[source.failure_next].failure_previous = source.failure_previous else quarry.failure_tail = source.failure_previous;
        source.failure = null;
        source.failure_previous = nil;
        source.failure_next = nil;
        quarry.failure_count -= 1;
        self.stats.outstanding_failures -= 1;
        if (quarry.failure_head == nil) self.linkFailureQuarry(slot, false);
    }

    fn linkFailureQuarry(self: *Scheduler, slot: u32, linked: bool) void {
        const link = &self.quarries.items[slot].failure_link;
        const queue = &self.failure_quarries;
        if (link.linked) {
            if (link.previous != nil) self.quarries.items[link.previous].failure_link.next = link.next else queue.head = link.next;
            if (link.next != nil) self.quarries.items[link.next].failure_link.previous = link.previous else queue.tail = link.previous;
        }
        link.* = .{};
        if (!linked) return;
        link.* = .{ .linked = true, .previous = queue.tail };
        if (queue.tail != nil) self.quarries.items[queue.tail].failure_link.next = slot else queue.head = slot;
        queue.tail = slot;
    }

    fn moveQuarry(self: *Scheduler, slot: u32, target: Wait) void {
        const quarry = &self.quarries.items[slot];
        if (quarry.queue == target) return;
        if (quarry.queue != .idle) {
            const queue = &self.queues[@backingInt(quarry.queue)];
            if (quarry.previous != nil) self.quarries.items[quarry.previous].next = quarry.next else queue.head = quarry.next;
            if (quarry.next != nil) self.quarries.items[quarry.next].previous = quarry.previous else queue.tail = quarry.previous;
        }
        quarry.queue = target;
        if (target == .ready) quarry.ready_stamp_ms = self.ready_stamp_ms;
        quarry.previous = nil;
        quarry.next = nil;
        if (target == .idle) return;
        const queue = &self.queues[@backingInt(target)];
        quarry.previous = queue.tail;
        if (queue.tail != nil) self.quarries.items[queue.tail].next = slot else queue.head = slot;
        queue.tail = slot;
        if (target != .ready) {
            self.wait_serial +|= 1;
            quarry.wait_serial = self.wait_serial;
        }
    }

    fn moveDestination(self: *Scheduler, slot: u32, target: DestinationQueue) void {
        const destination = &self.destinations[slot];
        if (destination.queue == target) return;
        if (destination.queue != .idle) {
            const queue = if (destination.queue == .ready) &self.destination_ready else &self.destination_retry;
            if (destination.previous != nil) self.destinations[destination.previous].next = destination.next else queue.head = destination.next;
            if (destination.next != nil) self.destinations[destination.next].previous = destination.previous else queue.tail = destination.previous;
        }
        destination.queue = target;
        if (target == .ready) destination.ready_stamp_ms = self.ready_stamp_ms;
        destination.previous = nil;
        destination.next = nil;
        if (target == .idle) return;
        const queue = if (target == .ready) &self.destination_ready else &self.destination_retry;
        destination.previous = queue.tail;
        if (queue.tail != nil) self.destinations[queue.tail].next = slot else queue.head = slot;
        queue.tail = slot;
        if (target == .retry) {
            self.wait_serial +|= 1;
            destination.wait_serial = self.wait_serial;
        }
    }
};

const TestWorld = struct {
    const a = std.testing.allocator;
    const Fault = struct { cell: zones.Cell, err: anyerror, transient: bool };
    zones_state: zones.State = .init(.{ 8192, 8192, 128 }),
    warehouse_state: warehouses.State = .init(1, .{ 8192, 8192, 128 }),
    scheduler: Scheduler,
    cache: supply.Cache = .{},
    blocked: ?zones.Id = null,
    hungry: ?zones.Id = null,
    source_failures: [2]?Fault = @splat(null),

    fn init() !TestWorld {
        return .{ .scheduler = try .init(a, 8) };
    }
    fn deinit(self: *TestWorld) void {
        self.cache.deinit(a);
        self.scheduler.deinit(a);
        self.warehouse_state.deinit(a);
        self.zones_state.deinit(a);
    }
    fn quarry(self: *TestWorld, cell: zones.Cell, width: u32, material: Material) !zones.Record {
        var cells: std.ArrayList(zones.SourceCell) = .empty;
        defer cells.deinit(a);
        for (0..width) |offset| try cells.append(a, .{ .cell = .{ cell[0] + @as(u32, @intCast(offset)), cell[1], cell[2] }, .value = .{ .material = material } });
        return self.zones_state.register(a, .{ .min = cell, .size = .{ width, 1, 1 } }, .{}, cells.items);
    }
    fn warehouse(self: *TestWorld, cell: zones.Cell, material: Material, width: i8) !warehouses.Record {
        const minimum = -@divTrunc(width - 1, 2);
        const record = try self.warehouse_state.register(a, .{ .origin = cell, .bounds = .{ .xmin = minimum, .ymin = minimum, .xmax = minimum + width - 1, .ymax = minimum + width - 1 } }, material);
        self.scheduler.warehouseChanged(record);
        return record;
    }
    fn retainOffer(self: *TestWorld, record: zones.Record, destination: warehouses.Identity, cells: []const zones.Cell) !void {
        std.debug.assert(record.id == self.scheduler.quarries.items.len + 1);
        var retained: Quarry = .{ .layer = cells[0][2], .scanned = true };
        errdefer retained.sources.deinit(a);
        for (cells) |cell| try retained.append(a, cell, outcome.forSource(self.zones_state.cellAt(cell).?.material).?.material);
        try self.scheduler.quarries.append(a, retained);
        retained.sources = .empty;
        self.scheduler.moveQuarry(@intCast(record.id - 1), .ready);
        const target = &self.scheduler.destinations[self.scheduler.by_destination.get(destination.id).?];
        try target.quarries.append(a, record.id);
        target.linked_through = self.scheduler.quarries.items.len;
    }
    fn accept(self: *TestWorld, start: jobs.Start) Attempt {
        if (self.blocked == start.quarry) return .read;
        const selected = (self.cache.select(a, &self.zones_state, &self.warehouse_state, start.quarry, start.cell) catch |err| return .{ .retry = err }) orelse return .no_destination;
        if (self.hungry == start.quarry) return .no_food;
        for (self.source_failures) |fault| if (fault) |failure| {
            if (std.meta.eql(failure.cell, start.cell)) return if (failure.transient) .{ .retry = failure.err } else .{ .failed = failure.err };
        };
        const value = self.zones_state.cellAt(start.cell).?;
        const extraction = jobs.extractionMilliseconds(value.material).?;
        if (self.warehouse_state.delivery_state.records.count() >= self.warehouse_state.delivery_state.record_limit) return .capacity;
        const delivery = self.warehouse_state.prepareQuarryDelivery(a, start.id, .{ .world_session = 1, .kind = .quarry, .id = start.quarry, .lifetime = start.quarry }, selected.destination, selected.material, .{
            .source_cell = start.cell,
            .source_material = value.material,
            .endpoint = selected.endpoint,
            .actual_start_ms = 0,
            .assigned_start_ms = 0,
            .extraction_due_ms = extraction,
            .arrival_due_ms = extraction + selected.haul.milliseconds,
            .haul_ms = selected.haul.milliseconds,
            .food_cost = jobs.foodCost(selected.haul.food),
        }) catch |err| return if (err == error.OutOfMemory) .{ .retry = err } else .{ .failed = err };
        std.debug.assert(self.zones_state.removeCell(start.cell));
        self.warehouse_state.commitQuarryDelivery(delivery);
        self.scheduler.warehouseChanged(self.warehouse_state.get(selected.destination).?);
        return .accepted;
    }
    fn turn(self: *TestWorld, allocator: std.mem.Allocator, budget: Budget) bool {
        return self.scheduler.run(allocator, &self.zones_state, &self.warehouse_state, budget, self, accept);
    }
    fn finishAll(self: *TestWorld) !void {
        while (self.warehouse_state.quarry_work.peek()) |event| {
            const delivery = self.warehouse_state.delivery_state.records.get(event.id).?;
            _ = try self.warehouse_state.advanceQuarryEvent(event, std.math.maxInt(u64));
            self.warehouse_state.quarry_work.pop();
            if (event.kind == .extraction) self.scheduler.wakeQuarry(delivery.intent.source.id, false);
            self.scheduler.wakeWaiters(.capacity);
        }
    }
    fn idle(self: *TestWorld, budget: Budget) !void {
        for (0..10_000) |_| {
            if (!self.scheduler.ready(&self.zones_state)) return;
            _ = self.turn(a, budget);
        }
        return error.SchedulerDidNotIdle;
    }
};

test "quarry food shortfall parks the source until its own payment wake" {
    var world = try TestWorld.init();
    defer world.deinit();
    const first = try world.quarry(.{ 400, 400, 20 }, 1, .stone);
    const second = try world.quarry(.{ 800, 800, 20 }, 1, .stone);
    const first_destination = try world.warehouse(.{ 410, 400, 20 }, .crushed_stone, 1);
    _ = try world.warehouse(.{ 810, 800, 20 }, .crushed_stone, 1);
    world.hungry = first.id;
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(u16, 0), world.warehouse_state.get(first_destination.identity).?.incoming);
    try std.testing.expect(world.zones_state.cellAt(first.bounds.min) != null);
    try std.testing.expect(world.zones_state.cellAt(second.bounds.min) == null);

    world.hungry = null;
    world.scheduler.wakeFood(second.id);
    try std.testing.expect(!world.scheduler.ready(&world.zones_state));
    world.scheduler.wakeFood(first.id);
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(u16, 1), world.warehouse_state.get(first_destination.identity).?.incoming);
}

test "quarry ready offers visit one local edge without extracting and apply real attempts through ordinary source waits" {
    var world = try TestWorld.init();
    defer world.deinit();
    const quarry = try world.quarry(.{ 450, 450, 20 }, 2, .stone);
    const destination = try world.warehouse(.{ 500, 450, 20 }, .crushed_stone, 1);
    try world.warehouse_state.getPtr(destination.identity).?.put(.crushed_stone, 3);
    world.scheduler.warehouseChanged(world.warehouse_state.get(destination.identity).?);
    const first = quarry.bounds.min;
    const second: zones.Cell = .{ first[0] + 1, first[1], first[2] };
    try world.retainOffer(quarry, destination.identity, &.{ first, second });

    var query: OfferQuery = .{ .destination = destination.identity };
    const offered = world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query).candidate;
    try std.testing.expect(world.scheduler.readyOffer(&world.zones_state, &world.warehouse_state, offered, destination.identity));
    try std.testing.expectEqual(first, offered.cell);
    try std.testing.expectEqual(@as(usize, 1), query.cursor);
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.offer_examinations);
    try std.testing.expectEqual(@as(u64, 0), world.scheduler.stats.attempts);
    try std.testing.expectEqual(@as(u64, 1), world.warehouse_state.delivery_state.next_id);
    try std.testing.expectEqual(@as(u16, 0), world.warehouse_state.get(destination.identity).?.incoming);
    try std.testing.expectEqual(@as(u32, 0), world.warehouse_state.quarry_work.get(quarry.id).extracting);
    try std.testing.expect(world.zones_state.cellAt(first) != null);
    try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));

    world.blocked = quarry.id;
    const blocked = world.accept(offered);
    try std.testing.expectEqual(Attempt.read, blocked);
    try std.testing.expect(world.scheduler.applyOfferAttempt(TestWorld.a, &world.zones_state, offered, blocked));
    try std.testing.expect(!world.scheduler.readyOffer(&world.zones_state, &world.warehouse_state, offered, destination.identity));
    try std.testing.expect(world.scheduler.revisitAdvancedOffer(&world.zones_state, &world.warehouse_state, &query, offered));
    try std.testing.expectEqual(@as(usize, 0), query.cursor);
    const healthy = world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query).candidate;
    try std.testing.expectEqual(second, healthy.cell);
    world.blocked = null;
    const accepted = world.accept(healthy);
    try std.testing.expectEqual(Attempt.accepted, accepted);
    try std.testing.expect(world.scheduler.applyOfferAttempt(TestWorld.a, &world.zones_state, healthy, accepted));
    try std.testing.expect(!world.scheduler.applyOfferAttempt(TestWorld.a, &world.zones_state, healthy, accepted));
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.read_blocks);
    try std.testing.expectEqual(@as(u16, 1), world.warehouse_state.get(destination.identity).?.incoming);
    try std.testing.expect(world.zones_state.cellAt(first) != null);
    try std.testing.expect(world.zones_state.cellAt(second) == null);
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));

    // A later completed read wakes the same retained source through its
    // ordinary queue after new demand opens; the offer consumed no promise.
    try world.finishAll();
    _ = try world.warehouse_state.getPtr(destination.identity).?.take(1);
    world.scheduler.warehouseChanged(world.warehouse_state.get(destination.identity).?);
    world.scheduler.wakeWaiters(.read);
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.starts);
    try std.testing.expect(world.zones_state.cellAt(first) == null);
    try world.warehouse_state.validate(TestWorld.a);
}

test "quarry offer continuation does not revisit an unchanged paused stopped capacity or extraction slot wait" {
    for ([_]Attempt{ .paused, .stopped, .capacity, .no_slot, .arrival_pending }) |result| {
        var world = try TestWorld.init();
        defer world.deinit();
        const quarry = try world.quarry(.{ 450, 450, 20 }, 2, .stone);
        const destination = try world.warehouse(.{ 500, 450, 20 }, .crushed_stone, 1);
        try world.warehouse_state.getPtr(destination.identity).?.put(.crushed_stone, 3);
        world.scheduler.warehouseChanged(world.warehouse_state.get(destination.identity).?);
        const next: zones.Cell = .{ quarry.bounds.min[0] + 1, quarry.bounds.min[1], quarry.bounds.min[2] };
        try world.retainOffer(quarry, destination.identity, &.{ quarry.bounds.min, next });
        var query: OfferQuery = .{ .destination = destination.identity };
        const first = world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query).candidate;
        try std.testing.expect(world.scheduler.applyOfferAttempt(TestWorld.a, &world.zones_state, first, result));
        try std.testing.expect(!world.scheduler.revisitAdvancedOffer(&world.zones_state, &world.warehouse_state, &query, first));
        try std.testing.expectEqual(@as(usize, 1), query.cursor);
        try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
        try std.testing.expect(world.zones_state.cellAt(quarry.bounds.min) != null);
        try std.testing.expectEqual(@as(u64, 0), world.scheduler.stats.starts);
    }
}

test "quarry ready offers skip unknown blocked stopped occupied and stale sources and only cover a normal last unit" {
    var world = try TestWorld.init();
    defer world.deinit();
    const quarry = try world.quarry(.{ 450, 450, 20 }, 1, .stone);
    const destination = try world.warehouse(.{ 500, 450, 20 }, .crushed_stone, 1);
    const target = world.warehouse_state.getPtr(destination.identity).?;
    try target.put(.crushed_stone, 3);
    world.scheduler.warehouseChanged(target.*);
    var query: OfferQuery = .{ .destination = destination.identity };
    try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    try world.retainOffer(quarry, destination.identity, &.{quarry.bounds.min});
    for ([_]Wait{ .idle, .read, .retry, .capacity, .failed }) |wait| {
        world.scheduler.moveQuarry(0, wait);
        query.cursor = 0;
        try std.testing.expectEqual(OfferStep.skipped, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    }
    world.scheduler.moveQuarry(0, .ready);
    _ = try world.zones_state.setEnabled(quarry.id, false);
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.skipped, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    _ = try world.zones_state.setEnabled(quarry.id, true);
    try world.warehouse_state.quarry_work.prepare(TestWorld.a, quarry.id);
    world.warehouse_state.quarry_work.counts.putAssumeCapacity(quarry.id, .{ .extracting = 1 });
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.skipped, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    _ = world.warehouse_state.quarry_work.counts.remove(quarry.id);
    for ([_]warehouses.Role{ .providing, .requesting }) |role| {
        _ = try target.setRole(role);
        query.cursor = 0;
        try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    }
    _ = try target.setRole(.normal);
    _ = try target.take(1);
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    try target.put(.crushed_stone, 1);
    _ = try target.setEnabled(false);
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    _ = try target.setEnabled(true);
    const limit = world.warehouse_state.delivery_state.record_limit;
    world.warehouse_state.delivery_state.record_limit = 0;
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.done, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
    world.warehouse_state.delivery_state.record_limit = limit;
    try std.testing.expect(world.zones_state.removeCell(quarry.bounds.min));
    query.cursor = 0;
    try std.testing.expectEqual(OfferStep.skipped, world.scheduler.readyOfferStep(&world.zones_state, &world.warehouse_state, &query));
}

test "quarry arrival arbitration yields retain the concrete source and charge an external dispatch against the turn" {
    var world = try TestWorld.init();
    defer world.deinit();
    const quarry = try world.quarry(.{ 450, 450, 20 }, 1, .stone);
    const destination = try world.warehouse(.{ 500, 450, 20 }, .crushed_stone, 1);
    try world.retainOffer(quarry, destination.identity, &.{quarry.bounds.min});
    const Context = struct {
        calls: usize = 0,
        fn start(self: *@This(), _: jobs.Start) Attempt {
            self.calls += 1;
            return .arrival_dispatched;
        }
    };
    var context: Context = .{};
    _ = world.scheduler.run(TestWorld.a, &world.zones_state, &world.warehouse_state, .{ .examinations = 128, .starts = 1 }, &context, Context.start);
    try std.testing.expectEqual(@as(usize, 1), context.calls);
    try std.testing.expectEqual(@as(usize, 1), world.scheduler.stats.max_turn_starts);
    try std.testing.expectEqual(@as(u64, 0), world.scheduler.stats.starts);
    try std.testing.expect(world.scheduler.quarries.items[0].heads[materialIndex(.crushed_stone)] != nil);
    const start: jobs.Start = .{ .id = 1, .quarry = quarry.id, .cell = quarry.bounds.min };
    try std.testing.expect(world.scheduler.applyOfferAttempt(TestWorld.a, &world.zones_state, start, .arrival_pending));
    try std.testing.expectEqual(Wait.ready, world.scheduler.quarries.items[0].queue);
    try std.testing.expect(world.zones_state.cellAt(quarry.bounds.min) != null);
}

test "quarry ordinary indivisible arrival lookups charge their real work and yield before another lookup" {
    var world = try TestWorld.init();
    defer world.deinit();
    const quarry = try world.quarry(.{ 450, 450, 20 }, 1, .stone);
    const destination = try world.warehouse(.{ 500, 450, 20 }, .crushed_stone, 1);
    try world.retainOffer(quarry, destination.identity, &.{quarry.bounds.min});
    const Context = struct {
        scheduler: *Scheduler,
        calls: usize = 0,
        fn start(self: *@This(), _: jobs.Start) Attempt {
            self.calls += 1;
            self.scheduler.chargeArrivalLookup(1024);
            return .arrival_pending;
        }
    };
    var context: Context = .{ .scheduler = &world.scheduler };
    const budget: Budget = .{ .examinations = 17, .starts = 1 };
    _ = world.scheduler.run(TestWorld.a, &world.zones_state, &world.warehouse_state, budget, &context, Context.start);
    try std.testing.expectEqual(@as(usize, 1), context.calls);
    try std.testing.expectEqual(@as(u64, 1024), world.scheduler.stats.arrival_lookup_examinations);
    try std.testing.expectEqual(@as(usize, 1024), world.scheduler.stats.max_turn_arrival_lookup_examinations);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
    _ = world.scheduler.run(TestWorld.a, &world.zones_state, &world.warehouse_state, budget, &context, Context.start);
    try std.testing.expectEqual(@as(usize, 2), context.calls);
    try std.testing.expectEqual(@as(u64, 2048), world.scheduler.stats.arrival_lookup_examinations);
}

test "automatic quarry overload samples individual FIFO age without ageing blocked waits or healthy turnover" {
    const a = std.testing.allocator;
    var scheduler = try Scheduler.init(a, 1);
    defer scheduler.deinit(a);
    try scheduler.quarries.append(a, .{});
    try scheduler.quarries.append(a, .{});
    scheduler.ready_stamp_ms = 100;
    scheduler.moveQuarry(0, .ready);
    scheduler.ready_stamp_ms = 200;
    scheduler.moveQuarry(1, .ready);
    scheduler.wakeQuarry(1, false); // Coalescing cannot rejuvenate an old entry.
    try std.testing.expectEqual(@as(?u64, 100), scheduler.oldestReadyStamp());
    scheduler.moveQuarry(0, .idle);
    scheduler.moveQuarry(0, .ready); // A completed processing opportunity does.
    try std.testing.expectEqual(@as(?u64, 200), scheduler.oldestReadyStamp());
    scheduler.moveQuarry(1, .capacity);
    scheduler.moveQuarry(0, .read);
    try std.testing.expectEqual(@as(?u64, null), scheduler.oldestReadyStamp());
    scheduler.ready_stamp_ms = 300;
    scheduler.moveDestination(0, .ready);
    try std.testing.expectEqual(@as(?u64, 300), scheduler.oldestReadyStamp());
    scheduler.ready_stamp_ms = 400;
    scheduler.moveDestination(0, .idle);
    scheduler.moveDestination(0, .ready);
    try std.testing.expectEqual(@as(?u64, 400), scheduler.oldestReadyStamp());
    scheduler.moveDestination(0, .retry);
    try std.testing.expectEqual(@as(?u64, null), scheduler.oldestReadyStamp());
}

test "automatic quarry scheduler budgets discovery and starts and rotates hot cold and quiet regions" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.quarry(.{ 430, 430, 20 }, 100, .stone);
    world.blocked = 1;
    for (0..64) |index| _ = try world.quarry(.{ 450 + @as(u32, @intCast(index % 8)) * 2, 450 + @as(u32, @intCast(index / 8)) * 2, 20 }, 1, .stone);
    const quiet = try world.quarry(.{ 540, 520, 20 }, 1, .coal);
    _ = try world.warehouse(.{ 500, 500, 40 }, .crushed_stone, 4);
    _ = try world.warehouse(.{ 550, 520, 40 }, .coal, 1);
    const budget: Budget = .{ .examinations = 32, .starts = 2 };
    try world.idle(budget);
    try std.testing.expect(world.zones_state.cellAt(quiet.bounds.min) == null);
    for (world.scheduler.quarries.items[1..]) |quarry| try std.testing.expect(quarry.scanned);
    try std.testing.expectEqual(@as(u64, 65), world.scheduler.stats.starts);
    try std.testing.expect(world.scheduler.stats.read_blocks >= 1);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
    try std.testing.expect(world.scheduler.stats.max_turn_starts <= budget.starts);
    const idle = world.scheduler.stats;
    for (0..100) |_| _ = world.turn(TestWorld.a, budget);
    try std.testing.expectEqualDeep(idle, world.scheduler.stats);
    // A completed cold read wakes its own retained source after demand is opened.
    try world.finishAll();
    const destination = world.warehouse_state.records.getPtr(1).?;
    _ = try destination.take(1);
    world.scheduler.warehouseChanged(destination.*);
    world.blocked = null;
    world.scheduler.wakeWaiters(.read);
    try world.idle(budget);
    try std.testing.expect(world.scheduler.stats.starts > idle.starts);
    try world.warehouse_state.validate(TestWorld.a);
}

test "automatic quarry scheduler retains failed allocations without polling or losing sources" {
    for (0..7) |failure_index| {
        var world = try TestWorld.init();
        defer world.deinit();
        const quarry = try world.quarry(.{ 450, 450, 20 }, 2, .stone);
        _ = try world.warehouse(.{ 500, 500, 40 }, .crushed_stone, 1);
        var failing = std.testing.FailingAllocator.init(TestWorld.a, .{ .fail_index = failure_index });
        var requested_retry = false;
        for (0..1000) |_| {
            if (!world.scheduler.ready(&world.zones_state)) break;
            requested_retry = world.turn(failing.allocator(), .{}) or requested_retry;
        }
        try std.testing.expect(!world.scheduler.ready(&world.zones_state));
        const waiting = world.scheduler.stats;
        for (0..10) |_| _ = world.turn(failing.allocator(), .{});
        try std.testing.expectEqualDeep(waiting, world.scheduler.stats);
        if (requested_retry) world.scheduler.retryFailures();
        try world.idle(.{});
        try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.starts);
        const remaining = @intFromBool(world.zones_state.cellAt(quarry.bounds.min) != null) + @as(u32, @intFromBool(world.zones_state.cellAt(.{ 451, 450, 20 }) != null));
        try std.testing.expectEqual(@as(u32, 1), remaining);
        try std.testing.expectEqual(@as(u16, 1), world.warehouse_state.records.get(1).?.incoming);
    }
}

test "automatic quarry scheduler converges when destination material and registrations change during bounded linking" {
    var world = try TestWorld.init();
    defer world.deinit();
    for (0..80) |index| _ = try world.quarry(.{ 450 + @as(u32, @intCast(index % 10)) * 2, 450 + @as(u32, @intCast(index / 10)) * 2, 20 }, 1, .stone);
    const budget: Budget = .{ .examinations = 16, .starts = 1 };
    try world.idle(budget);
    const destination = try world.warehouse(.{ 500, 500, 40 }, .coal, 1);
    for (0..3) |_| _ = world.turn(TestWorld.a, budget);
    const record = world.warehouse_state.getPtr(destination.identity).?;
    _ = try record.setEnabled(false);
    _ = try record.changeMaterial(.crushed_stone);
    _ = try record.setEnabled(true);
    world.scheduler.warehouseChanged(record.*);
    const quiet = try world.quarry(.{ 510, 510, 20 }, 1, .clay);
    _ = try world.warehouse(.{ 520, 520, 40 }, .clay, 1);
    try world.idle(budget);
    try std.testing.expectEqual(@as(u64, 5), world.scheduler.stats.starts);
    try std.testing.expect(world.zones_state.cellAt(quiet.bounds.min) == null);
    const blocked = world.scheduler.stats;
    // New demand repeatedly arrives before a fanout finishes. Every retained
    // neighbor still receives its turn; completed discovery is never restarted.
    for (0..80) |_| {
        try world.finishAll();
        const current = world.warehouse_state.getPtr(destination.identity).?;
        if (current.stock != 0) _ = try current.take(1);
        world.scheduler.warehouseChanged(current.*);
        _ = world.turn(TestWorld.a, budget);
    }
    try world.idle(budget);
    for (world.scheduler.quarries.items[0..80]) |quarry| try std.testing.expect(quarry.heads[materialIndex(.crushed_stone)] == nil);
    try std.testing.expectEqual(@as(u64, 81), world.scheduler.stats.starts);
    try std.testing.expectEqual(blocked.layer_cells, world.scheduler.stats.layer_cells);
    try world.warehouse_state.validate(TestWorld.a);
}

test "automatic quarry failing sources yield to same-material and different-material peers and release exhausted storage" {
    var world = try TestWorld.init();
    defer world.deinit();
    const cells = [_]zones.SourceCell{
        .{ .cell = .{ 450, 450, 20 }, .value = .{ .material = .stone } },
        .{ .cell = .{ 451, 450, 20 }, .value = .{ .material = .clay } },
        .{ .cell = .{ 452, 450, 20 }, .value = .{ .material = .stone } },
        .{ .cell = .{ 453, 450, 20 }, .value = .{ .material = .clay } },
    };
    _ = try world.zones_state.register(TestWorld.a, .{ .min = cells[0].cell, .size = .{ 20, 1, 1 } }, .{}, &cells);
    _ = try world.warehouse(.{ 500, 500, 40 }, .crushed_stone, 1);
    _ = try world.warehouse(.{ 510, 500, 40 }, .clay, 1);
    world.source_failures = .{
        .{ .cell = cells[0].cell, .err = error.ChecksumMismatch, .transient = false },
        .{ .cell = cells[1].cell, .err = error.Io, .transient = true },
    };
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(u16, 1), world.warehouse_state.records.get(1).?.incoming);
    try std.testing.expectEqual(@as(u16, 1), world.warehouse_state.records.get(2).?.incoming);
    try std.testing.expectEqual(@as(usize, 2), world.scheduler.stats.outstanding_failures);
    try std.testing.expectEqual(error.ChecksumMismatch, world.scheduler.currentError().?);
    const stalled = world.scheduler.stats;
    for (0..50) |_| _ = world.turn(TestWorld.a, .{});
    try std.testing.expectEqualDeep(stalled, world.scheduler.stats);
    world.scheduler.retryFailures();
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.starts);
    const failed_retry = world.scheduler.stats;
    for (0..50) |_| _ = world.turn(TestWorld.a, .{});
    try std.testing.expectEqualDeep(failed_retry, world.scheduler.stats);
    world.source_failures[1] = null;
    world.scheduler.retryFailures();
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 3), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(usize, 1), world.scheduler.stats.outstanding_failures);
    try std.testing.expectEqual(error.ChecksumMismatch, world.scheduler.currentError().?);
    world.source_failures[0] = null;
    world.scheduler.wakeQuarry(1, true);
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 4), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(usize, 0), world.scheduler.stats.outstanding_failures);
    try std.testing.expectEqual(null, world.scheduler.currentError());
    try std.testing.expectEqual(@as(usize, 0), world.scheduler.quarries.items[0].sources.capacity);
    try world.warehouse_state.validate(TestWorld.a);
}

test "automatic quarry index allocation pressure still admits already retained healthy cells" {
    var world = try TestWorld.init();
    defer world.deinit();
    const quarry = try world.quarry(.{ 450, 450, 20 }, 20, .stone);
    _ = try world.warehouse(.{ 500, 500, 40 }, .crushed_stone, 1);
    // Retain one valid discovery prefix, then fail its next growth allocation.
    var prefix: Quarry = .{ .layer = 20, .scan = 1 };
    try prefix.sources.ensureTotalCapacityPrecise(TestWorld.a, 1);
    try prefix.append(TestWorld.a, quarry.bounds.min, .crushed_stone);
    world.scheduler.quarries.append(TestWorld.a, prefix) catch |err| {
        prefix.sources.deinit(TestWorld.a);
        return err;
    };
    world.scheduler.moveQuarry(0, .ready);
    var failing = std.testing.FailingAllocator.init(TestWorld.a, .{ .fail_index = 0 });
    try std.testing.expect(world.turn(failing.allocator(), .{}));
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.starts);
    try std.testing.expectEqual(null, world.zones_state.cellAt(quarry.bounds.min));
    const waiting = world.scheduler.stats;
    for (0..20) |_| _ = world.turn(failing.allocator(), .{});
    try std.testing.expectEqualDeep(waiting, world.scheduler.stats);
    world.scheduler.retryFailures();
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 4), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(u16, 4), world.warehouse_state.records.get(1).?.incoming);
    try world.warehouse_state.validate(TestWorld.a);
}
