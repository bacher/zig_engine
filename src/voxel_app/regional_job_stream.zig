//! Disposable regional observation of accepted supply and construction work.
//! The shared index and its revisions do not participate in resource accounting.
const std = @import("std");
const layout_module = @import("engine");
const zones = @import("extraction_zone_state.zig");
const deliveries = @import("warehouse_deliveries.zig");
const food = @import("food.zig");
const warehouse_layout = @import("warehouse_layout.zig");
const supply_geometry = @import("supply_geometry.zig");
const cuts = @import("tree_cut_orders.zig");
const Time = @import("world_clock.zig").Time;
pub const RegionId = @import("consts.zig").ChunkId;
pub const ObjectIdentity = deliveries.Identity;
pub const Identity = struct {
    world_session: u64,
    id: u64,
    kind: enum(u2) { delivery, cut_order, lumberjack } = .delivery,

    pub fn key(self: Identity) Key {
        return (@as(Key, @backingInt(self.kind)) << 64) | self.id;
    }
};
/// Page and authority indexes already belong to a single world session.
pub const Key = u66;
/// Extraction/haul progress is committed by quarry authority. Construction and
/// timed hauls stay accepted until authority commits their final handover.
pub const Status = enum(u8) { extracting, hauling, accepted, completed, cancelled };
pub const Phase = enum { extracting, hauling, traveling, mounting, awaiting_authority, completed, cancelled };
pub const CancellationRefund = enum(u8) { returned_to_source, source_missing, discarded };
pub const Quarry = struct {
    quarry: ObjectIdentity,
    quarry_bounds: zones.Bounds,
    source_cell: zones.Cell,
    source_material: deliveries.BlockType,
    destination: ObjectIdentity,
    destination_geometry: warehouse_layout.Geometry,
    endpoint: zones.Cell,
    actual_start_ms: u64,
    assigned_start_ms: u64,
    extraction_due_ms: u64,
    arrival_due_ms: u64,
};
pub const Construction = struct {
    source: ObjectIdentity,
    site: ObjectIdentity,
    target_index: u32,
    pickup: zones.Cell,
    target: zones.Cell,
    dispatch_ms: u64,
    arrival_ms: u64,
    /// Accepted deadline, never proof of physical fulfillment.
    finish_ms: u64,
    /// The common simulation time of committed success/cancellation, if known.
    resolved_ms: ?u64 = null,
    refund: ?CancellationRefund = null,
};
/// Only accepted identities, endpoints and times cross the observation boundary.
/// Handling animation has no authority phase, timestamp, reservation or tariff.
pub const Haul = struct {
    source: ObjectIdentity,
    destination: ObjectIdentity,
    pickup: zones.Cell,
    dropoff: zones.Cell,
    dispatch_ms: u64,
    arrival_ms: u64,
};
pub const CutOrder = struct {
    bounds: zones.Bounds,
    remaining: u16,
    working: u16,
    limit: u64,
    /// Pending roots that failed their last local food check and still await a wake.
    waiting_for_food: u16,
    stopped: bool,
    /// Orders can change in either direction and appear in several regional pages.
    revision: u64 = 0,
};

pub const Lumberjack = struct {
    order: cuts.Id,
    root: zones.Cell,
    start: Time,
    deadline: Time,

    /// Reaching one only means the paid deadline has elapsed.
    pub fn progressAt(self: Lumberjack, time: Time) f32 {
        if (Time.order(time, self.start) != .gt) return 0;
        if (Time.order(time, self.deadline) != .lt) return 1;
        const elapsed_ns = @as(i64, @intCast(time.milliseconds - self.start.milliseconds)) * std.time.ns_per_ms +
            @as(i64, time.sub_ms_ns) - self.start.sub_ms_ns;
        return @as(f32, @floatFromInt(elapsed_ns)) / @as(f32, @floatFromInt(cuts.duration_ms * std.time.ns_per_ms));
    }
};
pub const Record = struct {
    identity: Identity,
    material: deliveries.BlockType,
    quantity: u16,
    /// Food freight carries departing units. Other records carry blocks.
    cargo: u16,
    status: Status,
    work: union(enum) { quarry: Quarry, construction: Construction, warehouse_haul: Haul, workbench_haul: Haul, food_haul: Haul, direct_workbench_haul: Haul, log_pile_haul: Haul, cut_order: CutOrder, lumberjack: Lumberjack },

    pub fn fromQuarry(delivery: deliveries.Delivery, bounds: zones.Bounds, geometry: warehouse_layout.Geometry) Record {
        const job = delivery.work.quarry;
        return .{
            .identity = .{ .world_session = delivery.intent.source.world_session, .id = delivery.id },
            .material = delivery.intent.material,
            .quantity = delivery.intent.quantity,
            .cargo = delivery.cargo,
            .status = if (job.phase == .extracting) .extracting else .hauling,
            .work = .{ .quarry = .{
                .quarry = delivery.intent.source,
                .quarry_bounds = bounds,
                .source_cell = job.source_cell,
                .source_material = job.source_material,
                .destination = delivery.intent.destination,
                .destination_geometry = geometry,
                .endpoint = job.endpoint,
                .actual_start_ms = job.actual_start_ms,
                .assigned_start_ms = job.assigned_start_ms,
                .extraction_due_ms = job.extraction_due_ms,
                .arrival_due_ms = job.arrival_due_ms,
            } },
        };
    }

    pub fn fromConstruction(delivery: deliveries.Delivery) Record {
        const job = delivery.work.construction;
        return .{
            .identity = .{ .world_session = delivery.intent.source.world_session, .id = delivery.id },
            .material = delivery.intent.material,
            .quantity = delivery.intent.quantity,
            .cargo = delivery.cargo,
            .status = .accepted,
            .work = .{ .construction = .{
                .source = delivery.intent.source,
                .site = delivery.intent.destination,
                .target_index = job.cell_index,
                .pickup = job.pickup,
                .target = job.target_cell,
                .dispatch_ms = job.dispatch_ms,
                .arrival_ms = job.arrival_ms,
                .finish_ms = job.finish_ms,
            } },
        };
    }

    pub fn fromTimedHaul(delivery: deliveries.Delivery) Record {
        const job = delivery.timedHaulSchedule().?;
        const haul: Haul = .{
            .source = delivery.intent.source,
            .destination = delivery.intent.destination,
            .pickup = job.pickup,
            .dropoff = job.dropoff,
            .dispatch_ms = job.dispatch_ms,
            .arrival_ms = job.arrival_ms,
        };
        return .{
            .identity = .{ .world_session = delivery.intent.source.world_session, .id = delivery.id },
            .material = delivery.intent.material,
            .quantity = delivery.intent.quantity,
            .cargo = delivery.cargo,
            .status = .accepted,
            .work = switch (delivery.work) {
                .warehouse_haul => .{ .warehouse_haul = haul },
                .workbench_haul => .{ .workbench_haul = haul },
                .food_haul => .{ .food_haul = haul },
                .direct_workbench_haul => .{ .direct_workbench_haul = haul },
                .log_pile_haul => .{ .log_pile_haul = haul },
                else => unreachable,
            },
        };
    }

    pub fn fromCutOrder(world_session: u64, order: cuts.Order) Record {
        return .{
            .identity = .{ .world_session = world_session, .id = order.id, .kind = .cut_order },
            .material = .none,
            .quantity = 0,
            .cargo = 0,
            .status = .accepted,
            .work = .{ .cut_order = .{
                .bounds = order.selection.bounds,
                .remaining = @intCast(order.remaining()),
                .working = @intCast(order.active),
                .limit = order.limit,
                .waiting_for_food = @intCast(order.food_waiters),
                .stopped = order.mode == .stopped,
            } },
        };
    }

    pub fn fromLumberjack(world_session: u64, paid: cuts.PaidCut) Record {
        return .{
            .identity = .{ .world_session = world_session, .id = paid.ref.deadlineId(), .kind = .lumberjack },
            .material = .none,
            .quantity = 0,
            .cargo = 0,
            .status = .accepted,
            .work = .{ .lumberjack = .{
                .order = paid.ref.order,
                .root = paid.instance.root,
                .start = paid.timing.start,
                .deadline = paid.timing.deadline,
            } },
        };
    }

    pub fn terminal(self: Record) bool {
        return self.status == .completed or self.status == .cancelled;
    }

    pub fn endpoints(self: Record) [2]zones.Cell {
        return switch (self.work) {
            .quarry => |job| .{ job.source_cell, job.endpoint },
            .construction => |job| .{ job.pickup, job.target },
            .lumberjack => |job| .{ job.root, job.root },
            .cut_order => unreachable,
            .warehouse_haul, .workbench_haul, .food_haul, .direct_workbench_haul, .log_pile_haul => |job| .{ job.pickup, job.dropoff },
        };
    }

    pub fn flight(self: Record, world_size: zones.Cell) error{InvalidCell}!supply_geometry.Flight {
        const cells = self.endpoints();
        return supply_geometry.Flight.init(world_size, cells[0], cells[1]);
    }

    /// Clock samples may change presentation, but never fulfill a target or
    /// retire cargo. A late/blocked finish remains explicitly pending authority.
    pub fn phaseAt(self: Record, milliseconds: u64) Phase {
        return switch (self.status) {
            .extracting => .extracting,
            .hauling => .hauling,
            .completed => .completed,
            .cancelled => .cancelled,
            .accepted => switch (self.work) {
                .construction => |job| if (milliseconds < job.arrival_ms) .traveling else if (milliseconds < job.finish_ms) .mounting else .awaiting_authority,
                .warehouse_haul, .workbench_haul, .food_haul, .direct_workbench_haul, .log_pile_haul => |job| if (milliseconds < job.arrival_ms) .traveling else .awaiting_authority,
                .lumberjack => |worker| if (milliseconds < worker.deadline.milliseconds or
                    (milliseconds == worker.deadline.milliseconds and worker.deadline.sub_ms_ns != 0)) .extracting else .awaiting_authority,
                .cut_order, .quarry => unreachable,
            },
        };
    }

    pub fn matchesSession(self: Record, session: u64) bool {
        if (session == 0 or self.identity.world_session != session or self.identity.id == 0) return false;
        switch (self.work) {
            .cut_order => |order| return self.identity.kind == .cut_order and self.material == .none and self.cargo == 0 and self.quantity == 0 and
                (self.status == .accepted or self.terminal()) and order.revision != 0 and order.working <= order.remaining and
                order.remaining <= cuts.max_targets and order.waiting_for_food <= order.remaining - order.working and
                order.limit >= @max(1, order.working) and order.bounds.size[0] != 0 and order.bounds.size[1] != 0 and order.bounds.size[2] != 0,
            .lumberjack => |worker| {
                const timing: cuts.Timing = .{ .start = worker.start, .deadline = worker.deadline };
                timing.validate(worker.start) catch return false;
                return self.identity.kind == .lumberjack and self.material == .none and self.cargo == 0 and self.quantity == 0 and
                    (self.status == .accepted or self.status == .completed) and worker.order != 0 and
                    cuts.Ref.fromDeadlineId(self.identity.id).order == worker.order;
            },
            else => if (self.identity.kind != .delivery or self.quantity != 1) return false,
        }
        if (self.work == .food_haul) {
            if (self.material != .food_crate) return false;
            if (self.terminal()) {
                if (self.cargo != 0) return false;
            } else if (self.cargo == 0 or self.cargo > food.units_per_crate or self.foodAt(.{ .milliseconds = self.work.food_haul.arrival_ms }) == null) return false;
        } else if (!self.material.canStoreAsWarehouseBlock() or self.cargo != (if (self.terminal()) @as(u16, 0) else self.quantity)) return false;
        return switch (self.work) {
            .cut_order, .lumberjack => unreachable,
            .quarry => |job| job.quarry.world_session == session and job.destination.world_session == session and
                job.quarry.kind == .quarry and job.destination.kind == .warehouse and
                (self.status == .extracting or self.status == .hauling or self.status == .completed),
            .construction => |job| job.source.world_session == session and deliveries.constructionEndpoints(job.source, job.site) and
                (job.source.kind != .workbench or @import("workbench_production.zig").isProduct(self.material)) and
                job.arrival_ms >= job.dispatch_ms and job.finish_ms >= job.arrival_ms and
                (switch (self.status) {
                    .accepted => job.resolved_ms == null and job.refund == null,
                    .completed => job.resolved_ms != null and job.resolved_ms.? >= job.finish_ms and job.refund == null,
                    .cancelled => job.resolved_ms != null and job.resolved_ms.? >= job.finish_ms and (switch (job.refund orelse return false) {
                        .returned_to_source => true,
                        .source_missing => job.source.kind == .warehouse,
                        .discarded => job.source.kind == .workbench,
                    }),
                    else => false,
                }),
            .warehouse_haul, .workbench_haul, .food_haul, .direct_workbench_haul, .log_pile_haul => |job| job.source.world_session == session and job.destination.world_session == session and
                job.source.id != 0 and job.destination.id != 0 and
                job.source.lifetime != 0 and job.destination.lifetime != 0 and
                (switch (self.work) {
                    .warehouse_haul => job.source.kind == .warehouse and job.destination.kind == .warehouse and job.source.id != job.destination.id,
                    .workbench_haul => (job.source.kind == .warehouse and job.destination.kind == .workbench and job.destination.id == job.destination.lifetime) or
                        (job.source.kind == .workbench and job.source.id == job.source.lifetime and job.destination.kind == .warehouse),
                    .direct_workbench_haul => deliveries.directWorkbenchEndpoints(job.source, job.destination) and
                        @import("workbench_production.zig").isProduct(self.material),
                    .log_pile_haul => deliveries.logPileEndpoints(job.source, job.destination) and
                        self.material == .tree_trunk and job.pickup[2] != 0,
                    .food_haul => job.destination.kind == .warehouse and (switch (job.source.kind) {
                        .warehouse => job.source.id != job.destination.id,
                        .gatherer => job.source.lifetime == job.source.id,
                        else => false,
                    }),
                    else => unreachable,
                }) and
                job.arrival_ms >= job.dispatch_ms and
                (std.meta.eql(job.pickup, job.dropoff) == (job.arrival_ms == job.dispatch_ms)) and
                (self.status == .accepted or self.status == .completed),
        };
    }

    /// Use scheduled handover as the end of in-flight spoilage, even if the
    /// authoritative completion has yet to enter the regional stream.
    pub fn foodAt(self: Record, time: food.Time) ?food.Crate {
        if (self.work != .food_haul or self.terminal()) return null;
        const job = self.work.food_haul;
        const crate = food.Crate.init(.init(self.cargo)) catch return null;
        const elapsed = food.Tick.at(.{ .milliseconds = @min(time.milliseconds, job.arrival_ms) }).elapsedSince(.at(.{ .milliseconds = job.dispatch_ms }));
        return crate.decay(elapsed);
    }
};

pub const Terminal = struct { record: Record, cut: u64 };
pub const Change = union(enum) {
    accepted: Record,
    phase: Record,
    completed: Terminal,
    cancelled: Terminal,
    /// Membership changed; the authority has made no terminal claim.
    left: Identity,
    /// Preserve this historical revision slot without replaying an active DTO
    /// whose identity is no longer active at the envelope construction cut.
    /// This is neither a membership departure nor a terminal claim.
    superseded,
};
/// A constant-size observer cursor. A sweep reads current pages independently;
/// its starting revision is replayed afterward, never a private row snapshot.
pub const Cursor = struct {
    epoch: u64 = 0,
    sequence: u64 = 0,
    revision: ?u64 = null,
    sweep_revision: u64 = 0,
    sweep_id: u64 = 0,
    next_page: u32 = 0,
    end_page: u32 = 0,

    pub fn resync(self: *Cursor) void {
        self.revision = null;
        self.next_page = 0;
        self.end_page = 0;
    }
};

pub const Update = struct {
    region: RegionId,
    subscription_id: u64,
    epoch: u64,
    /// Advertised regional fence; the cursor separately records the contiguous
    /// sent revision, which may lag while a bounded sweep is in progress.
    revision: u64,
    cut: u64 = 0,
    cursor: Cursor = .{},
    page: u32 = 0,
    page_revision: u64 = 0,
    /// Actual bounded index work, including empty directory slots. Hash-table
    /// lookups/allocator growth are separate from row/history examinations.
    work: struct { pages: u16 = 0, history: u16 = 0, records: u16 = 0, active_checks: u16 = 0 } = .{},
    data: union(enum) {
        baseline: []Record,
        changes: struct { base_revision: u64, values: []Change },
        check,
        unavailable,
    },

    pub fn deinit(self: Update, a: std.mem.Allocator) void {
        switch (self.data) {
            .baseline => |values| a.free(values),
            .changes => |value| a.free(value.values),
            else => {},
        }
    }

    pub fn ownedBytes(self: Update) usize {
        return @sizeOf(Update) + switch (self.data) {
            .baseline => |values| values.len * @sizeOf(Record),
            .changes => |value| value.values.len * @sizeOf(Change),
            else => @as(usize, 0),
        };
    }
};

pub const TimeReference = struct {
    time: @import("world_clock.zig").Time,
    paused: bool,
    serial: u64 = 0,
    /// Selected live simulation rate. Controlled clocks publish zero so wall
    /// time cannot move a presentation ahead of an explicit controlled step.
    rate_per_mille: u16 = 1000,
};
pub const history_limit = 32;
pub const page_size = 64;
pub const regions_per_package = 16;
pub const refresh_ms = 250;
pub const maximum_payload_bytes = regions_per_package * (@sizeOf(Update) + @max(page_size * @sizeOf(Record), history_limit * @sizeOf(Change)));

/// Endpoint-only mapping for callers that need the two attachment regions.
/// Active observation uses Index.upsertFlight for the entire straight flight.
pub fn endpointRegions(layout: *const layout_module.WorldLayout, value: Record, keys: *[2]RegionId) []const RegionId {
    const source, const destination = value.endpoints();
    keys[0] = layout.encodeChunkCoords(@intCast(@as(@Vector(3, u32), source) / @as(@Vector(3, u32), @splat(32))));
    keys[1] = layout.encodeChunkCoords(@intCast(@as(@Vector(3, u32), destination) / @as(@Vector(3, u32), @splat(32))));
    return keys[0..if (keys[0] == keys[1]) @as(usize, 1) else 2];
}

const Logged = struct { revision: u64, page: u32, page_revision: u64, change: Change };
pub const Page = struct {
    revision: u64 = 0,
    /// Lightweight references into Index.jobs; the DTO is retained once per job.
    records: std.ArrayList(Key) = .empty,
    next_free: ?u32 = null,
};
pub const Region = struct {
    watchers: usize = 0,
    revision: u64 = 0,
    record_count: u32 = 0,
    /// Slots are stable and reused, independent of job-ID distribution. Empty
    /// slots retain only this shared directory metadata until region retirement.
    pages: std.ArrayList(Page) = .empty,
    free_page: ?u32 = null,
    history: std.ArrayList(Logged) = .empty,

    fn deinit(self: *Region, a: std.mem.Allocator) void {
        for (self.pages.items) |*page| page.records.deinit(a);
        self.pages.deinit(a);
        self.history.deinit(a);
    }

    fn change(self: *Region, a: std.mem.Allocator, slot: u32, value: Change) !void {
        self.revision += 1;
        const page = &self.pages.items[slot];
        page.revision += 1;
        if (self.watchers == 0) return;
        try self.history.ensureTotalCapacityPrecise(a, history_limit);
        if (self.history.items.len == history_limit) _ = self.history.orderedRemove(0);
        self.history.appendAssumeCapacity(.{ .revision = self.revision, .page = slot, .page_revision = page.revision, .change = value });
    }

    fn add(self: *Region, a: std.mem.Allocator, value: Record, accepted: bool) !u32 {
        if (self.free_page == null) {
            const slot = std.math.cast(u32, self.pages.items.len) orelse return error.OutOfMemory;
            try self.pages.append(a, .{});
            self.free_page = slot;
        }
        const slot = self.free_page.?;
        const page = &self.pages.items[slot];
        std.debug.assert(page.records.items.len < page_size);
        if (page.records.items.len == page.records.capacity) {
            try page.records.ensureTotalCapacityPrecise(a, @min(page_size, @max(8, page.records.capacity * 2)));
        }
        page.records.appendAssumeCapacity(value.identity.key());
        self.record_count += 1;
        if (page.records.items.len == page_size) {
            self.free_page = page.next_free;
            page.next_free = null;
        }
        try self.change(a, slot, if (accepted) .{ .accepted = value } else .{ .phase = value });
        return slot;
    }

    fn replace(self: *Region, a: std.mem.Allocator, slot: u32, value: Record) !void {
        std.debug.assert(std.mem.indexOfScalar(Key, self.pages.items[slot].records.items, value.identity.key()) != null);
        try self.change(a, slot, .{ .phase = value });
    }

    fn remove(self: *Region, a: std.mem.Allocator, slot: u32, id: Key, value: Change) !void {
        const page = &self.pages.items[slot];
        for (page.records.items, 0..) |record, i| if (record == id) {
            if (page.records.items.len == page_size) {
                page.next_free = self.free_page;
                self.free_page = slot;
            }
            _ = page.records.swapRemove(i);
            self.record_count -= 1;
            if (page.records.items.len == 0) {
                page.records.deinit(a);
                page.records = .empty;
            }
            try self.change(a, slot, value);
            return;
        };
        unreachable;
    }
};
const Membership = struct { region: RegionId, page: u32 };
const Entry = struct { record: Record, regions: []Membership, flight_memberships: bool };

pub const Index = struct {
    epoch: u64 = 1,
    cut: u64 = 0,
    valid: bool = true,
    jobs: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    regions: std.AutoHashMapUnmanaged(RegionId, Region) = .empty,

    pub fn deinit(self: *Index, a: std.mem.Allocator) void {
        var jobs = self.jobs.valueIterator();
        while (jobs.next()) |job| a.free(job.regions);
        var regions = self.regions.valueIterator();
        while (regions.next()) |region| region.deinit(a);
        self.jobs.deinit(a);
        self.regions.deinit(a);
        self.* = .{};
    }

    pub fn invalidate(self: *Index, a: std.mem.Allocator) void {
        const epoch = self.epoch + 1;
        const cut = self.cut + 1;
        self.deinit(a);
        self.epoch = epoch;
        self.cut = cut;
        self.valid = false;
    }

    fn ensureRegion(self: *Index, a: std.mem.Allocator, key: RegionId) !*Region {
        const entry = try self.regions.getOrPut(a, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    pub fn watch(self: *Index, a: std.mem.Allocator, key: RegionId) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        (try self.ensureRegion(a, key)).watchers += 1;
    }

    pub fn unwatch(self: *Index, a: std.mem.Allocator, key: RegionId) void {
        if (!self.valid) return;
        const region = self.regions.getPtr(key) orelse return;
        std.debug.assert(region.watchers != 0);
        region.watchers -= 1;
        if (region.watchers == 0) {
            region.history.deinit(a);
            region.history = .empty;
        }
        self.prune(a, key);
    }

    fn prune(self: *Index, a: std.mem.Allocator, key: RegionId) void {
        const region = self.regions.getPtr(key).?;
        if (region.watchers != 0 or region.record_count != 0) return;
        var removed = self.regions.fetchRemove(key).?.value;
        removed.deinit(a);
    }

    pub fn upsert(self: *Index, a: std.mem.Allocator, value: Record, keys: []const RegionId) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        const copied = try a.alloc(Membership, keys.len);
        errdefer a.free(copied);
        for (keys, copied) |key, *item| item.* = .{ .region = key, .page = undefined };
        try self.install(a, value, copied, false);
    }

    /// Both endpoints and every positive-length transit chunk remain members
    /// throughout all active phases. No clock tick moves or reindexes a job.
    /// A two-pass iterator allocates exactly one compact membership array.
    pub fn upsertFlight(self: *Index, a: std.mem.Allocator, world: *const layout_module.WorldLayout, value: Record) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        const route = try value.flight(world.size_in_blocks);
        if (self.jobs.getPtr(value.identity.key())) |entry| {
            if (entry.flight_memberships and std.meta.eql(entry.record.endpoints(), value.endpoints())) {
                try self.replace(a, entry, value);
                return;
            }
        }
        var chunks = route.chunks();
        var count: usize = 0;
        while (chunks.next() != null) count += 1;
        const copied = try a.alloc(Membership, count);
        errdefer a.free(copied);
        chunks = route.chunks();
        for (copied) |*item| item.* = .{ .region = world.encodeChunkCoords(@intCast(@as(@Vector(3, u32), chunks.next().?))), .page = undefined };
        try self.install(a, value, copied, true);
    }

    /// One membership per box chunk, independent of any pending or paid root.
    pub fn upsertCutOrder(self: *Index, a: std.mem.Allocator, world: *const layout_module.WorldLayout, record: Record) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        var value = record;
        value.work.cut_order.revision = self.cut + 1;
        if (self.jobs.getPtr(value.identity.key())) |entry| {
            const previous = entry.record.work.cut_order;
            std.debug.assert(std.meta.eql(previous.bounds, value.work.cut_order.bounds));
            value.work.cut_order.revision = previous.revision;
            if (std.meta.eql(previous, value.work.cut_order)) return;
            value.work.cut_order.revision = self.cut + 1;
            try self.replace(a, entry, value);
            return;
        }
        var chunks = value.work.cut_order.bounds.chunks(world.size_in_blocks);
        const x, const y, const z = chunks.counts;
        const memberships = try a.alloc(Membership, @as(usize, x) * y * z);
        errdefer a.free(memberships);
        for (memberships) |*item| item.* = .{ .region = world.encodeChunkCoords(@intCast(@as(@Vector(3, u32), chunks.next().?))), .page = undefined };
        try self.install(a, value, memberships, false);
    }

    fn replace(self: *Index, a: std.mem.Allocator, entry: *Entry, value: Record) !void {
        self.cut += 1;
        for (entry.regions) |item| try self.regions.getPtr(item.region).?.replace(a, item.page, value);
        entry.record = value;
    }

    fn membershipLess(_: void, lhs: Membership, rhs: Membership) bool {
        return lhs.region < rhs.region;
    }

    /// Sorting once and merging old/new memberships avoids quadratic discovery
    /// and replacement work for flights crossing thousands of chunk planes.
    fn install(self: *Index, a: std.mem.Allocator, value: Record, copied: []Membership, flight_memberships: bool) !void {
        std.mem.sort(Membership, copied, {}, membershipLess);
        for (copied, 0..) |item, i| if (i != 0 and copied[i - 1].region == item.region) return error.DuplicateJobRegion;
        self.cut += 1;
        const old = self.jobs.get(value.identity.key());
        if (old == null) try self.jobs.ensureUnusedCapacity(a, 1);
        const previous: []const Membership = if (old) |entry| entry.regions else &.{};
        var before: usize = 0;
        for (copied) |*item| {
            while (before < previous.len and previous[before].region < item.region) : (before += 1) {
                const departed = previous[before];
                try self.regions.getPtr(departed.region).?.remove(a, departed.page, value.identity.key(), .{ .left = value.identity });
                self.prune(a, departed.region);
            }
            const region = try self.ensureRegion(a, item.region);
            item.page = if (before < previous.len and previous[before].region == item.region) blk: {
                const slot = previous[before].page;
                before += 1;
                try region.replace(a, slot, value);
                break :blk slot;
            } else try region.add(a, value, old == null);
        }
        for (previous[before..]) |item| {
            try self.regions.getPtr(item.region).?.remove(a, item.page, value.identity.key(), .{ .left = value.identity });
            self.prune(a, item.region);
        }
        self.jobs.putAssumeCapacity(value.identity.key(), .{ .record = value, .regions = copied, .flight_memberships = flight_memberships });
        if (old) |entry| a.free(entry.regions);
    }

    /// Handover is already committed when this disposable projection runs.
    pub fn complete(self: *Index, a: std.mem.Allocator, id: Key) !void {
        try self.finish(a, id, .completed);
    }

    pub fn cancelCutOrder(self: *Index, a: std.mem.Allocator, identity: Identity) !void {
        std.debug.assert(identity.kind == .cut_order);
        try self.finish(a, identity.key(), .cancelled);
    }

    fn finish(self: *Index, a: std.mem.Allocator, id: Key, status: Status) !void {
        if (!self.valid) return;
        const entry = self.jobs.get(id) orelse return;
        std.debug.assert(entry.record.work != .construction);
        var value = entry.record;
        value.status = status;
        value.cargo = 0;
        try self.retire(a, id, value);
    }

    pub const ConstructionResult = struct {
        resolved_ms: u64,
        /// null means installed; otherwise how the cancelled cargo was settled.
        cancellation: ?CancellationRefund = null,
    };

    pub fn resolveConstruction(self: *Index, a: std.mem.Allocator, id: u64, result: ConstructionResult) !void {
        if (!self.valid) return;
        const entry = self.jobs.get(id) orelse return;
        std.debug.assert(entry.record.work == .construction);
        var value = entry.record;
        value.status = if (result.cancellation != null) .cancelled else .completed;
        value.cargo = 0;
        value.work.construction.resolved_ms = result.resolved_ms;
        value.work.construction.refund = result.cancellation;
        try self.retire(a, id, value);
    }

    fn retire(self: *Index, a: std.mem.Allocator, id: Key, value: Record) !void {
        errdefer self.invalidate(a);
        const entry = self.jobs.get(id).?;
        self.cut += 1;
        const terminal_event: Terminal = .{ .record = value, .cut = self.cut };
        for (entry.regions) |item| {
            try self.regions.getPtr(item.region).?.remove(a, item.page, id, if (value.status == .cancelled) .{ .cancelled = terminal_event } else .{ .completed = terminal_event });
            self.prune(a, item.region);
        }
        _ = self.jobs.remove(id);
        a.free(entry.regions);
    }

    pub fn dirty(self: *const Index, key: RegionId, cursor: Cursor) bool {
        const region = self.regions.getPtr(key);
        const revision = if (region) |value| value.revision else 0;
        return cursor.epoch != self.epoch or cursor.revision != revision or cursor.next_page < cursor.end_page;
    }

    pub fn check(self: *const Index, key: RegionId, token: u64, cursor: Cursor) Update {
        const region = self.regions.getPtr(key);
        return .{ .region = key, .subscription_id = token, .epoch = self.epoch, .revision = if (region) |value| value.revision else 0, .cut = self.cut, .cursor = cursor, .data = if (self.valid) .check else .unavailable };
    }

    /// At most one directory slot/64 rows or 32 history entries. Empty slots
    /// consume the same one-envelope work allowance; no seek scans a region.
    pub fn publication(self: *const Index, a: std.mem.Allocator, key: RegionId, token: u64, previous: Cursor) !Update {
        var result = self.check(key, token, previous);
        var cursor = previous;
        cursor.epoch = self.epoch;
        if (!self.valid) {
            cursor.resync();
            cursor.revision = 0;
            cursor.sequence += 1;
            result.cursor = cursor;
            return result;
        }
        if (previous.epoch != self.epoch) cursor.resync();
        if (cursor.next_page >= cursor.end_page and cursor.revision == result.revision) return result;
        const region = self.regions.getPtr(key);
        const history = if (region) |value| value.history.items else &.{};
        if (cursor.next_page >= cursor.end_page and cursor.revision != null and history.len != 0 and
            cursor.revision.? < result.revision and cursor.revision.? + 1 >= history[0].revision)
        {
            var first: usize = 0;
            while (history[first].revision <= cursor.revision.?) : (first += 1) {}
            var end = first + 1;
            while (end < history.len and history[end].page == history[first].page) : (end += 1) {}
            const values = try a.alloc(Change, end - first);
            var active_checks: u16 = 0;
            for (values, history[first..end]) |*value, logged| {
                value.* = logged.change;
                switch (logged.change) {
                    .accepted, .phase => |record| {
                        active_checks += 1;
                        const active = self.jobs.getPtr(record.identity.key());
                        // Envelopes formed after terminal-floor advancement
                        // must not launder an old active history payload through
                        // their newer construction cut. IDs never reopen after
                        // authoritative retirement within a world session.
                        if (active == null or !std.meta.eql(active.?.record.identity, record.identity)) value.* = .superseded;
                    },
                    else => {},
                }
            }
            result.page = history[first].page;
            result.page_revision = history[end - 1].page_revision;
            result.data = .{ .changes = .{ .base_revision = history[first].page_revision - 1, .values = values } };
            result.work = .{ .history = @intCast(@min(history.len, end + 1)), .records = @intCast(values.len), .active_checks = active_checks };
            cursor.revision = history[end - 1].revision;
        } else {
            if (cursor.next_page >= cursor.end_page) {
                cursor.sweep_id = cursor.sequence + 1;
                cursor.sweep_revision = result.revision;
                cursor.next_page = 0;
                cursor.end_page = @intCast(@max(1, if (region) |value| value.pages.items.len else 0));
                cursor.revision = null;
            }
            result.page = cursor.next_page;
            const page: ?*const Page = if (region != null and result.page < region.?.pages.items.len) &region.?.pages.items[result.page] else null;
            result.page_revision = if (page) |value| value.revision else 0;
            const references: []const Key = if (page) |value| value.records.items else &.{};
            const records = try a.alloc(Record, references.len);
            for (references, records) |id, *value| value.* = self.jobs.getPtr(id).?.record;
            result.data = .{ .baseline = records };
            result.work = .{ .pages = 1, .records = @intCast(result.data.baseline.len) };
            cursor.next_page += 1;
            if (cursor.next_page == cursor.end_page) cursor.revision = cursor.sweep_revision;
        }
        cursor.sequence += 1;
        result.cursor = cursor;
        return result;
    }
};
