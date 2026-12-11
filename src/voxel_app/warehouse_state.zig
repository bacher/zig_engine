//! Simulation-owned warehouse aggregates. The service executor owns mutation;
//! terrain, player inventory, and publication commit around these local APIs.
const std = @import("std");
pub const layout = @import("warehouse_layout.zig");
pub const claims_module = @import("warehouse_claims.zig");
pub const deliveries = @import("warehouse_deliveries.zig");
pub const quarry_jobs = @import("quarry_jobs.zig");
pub const construction_jobs = @import("construction_jobs.zig");
pub const Identity = @import("construction_state.zig").Identity;
pub const BlockType = @import("engine").voxel_chunk.BlockType;
pub const Cell = layout.Cell;
pub const Geometry = layout.Geometry;
pub const Transition = deliveries.Transition;
pub const Error = error{ InvalidIdentity, InvalidMaterial, InvalidRole, InvalidQuantity, InvalidStock, InvalidActiveCount, CapacityExceeded, EmptyStock, Stopped, Busy, NotStopped, MissingWarehouse, ConflictingClaim, IdentityExhausted, RevisionExhausted, SameWarehouse, InvalidObligations, InvalidJobSchedule, Overflow, QuarryTimingRequired, ConstructionTimingRequired, TargetClaimed, NotDue } || layout.Error || deliveries.Error || std.mem.Allocator.Error;
/// A warehouse's redistribution policy. Quarry and construction admissions do
/// not depend on this role. Unknown external values are rejected before mutation.
pub const Role = enum(u8) {
    normal = 0,
    requesting = 1,
    providing = 2,
    _,

    pub fn isValid(self: Role) bool {
        return switch (self) {
            .normal, .requesting, .providing => true,
            else => false,
        };
    }
};
const Accounting = struct { incoming: u32 = 0, obligations: u32 = 0, refund_slots: u32 = 0 };

/// validate() creates one empty accounting table and reserves it once. Four
/// buckets per row cover 80%-load power-of-two rounding; the fixed allowance
/// covers the minimum table, header and alignment. There is no growth overlap.
pub fn validationMemoryBound(warehouse_count: usize) !usize {
    const bucket_bytes = @sizeOf(u64) + @sizeOf(Accounting) + 1;
    return std.math.add(usize, 512, try std.math.mul(usize, warehouse_count, 4 * bucket_bytes));
}

pub const Record = struct {
    identity: Identity,
    geometry: Geometry,
    material: BlockType,
    role: Role = .normal,
    stock: u16 = 0,
    incoming: u16 = 0,
    /// Rebuilt from accepted outgoing construction cargo. This holds only
    /// physical room for a refund; it is neither stock nor incoming demand.
    refund_slots: u16 = 0,
    active: u8,
    enabled: bool = true,
    obligations: u32 = 0,
    revision: u64 = 0,

    pub fn init(identity: Identity, geometry: Geometry, material: BlockType) Error!Record {
        return initWithRole(identity, geometry, material, .normal);
    }

    pub fn initWithRole(identity: Identity, geometry: Geometry, material: BlockType, role: Role) Error!Record {
        try geometry.bounds.validate();
        const result: Record = .{ .identity = identity, .geometry = geometry, .material = material, .role = role, .active = geometry.bounds.count() };
        try result.validate();
        return result;
    }

    pub fn validate(self: Record) Error!void {
        if (self.identity.kind != .warehouse or self.identity.id == 0 or self.identity.lifetime == 0) return error.InvalidIdentity;
        try self.geometry.bounds.validate();
        if (!self.material.canStoreInWarehouse()) return error.InvalidMaterial;
        if (!self.role.isValid()) return error.InvalidRole;
        if (self.active > self.geometry.bounds.count()) return error.InvalidActiveCount;
        if (@as(u32, self.stock) + self.incoming + self.refund_slots > self.physicalCapacity()) return error.InvalidStock;
    }

    pub fn physicalCapacity(self: Record) u16 {
        return @as(u16, self.geometry.bounds.count()) * layout.levels;
    }

    pub fn activeCapacity(self: Record) u16 {
        return @as(u16, self.active) * layout.levels;
    }

    pub fn demand(self: Record) u16 {
        return @as(u16, self.active) * 4 -| (self.stock + self.incoming);
    }

    pub fn admissionRoom(self: Record) u16 {
        return @min(self.activeCapacity() -| (self.stock + self.incoming), self.physicalCapacity() -| (self.stock + self.incoming + self.refund_slots));
    }

    pub fn canAdd(self: Record, quantity: u16) bool {
        return quantity > 0 and quantity <= self.admissionRoom();
    }

    pub fn canManage(self: Record) bool {
        return !self.enabled and self.stock == 0 and self.incoming == 0 and self.refund_slots == 0 and self.obligations == 0;
    }

    pub fn ensureRevision(self: Record) Error!void {
        if (self.revision == std.math.maxInt(u64)) return error.RevisionExhausted;
    }

    pub fn put(self: *Record, material: BlockType, quantity: u16) Error!void {
        if (material != self.material or !material.canStoreInWarehouse()) return error.InvalidMaterial;
        if (quantity == 0) return error.InvalidQuantity;
        if (!self.canAdd(quantity)) return error.CapacityExceeded;
        try self.ensureRevision();
        self.stock += quantity;
        self.revision += 1;
    }

    pub fn take(self: *Record, quantity: u16) Error!BlockType {
        if (quantity == 0) return error.InvalidQuantity;
        if (quantity > self.stock) return error.EmptyStock;
        try self.ensureRevision();
        self.stock -= quantity;
        self.revision += 1;
        return self.material;
    }

    pub fn setActive(self: *Record, active: u8) Error!bool {
        if (active > self.geometry.bounds.count()) return error.InvalidActiveCount;
        if (self.active == active) return false;
        try self.ensureRevision();
        self.active = active;
        self.revision += 1;
        return true;
    }

    pub fn setEnabled(self: *Record, enabled: bool) Error!bool {
        if (self.enabled == enabled) return false;
        try self.ensureRevision();
        self.enabled = enabled;
        self.revision += 1;
        return true;
    }

    pub fn changeMaterial(self: *Record, material: BlockType) Error!bool {
        if (!material.canStoreInWarehouse()) return error.InvalidMaterial;
        if (!self.canManage()) return if (self.enabled) error.NotStopped else error.Busy;
        if (self.material == material) return false;
        try self.ensureRevision();
        self.material = material;
        self.revision += 1;
        return true;
    }

    /// Role edits are independent of Stop, stock and accepted obligations.
    pub fn setRole(self: *Record, role: Role) Error!bool {
        if (!role.isValid()) return error.InvalidRole;
        if (self.role == role) return false;
        try self.ensureRevision();
        self.role = role;
        self.revision += 1;
        return true;
    }

    pub fn occupied(self: Record, derived: layout.Layout, world_width: u32, cell: Cell) bool {
        const relative = self.geometry.relativeCell(world_width, cell) orelse return false;
        return derived.occupied(self.stock, self.active, relative);
    }
};

pub const State = struct {
    records: std.AutoHashMapUnmanaged(u64, Record) = .empty,
    /// Disposable permutations; never serialized or independently writable stock.
    layouts: std.AutoHashMapUnmanaged(u64, layout.Layout) = .empty,
    claims: claims_module.Index = .{},
    delivery_state: deliveries.Store = .{},
    /// Rebuilt from accepted jobs, never independently serialized.
    quarry_work: quarry_jobs.Index = .{},
    construction_work: construction_jobs.Index = .{},
    world_session: u64 = 0,
    world_size: Cell = .{ 0, 0, 0 },
    next_id: u64 = 1,
    revision: u64 = 0,
    /// Disposable supply-cache generation, independent of stock/configuration.
    /// Rebuilt with claims on restore; never part of the saved warehouse image.
    geometry_revision: u64 = 0,
    record_limit: usize = 4096,

    pub fn init(world_session: u64, world_size: Cell) State {
        return .{ .world_session = world_session, .world_size = world_size };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.records.deinit(allocator);
        self.layouts.deinit(allocator);
        self.claims.deinit(allocator);
        self.delivery_state.deinit(allocator);
        self.quarry_work.deinit(allocator);
        self.construction_work.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: State, allocator: std.mem.Allocator) !State {
        var result = self;
        result.claims = .{};
        result.layouts = .empty;
        result.quarry_work = .{};
        result.construction_work = .{};
        result.records = try self.records.clone(allocator);
        errdefer result.records.deinit(allocator);
        result.delivery_state = try self.delivery_state.clone(allocator);
        errdefer result.delivery_state.deinit(allocator);
        try result.rebuildClaims(allocator);
        errdefer {
            result.claims.deinit(allocator);
            result.layouts.deinit(allocator);
        }
        try result.quarry_work.rebuild(allocator, result.delivery_state.records);
        errdefer result.quarry_work.deinit(allocator);
        errdefer result.construction_work.deinit(allocator);
        try result.rebuildConstructionWork(allocator);
        return result;
    }

    pub fn estimatedOwnedBytes(self: State) usize {
        return self.records.capacity() * (@sizeOf(u64) + @sizeOf(Record) + 1) +
            self.delivery_state.records.capacity() * (@sizeOf(u64) + @sizeOf(deliveries.Delivery) + 1) +
            self.quarry_work.counts.capacity() * (@sizeOf(u64) + @sizeOf(quarry_jobs.Counts) + 1) + self.quarry_work.deadlines.capacity * @sizeOf(quarry_jobs.Event) +
            self.construction_work.counts.capacity() * (@sizeOf(Identity) + @sizeOf(u32) + 1) +
            self.construction_work.targets.capacity() * (@sizeOf(construction_jobs.Target) + @sizeOf(construction_jobs.Claim) + 1) +
            self.construction_work.parked.capacity() * (@sizeOf(u32) + @sizeOf(construction_jobs.Parked) + 1) +
            (self.construction_work.deadlines.capacity() + self.construction_work.waiting.buffer.len) * @sizeOf(construction_jobs.Event) +
            self.layouts.capacity() * (@sizeOf(u64) + @sizeOf(layout.Layout) + 1) + self.claims.estimatedOwnedBytes();
    }

    pub fn ensureRevision(self: *const State) Error!void {
        if (self.revision == std.math.maxInt(u64)) return error.RevisionExhausted;
    }

    fn ensureGeometryRevision(self: *const State) Error!void {
        if (self.geometry_revision == std.math.maxInt(u64)) return error.RevisionExhausted;
    }

    /// Call only after ensureRevision succeeds and the complete resource/record
    /// mutation is ready to commit. There are no fallible operations afterward.
    pub fn commitChanged(self: *State) void {
        std.debug.assert(self.revision != std.math.maxInt(u64));
        self.revision += 1;
    }

    pub fn touch(self: *State) Error!void {
        try self.ensureRevision();
        self.commitChanged();
    }

    pub fn get(self: *const State, identity: Identity) ?Record {
        const record = self.records.get(identity.id) orelse return null;
        return if (record.identity.eql(identity)) record else null;
    }

    pub fn getPtr(self: *State, identity: Identity) ?*Record {
        const record = self.records.getPtr(identity.id) orelse return null;
        return if (record.identity.eql(identity)) record else null;
    }

    pub fn layoutFor(self: *const State, identity: Identity) ?*const layout.Layout {
        _ = self.get(identity) orelse return null;
        return self.layouts.getPtr(identity.id);
    }

    pub fn occupied(self: *const State, identity: Identity, cell: Cell) bool {
        const record = self.get(identity) orelse return false;
        return record.occupied((self.layoutFor(identity) orelse return false).*, self.world_size[0], cell);
    }

    /// Terrain members, support, reach and blueprint-target checks must already
    /// be established by the service in the same serialized confirmation.
    pub fn register(self: *State, allocator: std.mem.Allocator, geometry: Geometry, material: BlockType) Error!Record {
        return self.registerWithRole(allocator, geometry, material, .normal);
    }

    pub fn registerWithRole(self: *State, allocator: std.mem.Allocator, geometry: Geometry, material: BlockType, role: Role) Error!Record {
        try geometry.validate(self.world_size);
        try self.ensureRevision();
        try self.ensureGeometryRevision();
        if (self.records.count() >= self.record_limit) return error.Busy;
        if (self.next_id == std.math.maxInt(u64)) return error.IdentityExhausted;
        if (!try self.claims.canInsert(self.world_size, geometry)) return error.ConflictingClaim;
        const identity: Identity = .{ .world_session = self.world_session, .kind = .warehouse, .id = self.next_id, .lifetime = self.next_id };
        const record = try Record.initWithRole(identity, geometry, material, role);
        try self.records.ensureUnusedCapacity(allocator, 1);
        try self.layouts.ensureUnusedCapacity(allocator, 1);
        self.claims.insert(allocator, self.world_size, .{ .identity = identity, .geometry = geometry }) catch |err| switch (err) {
            error.DuplicateRegistration => return error.InvalidIdentity,
            else => |failure| return failure,
        };
        self.records.putAssumeCapacityNoClobber(identity.id, record);
        self.layouts.putAssumeCapacityNoClobber(identity.id, layout.Layout.init(geometry));
        self.next_id += 1;
        self.geometry_revision += 1;
        self.commitChanged();
        return record;
    }

    pub fn unregister(self: *State, allocator: std.mem.Allocator, identity: Identity) Error!Record {
        const record = self.get(identity) orelse return error.MissingWarehouse;
        if (!record.canManage()) return if (record.enabled) error.NotStopped else error.Busy;
        try self.ensureRevision();
        try self.ensureGeometryRevision();
        self.claims.remove(allocator, self.world_size, .{ .identity = identity, .geometry = record.geometry });
        _ = self.records.remove(identity.id);
        _ = self.layouts.remove(identity.id);
        self.geometry_revision += 1;
        self.commitChanged();
        return record;
    }

    pub fn rebuildClaims(self: *State, allocator: std.mem.Allocator) Error!void {
        try self.ensureGeometryRevision();
        var rebuilt: claims_module.Index = .{};
        errdefer rebuilt.deinit(allocator);
        var rebuilt_layouts: std.AutoHashMapUnmanaged(u64, layout.Layout) = .empty;
        errdefer rebuilt_layouts.deinit(allocator);
        try rebuilt_layouts.ensureTotalCapacity(allocator, self.records.count());
        var iterator = self.records.valueIterator();
        while (iterator.next()) |record| {
            try record.validate();
            try record.geometry.validate(self.world_size);
            if (!try rebuilt.canInsert(self.world_size, record.geometry)) return error.ConflictingClaim;
            rebuilt.insert(allocator, self.world_size, .{ .identity = record.identity, .geometry = record.geometry }) catch |err| switch (err) {
                error.DuplicateRegistration => return error.InvalidIdentity,
                else => |failure| return failure,
            };
            rebuilt_layouts.putAssumeCapacityNoClobber(record.identity.id, layout.Layout.init(record.geometry));
        }
        self.claims.deinit(allocator);
        self.claims = rebuilt;
        self.layouts.deinit(allocator);
        self.layouts = rebuilt_layouts;
        self.geometry_revision += 1;
    }

    /// No routing, cost, worker allocation, or clock is introduced here. The
    /// caller establishes those prerequisites; this transition owns real stock,
    /// delivery cargo, a matching destination promise, and both obligations.
    pub fn startDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, quantity: u16) Error!Transition {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = quantity };
        if (try self.delivery_state.existing(id, intent)) |_| return .replayed;
        try self.ensureRevision();
        if (source_id.eql(destination_id)) return error.SameWarehouse;
        const source = self.getPtr(source_id) orelse return error.MissingWarehouse;
        const destination = self.getPtr(destination_id) orelse return error.MissingWarehouse;
        if (!source.enabled or !destination.enabled) return error.Stopped;
        if (material != source.material or material != destination.material or !material.canStoreInWarehouse()) return error.InvalidMaterial;
        if (quantity == 0) return error.InvalidQuantity;
        if (source.stock < quantity) return error.EmptyStock;
        if (!destination.canAdd(quantity)) return error.CapacityExceeded;
        if (source.obligations == std.math.maxInt(u32) or destination.obligations == std.math.maxInt(u32)) return error.Busy;
        try source.ensureRevision();
        try destination.ensureRevision();
        try self.delivery_state.prepare(allocator);
        // All failure points precede the coherent transition.
        source.stock -= quantity;
        destination.incoming += quantity;
        source.obligations += 1;
        destination.obligations += 1;
        source.revision += 1;
        destination.revision += 1;
        self.delivery_state.install(.{ .id = id, .intent = intent, .cargo = quantity, .remaining_promise = quantity });
        self.commitChanged();
        return .applied;
    }

    /// Prepare the destination half before removing a certified physical source.
    /// The executor must commit this immediately after successful removal, with
    /// no intervening mutation or fallible work. No player inventory is involved.
    pub fn prepareQuarryDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source: Identity, destination_id: Identity, material: BlockType, schedule: quarry_jobs.Schedule) Error!deliveries.Delivery {
        if (source.kind != .quarry or source.id == 0 or source.lifetime != source.id or source.world_session != self.world_session) return error.InvalidIdentity;
        const intent: deliveries.Intent = .{ .source = source, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        try schedule.validate(self.world_size, material);
        try self.ensureRevision();
        const destination = self.get(destination_id) orelse return error.MissingWarehouse;
        if (!destination.enabled) return error.Stopped;
        if (destination.material != material) return error.InvalidMaterial;
        if (destination.demand() == 0 or !destination.canAdd(1)) return error.CapacityExceeded;
        if (destination.obligations == std.math.maxInt(u32) or self.quarry_work.get(source.id).obligations == std.math.maxInt(u32)) return error.Busy;
        try destination.ensureRevision();
        try self.delivery_state.prepare(allocator);
        try self.quarry_work.prepare(allocator, source.id);
        return .{ .id = id, .intent = intent, .cargo = 1, .remaining_promise = 1, .work = .{ .quarry = schedule } };
    }

    pub fn commitQuarryDelivery(self: *State, delivery: deliveries.Delivery) void {
        const destination = self.getPtr(delivery.intent.destination).?;
        destination.incoming += 1;
        destination.obligations += 1;
        destination.revision += 1;
        self.delivery_state.install(delivery);
        self.quarry_work.install(delivery.id, delivery.intent.source.id, delivery.work.quarry);
        self.commitChanged();
    }

    pub fn handover(self: *State, id: u64) Error!Transition {
        if (self.delivery_state.records.get(id)) |delivery| {
            if (delivery.work == .quarry) return error.QuarryTimingRequired;
            if (delivery.work == .construction) return error.ConstructionTimingRequired;
        }
        return self.handoverAccepted(id);
    }

    /// Source stock, refund room, exclusive target and site occupancy are one
    /// acceptance. The service has already confirmed live support/site geometry.
    pub fn prepareConstructionDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, site: Identity, material: BlockType, schedule: construction_jobs.Schedule) Error!deliveries.Delivery {
        if (site.kind != .construction or site.id == 0 or site.lifetime == 0 or site.world_session != self.world_session) return error.InvalidIdentity;
        const intent: deliveries.Intent = .{ .source = source_id, .destination = site, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        try schedule.validate(self.world_size);
        try self.ensureRevision();
        const source = self.get(source_id) orelse return error.MissingWarehouse;
        if (!source.enabled) return error.Stopped;
        if (source.material != material or !material.canStoreInWarehouse()) return error.InvalidMaterial;
        if (source.stock == 0) return error.EmptyStock;
        if (source.obligations == std.math.maxInt(u32) or self.construction_work.count(site) == std.math.maxInt(u32)) return error.Busy;
        try source.ensureRevision();
        try self.delivery_state.prepare(allocator);
        try self.construction_work.prepare(allocator, site, schedule.cell_index);
        return .{ .id = id, .intent = intent, .cargo = 1, .remaining_promise = 0, .work = .{ .construction = schedule } };
    }

    pub fn commitConstructionDelivery(self: *State, allocator: std.mem.Allocator, delivery: deliveries.Delivery) void {
        const source = self.getPtr(delivery.intent.source).?;
        source.stock -= 1;
        source.refund_slots += 1;
        source.obligations += 1;
        source.revision += 1;
        self.delivery_state.install(delivery);
        self.construction_work.install(allocator, delivery.id, delivery.intent.destination, delivery.work.construction);
        self.commitChanged();
    }

    /// Prepare before changing physical construction progress. There must be no
    /// fallible work between a successful fulfillment and terminal accounting.
    pub fn prepareConstructionFinish(self: *State, id: u64) Error!deliveries.Delivery {
        const delivery = self.delivery_state.records.get(id) orelse return error.MissingDelivery;
        if (delivery.work != .construction or delivery.cargo != 1 or delivery.remaining_promise != 0) return error.InvalidDeliveryState;
        try self.ensureRevision();
        if (self.get(delivery.intent.source)) |source| {
            if (source.refund_slots == 0 or source.obligations == 0 or source.material != delivery.intent.material) return error.InvalidDeliveryState;
            try source.ensureRevision();
        }
        return delivery;
    }

    /// Stop/A=0 and stock above the active target do not affect reserved refunds.
    /// A needed refund loses its original registration rather than crediting a
    /// successor. Valid task-owned cargo may still install after source removal.
    pub fn commitConstructionFinish(self: *State, delivery: deliveries.Delivery, refund: bool) void {
        if (self.getPtr(delivery.intent.source)) |source| {
            source.refund_slots -= 1;
            source.obligations -= 1;
            if (refund) source.stock += 1;
            source.revision += 1;
        }
        self.construction_work.finish(delivery.intent.destination, delivery.work.construction.cell_index);
        self.delivery_state.retire(delivery.id);
        self.commitChanged();
    }

    pub fn rebuildConstructionWork(self: *State, allocator: std.mem.Allocator) Error!void {
        try self.construction_work.rebuild(allocator, self.delivery_state.records);
        var records = self.records.valueIterator();
        while (records.next()) |record| record.refund_slots = 0;
        var jobs = self.delivery_state.records.valueIterator();
        while (jobs.next()) |job| {
            if (job.work != .construction) continue;
            if (self.getPtr(job.intent.source)) |source| source.refund_slots = std.math.add(u16, source.refund_slots, 1) catch return error.InvalidObligations;
        }
    }

    /// Event remains queued until this transition succeeds. Late processing
    /// retains both absolute deadlines, including a zero-duration transport.
    pub fn advanceQuarryEvent(self: *State, event: quarry_jobs.Event, now_ms: u64) Error!Transition {
        if (now_ms < event.at) return error.NotDue;
        if (event.id == 0) return error.InvalidDeliveryId;
        const delivery = self.delivery_state.records.getPtr(event.id) orelse {
            if (event.id < self.delivery_state.next_id) return .replayed;
            return error.MissingDelivery;
        };
        const job = if (delivery.work == .quarry) &delivery.work.quarry else return error.InvalidDeliveryState;
        if (event.kind == .arrival) {
            if (event.at != job.arrival_due_ms or job.phase != .hauling) return error.InvalidDeliveryState;
            return self.handoverAccepted(event.id);
        }
        if (event.at != job.extraction_due_ms) return error.InvalidDeliveryState;
        if (job.phase == .hauling) return .replayed;
        try self.ensureRevision();
        self.quarry_work.finishExtraction(delivery.intent.source.id);
        job.phase = .hauling;
        self.commitChanged();
        return .applied;
    }

    fn handoverAccepted(self: *State, id: u64) Error!Transition {
        if (id == 0) return error.InvalidDeliveryId;
        const delivery = self.delivery_state.records.getPtr(id) orelse {
            if (id < self.delivery_state.next_id) return .replayed;
            return error.MissingDelivery;
        };
        try self.ensureRevision();
        const source = if (delivery.work != .quarry) self.getPtr(delivery.intent.source) orelse return error.MissingWarehouse else null;
        const destination = self.getPtr(delivery.intent.destination) orelse return error.MissingWarehouse;
        const quantity = delivery.intent.quantity;
        if (quantity == 0 or delivery.cargo != quantity or delivery.remaining_promise != quantity or destination.incoming < quantity or
            (if (source) |from| from.obligations == 0 or from.material != delivery.intent.material else self.quarry_work.get(delivery.intent.source.id).obligations == 0) or
            destination.obligations == 0 or destination.material != delivery.intent.material or
            @as(u32, destination.stock) + quantity > destination.physicalCapacity()) return error.InvalidDeliveryState;
        if (source) |from| try from.ensureRevision();
        try destination.ensureRevision();
        // The delivery consumes its own promise, including after Stop/A=0.
        destination.incoming -= quantity;
        destination.stock += quantity;
        if (source) |from| {
            from.obligations -= 1;
            from.revision += 1;
        } else self.quarry_work.finishHandover(delivery.intent.source.id);
        destination.obligations -= 1;
        destination.revision += 1;
        self.delivery_state.retire(id);
        self.commitChanged();
        return .applied;
    }

    /// Capture/load validation is allowed to scan task records; ordinary stock
    /// mutations and handovers use only local aggregates and matching records.
    pub fn validate(self: *const State, allocator: std.mem.Allocator) Error!void {
        if (self.next_id == 0 or self.records.count() > self.record_limit) return error.InvalidIdentity;
        try self.delivery_state.validate();
        var accounting: std.AutoHashMapUnmanaged(u64, Accounting) = .empty;
        defer accounting.deinit(allocator);
        try accounting.ensureTotalCapacity(allocator, self.records.count());
        var construction_count: usize = 0;
        var jobs = self.delivery_state.records.valueIterator();
        while (jobs.next()) |delivery| if (delivery.work == .construction) {
            construction_count += 1;
        };
        const targets = try allocator.alloc(construction_jobs.Target, construction_count);
        defer allocator.free(targets);
        var target_count: usize = 0;
        var records = self.records.iterator();
        while (records.next()) |entry| {
            const record = entry.value_ptr.*;
            try record.validate();
            try record.geometry.validate(self.world_size);
            if (entry.key_ptr.* != record.identity.id or record.identity.id >= self.next_id or record.identity.world_session != self.world_session) return error.InvalidIdentity;
            accounting.putAssumeCapacityNoClobber(record.identity.id, .{});
        }
        var accepted = self.delivery_state.records.valueIterator();
        while (accepted.next()) |delivery| {
            if (delivery.intent.source.id == 0 or delivery.intent.source.lifetime == 0 or
                delivery.intent.destination.id == 0 or delivery.intent.destination.lifetime == 0 or
                delivery.intent.source.world_session != self.world_session or delivery.intent.destination.world_session != self.world_session) return error.InvalidIdentity;
            if (delivery.quarrySchedule()) |job| try job.validate(self.world_size, delivery.intent.material);
            if (delivery.intent.source.eql(delivery.intent.destination)) return error.InvalidDeliveryState;
            if (delivery.constructionSchedule()) |job| {
                try job.validate(self.world_size);
                if (delivery.intent.source.id >= self.next_id) return error.InvalidIdentity;
                targets[target_count] = .{ .site = delivery.intent.destination, .cell_index = job.cell_index };
                target_count += 1;
                if (self.get(delivery.intent.source)) |source| {
                    if (source.material != delivery.intent.material) return error.InvalidMaterial;
                    const from = accounting.getPtr(source.identity.id).?;
                    from.obligations = std.math.add(u32, from.obligations, 1) catch return error.InvalidObligations;
                    from.refund_slots = std.math.add(u32, from.refund_slots, 1) catch return error.InvalidObligations;
                }
                continue;
            }
            const destination = self.get(delivery.intent.destination) orelse return error.MissingWarehouse;
            if (destination.material != delivery.intent.material) return error.InvalidMaterial;
            if (delivery.work != .quarry) {
                const source = self.get(delivery.intent.source) orelse return error.MissingWarehouse;
                if (source.material != delivery.intent.material) return error.InvalidMaterial;
                const from = accounting.getPtr(source.identity.id).?;
                from.obligations = std.math.add(u32, from.obligations, 1) catch return error.InvalidObligations;
            }
            const to = accounting.getPtr(destination.identity.id).?;
            to.obligations = std.math.add(u32, to.obligations, 1) catch return error.InvalidObligations;
            to.incoming = std.math.add(u32, to.incoming, delivery.remaining_promise) catch return error.InvalidObligations;
        }
        std.mem.sort(construction_jobs.Target, targets, {}, construction_jobs.Target.less);
        for (targets[0..targets.len -| 1], targets[@min(1, targets.len)..]) |first, second| {
            if (std.meta.eql(first, second)) return error.TargetClaimed;
        }
        records = self.records.iterator();
        while (records.next()) |entry| {
            const counts = accounting.get(entry.key_ptr.*).?;
            if (entry.value_ptr.incoming != counts.incoming or entry.value_ptr.obligations != counts.obligations or entry.value_ptr.refund_slots != counts.refund_slots) return error.InvalidObligations;
        }
    }
};

test "warehouse aggregate APIs cover all supported footprint A C I states" {
    for (1..6) |width| for (1..6) |height| {
        const geometry = try Geometry.fromMinimum(.{ 128, 128, 128 }, .{ 10, 10, 10 }, .{ @intCast(width), @intCast(height) });
        const count = width * height;
        var record = try Record.init(.{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 1 }, geometry, .dirt);
        for (0..count + 1) |active| for (0..6 * count + 1) |stock| for (0..6 * count - stock + 1) |incoming| {
            record.active = @intCast(active);
            record.stock = @intCast(stock);
            record.incoming = @intCast(incoming);
            try record.validate();
            const total = stock + incoming;
            try std.testing.expectEqual(@as(u16, @intCast(4 * active -| total)), record.demand());
            try std.testing.expectEqual(@as(u16, @intCast(6 * active -| total)), record.admissionRoom());
            try std.testing.expectEqual(total + 1 <= 6 * active, record.canAdd(1));
            try std.testing.expect(!record.canAdd(0));
            if (record.admissionRoom() > 0) {
                try std.testing.expect(record.canAdd(record.admissionRoom()));
                try std.testing.expect(!record.canAdd(record.admissionRoom() + 1));
            }
        };
    };
}

test "quarry job same timestamp extraction and zero haul handover are causal and repeatable" {
    const a = std.testing.allocator;
    var state = State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const destination = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 20, 10, 20 }, .{ 1, 1 }), .crushed_stone);
    const schedule: quarry_jobs.Schedule = .{
        .source_cell = .{ 19, 10, 20 },
        .source_material = .stone,
        .endpoint = .{ 19, 10, 20 },
        .actual_start_ms = 100,
        .assigned_start_ms = 100,
        .extraction_due_ms = 18100,
        .arrival_due_ms = 18100,
        .haul_ms = 0,
        .food_cost = 0,
    };
    const prepared = try state.prepareQuarryDelivery(a, 1, .{ .world_session = 7, .kind = .quarry, .id = 100, .lifetime = 100 }, destination.identity, .crushed_stone, schedule);
    state.commitQuarryDelivery(prepared);
    try std.testing.expectError(error.QuarryTimingRequired, state.handover(1));
    const extraction = state.quarry_work.peek().?;
    try std.testing.expectEqual(.extraction, extraction.kind);
    try std.testing.expectError(error.NotDue, state.advanceQuarryEvent(extraction, 18099));
    try std.testing.expectEqual(.applied, try state.advanceQuarryEvent(extraction, 18100));
    try std.testing.expectEqual(.replayed, try state.advanceQuarryEvent(extraction, 18100));
    state.quarry_work.pop();
    const arrival = state.quarry_work.peek().?;
    try std.testing.expectEqual(.arrival, arrival.kind);
    try std.testing.expectEqual(.applied, try state.advanceQuarryEvent(arrival, 18100));
    state.quarry_work.pop();
    try std.testing.expectEqual(.replayed, try state.advanceQuarryEvent(arrival, 18100));
    try std.testing.expectEqual(.replayed, try state.advanceQuarryEvent(extraction, 18100));
    var invalid = arrival;
    invalid.id = 0;
    try std.testing.expectError(error.InvalidDeliveryId, state.advanceQuarryEvent(invalid, 18100));
    invalid.id = 2;
    try std.testing.expectError(error.MissingDelivery, state.advanceQuarryEvent(invalid, 18100));
    try std.testing.expectEqual(quarry_jobs.Counts{}, state.quarry_work.get(100));
    try std.testing.expectEqual(@as(?quarry_jobs.Event, null), state.quarry_work.peek());
    try std.testing.expectEqual(@as(u16, 1), state.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), state.get(destination.identity).?.incoming);
    try state.validate(a);
}

fn testState() State {
    return State.init(11, .{ 128, 128, 128 });
}

fn testRegister(state: *State, minimum: Cell, size: [2]u8) !Record {
    return state.register(std.testing.allocator, try Geometry.fromMinimum(state.world_size, minimum, size), .dirt);
}

test "warehouse registration defaults and stopped empty management preserve identity" {
    var state = testState();
    defer state.deinit(std.testing.allocator);
    const first = try testRegister(&state, .{ 10, 10, 10 }, .{ 3, 3 });
    try std.testing.expect(first.enabled and first.active == 9 and first.stock == 0 and first.incoming == 0 and first.obligations == 0);
    try std.testing.expectError(error.NotStopped, state.unregister(std.testing.allocator, first.identity));
    const record = state.getPtr(first.identity).?;
    try record.put(.dirt, 20);
    _ = try record.setActive(0);
    _ = try record.setEnabled(false);
    try std.testing.expectError(error.CapacityExceeded, record.put(.dirt, 1));
    try std.testing.expectError(error.Busy, record.changeMaterial(.sand));
    try std.testing.expectEqual(BlockType.dirt, try record.take(20));
    _ = try record.changeMaterial(.pallet);
    try std.testing.expect(!record.enabled);
    _ = try state.unregister(std.testing.allocator, first.identity);
    const second = try testRegister(&state, .{ 10, 10, 10 }, .{ 3, 3 });
    try std.testing.expect(!first.identity.eql(second.identity));
    try std.testing.expect(second.enabled and second.active == 9);
    try std.testing.expect(state.get(first.identity) == null);
}

test "warehouse accepted delivery retains coherent cargo promise and obligations through restart stop and reduction" {
    const allocator = std.testing.allocator;
    var state = testState();
    defer state.deinit(allocator);
    const source = try testRegister(&state, .{ 10, 10, 10 }, .{ 3, 3 });
    const destination = try testRegister(&state, .{ 20, 10, 10 }, .{ 3, 3 });
    try state.getPtr(source.identity).?.put(.dirt, 40);
    try state.getPtr(destination.identity).?.put(.dirt, 20);
    try std.testing.expectEqual(Transition.applied, try state.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 8));
    try std.testing.expectEqual(Transition.replayed, try state.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 8));
    try std.testing.expectError(error.ConflictingDelivery, state.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 7));
    _ = try state.getPtr(destination.identity).?.setActive(4);
    _ = try state.getPtr(destination.identity).?.setEnabled(false);
    _ = try state.getPtr(source.identity).?.setEnabled(false);
    try std.testing.expectError(error.CapacityExceeded, state.getPtr(destination.identity).?.put(.dirt, 1));
    try std.testing.expectError(error.Stopped, state.startDelivery(allocator, 2, source.identity, destination.identity, .dirt, 1));
    try state.validate(allocator);
    var reopened = try state.clone(allocator);
    defer reopened.deinit(allocator);
    try reopened.validate(allocator);
    try std.testing.expectEqual(Transition.applied, try reopened.handover(1));
    try std.testing.expectEqual(Transition.replayed, try reopened.handover(1));
    try std.testing.expectError(error.RetiredDelivery, reopened.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 8));
    try reopened.validate(allocator);
    try std.testing.expectEqual(@as(u16, 32), reopened.get(source.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 28), reopened.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), reopened.get(destination.identity).?.incoming);
    try std.testing.expect(!reopened.get(destination.identity).?.enabled);
    try std.testing.expectEqual(@as(u32, 0), reopened.get(source.identity).?.obligations);
}

test "warehouse sparse deliveries retire out of order and bound only live cargo" {
    const allocator = std.testing.allocator;
    var state = testState();
    defer state.deinit(allocator);
    state.delivery_state.record_limit = 2;
    const source = try testRegister(&state, .{ 10, 10, 10 }, .{ 3, 3 });
    const destination = try testRegister(&state, .{ 20, 10, 10 }, .{ 3, 3 });
    try state.getPtr(source.identity).?.put(.dirt, 12);
    _ = try state.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 2);
    _ = try state.startDelivery(allocator, 2, source.identity, destination.identity, .dirt, 3);
    const before = state.revision;
    try std.testing.expectError(error.Busy, state.startDelivery(allocator, 3, source.identity, destination.identity, .dirt, 1));
    try std.testing.expectEqual(before, state.revision);
    try std.testing.expectEqual(@as(u64, 3), state.delivery_state.next_id);
    _ = try state.handover(2);
    try std.testing.expectEqual(@as(u64, 1), state.delivery_state.retired_count);
    try std.testing.expectEqual(@as(u32, 1), state.delivery_state.records.count());
    try std.testing.expectEqual(@as(u16, 7), state.get(source.identity).?.stock);
    // An old live ID never pins a later completion, even after many reuses of
    // the second active slot. Retired starts lose intent history immediately.
    for (3..34) |id| {
        try state.getPtr(source.identity).?.put(.dirt, 1);
        _ = try state.startDelivery(allocator, id, source.identity, destination.identity, .dirt, 1);
        try std.testing.expectEqual(Transition.replayed, try state.startDelivery(allocator, id, source.identity, destination.identity, .dirt, 1));
        try std.testing.expectError(error.ConflictingDelivery, state.startDelivery(allocator, id, source.identity, destination.identity, .dirt, 2));
        _ = try state.handover(id);
        _ = try state.getPtr(destination.identity).?.take(1);
        try std.testing.expectEqual(@as(u32, 1), state.delivery_state.records.count());
    }
    for (1..33) |offset| {
        const id = 34 - offset;
        try std.testing.expectEqual(Transition.replayed, try state.handover(id));
        try std.testing.expectError(error.RetiredDelivery, state.startDelivery(allocator, id, source.identity, destination.identity, .dirt, 1));
        try std.testing.expectError(error.RetiredDelivery, state.startDelivery(allocator, id, destination.identity, source.identity, .sand, 9));
    }
    try std.testing.expectError(error.InvalidDeliveryId, state.startDelivery(allocator, 0, source.identity, destination.identity, .dirt, 1));
    try std.testing.expectError(error.InvalidDeliveryId, state.startDelivery(allocator, 35, source.identity, destination.identity, .dirt, 1));
    try std.testing.expectError(error.InvalidDeliveryId, state.handover(0));
    try std.testing.expectError(error.MissingDelivery, state.handover(34));
    try std.testing.expectEqual(@as(u16, 3), state.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 2), state.get(destination.identity).?.incoming);
    try state.validate(allocator);
    _ = try state.handover(1);
    try std.testing.expectEqual(@as(u64, 33), state.delivery_state.retired_count);
    try std.testing.expectEqual(@as(u32, 0), state.delivery_state.records.count());
    _ = try state.startDelivery(allocator, 34, source.identity, destination.identity, .dirt, 1);
    try state.validate(allocator);
}

test "warehouse outgoing obligation protects an empty stopped source through handover" {
    const allocator = std.testing.allocator;
    var state = testState();
    defer state.deinit(allocator);
    const source = try testRegister(&state, .{ 10, 10, 10 }, .{ 1, 1 });
    const destination = try testRegister(&state, .{ 20, 10, 10 }, .{ 1, 1 });
    try state.getPtr(source.identity).?.put(.dirt, 4);
    _ = try state.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 4);
    _ = try state.getPtr(source.identity).?.setEnabled(false);
    try std.testing.expectEqual(@as(u16, 0), state.get(source.identity).?.stock);
    try std.testing.expectError(error.Busy, state.unregister(allocator, source.identity));
    try std.testing.expectError(error.Busy, state.getPtr(source.identity).?.changeMaterial(.sand));
    _ = try state.getPtr(destination.identity).?.setActive(0);
    _ = try state.getPtr(destination.identity).?.setEnabled(false);
    _ = try state.handover(1);
    _ = try state.unregister(allocator, source.identity);
    const replacement = try testRegister(&state, .{ 10, 10, 10 }, .{ 1, 1 });
    try std.testing.expect(!replacement.identity.eql(source.identity));
    try std.testing.expectEqual(Transition.replayed, try state.handover(1));
    try std.testing.expectEqual(@as(u16, 0), state.get(replacement.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 4), state.get(destination.identity).?.stock);
    try state.validate(allocator);
}

test "warehouse revision exhaustion refuses changes before resource mutation" {
    const allocator = std.testing.allocator;
    var state = testState();
    defer state.deinit(allocator);
    const source = try testRegister(&state, .{ 10, 10, 10 }, .{ 1, 1 });
    const destination = try testRegister(&state, .{ 20, 10, 10 }, .{ 1, 1 });
    const record = state.getPtr(source.identity).?;
    record.revision = std.math.maxInt(u64);
    try std.testing.expectError(error.RevisionExhausted, record.put(.dirt, 1));
    try std.testing.expectError(error.RevisionExhausted, record.setRole(.providing));
    try std.testing.expectEqual(Role.normal, record.role);
    try std.testing.expectEqual(@as(u16, 0), record.stock);
    record.revision = 0;
    try record.put(.dirt, 4);
    state.revision = std.math.maxInt(u64);
    try std.testing.expectError(error.RevisionExhausted, state.startDelivery(allocator, 1, source.identity, destination.identity, .dirt, 1));
    try std.testing.expectEqual(@as(u16, 4), state.get(source.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), state.get(destination.identity).?.incoming);
    try std.testing.expectEqual(@as(u64, 1), state.delivery_state.next_id);
}

test "warehouse roles validate before registration and preserve live configuration" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const geometry = try Geometry.fromMinimum(state.world_size, .{ 10, 10, 10 }, .{ 1, 1 });
    try std.testing.expectError(error.InvalidRole, state.registerWithRole(a, geometry, .clay, @enumFromInt(255)));
    try std.testing.expectEqual(@as(u64, 1), state.next_id);
    try std.testing.expectEqual(@as(u64, 0), state.revision);
    try std.testing.expectEqual(@as(u32, 0), state.records.count());
    const source = try state.registerWithRole(a, geometry, .clay, .providing);
    const record = state.getPtr(source.identity).?;
    try record.put(.clay, 2);
    _ = try record.setEnabled(false);
    const before = record.*;
    try std.testing.expect(try record.setRole(.requesting));
    var expected = before;
    expected.role = .requesting;
    expected.revision += 1;
    try std.testing.expectEqualDeep(expected, record.*);
    try std.testing.expect(!try record.setRole(.requesting));
    try std.testing.expectError(error.InvalidRole, record.setRole(@enumFromInt(3)));
    try std.testing.expectEqualDeep(expected, record.*);
    try std.testing.expectError(error.Busy, record.changeMaterial(.dirt));
    record.role = @enumFromInt(254);
    try std.testing.expectError(error.InvalidRole, record.validate());
}

test "warehouse all roles independently admit quarry and construction work" {
    const a = std.testing.allocator;
    for ([_]Role{ .normal, .requesting, .providing }) |role| {
        var state = State.init(7, .{ 128, 128, 128 });
        defer state.deinit(a);
        const source = try state.registerWithRole(a, try Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 1, 1 }), .crushed_stone, role);
        try state.getPtr(source.identity).?.put(.crushed_stone, 1);
        const quarry: Identity = .{ .world_session = 7, .kind = .quarry, .id = 1, .lifetime = 1 };
        const extraction = quarry_jobs.extractionMilliseconds(.stone).?;
        state.commitQuarryDelivery(try state.prepareQuarryDelivery(a, 1, quarry, source.identity, .crushed_stone, .{ .source_cell = .{ 5, 10, 20 }, .source_material = .stone, .endpoint = .{ 9, 10, 20 }, .actual_start_ms = 0, .assigned_start_ms = 0, .extraction_due_ms = extraction, .arrival_due_ms = extraction + 2000, .haul_ms = 2000, .food_cost = 40 }));
        const site: Identity = .{ .world_session = 7, .kind = .construction, .id = 1, .lifetime = 1 };
        const travel = try @import("supply_geometry.zig").haul(state.world_size, .{ 11, 10, 20 }, .{ 20, 10, 20 });
        state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 2, source.identity, site, .crushed_stone, .{ .target_cell = .{ 20, 10, 20 }, .cell_index = 0, .pickup = .{ 11, 10, 20 }, .dispatch_ms = 0, .arrival_ms = travel.milliseconds, .finish_ms = travel.milliseconds + 3000, .food_cost = travel.food }));
        const record = state.get(source.identity).?;
        try std.testing.expectEqual(role, record.role);
        try std.testing.expectEqual(@as(u16, 0), record.stock);
        try std.testing.expectEqual(@as(u16, 1), record.incoming);
        try std.testing.expectEqual(@as(u16, 1), record.refund_slots);
        try std.testing.expectEqual(@as(u32, 2), record.obligations);
        try state.validate(a);
    }
}

test "warehouse geometry generation refuses exhaustion before claims change" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const first = try testRegister(&state, .{ 10, 10, 10 }, .{ 1, 1 });
    _ = try state.getPtr(first.identity).?.setEnabled(false);
    state.geometry_revision = std.math.maxInt(u64);
    const revision = state.revision;
    try std.testing.expectError(error.RevisionExhausted, state.unregister(a, first.identity));
    try std.testing.expectError(error.RevisionExhausted, testRegister(&state, .{ 20, 10, 10 }, .{ 1, 1 }));
    try std.testing.expectError(error.RevisionExhausted, state.rebuildClaims(a));
    try std.testing.expectEqual(revision, state.revision);
    try std.testing.expectEqual(@as(u32, 1), state.records.count());
    try std.testing.expect(state.claims.memberAt(state.world_size[0], first.geometry.origin).?.identity.eql(first.identity));
}

test "warehouse historical native capacity bounds 4096 deliveries and eight discovery refs" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counted.allocator();
    var state = State.init(11, .{ 2048, 2048, 2048 });
    state.delivery_state.record_limit = 4096;
    errdefer state.deinit(allocator);
    var identities: [4096]Identity = undefined;
    for (&identities, 0..) |*identity, index| {
        const minimum: Cell = .{ @intCast(31 + (index % 16) * 64), @intCast(31 + ((index / 16) % 16) * 64), @intCast(31 + (index / 256) * 64) };
        const record = try state.register(allocator, try Geometry.fromMinimum(state.world_size, minimum, .{ 5, 5 }), .dirt);
        identity.* = record.identity;
        try state.getPtr(record.identity).?.put(.dirt, 2);
    }
    for (identities, 0..) |identity, index| {
        _ = try state.startDelivery(allocator, index + 1, identity, identities[(index + 1) % identities.len], .dirt, 1);
    }
    try std.testing.expectError(error.Busy, state.startDelivery(allocator, 4097, identities[0], identities[1], .dirt, 1));
    try std.testing.expectEqual(@as(u64, 4097), state.delivery_state.next_id);
    _ = try state.handover(4096);
    try std.testing.expectError(error.RetiredDelivery, state.startDelivery(allocator, 4096, identities[0], identities[1], .dirt, 1));
    _ = try state.startDelivery(allocator, 4097, identities[0], identities[1], .dirt, 1);
    try state.validate(allocator);
    const live_bytes = counted.allocated_bytes - counted.freed_bytes;
    var reference_count: usize = 0;
    var reference_capacity: usize = 0;
    var lists = state.claims.by_chunk.valueIterator();
    while (lists.next()) |list| {
        reference_count += list.items.len;
        reference_capacity += list.capacity;
    }
    try std.testing.expectEqual(identities.len * claims_module.max_chunks_per_warehouse, reference_count);
    try std.testing.expectEqual(reference_count, reference_capacity);
    try std.testing.expectEqual(@as(u32, 4096), state.delivery_state.records.count());
    std.debug.print("\nwarehouse cap native retained={d} estimate={d}; record={d} layout={d} delivery={d} ref={d}; capacities warehouse={d} layout={d} delivery={d} chunk={d} refs={d}\n", .{ live_bytes, state.estimatedOwnedBytes(), @sizeOf(Record), @sizeOf(layout.Layout), @sizeOf(deliveries.Delivery), @sizeOf(claims_module.Reference), state.records.capacity(), state.layouts.capacity(), state.delivery_state.records.capacity(), state.claims.by_chunk.capacity(), reference_capacity });
    state.deinit(allocator);
    try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "warehouse aggregate validation scratch bound covers native hash capacity rounding" {
    const a = std.testing.allocator;
    const Budget = @import("persistence/budget.zig").Budget;
    for ([_]usize{ 0, 1, 6, 7, 12, 13, 25, 26, 51, 52, 102, 103 }) |count| {
        var state = State.init(1, .{ 8192, 128, 128 });
        defer state.deinit(a);
        for (0..count) |index| {
            _ = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ @intCast(10 + 64 * index), 10, 31 }, .{ 1, 1 }), .dirt);
        }
        var meter = Budget.init(a, try validationMemoryBound(count));
        try state.validate(meter.allocator());
        try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
        try std.testing.expectEqual(@as(u64, 0), meter.stats().rejections);
    }
}

test {
    _ = @import("warehouse_recognition.zig");
    _ = @import("warehouse_claims.zig");
    _ = @import("persistence/warehouses.zig");
}

test "construction job physical refund room constrains manual transfer and quarry admissions across shrink" {
    const a = std.testing.allocator;
    var state = State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 2, 1 }), .crushed_stone);
    const other = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 25, 10, 20 }, .{ 1, 1 }), .crushed_stone);
    try state.getPtr(source.identity).?.put(.crushed_stone, 4);
    try state.getPtr(other.identity).?.put(.crushed_stone, 6);
    const site: Identity = .{ .world_session = 7, .kind = .construction, .id = 1, .lifetime = 1 };
    const travel = try @import("supply_geometry.zig").haul(state.world_size, .{ 12, 10, 20 }, .{ 20, 10, 20 });
    state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 1, source.identity, site, .crushed_stone, .{ .target_cell = .{ 20, 10, 20 }, .cell_index = 0, .pickup = .{ 12, 10, 20 }, .dispatch_ms = 0, .arrival_ms = travel.milliseconds, .finish_ms = travel.milliseconds + 3000, .food_cost = travel.food }));
    const from = state.getPtr(source.identity).?;
    try std.testing.expectEqual(@as(u16, 5), from.demand());
    _ = try state.startDelivery(a, 2, other.identity, source.identity, .crushed_stone, 4);
    _ = try from.setActive(1);
    try std.testing.expectEqual(@as(u16, 0), from.admissionRoom());
    try std.testing.expectError(error.CapacityExceeded, from.put(.crushed_stone, 1));
    // Release ordinary stock while keeping the incoming promise and refund room.
    _ = try from.take(3);
    try from.put(.crushed_stone, 2);
    try std.testing.expectEqual(@as(u16, 0), from.admissionRoom());
    _ = try from.setActive(2);
    try from.put(.crushed_stone, 5);
    try std.testing.expectEqual(@as(u16, 0), from.admissionRoom());
    try std.testing.expectError(error.CapacityExceeded, state.startDelivery(a, 3, other.identity, source.identity, .crushed_stone, 1));
    const quarry: Identity = .{ .world_session = 7, .kind = .quarry, .id = 1, .lifetime = 1 };
    try std.testing.expectError(error.CapacityExceeded, state.prepareQuarryDelivery(a, 3, quarry, source.identity, .crushed_stone, .{ .source_cell = .{ 5, 10, 20 }, .source_material = .stone, .endpoint = .{ 9, 10, 20 }, .actual_start_ms = 0, .assigned_start_ms = 0, .extraction_due_ms = quarry_jobs.extractionMilliseconds(.stone).?, .arrival_due_ms = quarry_jobs.extractionMilliseconds(.stone).? + 2000, .haul_ms = 2000, .food_cost = 40 }));
    _ = try from.setActive(0);
    _ = try from.setEnabled(false);
    _ = try state.handover(2);
    state.commitConstructionFinish(try state.prepareConstructionFinish(1), true);
    state.construction_work.pop();
    try std.testing.expectEqual(@as(u16, 12), from.stock);
    try std.testing.expectEqual(@as(u16, 0), from.incoming);
    try std.testing.expectEqual(@as(u16, 0), from.refund_slots);
    try state.validate(a);
}
