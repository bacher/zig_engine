//! Rebuildable workbench freight opportunities. Inventory, reservations and
//! the departure deadline remain in the authority's production record.
const std = @import("std");
const workbenches = @import("workbench_registration.zig");
const warehouses = @import("warehouse_state.zig");
const warehouse_hauls = @import("warehouse_haul_scheduler.zig");
const jobs = @import("workbench_jobs.zig");
const production = @import("workbench_production.zig");
const geometry = @import("supply_geometry.zig");
const Time = @import("world_clock.zig").Time;
const BlockType = @import("block_rules.zig").BlockType;
const Entry = workbenches.Entry;
const Identity = warehouses.Identity;
const Cell = geometry.Cell;

pub const StockStart = struct { source: Identity, bench: Identity, material: BlockType };
pub const StockCandidate = struct { start: StockStart };
pub const StockQuery = struct { source: Identity, cursor: usize = 0 };
pub const StockStep = union(enum) { candidate: StockCandidate, skipped, done };
pub const StockPreference = union(enum) { preferred: StockCandidate, rejected: StockCandidate, pending };
pub const Outbound = struct { entry: *Entry, destination: Identity, index: usize, arrival_ms: u64 };
pub const CompetitionStep = union(enum) { pending, direct_pending, earlier: Outbound, ready };
pub const Attempt = union(enum) { accepted, changed, capacity, retry: anyerror, no_food, food_pending, failed: anyerror };
pub const Gate = struct {
    context: *anyopaque,
    input: *const fn (*anyopaque, Identity, BlockType) bool,
    output: *const fn (*anyopaque, Identity) bool,
};
pub const Payment = union(enum) {
    unlimited,
    limited: u64,
    local: struct {
        context: *anyopaque,
        can_pay: *const fn (*anyopaque, Identity, u64) bool,
        revision: u64 = 0,
    },

    fn canPay(self: Payment, source: Identity, cost: u64) bool {
        return switch (self) {
            .unlimited => true,
            .limited => |balance| balance >= cost,
            .local => |local| local.can_pay(local.context, source, cost),
        };
    }
};
pub const Stats = struct { starts: u64 = 0, examinations: u64 = 0 };
const Queue = @FieldType(Entry, "freight_queue");

const freight_materials = blk: {
    var materials: std.EnumSet(BlockType) = .empty;
    for (std.enums.values(production.RecipeId)) |id| {
        const recipe = id.recipe();
        for (recipe.inputs) |input| materials.insert(input.material);
        for (recipe.products) |product| materials.insert(product.material);
    }
    var result: [materials.count()]BlockType = undefined;
    var iterator = materials.iterator();
    for (&result) |*material| material.* = iterator.next().?;
    break :blk result;
};
const Revisions = [freight_materials.len]u64;
const Materials = [production.buffer_capacity]BlockType;
const NearbyWarehouse = struct {
    identity: Identity,
    distance: u128,

    fn less(a: NearbyWarehouse, b: NearbyWarehouse) bool {
        return a.distance < b.distance or (a.distance == b.distance and warehouses.balance.identityLess(a.identity, b.identity));
    }
};
const Nearest = struct {
    reach: geometry.Range,
    centres: warehouses.balance.Query,
    best: ?NearbyWarehouse = null,
};
const RouteSearch = struct {
    materials: Materials = @splat(.none),
    position: usize = 0,
    revision: u64 = 0,
    lookup: ?Nearest = null,
    chosen: ?NearbyWarehouse = null,
    after: ?NearbyWarehouse = null,
    food_shortfall: bool = false,
    direct_blocked: bool = false,

    fn more(self: *const RouteSearch) bool {
        return self.position < self.materials.len and self.materials[self.position] != .none;
    }

    fn skipForFood(self: *RouteSearch, route: NearbyWarehouse) void {
        self.food_shortfall = true;
        self.after = route;
        self.chosen = null;
        self.lookup = null;
    }
};

pub const Plan = struct {
    inbound: RouteSearch = .{},
    outbound: RouteSearch = .{},
    next: jobs.Direction = .outbound,
    food: Payment = .unlimited,
    earlier_warehouse: ?warehouse_hauls.EarlierWarehouse = null,

    pub fn direction(self: *Plan) ?jobs.Direction {
        const inbound = self.inbound.more();
        const outbound = self.outbound.more() and !self.outbound.direct_blocked;
        if (inbound and outbound) {
            const first = self.next;
            self.next = if (first == .inbound) .outbound else .inbound;
            return first;
        }
        if (inbound) return .inbound;
        if (outbound) return .outbound;
        return null;
    }

    pub fn waitsForDirect(self: *const Plan) bool {
        return self.inbound.direct_blocked or self.outbound.direct_blocked;
    }

    pub fn waitsForFood(self: *const Plan) bool {
        return self.inbound.food_shortfall or self.outbound.food_shortfall;
    }
};

pub const RouteStep = union(enum) { pending, inbound: StockCandidate, outbound: Outbound };

// A reach query intersects at most three 128 m buckets along each axis.
// A partial bucket at the wrapped seam can add one more X bucket.
const span_per_bucket = workbenches.max_entries + 1;
const WarehouseWake = struct { identity: Identity, node: std.DoublyLinkedList.Node = .{} };
const WakeCursor = struct { source: Identity, position: usize = 0, revision: u64 };
const StockFoodWake = struct { source: Identity, through: u64 };

const Bucket = struct {
    entries: std.ArrayList(*Entry) = .empty,
    revision: u64 = 0,
    source_revisions: Revisions = @splat(0),
    receiver_revisions: Revisions = @splat(0),
    output_revisions: Revisions = @splat(0),
};

const CompetitionBucket = struct { count: usize = 0, revisions: Revisions = @splat(0) };
const BenchOffer = struct { bench: Identity, duration_ms: u64, food_cost: u64 };
const Competition = struct {
    target: Identity,
    material: BlockType,
    bucket_key: Cell,
    warehouse_revision: u64,
    output_revision: u64,
    links_revision: u64,
    food: Payment,
    position: usize = 0,
    best: ?BenchOffer = null,
    checking: ?struct {
        offer: BenchOffer,
        reach: geometry.Range,
        distance: u128,
        neighbours: warehouses.balance.Query,
    } = null,
    next_outbound: ?Time = null,
    complete: bool = false,
};

const StockVerifier = struct {
    candidate: StockCandidate,
    reach: geometry.Range,
    distance: u128,
    query: warehouses.balance.Query,
    food: Payment,
    invalidated: bool = false,

    fn nearer(self: *const StockVerifier, world: Cell, bench: workbenches.Geometry, record: warehouses.Record) bool {
        const source = self.candidate.start.source;
        if (record.identity.eql(source) or !record.enabled or record.stock == 0 or record.material != self.candidate.start.material or
            !self.reach.contains(geometry.warehouseCenter(world[0], record.geometry))) return false;
        const distance = jobs.bufferDistanceSquared(world, bench, record.geometry, .inbound) orelse return false;
        if (distance > self.distance or (distance == self.distance and !warehouses.balance.identityLess(record.identity, source))) return false;
        if (self.food == .unlimited) return true;
        const trip = jobs.route(world, bench, record.geometry, .inbound, 0) catch return false;
        return self.food.canPay(record.identity, trip.food_cost);
    }
};

fn cellAtCenter(center: geometry.Center) Cell {
    var result: Cell = undefined;
    for (center, &result) |coordinate, *cell| cell.* = @intCast(@divFloor(coordinate, 2));
    return result;
}

fn nearbyBuckets(world: Cell, center: geometry.Center) geometry.BucketRange {
    return geometry.BucketRange.init(world, center, jobs.reach(world[0], .{ .middle = .{ 0, 0, 0 }, .front = .north }).search_radius);
}

pub const Scheduler = struct {
    gate: ?Gate = null,
    storage: ?*const warehouses.State = null,
    benches: ?*const workbenches.State = null,
    buckets: std.AutoHashMapUnmanaged(Cell, Bucket) = .empty,
    links_revision: u64 = 0,
    stock_verifier: ?StockVerifier = null,
    food_wait_serial: u64 = 0,
    stock_food_wakes: std.AutoHashMapUnmanaged(u64, StockFoodWake) = .empty,
    wake_records: std.AutoHashMapUnmanaged(u64, WarehouseWake) = .empty,
    warehouse_wakes: std.DoublyLinkedList = .{},
    wake_cursor: ?WakeCursor = null,
    wake_first: bool = true,
    competition_buckets: std.AutoHashMapUnmanaged(Cell, CompetitionBucket) = .empty,
    competitions: std.AutoHashMapUnmanaged(u64, Competition) = .empty,
    plans: std.AutoHashMapUnmanaged(workbenches.Id, Plan) = .empty,
    availability_revision: u64 = 0,
    queues: std.EnumArray(Queue, std.DoublyLinkedList) = .initFill(.{}),
    deadlines: std.ArrayList(*Entry) = .empty,
    configured: usize = 0,
    stats: Stats = .{},

    pub fn bind(self: *Scheduler, storage: *const warehouses.State, benches: *const workbenches.State) void {
        self.storage = storage;
        self.benches = benches;
    }

    pub fn deinit(self: *Scheduler, allocator: std.mem.Allocator) void {
        var lists = self.buckets.valueIterator();
        while (lists.next()) |list| list.entries.deinit(allocator);
        self.buckets.deinit(allocator);
        self.deadlines.deinit(allocator);
        self.wake_records.deinit(allocator);
        self.stock_food_wakes.deinit(allocator);
        self.competitions.deinit(allocator);
        self.competition_buckets.deinit(allocator);
        self.plans.deinit(allocator);
    }

    pub fn add(self: *Scheduler, allocator: std.mem.Allocator, entry: *Entry) !void {
        if (self.storage) |storage| {
            if (self.wake_records.capacity() == 0) try self.wake_records.ensureTotalCapacity(allocator, @intCast(storage.record_limit));
            if (self.stock_food_wakes.capacity() == 0) try self.stock_food_wakes.ensureTotalCapacity(allocator, @intCast(storage.record_limit));
        }
        try self.deadlines.ensureTotalCapacity(allocator, self.configured + 1);
        const key = geometry.spatialBucket(entry.record.geometry.middle);
        const row = try self.buckets.getOrPut(allocator, key);
        if (!row.found_existing) row.value_ptr.* = .{};
        const items = &row.value_ptr.entries;
        errdefer {
            if (items.items.len == 0) _ = self.buckets.remove(key);
        }
        const index = items.items.len;
        try items.append(allocator, entry);
        self.configured += 1;
        entry.freight_bucket_index = index;
    }

    pub fn remove(self: *Scheduler, allocator: std.mem.Allocator, entry: *Entry) void {
        const index = entry.freight_bucket_index orelse return;
        self.move(entry, .idle);
        self.removeDeadline(entry);
        self.finishPlan(entry);
        const key = geometry.spatialBucket(entry.record.geometry.middle);
        const row = self.buckets.getPtr(key).?;
        _ = row.entries.swapRemove(index);
        if (index < row.entries.items.len) {
            row.entries.items[index].freight_bucket_index = index;
            self.links_revision +%= 1;
            row.revision = self.links_revision;
        }
        if (row.entries.items.len == 0) {
            row.entries.deinit(allocator);
            _ = self.buckets.remove(key);
        }
        entry.freight_bucket_index = null;
        self.configured -= 1;
    }

    /// One local receiver examination for a point source. A removal can move
    /// another entry behind the cursor, so restart that bucket on revision.
    pub fn pointReceiver(self: *const Scheduler, key: Cell, position: *usize, revision: *u64) ?*const Entry {
        const row = self.buckets.getPtr(key) orelse return null;
        if (row.revision != revision.*) {
            revision.* = row.revision;
            position.* = 0;
        }
        if (position.* >= row.entries.items.len) return null;
        const entry = row.entries.items[position.*];
        position.* += 1;
        return entry;
    }

    fn entries(self: *const Scheduler, key: Cell) []*Entry {
        return if (self.buckets.get(key)) |row| row.entries.items else &.{};
    }

    fn move(self: *Scheduler, entry: *Entry, queue: Queue) void {
        if (queue == .food) {
            self.food_wait_serial +|= 1;
            entry.freight_food_wait_serial = self.food_wait_serial;
        }
        if (entry.freight_queue == queue) return;
        if (entry.freight_queue != .idle) self.queues.getPtr(entry.freight_queue).remove(&entry.freight_node);
        entry.freight_node = .{};
        if (queue != .idle) self.queues.getPtr(queue).append(&entry.freight_node);
        entry.freight_queue = queue;
    }

    fn first(self: *const Scheduler, queue: Queue) ?*Entry {
        const node = self.queues.getPtrConst(queue).first orelse return null;
        return @alignCast(@fieldParentPtr("freight_node", node));
    }

    pub fn warehouseChanged(self: *Scheduler, record: warehouses.Record, previous: ?warehouses.Record) void {
        self.stockVerifierWarehouseChanged(record);
        self.warehouseAvailabilityChanged(previous, record);
        if (self.configured == 0 or !record.enabled or (record.stock == 0 and !receiverReady(record))) return;
        const wake = self.wake_records.getOrPutAssumeCapacity(record.identity.id);
        if (wake.found_existing) return;
        wake.value_ptr.* = .{ .identity = record.identity };
        self.warehouse_wakes.append(&wake.value_ptr.node);
    }

    pub fn warehouseRemoved(self: *Scheduler, identity_: Identity, record: ?warehouses.Record) void {
        self.warehouseAvailabilityChanged(record, null);
        if (self.stock_food_wakes.get(identity_.id)) |wake| if (wake.source.eql(identity_)) {
            _ = self.stock_food_wakes.remove(identity_.id);
        };
        if (self.competitions.fetchRemove(identity_.id)) |removed| {
            const key = removed.value.bucket_key;
            const region = self.competition_buckets.getPtr(key).?;
            region.count -= 1;
            if (region.count == 0) _ = self.competition_buckets.remove(key);
        }
        if (self.wake_records.getPtr(identity_.id)) |wake| {
            self.warehouse_wakes.remove(&wake.node);
            _ = self.wake_records.remove(identity_.id);
        }
        if (self.wake_cursor) |cursor| {
            if (cursor.source.eql(identity_)) self.wake_cursor = null;
        }
    }

    fn warehouseAvailabilityChanged(self: *Scheduler, previous: ?warehouses.Record, current: ?warehouses.Record) void {
        const old_source = warehouseMaterial(previous, .inbound);
        const new_source = warehouseMaterial(current, .inbound);
        const old_receiver = warehouseMaterial(previous, .outbound);
        const new_receiver = warehouseMaterial(current, .outbound);
        if (old_source == new_source and old_receiver == new_receiver) return;
        const storage = self.storage orelse return;
        const record = current orelse previous.?;
        const center = geometry.warehouseCenter(storage.world_size[0], record.geometry);
        self.availability_revision +%= 1;
        if (self.plans.count() != 0) {
            const nearby = nearbyBuckets(storage.world_size, center);
            for (0..nearby.len()) |i| if (self.buckets.getPtr(nearby.at(i))) |row| {
                if (old_source != new_source) markRevisions(&row.source_revisions, old_source, new_source, self.availability_revision);
                if (old_receiver != new_receiver) markRevisions(&row.receiver_revisions, old_receiver, new_receiver, self.availability_revision);
            };
        }
        // An alternative receiver can affect the contest only when both
        // receivers might lie within the same bench's range.
        if (old_receiver != new_receiver and self.competition_buckets.count() != 0) {
            const radius = 2 * jobs.reach(storage.world_size[0], .{ .middle = .{ 0, 0, 0 }, .front = .north }).search_radius;
            const nearby = geometry.BucketRange.init(storage.world_size, center, radius);
            for (0..nearby.len()) |i| if (self.competition_buckets.getPtr(nearby.at(i))) |row| {
                markRevisions(&row.revisions, old_receiver, new_receiver, self.availability_revision);
            };
        }
    }

    fn warehouseMaterial(record: ?warehouses.Record, direction: jobs.Direction) ?BlockType {
        const warehouse = record orelse return null;
        if (!warehouse.enabled) return null;
        return switch (direction) {
            .inbound => if (warehouse.stock != 0) warehouse.material else null,
            .outbound => if (receiverReady(warehouse)) warehouse.material else null,
        };
    }

    fn markRevisions(revisions: *Revisions, old: ?BlockType, new: ?BlockType, revision: u64) void {
        for ([_]?BlockType{ old, new }) |maybe| if (maybe) |material| {
            if (std.mem.indexOfScalar(BlockType, &freight_materials, material)) |index| revisions[index] = revision;
        };
    }

    pub fn benchAvailabilityChanged(self: *Scheduler, entry: *Entry, materials: []const BlockType) void {
        if (materials.len == 0) return;
        const row = self.buckets.getPtr(geometry.spatialBucket(entry.record.geometry.middle)) orelse return;
        self.availability_revision +%= 1;
        for (materials) |material| markRevisions(&row.output_revisions, null, material, self.availability_revision);
    }

    pub fn directChanged(self: *Scheduler, entry: *Entry, now: Time, side: @import("direct_workbench_discovery.zig").Side, _: BlockType) void {
        if (side == .output) self.benchAvailabilityChanged(entry, entry.record.production.output.items());
        const plan = self.plans.getPtr(entry.record.id) orelse return;
        const search = if (side == .input) &plan.inbound else &plan.outbound;
        if (!search.direct_blocked) return;
        if (side == .input) {
            // Restore only the exhausted input scan. The outbound scan can
            // retain its warehouse choice across this ingredient verdict.
            search.* = .{ .materials = search.materials, .revision = search.revision };
        } else search.direct_blocked = false;
        if (entry.freight_queue == .idle or entry.freight_queue == .ready) self.changed(entry, now);
    }

    pub fn outputChanged(self: *Scheduler, entry: *Entry, next: *const production.State) void {
        if (entry.record.phase != .enabled or parked(entry)) return;
        const previous = &entry.record.production;
        if (Time.order(previous.next_outbound, next.next_outbound) != .eq) {
            self.benchAvailabilityChanged(entry, previous.output.items());
            self.benchAvailabilityChanged(entry, next.output.items());
            return;
        }
        var changed_materials: [freight_materials.len]BlockType = undefined;
        var count: usize = 0;
        for (freight_materials) |material| {
            if ((previous.output.count(material) == 0) == (next.output.count(material) == 0)) continue;
            changed_materials[count] = material;
            count += 1;
        }
        if (count != 0) self.benchAvailabilityChanged(entry, changed_materials[0..count]);
    }

    pub fn stepWake(self: *Scheduler, now: Time) bool {
        const storage = self.storage orelse return false;
        if (self.wake_cursor == null) {
            const node = self.warehouse_wakes.first orelse return false;
            const wake: *WarehouseWake = @alignCast(@fieldParentPtr("node", node));
            const source = wake.identity;
            self.warehouse_wakes.remove(node);
            _ = self.wake_records.remove(source.id);
            self.wake_cursor = .{ .source = source, .revision = self.stockLinksRevision(source) };
        }
        const cursor = &self.wake_cursor.?;
        const record = storage.get(cursor.source) orelse {
            self.wake_cursor = null;
            return true;
        };
        if (cursor.revision != self.stockLinksRevision(cursor.source)) {
            cursor.position = 0;
            cursor.revision = self.stockLinksRevision(cursor.source);
        }
        const region = nearbyBuckets(storage.world_size, geometry.warehouseCenter(storage.world_size[0], record.geometry));
        const ordinal = cursor.position / span_per_bucket;
        if (!record.enabled or (record.stock == 0 and !receiverReady(record)) or ordinal >= region.len()) {
            self.wake_cursor = null;
            return true;
        }
        const row = self.entries(region.at(ordinal));
        const index = cursor.position % span_per_bucket;
        if (index >= row.len) {
            cursor.position = (ordinal + 1) * span_per_bucket;
            return true;
        }
        cursor.position += 1;
        const entry = row[index];
        if (entry.record.phase != .enabled or !jobs.inReach(storage.world_size, entry.record.geometry, record.geometry)) return true;
        const state = &entry.record.production;
        if ((record.stock != 0 and state.demand(true, record.material) != 0) or (receiverReady(record) and state.output.count(record.material) != 0)) {
            self.changed(entry, now);
        }
        return true;
    }

    pub fn changed(self: *Scheduler, entry: *Entry, now: Time) void {
        if (entry.freight_bucket_index == null) return;
        const was_parked = parked(entry);
        self.move(entry, .idle);
        self.removeDeadline(entry);
        if (entry.record.phase != .enabled) {
            self.finishPlan(entry);
            return;
        }
        const state = &entry.record.production;
        if (was_parked) self.benchAvailabilityChanged(entry, state.output.items());
        const has_output = state.output.len != 0;
        const cooling = has_output and Time.order(now, state.next_outbound) == .lt;
        if (cooling) self.addDeadline(entry);
        if (has_output and !cooling or wantsInput(entry)) self.move(entry, .ready);
    }

    fn wantsInput(entry: *const Entry) bool {
        const state = &entry.record.production;
        const recipe = state.recipe orelse return false;
        for (recipe.recipe().inputs) |ingredient| {
            if (state.demand(entry.record.phase == .enabled, ingredient.material) != 0) return true;
        }
        return false;
    }

    pub fn nextDeadline(self: *const Scheduler) ?Time {
        return if (self.deadlines.items.len == 0) null else self.deadlines.items[0].record.production.next_outbound;
    }

    pub fn ready(self: *const Scheduler, now: Time) bool {
        return self.wake_cursor != null or self.warehouse_wakes.first != null or self.first(.ready) != null or
            if (self.nextDeadline()) |deadline| Time.order(deadline, now) != .gt else false;
    }

    pub fn takeReady(self: *Scheduler, now: Time) ?*Entry {
        if (self.deadlines.items.len != 0) {
            const entry = self.deadlines.items[0];
            if (Time.order(entry.record.production.next_outbound, now) != .gt) {
                self.removeDeadline(entry);
                self.move(entry, .ready);
            }
        }
        const entry = self.first(.ready) orelse return null;
        self.move(entry, .idle);
        return entry;
    }

    pub fn takeComparisonOwner(self: *Scheduler, owner: workbenches.Id) ?*Entry {
        const plan = self.plans.getPtr(owner) orelse return null;
        if (plan.outbound.chosen == null) return null;
        const entry = (self.benches orelse return null).records.get(owner) orelse return null;
        if (entry.record.phase != .enabled or entry.freight_queue != .ready) return null;
        self.move(entry, .idle);
        return entry;
    }

    pub fn wait(self: *Scheduler, entry: *Entry, result: Attempt) void {
        switch (result) {
            .capacity => self.move(entry, .capacity),
            .retry => self.move(entry, .retry),
            .no_food, .food_pending => self.move(entry, .food),
            .accepted => self.stats.starts +|= 1,
            .failed => self.move(entry, .failed),
            .changed => {},
        }
        if (parked(entry)) self.benchAvailabilityChanged(entry, entry.record.production.output.items());
        self.finishPlan(entry);
    }

    fn wakeWaiters(self: *Scheduler, queue: Queue) void {
        while (self.first(queue)) |entry| {
            self.move(entry, .ready);
            self.benchAvailabilityChanged(entry, entry.record.production.output.items());
        }
    }

    pub fn wakeCapacity(self: *Scheduler) void {
        self.wakeWaiters(.capacity);
    }

    pub fn retryFailures(self: *Scheduler) void {
        self.wakeWaiters(.retry);
    }

    pub fn wakeAllFood(self: *Scheduler) void {
        self.wakeWaiters(.food);
    }

    pub fn wakeFood(self: *Scheduler, bench: Identity, now: Time) void {
        const entry = self.entryFor(self.storage orelse return, bench) orelse return;
        if (entry.freight_queue != .food) {
            const plan = self.plans.getPtr(entry.record.id) orelse return;
            if (!plan.waitsForFood()) return;
        }
        self.finishPlan(entry);
        self.changed(entry, now);
    }

    pub fn foodStockChanged(self: *Scheduler, source: Identity) void {
        if (self.stock_verifier) |verifier| {
            if (verifier.candidate.start.source.eql(source)) self.stock_verifier = null;
        }
        if (self.first(.food) == null or (self.storage orelse return).get(source) == null) return;
        // Source-local rotation sees previously parked claimants immediately.
        // Leave the ordinary bench queue to its bounded, object-level wake.
        self.stock_food_wakes.putAssumeCapacity(source.id, .{ .source = source, .through = self.food_wait_serial });
    }

    fn warehouseRegion(self: *const Scheduler, source: Identity) ?geometry.BucketRange {
        const storage = self.storage orelse return null;
        const record = storage.get(source) orelse return null;
        return nearbyBuckets(storage.world_size, geometry.warehouseCenter(storage.world_size[0], record.geometry));
    }

    pub fn hasStockBenches(self: *const Scheduler, source: Identity) bool {
        const region = self.warehouseRegion(source) orelse return false;
        for (0..region.len()) |i| if (self.entries(region.at(i)).len != 0) return true;
        return false;
    }

    pub fn multipleStockBenches(self: *const Scheduler, source: Identity) bool {
        const region = self.warehouseRegion(source) orelse return false;
        var count: usize = 0;
        for (0..region.len()) |i| {
            count += self.entries(region.at(i)).len;
            if (count > 1) return true;
        }
        return false;
    }

    pub fn stockSpan(self: *const Scheduler, source: Identity) usize {
        return if (self.warehouseRegion(source)) |region| region.len() * span_per_bucket else 0;
    }

    pub fn stockLinksRevision(self: *const Scheduler, source: Identity) u64 {
        if (self.links_revision == 0) return 0;
        const region = self.warehouseRegion(source) orelse return 0;
        var revision: u64 = 0;
        for (0..region.len()) |i| if (self.buckets.getPtr(region.at(i))) |row| {
            revision = @max(revision, row.revision);
        };
        return revision;
    }

    pub fn stockPosition(self: *const Scheduler, source: Identity, bench: Identity) ?usize {
        const storage = self.storage orelse return null;
        const entry = self.entryFor(storage, bench) orelse return null;
        const index = entry.freight_bucket_index orelse return null;
        const region = self.warehouseRegion(source) orelse return null;
        const ordinal = region.position(geometry.spatialBucket(entry.record.geometry.middle)) orelse return null;
        return ordinal * span_per_bucket + index;
    }

    pub fn stockClaimants(_: *const Scheduler, source: Identity) StockQuery {
        return .{ .source = source };
    }

    pub fn stepStockClaimant(self: *Scheduler, storage: *const warehouses.State, _: u64, query: *StockQuery) StockStep {
        const source = storage.get(query.source) orelse return .done;
        if (!source.enabled or source.stock == 0) return .done;
        const region = self.warehouseRegion(query.source) orelse return .done;
        const ordinal = query.cursor / span_per_bucket;
        if (ordinal >= region.len()) return .done;
        const row = self.entries(region.at(ordinal));
        const index = query.cursor % span_per_bucket;
        if (index >= row.len) {
            query.cursor = (ordinal + 1) * span_per_bucket;
            return .skipped;
        }
        query.cursor += 1;
        const entry = row[index];
        if (self.stockClaimantParked(entry, source.identity) or entry.record.production.demand(entry.record.phase == .enabled, source.material) == 0 or
            !jobs.inReach(storage.world_size, entry.record.geometry, source.geometry)) return .skipped;
        const bench = identity(storage, entry);
        if (!self.allowsInput(bench, source.material)) return .skipped;
        return .{ .candidate = .{ .start = .{ .source = query.source, .bench = bench, .material = source.material } } };
    }

    pub fn entryFor(self: *const Scheduler, storage: *const warehouses.State, bench: Identity) ?*Entry {
        if (bench.kind != .workbench or bench.lifetime != bench.id) return null;
        return (self.benches orelse return null).activeEntry(storage.world_session, .{ .world_session = bench.world_session, .id = bench.id });
    }

    pub fn identity(storage: *const warehouses.State, entry: *const Entry) Identity {
        return .{ .world_session = storage.world_session, .kind = .workbench, .id = entry.record.id, .lifetime = entry.record.id };
    }

    fn allowsInput(self: *const Scheduler, bench: Identity, material: BlockType) bool {
        const gate = self.gate orelse return true;
        return gate.input(gate.context, bench, material);
    }

    fn allowsOutput(self: *const Scheduler, bench: Identity) bool {
        const gate = self.gate orelse return true;
        return gate.output(gate.context, bench);
    }

    pub fn stepStockSourcePreferred(self: *Scheduler, storage: *const warehouses.State, _: u64, candidate: StockCandidate, food: Payment) StockPreference {
        const chosen = if (self.stock_verifier) |verifier| verifier.candidate else candidate;
        const bench = self.entryFor(storage, chosen.start.bench) orelse return self.rejectStock(chosen);
        const source = storage.get(chosen.start.source) orelse return self.rejectStock(chosen);
        if (self.stockClaimantParked(bench, source.identity) or !source.enabled or source.stock == 0 or source.material != chosen.start.material or
            bench.record.production.demand(bench.record.phase == .enabled, chosen.start.material) == 0 or
            !self.allowsInput(chosen.start.bench, chosen.start.material)) return self.rejectStock(chosen);

        const bench_geometry = bench.record.geometry;
        if (self.stock_verifier == null) {
            const reach = jobs.reach(storage.world_size[0], bench_geometry);
            if (!reach.contains(geometry.warehouseCenter(storage.world_size[0], source.geometry))) return self.rejectStock(chosen);
            const distance = jobs.bufferDistanceSquared(storage.world_size, bench_geometry, source.geometry, .inbound) orelse return self.rejectStock(chosen);
            const radius: u128 = @intCast(reach.search_radius);
            self.stock_verifier = .{
                .candidate = chosen,
                .reach = reach,
                .distance = distance,
                .query = storage.balance_topology.queryCenters(reach.center, radius * radius),
                .food = food,
            };
        }
        const verifier = &self.stock_verifier.?;
        if (!std.meta.eql(verifier.food, food)) return self.rejectStock(chosen);
        if (!verifier.invalidated) switch (verifier.query.step()) {
            .done => {
                self.stock_verifier = null;
                return .{ .preferred = chosen };
            },
            .skipped => {
                self.stats.examinations +|= 1;
                return .pending;
            },
            .found => |node| {
                self.stats.examinations +|= 1;
                const record = storage.get(node.identity) orelse return .pending;
                if (!verifier.nearer(storage.world_size, bench_geometry, record)) return .pending;
            },
            .invalidated => {},
        };
        return self.rejectStock(chosen);
    }

    fn rejectStock(self: *Scheduler, candidate: StockCandidate) StockPreference {
        self.stock_verifier = null;
        return .{ .rejected = candidate };
    }

    fn stockVerifierWarehouseChanged(self: *Scheduler, record: warehouses.Record) void {
        const verifier = if (self.stock_verifier) |*value| value else return;
        const storage = self.storage orelse return;
        const bench = self.entryFor(storage, verifier.candidate.start.bench) orelse return;
        if (verifier.nearer(storage.world_size, bench.record.geometry, record)) verifier.invalidated = true;
    }

    pub fn preparePlan(self: *Scheduler, allocator: std.mem.Allocator, entry: *const Entry, now: Time, food: Payment) !*Plan {
        const item = try self.plans.getOrPut(allocator, entry.record.id);
        if (!item.found_existing) item.value_ptr.* = .{};
        const plan = item.value_ptr;
        const row = self.buckets.getPtr(geometry.spatialBucket(entry.record.geometry.middle)).?;
        const food_increased = switch (food) {
            .unlimited => plan.food == .limited,
            .limited => |balance| plan.food == .limited and balance > plan.food.limited,
            .local => false, // Local stock notifications discard a parked plan.
        };
        _ = refreshSearch(&plan.inbound, recipeMaterials(entry), &row.source_revisions, food_increased);
        if (refreshSearch(&plan.outbound, outputMaterials(entry, now), &row.receiver_revisions, food_increased)) {
            plan.earlier_warehouse = null;
        }
        if (plan.outbound.more()) plan.outbound.direct_blocked = !self.allowsOutput(identity(self.storage.?, entry));
        plan.food = food;
        return plan;
    }

    pub fn finishPlan(self: *Scheduler, entry: *const Entry) void {
        _ = self.plans.remove(entry.record.id);
    }

    fn recipeMaterials(entry: *const Entry) Materials {
        var result: Materials = @splat(.none);
        const state = &entry.record.production;
        const recipe = state.recipe orelse return result;
        var len: usize = 0;
        for (recipe.recipe().inputs) |ingredient| {
            if (state.demand(entry.record.phase == .enabled, ingredient.material) == 0) continue;
            result[len] = ingredient.material;
            len += 1;
        }
        return result;
    }

    fn outputMaterials(entry: *const Entry, now: Time) Materials {
        var result: Materials = @splat(.none);
        if (!outboundReady(entry, now)) return result;
        var len: usize = 0;
        for (entry.record.production.output.items()) |material| {
            if (std.mem.indexOfScalar(BlockType, result[0..len], material) != null) continue;
            result[len] = material;
            len += 1;
        }
        return result;
    }

    fn refreshSearch(search: *RouteSearch, materials: Materials, revisions: *const Revisions, food_increased: bool) bool {
        var revision: u64 = 0;
        for (materials) |material| {
            if (material == .none) break;
            const index = std.mem.indexOfScalar(BlockType, &freight_materials, material).?;
            revision = @max(revision, revisions[index]);
        }
        if (search.revision == revision and std.mem.eql(BlockType, &search.materials, &materials) and
            !(search.food_shortfall and food_increased)) return false;
        search.* = .{ .materials = materials, .revision = revision };
        return true;
    }

    pub fn stepRoute(self: *Scheduler, storage: *const warehouses.State, entry: *Entry, plan: *Plan, direction: jobs.Direction, now: Time) RouteStep {
        const search = if (direction == .inbound) &plan.inbound else &plan.outbound;
        std.debug.assert(search.more());
        const material = search.materials[search.position];
        if (direction == .inbound and !self.allowsInput(identity(storage, entry), material)) {
            search.direct_blocked = true;
            search.position += 1;
            search.lookup = null;
            search.chosen = null;
            search.after = null;
            return .pending;
        }
        if (search.chosen) |candidate| chosen: {
            const record = storage.get(candidate.identity) orelse break :chosen;
            if (warehouseMaterial(record, direction) != material) break :chosen;
            if (direction == .inbound) {
                return .{ .inbound = .{ .start = .{ .source = candidate.identity, .bench = identity(storage, entry), .material = material } } };
            }
            const schedule = jobs.route(storage.world_size, entry.record.geometry, record.geometry, .outbound, now.milliseconds) catch break :chosen;
            // Local affordability is checked by the admission callback so it
            // can track the payment location and register a targeted wake.
            if (plan.food == .limited and schedule.food_cost > plan.food.limited) {
                search.skipForFood(candidate);
                return .pending;
            }
            const index = std.mem.indexOfScalar(BlockType, entry.record.production.output.items(), material).?;
            return .{ .outbound = .{ .entry = entry, .destination = candidate.identity, .index = index, .arrival_ms = schedule.arrival_ms } };
        }
        search.chosen = null;
        if (search.lookup == null) {
            const reach = jobs.reach(storage.world_size[0], entry.record.geometry);
            const radius: u128 = @intCast(reach.search_radius);
            search.lookup = .{ .reach = reach, .centres = storage.balance_topology.queryCenters(reach.center, radius * radius) };
        }
        const nearest = &search.lookup.?;
        self.stats.examinations +|= 1;
        switch (nearest.centres.step()) {
            .invalidated => search.lookup = null,
            .done => {
                if (nearest.best) |best| search.chosen = best else {
                    search.position += 1;
                    search.after = null;
                }
                search.lookup = null;
            },
            .skipped => {},
            .found => |node| {
                const record = storage.get(node.identity) orelse return .pending;
                if (warehouseMaterial(record, direction) != material or
                    !nearest.reach.contains(geometry.warehouseCenter(storage.world_size[0], record.geometry))) return .pending;
                const distance = jobs.bufferDistanceSquared(storage.world_size, entry.record.geometry, record.geometry, direction).?;
                const candidate: NearbyWarehouse = .{ .identity = node.identity, .distance = distance };
                if (search.after) |previous| if (!previous.less(candidate)) return .pending;
                if (nearest.best) |best| if (!candidate.less(best)) return .pending;
                nearest.best = candidate;
            },
        }
        return .pending;
    }

    /// Continue after this rejected route. A candidate borrowed by another
    /// scheduler may have no matching retained route in this bench's plan.
    pub fn holdForFood(self: *Scheduler, entry: *Entry, now: Time, direction: jobs.Direction, warehouse: Identity) bool {
        if (self.plans.getPtr(entry.record.id)) |plan| {
            const search = if (direction == .inbound) &plan.inbound else &plan.outbound;
            if (search.chosen) |candidate| if (candidate.identity.eql(warehouse)) {
                search.skipForFood(candidate);
                if (direction == .outbound) plan.earlier_warehouse = null;
            };
            if (!plan.inbound.more() and !plan.outbound.more()) return false;
        }
        self.changed(entry, now);
        return entry.freight_queue == .ready;
    }

    /// Continue the race for this receiver a bench or warehouse at a time.
    /// A passed prefix remains valid through changes outside the receiver's
    /// possible routes. Both kinds of arriving shipper use the same verdict.
    pub fn earlierOutboundStep(self: *Scheduler, allocator: std.mem.Allocator, storage: *const warehouses.State, target: warehouses.Record, now: Time, food: Payment, before_ms: u64) !CompetitionStep {
        if (before_ms <= now.milliseconds or self.configured == 0) return .ready;
        const material_index = std.mem.indexOfScalar(BlockType, &freight_materials, target.material) orelse return .ready;
        const region = self.warehouseRegion(target.identity) orelse return .ready;
        const key = geometry.spatialBucket(cellAtCenter(geometry.warehouseCenter(storage.world_size[0], target.geometry)));
        var output_revision: u64 = 0;
        var links_revision: u64 = 0;
        var occupied = false;
        for (0..region.len()) |ordinal| if (self.buckets.getPtr(region.at(ordinal))) |row| {
            occupied = true;
            output_revision = @max(output_revision, row.output_revisions[material_index]);
            links_revision = @max(links_revision, row.revision);
        };
        if (!occupied) return .ready;

        const request = try self.competitions.getOrPut(allocator, target.identity.id);
        const contest = request.value_ptr;
        if (!request.found_existing) {
            errdefer {
                _ = self.competitions.remove(target.identity.id);
            }
            const bucket_row = try self.competition_buckets.getOrPut(allocator, key);
            if (!bucket_row.found_existing) bucket_row.value_ptr.* = .{};
            bucket_row.value_ptr.count += 1;
        }
        const warehouse_revision = self.competition_buckets.getPtr(key).?.revisions[material_index];
        if (!request.found_existing or !contest.target.eql(target.identity) or contest.material != target.material or
            contest.links_revision != links_revision or contest.warehouse_revision != warehouse_revision or contest.output_revision != output_revision or
            !std.meta.eql(contest.food, food) or if (contest.next_outbound) |due| Time.order(due, now) != .gt else false)
        {
            contest.* = .{
                .target = target.identity,
                .material = target.material,
                .bucket_key = key,
                .warehouse_revision = warehouse_revision,
                .output_revision = output_revision,
                .links_revision = links_revision,
                .food = food,
            };
        }
        if (!contest.complete) {
            self.stats.examinations +|= 1;
            self.stepCompetition(contest, region, storage, target, now);
            return .pending;
        }
        const best = contest.best orelse return .ready;
        if (best.duration_ms >= before_ms - now.milliseconds) return .ready;
        const entry = self.entryFor(storage, best.bench) orelse return .ready;
        if (!food.canPay(best.bench, best.food_cost)) {
            contest.complete = false;
            contest.position = 0;
            contest.best = null;
            contest.checking = null;
            return .pending;
        }
        const index = std.mem.indexOfScalar(BlockType, entry.record.production.output.items(), target.material) orelse return .ready;
        if (!self.allowsOutput(best.bench)) return .direct_pending;
        return .{ .earlier = .{ .entry = entry, .destination = target.identity, .index = index, .arrival_ms = now.milliseconds + best.duration_ms } };
    }

    fn stepCompetition(self: *Scheduler, contest: *Competition, region: geometry.BucketRange, storage: *const warehouses.State, target: warehouses.Record, now: Time) void {
        if (contest.checking) |*checking| {
            switch (checking.neighbours.step()) {
                .invalidated => contest.position -= 1,
                .done => contest.best = checking.offer,
                .skipped => return,
                .found => |node| {
                    const other = storage.get(node.identity) orelse return;
                    if (target.identity.eql(other.identity) or !receiverReady(other) or other.material != target.material or
                        !checking.reach.contains(geometry.warehouseCenter(storage.world_size[0], other.geometry))) return;
                    const entry = self.entryFor(storage, checking.offer.bench) orelse {
                        contest.checking = null;
                        return;
                    };
                    const distance = jobs.bufferDistanceSquared(storage.world_size, entry.record.geometry, other.geometry, .outbound).?;
                    if (distance > checking.distance or (distance == checking.distance and target.identity.id < other.identity.id)) return;
                    if (contest.food != .unlimited) {
                        const trip = jobs.route(storage.world_size, entry.record.geometry, other.geometry, .outbound, 0) catch return;
                        if (!contest.food.canPay(checking.offer.bench, trip.food_cost)) return;
                    }
                },
            }
            contest.checking = null;
            return;
        }
        const ordinal = contest.position / span_per_bucket;
        if (ordinal >= region.len()) {
            contest.complete = true;
            return;
        }
        const row = self.entries(region.at(ordinal));
        const index = contest.position % span_per_bucket;
        if (index >= row.len) {
            contest.position = (ordinal + 1) * span_per_bucket;
            return;
        }
        contest.position += 1;
        const entry = row[index];
        if (entry.record.phase != .enabled or parked(entry) or entry.record.production.output.count(target.material) == 0 or
            !jobs.inReach(storage.world_size, entry.record.geometry, target.geometry)) return;
        const route = jobs.route(storage.world_size, entry.record.geometry, target.geometry, .outbound, 0) catch return;
        if (contest.best) |best| if (route.arrival_ms >= best.duration_ms) return;
        if (!contest.food.canPay(identity(storage, entry), route.food_cost)) return;
        if (!outboundReady(entry, now)) {
            const due = entry.record.production.next_outbound;
            if (Time.order(due, now) == .gt) contest.next_outbound = if (contest.next_outbound) |known| (if (Time.order(known, due) == .lt) known else due) else due;
            return;
        }
        const reach = jobs.reach(storage.world_size[0], entry.record.geometry);
        const radius: u128 = @intCast(reach.search_radius);
        contest.checking = .{
            .offer = .{ .bench = identity(storage, entry), .duration_ms = route.arrival_ms, .food_cost = route.food_cost },
            .reach = reach,
            .distance = jobs.bufferDistanceSquared(storage.world_size, entry.record.geometry, target.geometry, .outbound).?,
            .neighbours = storage.balance_topology.queryCenters(reach.center, radius * radius),
        };
    }

    fn parked(entry: *const Entry) bool {
        return switch (entry.freight_queue) {
            .capacity, .retry, .food, .failed => true,
            .idle, .ready => false,
        };
    }

    fn stockClaimantParked(self: *const Scheduler, entry: *const Entry, source: Identity) bool {
        if (entry.freight_queue != .food) return parked(entry);
        const wake = self.stock_food_wakes.get(source.id) orelse return true;
        return !wake.source.eql(source) or entry.freight_food_wait_serial > wake.through;
    }

    fn outboundReady(entry: *const Entry, now: Time) bool {
        const state = &entry.record.production;
        return entry.record.phase == .enabled and !parked(entry) and state.output.len != 0 and
            state.outbound_count < std.math.maxInt(u32) and Time.order(now, state.next_outbound) != .lt;
    }

    pub fn receiverReady(record: warehouses.Record) bool {
        return record.enabled and record.demand() != 0 and record.canAdd(1);
    }

    fn addDeadline(self: *Scheduler, entry: *Entry) void {
        entry.freight_deadline_index = self.deadlines.items.len;
        self.deadlines.appendAssumeCapacity(entry);
        _ = self.siftUp(self.deadlines.items.len - 1);
    }

    fn removeDeadline(self: *Scheduler, entry: *Entry) void {
        const index = entry.freight_deadline_index orelse return;
        _ = self.deadlines.swapRemove(index);
        entry.freight_deadline_index = null;
        if (index == self.deadlines.items.len) return;
        self.deadlines.items[index].freight_deadline_index = index;
        self.siftDown(self.siftUp(index));
    }

    fn before(a: *const Entry, b: *const Entry) bool {
        const order = Time.order(a.record.production.next_outbound, b.record.production.next_outbound);
        return order == .lt or (order == .eq and a.record.id < b.record.id);
    }

    fn swap(self: *Scheduler, a: usize, b: usize) void {
        const items = self.deadlines.items;
        std.mem.swap(*Entry, &items[a], &items[b]);
        items[a].freight_deadline_index = a;
        items[b].freight_deadline_index = b;
    }

    fn siftUp(self: *Scheduler, start: usize) usize {
        const items = self.deadlines.items;
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!before(items[index], items[parent])) break;
            self.swap(index, parent);
            index = parent;
        }
        return index;
    }

    fn siftDown(self: *Scheduler, start: usize) void {
        const items = self.deadlines.items;
        var index = start;
        while (index * 2 + 1 < items.len) {
            var child = index * 2 + 1;
            if (child + 1 < items.len and before(items[child + 1], items[child])) child += 1;
            if (!before(items[child], items[index])) break;
            self.swap(index, child);
            index = child;
        }
    }
};

test "workbench freight regions cover exact reach across a partial wrapped bucket" {
    const world: Cell = .{ 288, 640, 640 };
    const region = nearbyBuckets(world, geometry.cellCenter(.{ 260, 130, 300 }));
    try std.testing.expect(region.position(geometry.spatialBucket(.{ 45, 130, 300 })) != null);
    try std.testing.expect(region.position(geometry.spatialBucket(.{ 260, 20, 300 })) != null);
    try std.testing.expect(region.position(geometry.spatialBucket(.{ 260, 130, 520 })) == null);
    for (0..region.len()) |i| try std.testing.expectEqual(i, region.position(region.at(i)).?);
}

test "workbench stock cursor revision changes only for nearby swapped links" {
    const allocator = std.testing.allocator;
    const world: Cell = .{ 1024, 1024, 256 };
    var storage = warehouses.State.init(1, world);
    defer storage.deinit(allocator);
    var benches: workbenches.State = .{};
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    scheduler.bind(&storage, &benches);
    const near = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 128, 128, 49 }, .{ 1, 1 }), .tree_trunk);
    const far = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 640, 640, 49 }, .{ 1, 1 }), .tree_trunk);
    var entries: [4]Entry = undefined;
    for ([_]Cell{ .{ 140, 128, 49 }, .{ 146, 128, 49 }, .{ 652, 640, 49 }, .{ 658, 640, 49 } }, 0..) |middle, i| {
        entries[i] = .{ .record = .{ .id = i + 1, .geometry = .{ .middle = middle, .front = .north }, .phase = .enabled } };
        try scheduler.add(allocator, &entries[i]);
    }
    const local_initial = scheduler.stockLinksRevision(near.identity);
    const distant_initial = scheduler.stockLinksRevision(far.identity);
    scheduler.remove(allocator, &entries[2]);
    try std.testing.expectEqual(local_initial, scheduler.stockLinksRevision(near.identity));
    const distant_compacted = scheduler.stockLinksRevision(far.identity);
    try std.testing.expect(distant_compacted > distant_initial);
    try std.testing.expectEqual(@as(?usize, 0), entries[3].freight_bucket_index);
    scheduler.remove(allocator, &entries[0]);
    try std.testing.expect(scheduler.stockLinksRevision(near.identity) > local_initial);
    try std.testing.expectEqual(distant_compacted, scheduler.stockLinksRevision(far.identity));
}

test "workbench stock supplier check reconsiders a nearer warehouse restocked behind its cursor" {
    const allocator = std.testing.allocator;
    const layout = &@import("test_world.zig").layout;
    const world = layout.size_in_blocks;
    var storage = warehouses.State.init(1, world);
    defer storage.deinit(allocator);
    const near = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 70, 64, 49 }, .{ 1, 1 }), .tree_trunk);
    const far = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 70, 100, 49 }, .{ 1, 1 }), .tree_trunk);
    try storage.getPtr(far.identity).?.put(.tree_trunk, 1);

    var benches: workbenches.State = .{};
    defer benches.deinit(allocator);
    try benches.restoreEntry(allocator, layout, .{
        .id = 1,
        .geometry = .{ .middle = .{ 70, 70, 49 }, .front = .north },
        .phase = .enabled,
        .production = .{ .recipe = .planks },
    });
    const entry = benches.records.get(1).?;
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    scheduler.bind(&storage, &benches);
    try scheduler.add(allocator, entry);

    const candidate: StockCandidate = .{ .start = .{
        .source = far.identity,
        .bench = Scheduler.identity(&storage, entry),
        .material = .tree_trunk,
    } };
    try std.testing.expectEqual(StockPreference.pending, scheduler.stepStockSourcePreferred(&storage, 0, candidate, .unlimited));
    try std.testing.expectEqual(@as(usize, 1), scheduler.stock_verifier.?.query.examined);
    try std.testing.expect(scheduler.stock_verifier.?.query.nodes[scheduler.stock_verifier.?.query.cursor - 1].identity.eql(near.identity));
    try storage.getPtr(near.identity).?.put(.tree_trunk, 1);
    scheduler.warehouseChanged(storage.get(near.identity).?, near);
    const verdict = scheduler.stepStockSourcePreferred(&storage, 0, candidate, .unlimited);
    try std.testing.expectEqual(StockPreference{ .rejected = candidate }, verdict);
    try std.testing.expect(scheduler.stock_verifier == null);

    const TestPayment = struct {
        fn canPay(raw: *anyopaque, source: Identity, _: u64) bool {
            const funded: *Identity = @ptrCast(@alignCast(raw));
            return source.eql(funded.*);
        }
    };
    var funded = far.identity;
    const payment: Payment = .{ .local = .{ .context = &funded, .can_pay = TestPayment.canPay } };
    for (0..32) |_| {
        switch (scheduler.stepStockSourcePreferred(&storage, 0, candidate, payment)) {
            .pending => {},
            .preferred => |preferred| {
                try std.testing.expectEqual(candidate, preferred);
                return;
            },
            .rejected => return error.UnfundedSupplierBlockedFallback,
        }
    }
    return error.TestStockPreferenceDidNotFinish;
}

test "workbench freight tries other routes after food shortfalls and stops once exhausted" {
    const allocator = std.testing.allocator;
    const layout = &@import("test_world.zig").layout;
    const world = layout.size_in_blocks;
    var storage = warehouses.State.init(1, world);
    defer storage.deinit(allocator);
    const stone_near = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 65, 60, 49 }, .{ 1, 1 }), .crushed_stone);
    const stone_far = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 65, 50, 49 }, .{ 1, 1 }), .crushed_stone);
    const cement = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 55, 70, 49 }, .{ 1, 1 }), .cement);
    const receiver = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 85, 70, 49 }, .{ 1, 1 }), .plain_concrete);
    for ([_]warehouses.Record{ stone_near, stone_far, cement }) |record| try storage.getPtr(record.identity).?.put(record.material, 2);

    var benches: workbenches.State = .{};
    defer benches.deinit(allocator);
    try benches.restoreEntry(allocator, layout, .{
        .id = 1,
        .geometry = .{ .middle = .{ 65, 70, 49 }, .front = .north },
        .phase = .enabled,
        .production = .{ .recipe = .plain_concrete, .output = .{ .materials = .{ .plain_concrete, .none, .none, .none }, .len = 1 } },
    });
    const entry = benches.records.get(1).?;
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    scheduler.bind(&storage, &benches);
    try scheduler.add(allocator, entry);
    scheduler.changed(entry, .{});

    var attempted: std.EnumSet(enum { near, far, cement, outbound }) = .empty;
    for (0..128) |_| {
        try std.testing.expectEqual(entry, scheduler.takeReady(.{}).?);
        const plan = try scheduler.preparePlan(allocator, entry, .{}, .unlimited);
        const direction = plan.direction() orelse {
            try std.testing.expect(plan.waitsForFood());
            try std.testing.expectEqual(@as(usize, 4), attempted.count());
            scheduler.wait(entry, .no_food);
            try std.testing.expect(!scheduler.ready(.{}));
            scheduler.wakeFood(Scheduler.identity(&storage, entry), .{});
            try std.testing.expectEqual(entry, scheduler.takeReady(.{}).?);
            const refreshed = try scheduler.preparePlan(allocator, entry, .{}, .unlimited);
            try std.testing.expect(!refreshed.waitsForFood());
            try std.testing.expectEqual(jobs.Direction.outbound, refreshed.direction().?);
            return;
        };
        switch (scheduler.stepRoute(&storage, entry, plan, direction, .{})) {
            .pending => scheduler.changed(entry, .{}),
            .inbound => |candidate| {
                const source = candidate.start.source;
                if (source.eql(stone_near.identity)) {
                    try std.testing.expect(!attempted.contains(.near));
                    attempted.insert(.near);
                } else if (source.eql(stone_far.identity)) {
                    try std.testing.expect(attempted.contains(.near) and !attempted.contains(.far));
                    attempted.insert(.far);
                } else {
                    try std.testing.expect(source.eql(cement.identity));
                    try std.testing.expect(attempted.contains(.far) and !attempted.contains(.cement));
                    attempted.insert(.cement);
                }
                try std.testing.expect(scheduler.holdForFood(entry, .{}, .inbound, source));
            },
            .outbound => |offer| {
                try std.testing.expect(offer.destination.eql(receiver.identity));
                try std.testing.expect(!attempted.contains(.outbound));
                attempted.insert(.outbound);
                try std.testing.expect(scheduler.holdForFood(entry, .{}, .outbound, receiver.identity));
            },
        }
    }
    return error.TestRouteSearchDidNotFinish;
}

test "workbench freight cooldown follows the exact world time and Stop clears it" {
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(std.testing.allocator);
    var entry: Entry = .{ .record = .{
        .id = 1,
        .geometry = .{ .middle = .{ 1, 1, 2 }, .front = .north },
        .phase = .enabled,
        .production = .{ .recipe = .planks, .output = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 }, .next_outbound = .{ .milliseconds = 1000, .sub_ms_ns = 123 } },
    } };
    try scheduler.add(std.testing.allocator, &entry);
    try std.testing.expect(entry.record.production.depositInput(.tree_trunk));
    scheduler.changed(&entry, .{});
    try std.testing.expect(!scheduler.ready(.{ .milliseconds = 1000, .sub_ms_ns = 122 }));
    try std.testing.expectEqual(&entry, scheduler.takeReady(.{ .milliseconds = 1000, .sub_ms_ns = 123 }).?);
    try std.testing.expect(scheduler.nextDeadline() == null);
    scheduler.changed(&entry, .{});
    entry.record.phase = .stopped;
    scheduler.changed(&entry, .{});
    try std.testing.expect(scheduler.nextDeadline() == null);
}

test "workbench freight contest progresses through nearby unrelated material changes" {
    const allocator = std.testing.allocator;
    const layout = @import("test_world.zig").layout;
    const world = layout.size_in_blocks;
    var storage = warehouses.State.init(1, world);
    defer storage.deinit(allocator);
    var benches: workbenches.State = .{};
    defer benches.deinit(allocator);
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    scheduler.bind(&storage, &benches);

    const receiver = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 96, 100, 49 }, .{ 1, 1 }), .planks);
    try storage.getPtr(receiver.identity).?.put(.planks, 3);
    const other = try storage.register(allocator, try warehouses.Geometry.fromMinimum(world, .{ 114, 112, 49 }, .{ 1, 1 }), .cement);
    try benches.restoreEntry(allocator, &layout, .{
        .id = 1,
        .geometry = .{ .middle = .{ 120, 110, 49 }, .front = .north },
        .phase = .enabled,
        .production = .{ .recipe = .planks, .output = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 } },
    });
    try benches.restoreEntry(allocator, &layout, .{
        .id = 2,
        .geometry = .{ .middle = .{ 122, 118, 49 }, .front = .north },
        .phase = .enabled,
        .production = .{ .recipe = .cement },
    });
    const plank_bench = benches.records.get(1).?;
    const cement_bench = benches.records.get(2).?;
    try scheduler.add(allocator, plank_bench);
    try scheduler.add(allocator, cement_bench);

    var winner: ?Outbound = null;
    for (0..64) |iteration| {
        const before = storage.get(other.identity).?;
        _ = try storage.getPtr(other.identity).?.setEnabled(!before.enabled);
        storage.warehouseChanged(before);
        scheduler.warehouseChanged(storage.get(other.identity).?, before);
        var cement = cement_bench.record.production;
        cement.output = if (iteration % 2 == 0) .{ .materials = .{ .cement, .none, .none, .none }, .len = 1 } else .{};
        scheduler.outputChanged(cement_bench, &cement);
        cement_bench.record.production = cement;
        var planks = plank_bench.record.production;
        planks.output.len = if (iteration % 2 == 0) 2 else 1;
        planks.output.materials[1] = if (iteration % 2 == 0) .planks else .none;
        scheduler.outputChanged(plank_bench, &planks);
        plank_bench.record.production = planks;

        const examined = scheduler.stats.examinations;
        switch (try scheduler.earlierOutboundStep(allocator, &storage, storage.get(receiver.identity).?, .{}, .unlimited, 100_000)) {
            .pending => try std.testing.expectEqual(examined + 1, scheduler.stats.examinations),
            .direct_pending => unreachable,
            .ready => return error.TestExpectedEarlierWorkbench,
            .earlier => |offer| {
                winner = offer;
                break;
            },
        }
    }
    try std.testing.expectEqual(plank_bench, (winner orelse return error.TestContestDidNotFinish).entry);

    const current = storage.getPtr(other.identity).?;
    const before = current.*;
    _ = try current.setEnabled(false);
    try std.testing.expect(try current.changeMaterial(.planks));
    _ = try current.setEnabled(true);
    storage.warehouseChanged(before);
    scheduler.warehouseChanged(current.*, before);
    for (0..64) |_| {
        switch (try scheduler.earlierOutboundStep(allocator, &storage, storage.get(receiver.identity).?, .{}, .unlimited, 100_000)) {
            .pending => {},
            .direct_pending => unreachable,
            .earlier => return error.TestAcceptedStaleWorkbenchOffer,
            .ready => return,
        }
    }
    return error.TestContestDidNotFinish;
}
