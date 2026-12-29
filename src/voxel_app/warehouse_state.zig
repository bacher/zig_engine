//! Simulation-owned warehouse aggregates. The service executor owns mutation;
//! terrain, player inventory, and publication commit around these local APIs.
const std = @import("std");
pub const layout = @import("warehouse_layout.zig");
pub const claims_module = @import("warehouse_claims.zig");
pub const deliveries = @import("warehouse_deliveries.zig");
pub const quarry_jobs = @import("quarry_jobs.zig");
pub const construction_jobs = @import("construction_jobs.zig");
pub const warehouse_haul_jobs = @import("warehouse_haul_jobs.zig");
pub const workbench_jobs = @import("workbench_jobs.zig");
const direct_workbench_geometry = @import("direct_workbench_geometry.zig");
const workbench_production = @import("workbench_production.zig");
const WorkbenchGeometry = @import("workbench_registration.zig").Geometry;
const log_pile_haul = @import("log_pile_haul.zig");
pub const balance = @import("warehouse_balance.zig");
pub const balance_pairs = @import("warehouse_balance_state.zig");
const supply_geometry = @import("supply_geometry.zig");
const food = @import("food.zig");
pub const Identity = @import("construction_state.zig").Identity;
pub const BlockType = @import("engine").voxel_chunk.BlockType;
pub const Cell = layout.Cell;
pub const Geometry = layout.Geometry;
pub const Transition = deliveries.Transition;
pub const Error = error{ InvalidIdentity, InvalidMaterial, InvalidRole, InvalidQuantity, InvalidStock, InvalidTime, InvalidActiveCount, CapacityExceeded, EmptyStock, Stopped, Busy, NotStopped, MissingWarehouse, ConflictingClaim, IdentityExhausted, RevisionExhausted, SameWarehouse, InvalidObligations, InvalidJobSchedule, InvalidBalanceState, BalanceNotReady, Overflow, QuarryTimingRequired, ConstructionTimingRequired, WarehouseHaulTimingRequired, WorkbenchHaulTimingRequired, DispatchCooldown, SourceOutOfRange, TargetClaimed, NotDue } || layout.Error || deliveries.Error || std.mem.Allocator.Error;
/// A warehouse's redistribution policy. Quarry, construction and workbench
/// freight use stock or demand independently of this role.
pub const Role = balance.Role;
const Accounting = struct { incoming: u32 = 0, food_incoming: u32 = 0, obligations: u32 = 0, refund_slots: u32 = 0 };

pub fn warehouseDirectionAllowed(source: Role, destination: Role) bool {
    return balance.directionAllowed(source, destination);
}

/// Recovery validates only immutable route facts and the durable source clock.
/// Current role, Stop, active count and demand cannot revoke accepted cargo.
pub fn validateWarehouseHaulSchedule(world_size: Cell, source_geometry: Geometry, destination_geometry: Geometry, next_dispatch_ms: u64, schedule: warehouse_haul_jobs.Schedule) Error!void {
    try schedule.validate(world_size);
    if (!supply_geometry.inWarehouseRange(world_size, source_geometry, destination_geometry)) return error.SourceOutOfRange;
    const pair = supply_geometry.bestWarehousePair(world_size, source_geometry, destination_geometry) catch return error.InvalidJobSchedule;
    // The cooldown also represents the latest dispatch after that delivery has
    // retired. A still-live predecessor must respect its departure interval.
    const accepted_next = try std.math.add(u64, schedule.dispatch_ms, warehouse_haul_jobs.dispatch_interval_ms);
    if (!std.meta.eql(pair.pickup, schedule.pickup) or !std.meta.eql(pair.dropoff, schedule.dropoff) or
        next_dispatch_ms < accepted_next or (next_dispatch_ms != accepted_next and
        next_dispatch_ms - accepted_next < warehouse_haul_jobs.dispatch_interval_ms)) return error.InvalidJobSchedule;
}

/// Verify immutable food-route facts and the destination's decay anchor. The
/// basket lifetime's position is also checked by the owner of registrations.
pub fn validateFoodHaulLeg(world_size: Cell, source: ?Record, destination: Record, delivery: deliveries.Delivery) Error!void {
    const schedule = delivery.work.food_haul.schedule;
    const dispatch_tick: food.Tick = .at(.{ .milliseconds = schedule.dispatch_ms });
    const arrival_tick: food.Tick = .at(.{ .milliseconds = schedule.arrival_ms });
    if (destination.material != .food_crate or dispatch_tick.elapsedSince(destination.food_stock.settled_tick) != 0 or
        destination.food_stock.settled_tick.elapsedSince(arrival_tick) != 0) return error.InvalidDeliveryState;
    if (delivery.intent.source.kind == .warehouse) {
        const from = source orelse return error.MissingWarehouse;
        if (from.material != .food_crate) return error.InvalidMaterial;
        try validateWarehouseHaulSchedule(world_size, from.geometry, destination.geometry, from.next_warehouse_dispatch_ms, schedule);
    } else {
        try schedule.validate(world_size);
        if (schedule.pickup[2] == 0) return error.InvalidJobSchedule;
        const pair = supply_geometry.basketRoute(world_size, schedule.pickup, destination.geometry) orelse return error.SourceOutOfRange;
        if (!std.meta.eql(pair.dropoff, schedule.dropoff)) return error.InvalidJobSchedule;
    }
}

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
    food_stock: food.WarehouseStock = .{},
    food_incoming: food.Units = .zero,
    /// Rebuilt from accepted outgoing construction cargo. This holds only
    /// physical room for a refund; it is neither stock nor incoming demand.
    refund_slots: u16 = 0,
    active: u8,
    enabled: bool = true,
    obligations: u32 = 0,
    revision: u64 = 0,
    /// Earliest next warehouse dispatch. Idle time grants no extra departures;
    /// this is preserved across management edits and even with no live cargo.
    next_warehouse_dispatch_ms: u64 = 0,
    /// Transient mutation generation. Retained directions bind this generation;
    /// codec restore rebinds validated directions to the restored configuration.
    balance_configuration_revision: u64 = 0,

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
        if (self.next_warehouse_dispatch_ms != 0 and self.next_warehouse_dispatch_ms < warehouse_haul_jobs.dispatch_interval_ms) return error.InvalidJobSchedule;
        if (self.active > self.geometry.bounds.count()) return error.InvalidActiveCount;
        if (@as(u32, self.stock) + self.incoming + self.refund_slots > self.physicalCapacity()) return error.InvalidStock;
        if (self.material == .food_crate) {
            if (self.stock != 0 or self.incoming != 0 or self.refund_slots != 0 or
                @as(u64, self.food_stock.units.count()) + self.food_incoming.count() > self.foodCapacity().physical().count()) return error.InvalidStock;
            if (self.food_stock.settled_tick.boundary() == null) return error.InvalidTime;
        } else if (self.food_stock.units != .zero or self.food_stock.settled_tick != .zero or self.food_incoming != .zero) return error.InvalidStock;
    }

    pub fn physicalCapacity(self: Record) u16 {
        return @as(u16, self.geometry.bounds.count()) * layout.levels;
    }

    pub fn activeCapacity(self: Record) u16 {
        return @as(u16, self.active) * layout.levels;
    }

    pub fn demand(self: Record) u16 {
        if (self.material == .food_crate) return 0;
        return @as(u16, self.active) * 4 -| (self.stock + self.incoming);
    }

    pub fn admissionRoom(self: Record) u16 {
        if (self.material == .food_crate) return 0;
        return @min(self.activeCapacity() -| (self.stock + self.incoming), self.physicalCapacity() -| (self.stock + self.incoming + self.refund_slots));
    }

    pub fn canAdd(self: Record, quantity: u16) bool {
        return quantity > 0 and quantity <= self.admissionRoom();
    }

    pub fn canManage(self: Record) bool {
        return !self.enabled and self.stock == 0 and self.incoming == 0 and self.refund_slots == 0 and
            self.food_stock.units == .zero and self.food_incoming == .zero and self.obligations == 0;
    }

    pub fn ensureRevision(self: Record) Error!void {
        if (self.revision == std.math.maxInt(u64)) return error.RevisionExhausted;
    }

    pub fn put(self: *Record, material: BlockType, quantity: u16) Error!void {
        if (material != self.material or !material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
        if (quantity == 0) return error.InvalidQuantity;
        if (!self.canAdd(quantity)) return error.CapacityExceeded;
        try self.ensureRevision();
        self.stock += quantity;
        self.revision += 1;
    }

    pub fn take(self: *Record, quantity: u16) Error!BlockType {
        if (!self.material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
        if (quantity == 0) return error.InvalidQuantity;
        if (quantity > self.stock) return error.EmptyStock;
        try self.ensureRevision();
        self.stock -= quantity;
        self.revision += 1;
        return self.material;
    }

    pub fn foodCapacity(self: Record) food.WarehouseCapacity {
        return .{ .physical_pallets = self.geometry.bounds.count(), .active_pallets = self.active };
    }

    pub fn foodDirectedDeficit(self: Record) food.Units {
        if (self.material != .food_crate) return .zero;
        return self.foodCapacity().directedDeficit(self.food_stock.units, self.food_incoming);
    }

    pub fn foodAdmissionRoom(self: Record) food.Units {
        if (self.material != .food_crate) return .zero;
        return self.foodCapacity().admissionRoom(self.food_stock.units, self.food_incoming, .zero);
    }

    pub fn packedStock(self: Record) u16 {
        if (self.material != .food_crate) return self.stock;
        return @intCast(std.math.divCeil(u32, self.food_stock.units.count(), food.units_per_crate) catch unreachable);
    }

    fn foodAt(self: Record, now: food.Tick) Error!food.WarehouseStock {
        if (self.material != .food_crate) return error.InvalidMaterial;
        if (@backingInt(now) < @backingInt(self.food_stock.settled_tick) or now.boundary() == null) return error.InvalidTime;
        return self.food_stock.project(now);
    }

    pub fn settleFood(self: *Record, now: food.Tick) Error!bool {
        const projected = try self.foodAt(now);
        if (projected.units == self.food_stock.units) return false;
        try self.ensureRevision();
        self.food_stock = projected;
        self.revision += 1;
        return true;
    }

    pub fn putFood(self: *Record, crate: food.Crate, now: food.Tick) Error!void {
        if (!crate.isValid()) return error.InvalidQuantity;
        const projected = try self.foodAt(now);
        const room = self.foodCapacity().admissionRoom(projected.units, self.food_incoming, .zero);
        if (crate.units.count() > room.count()) return error.CapacityExceeded;
        try self.ensureRevision();
        self.food_stock = .{ .units = .init(projected.units.count() + crate.units.count()), .settled_tick = now };
        self.revision += 1;
    }

    pub fn takeFood(self: *Record, now: food.Tick) Error!food.CrateState {
        const projected = try self.foodAt(now);
        const crate = projected.crateAt(0) orelse return error.EmptyStock;
        try self.ensureRevision();
        self.food_stock = .{ .units = .init(projected.units.count() - crate.units.count()), .settled_tick = now };
        self.revision += 1;
        return .{ .crate = crate, .settled_tick = now };
    }

    pub fn spendFood(self: *Record, units: food.Units, now: food.Tick) Error!void {
        const projected = try self.foodAt(now);
        if (units == .zero or units.count() > projected.units.count()) return error.InvalidQuantity;
        try self.ensureRevision();
        self.food_stock = .{ .units = .init(projected.units.count() - units.count()), .settled_tick = now };
        self.revision += 1;
    }

    /// Freight admission reserves edible arrival units after the caller checks
    /// the route's demand and payment policy.
    pub fn reserveFood(self: *Record, crate: food.Crate, now: food.Tick) Error!void {
        if (!crate.isValid()) return error.InvalidQuantity;
        if (!self.enabled) return error.Stopped;
        const projected = try self.foodAt(now);
        const room = self.foodCapacity().admissionRoom(projected.units, self.food_incoming, .zero);
        if (crate.units.count() > room.count()) return error.CapacityExceeded;
        try self.ensureRevision();
        self.food_stock = projected;
        self.food_incoming = .init(self.food_incoming.count() + crate.units.count());
        self.revision += 1;
    }

    /// The caller owns and retires the accepted cargo identity. Settle existing
    /// stock at scheduled arrival before merging the already decayed cargo.
    pub fn receiveFood(self: *Record, crate: food.Crate, arrival: food.Tick) Error!void {
        if (!crate.isValid()) return error.InvalidQuantity;
        const projected = try self.foodAt(arrival);
        if (crate.units.count() > self.food_incoming.count()) return error.InvalidObligations;
        try self.ensureRevision();
        self.food_stock = .{ .units = .init(projected.units.count() + crate.units.count()), .settled_tick = arrival };
        self.food_incoming = .init(self.food_incoming.count() - crate.units.count());
        self.revision += 1;
    }

    pub fn setActive(self: *Record, active: u8) Error!bool {
        if (active > self.geometry.bounds.count()) return error.InvalidActiveCount;
        if (self.active == active) return false;
        try self.ensureRevision();
        if (self.balance_configuration_revision == std.math.maxInt(u64)) return error.RevisionExhausted;
        self.active = active;
        self.balance_configuration_revision += 1;
        self.revision += 1;
        return true;
    }

    pub fn setEnabled(self: *Record, enabled: bool) Error!bool {
        if (self.enabled == enabled) return false;
        try self.ensureRevision();
        if (self.balance_configuration_revision == std.math.maxInt(u64)) return error.RevisionExhausted;
        self.enabled = enabled;
        self.balance_configuration_revision += 1;
        self.revision += 1;
        return true;
    }

    pub fn changeMaterial(self: *Record, material: BlockType) Error!bool {
        if (!material.canStoreInWarehouse()) return error.InvalidMaterial;
        if (!self.canManage()) return if (self.enabled) error.NotStopped else error.Busy;
        if (self.material == material) return false;
        try self.ensureRevision();
        if (self.balance_configuration_revision == std.math.maxInt(u64)) return error.RevisionExhausted;
        self.material = material;
        self.food_stock = .{};
        self.balance_configuration_revision += 1;
        self.revision += 1;
        return true;
    }

    /// Role edits are independent of Stop, stock and accepted obligations.
    pub fn setRole(self: *Record, role: Role) Error!bool {
        if (!role.isValid()) return error.InvalidRole;
        if (self.role == role) return false;
        try self.ensureRevision();
        if (self.balance_configuration_revision == std.math.maxInt(u64)) return error.RevisionExhausted;
        self.role = role;
        self.balance_configuration_revision += 1;
        self.revision += 1;
        return true;
    }

    pub fn occupied(self: Record, derived: layout.Layout, world_width: u32, cell: Cell) bool {
        const relative = self.geometry.relativeCell(world_width, cell) orelse return false;
        return derived.occupied(self.packedStock(), self.active, relative);
    }
};

const FoodFillProjection = struct {
    stock: food.WarehouseStock,
    fill: balance.FoodFill,
    batches: ?warehouse_haul_jobs.FoodArrivals.BatchIterator,

    fn at(self: *FoodFillProjection, tick: food.Tick) ?balance.FoodFill {
        if (self.batches) |*batches| while (batches.peek()) |arrival| {
            if (@backingInt(arrival) > @backingInt(tick)) break;
            const units = batches.take();
            if (units == 0) continue;
            self.stock = self.stock.project(arrival);
            if (units > self.fill.incoming) return null;
            self.stock.units = .init(std.math.add(u32, self.stock.units.count(), units) catch return null);
            self.fill.incoming -= units;
        };
        self.stock = self.stock.project(tick);
        self.fill.stock = self.stock.units.count();
        return self.fill;
    }
};

/// The two endpoints' accepted cargos affect projected fill without changing
/// authoritative stock or delivery lifetimes. At a boundary, stocked food
/// spoils before the batch joins it.
pub fn activeFoodDirectionWithArrivals(
    source: Record,
    destination: Record,
    from_batches: ?warehouse_haul_jobs.FoodArrivals.BatchIterator,
    to_batches: ?warehouse_haul_jobs.FoodArrivals.BatchIterator,
    at: food.Tick,
) bool {
    if (from_batches == null and to_batches == null) return balance.activeFoodDirectionAt(source, destination, at);
    var from: FoodFillProjection = .{ .stock = source.food_stock, .fill = .fromRecord(source), .batches = from_batches };
    var to: FoodFillProjection = .{ .stock = destination.food_stock, .fill = .fromRecord(destination), .batches = to_batches };
    var tick = @max(@backingInt(source.food_stock.settled_tick), @backingInt(destination.food_stock.settled_tick));
    while (true) : (tick += 1) {
        const from_fill = from.at(@fromBackingInt(tick)) orelse return false;
        const to_fill = to.at(@fromBackingInt(tick)) orelse return false;
        if (!balance.activeFoodDirection(from_fill, to_fill)) return false;
        if (tick >= @backingInt(at) or
            (from_fill.stock == 0 and to_fill.stock == 0 and
                (from.batches == null or from.batches.?.remaining == 0) and
                (to.batches == null or to.batches.?.remaining == 0))) return true;
    }
}

pub const State = struct {
    records: std.AutoHashMapUnmanaged(u64, Record) = .empty,
    /// Disposable permutations; never serialized or independently writable stock.
    layouts: std.AutoHashMapUnmanaged(u64, layout.Layout) = .empty,
    claims: claims_module.Index = .{},
    delivery_state: deliveries.Store = .{},
    /// Rebuilt from accepted jobs, never independently serialized.
    quarry_work: quarry_jobs.Index = .{},
    construction_work: construction_jobs.Index = .{},
    haul_work: warehouse_haul_jobs.Index = .{},
    food_arrivals: warehouse_haul_jobs.FoodArrivals = .{},
    balance_state: balance_pairs.Store = .{},
    /// Derived relay search structure; stock and promises never rebuild it.
    balance_topology: balance.Index = .{},
    world_session: u64 = 0,
    world_size: Cell = .{ 0, 0, 0 },
    next_id: u64 = 1,
    revision: u64 = 0,
    /// Disposable supply-cache generation, independent of stock/configuration.
    /// Rebuilt with claims on restore; never part of the saved warehouse image.
    geometry_revision: u64 = 0,
    record_limit: usize = 4096,
    food_count: usize = 0,

    pub fn init(world_session: u64, world_size: Cell) State {
        return .{ .world_session = world_session, .world_size = world_size, .balance_topology = balance.Index.init(world_size[0]) };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.records.deinit(allocator);
        self.layouts.deinit(allocator);
        self.claims.deinit(allocator);
        self.delivery_state.deinit(allocator);
        self.quarry_work.deinit(allocator);
        self.construction_work.deinit(allocator);
        self.haul_work.deinit(allocator);
        self.food_arrivals.deinit(allocator);
        self.balance_state.deinit(allocator);
        self.balance_topology.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: State, allocator: std.mem.Allocator) !State {
        var result = self;
        result.claims = .{};
        result.layouts = .empty;
        result.quarry_work = .{};
        result.construction_work = .{};
        result.haul_work = .{};
        result.food_arrivals = .{};
        result.balance_state = .{};
        result.balance_topology = .{};
        result.records = try self.records.clone(allocator);
        errdefer result.records.deinit(allocator);
        result.delivery_state = try self.delivery_state.clone(allocator);
        errdefer result.delivery_state.deinit(allocator);
        try result.rebuildClaims(allocator);
        errdefer {
            result.claims.deinit(allocator);
            result.layouts.deinit(allocator);
            result.balance_topology.deinit(allocator);
        }
        try result.quarry_work.rebuild(allocator, result.delivery_state.records);
        errdefer result.quarry_work.deinit(allocator);
        errdefer result.construction_work.deinit(allocator);
        try result.rebuildConstructionWork(allocator);
        errdefer result.haul_work.deinit(allocator);
        errdefer result.food_arrivals.deinit(allocator);
        try result.rebuildHaulWork(allocator);
        errdefer result.balance_state.deinit(allocator);
        var pairs = self.balance_state.iterator();
        while (pairs.next()) |entry| {
            const direction = self.activeBalanceDirection(entry.pair) orelse continue;
            try result.restoreBalancePair(allocator, entry.pair, direction);
        }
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
            self.haul_work.deadlines.capacity * @sizeOf(warehouse_haul_jobs.Event) + self.haul_work.parked.buffer.len * @sizeOf(warehouse_haul_jobs.Parked) +
            self.haul_work.food_positions.capacity() * (@sizeOf(u64) + @sizeOf(usize) + 1) + self.food_arrivals.estimatedOwnedBytes() +
            self.layouts.capacity() * (@sizeOf(u64) + @sizeOf(layout.Layout) + 1) + self.claims.estimatedOwnedBytes() +
            self.balance_state.estimatedOwnedBytes() + self.balance_topology.estimatedOwnedBytes();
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
        self.balance_topology.insert(allocator, balance.Node.fromRecord(record)) catch |err| switch (err) {
            error.DuplicateRegistration => return error.InvalidIdentity,
            else => |failure| return failure,
        };
        errdefer _ = self.balance_topology.remove(identity);
        self.claims.insert(allocator, self.world_size, .{ .identity = identity, .geometry = geometry }) catch |err| switch (err) {
            error.DuplicateRegistration => return error.InvalidIdentity,
            else => |failure| return failure,
        };
        self.records.putAssumeCapacityNoClobber(identity.id, record);
        self.layouts.putAssumeCapacityNoClobber(identity.id, layout.Layout.init(geometry));
        if (material == .food_crate) self.food_count += 1;
        self.invalidateBalanceRelay(record);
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
        self.balance_state.removeEndpoint(allocator, identity);
        _ = self.balance_topology.remove(identity);
        self.claims.remove(allocator, self.world_size, .{ .identity = identity, .geometry = record.geometry });
        _ = self.records.remove(identity.id);
        _ = self.layouts.remove(identity.id);
        if (record.material == .food_crate) self.food_count -= 1;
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
        var food_count: usize = 0;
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
            if (record.material == .food_crate) food_count += 1;
        }
        var rebuilt_topology: balance.Index = .{};
        errdefer rebuilt_topology.deinit(allocator);
        try rebuilt_topology.rebuild(allocator, self.world_size[0], self.records);
        // The published Index stays at the same address. Paused queries must
        // observe a fresh generation before touching their replaced slices.
        rebuilt_topology.generation = self.balance_topology.generation +% 1;
        rebuilt_topology.center_generation = self.balance_topology.center_generation +% 1;
        self.claims.deinit(allocator);
        self.claims = rebuilt;
        self.layouts.deinit(allocator);
        self.layouts = rebuilt_layouts;
        self.balance_topology.deinit(allocator);
        self.balance_topology = rebuilt_topology;
        self.food_count = food_count;
        self.geometry_revision += 1;
    }

    /// The owner calls this once after a successful external record edit, with
    /// its previous value. No allocation or world scan occurs for stock edits.
    pub fn warehouseChanged(self: *State, before: Record) void {
        const after = self.get(before.identity) orelse return;
        if (before.material != after.material) {
            if (before.material == .food_crate) self.food_count -= 1;
            if (after.material == .food_crate) self.food_count += 1;
        }
        if (before.balance_configuration_revision != after.balance_configuration_revision) {
            self.balance_state.clearEndpoint(after.identity, after.balance_configuration_revision);
            self.balance_topology.changed(balance.Node.fromRecord(after));
            // A newly eligible relay can destroy old links. Checking only this
            // witness records an away-and-back edit before any later matching.
            if (balance.relayCapable(balance.Node.fromRecord(after)) and
                (!balance.relayCapable(balance.Node.fromRecord(before)) or before.material != after.material)) self.invalidateBalanceRelay(after);
        }
        self.refreshBalanceIncident(after.identity);
    }

    fn invalidateBalanceRelay(self: *State, relay: Record) void {
        if (!balance.relayCapable(balance.Node.fromRecord(relay))) return;
        var pairs = self.balance_state.iterator();
        while (pairs.next()) |entry| {
            const first = self.get(entry.pair.first) orelse continue;
            const second = self.get(entry.pair.second) orelse continue;
            if (balance.suppresses(self.world_size[0], balance.Node.fromRecord(first), balance.Node.fromRecord(second), balance.Node.fromRecord(relay))) self.balance_state.clearPair(entry.pair);
        }
    }

    /// Active direction is independent of live cargo and actual availability.
    /// Configuration generations also protect callers that edit a Record and
    /// defer the owner notification until the end of their transaction.
    pub fn activeBalanceDirection(self: *const State, pair: balance_pairs.Pair) ?balance_pairs.Direction {
        return self.balanceDirection(pair, null);
    }

    pub fn activeBalanceDirectionAt(self: *const State, pair: balance_pairs.Pair, at: food.Tick) ?balance_pairs.Direction {
        return self.balanceDirection(pair, at);
    }

    fn balanceDirection(self: *const State, pair: balance_pairs.Pair, at: ?food.Tick) ?balance_pairs.Direction {
        const direction = self.balance_state.direction(pair) orelse return null;
        const first = self.get(pair.first) orelse return null;
        const second = self.get(pair.second) orelse return null;
        if (self.balance_state.configuration(first.identity) != first.balance_configuration_revision or
            self.balance_state.configuration(second.identity) != second.balance_configuration_revision) return null;
        if (!balance.eligibleNormalPair(self.world_size[0], balance.Node.fromRecord(first), balance.Node.fromRecord(second))) return null;
        const source = if (direction == .first_to_second) first else second;
        const destination = if (direction == .first_to_second) second else first;
        if (source.material == .food_crate) {
            const tick = at orelse mostRecentFoodStockTick(source, destination);
            return if (self.activeFoodDirectionAt(source, destination, tick)) direction else null;
        }
        return if (balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination), .active).retained == .active) direction else null;
    }

    fn mostRecentFoodStockTick(source: Record, destination: Record) food.Tick {
        return @fromBackingInt(@max(@backingInt(source.food_stock.settled_tick), @backingInt(destination.food_stock.settled_tick)));
    }

    pub fn activeFoodDirectionAt(self: *const State, source: Record, destination: Record, at: food.Tick) bool {
        if (source.food_incoming == .zero and destination.food_incoming == .zero) return balance.activeFoodDirectionAt(source, destination, at);
        return activeFoodDirectionWithArrivals(source, destination, self.food_arrivals.batches(source.identity.id), self.food_arrivals.batches(destination.identity.id), at);
    }

    /// Before replacing an endpoint's old stock anchor, remember any stop
    /// threshold reached through spoilage at those old balances.
    pub fn pruneWarehouseFoodBalance(self: *State, identity: Identity, at: food.Tick) void {
        var pairs = self.balance_state.incident(identity);
        while (pairs.next()) |pair| if (self.activeBalanceDirectionAt(pair, at) == null) {
            self.balance_state.clearPair(pair);
        };
    }

    fn refreshBalanceIncident(self: *State, identity: Identity) void {
        var pairs = self.balance_state.incident(identity);
        while (pairs.next()) |pair| if (self.activeBalanceDirection(pair) == null) {
            self.balance_state.clearPair(pair);
        };
    }

    pub fn effectiveBalancePairCount(self: *const State) usize {
        var count: usize = 0;
        var pairs = self.balance_state.iterator();
        while (pairs.next()) |entry| if (self.activeBalanceDirection(entry.pair) != null) {
            count += 1;
        };
        return count;
    }

    /// Admission may add one retained direction. Other incident directions can
    /// only disappear, so this is a constant-time image-capacity upper bound.
    pub fn balancePairAdmissionBound(self: *const State, source_id: Identity, destination_id: Identity) usize {
        const source = self.get(source_id) orelse return self.balance_state.count();
        const destination = self.get(destination_id) orelse return self.balance_state.count();
        if (source.role != .normal or destination.role != .normal or source.active == 0 or destination.active == 0) return self.balance_state.count();
        const pair = balance_pairs.Pair.init(source_id, destination_id);
        if (self.activeBalanceDirection(pair) != null) return self.balance_state.count();
        if (source.material == .food_crate) return self.balance_state.count() + 1;
        const decision = balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination), .idle);
        return self.balance_state.count() + @intFromBool(decision.may_dispatch and decision.after_dispatch == .active);
    }

    pub fn restoreBalancePair(self: *State, allocator: std.mem.Allocator, pair: balance_pairs.Pair, direction: balance_pairs.Direction) Error!void {
        if (!pair.canonical() or self.balance_state.direction(pair) != null) return error.InvalidBalanceState;
        const first = self.get(pair.first) orelse return error.InvalidBalanceState;
        const second = self.get(pair.second) orelse return error.InvalidBalanceState;
        if (!balance.eligibleNormalPair(self.world_size[0], balance.Node.fromRecord(first), balance.Node.fromRecord(second)) or
            !self.balance_topology.normalNeighbors(balance.Node.fromRecord(first), balance.Node.fromRecord(second))) return error.InvalidBalanceState;
        const source = if (direction == .first_to_second) first else second;
        const destination = if (direction == .first_to_second) second else first;
        if (source.material == .food_crate) {
            if (!self.activeFoodDirectionAt(source, destination, mostRecentFoodStockTick(source, destination))) return error.InvalidBalanceState;
        } else if (balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination), .active).retained != .active) return error.InvalidBalanceState;
        try self.balance_state.prepare(allocator, pair, first.balance_configuration_revision, second.balance_configuration_revision);
        self.balance_state.activateAssumeCapacity(pair, direction);
    }

    /// No routing, cost, worker allocation, or clock is introduced here. The
    /// caller establishes those prerequisites; this transition owns real stock,
    /// delivery cargo, a matching destination promise, and both obligations.
    pub fn startDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, quantity: u16) Error!Transition {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = quantity };
        if (try self.delivery_state.existing(id, intent)) |existing| return if (existing.work == .transfer) .replayed else error.ConflictingDelivery;
        try self.ensureRevision();
        if (source_id.eql(destination_id)) return error.SameWarehouse;
        const source = self.getPtr(source_id) orelse return error.MissingWarehouse;
        const destination = self.getPtr(destination_id) orelse return error.MissingWarehouse;
        if (!source.enabled or !destination.enabled) return error.Stopped;
        if (material != source.material or material != destination.material or !material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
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
        self.refreshBalanceIncident(source_id);
        self.refreshBalanceIncident(destination_id);
        self.commitChanged();
        return .applied;
    }

    /// Prepare the destination half before removing a certified physical source.
    /// The executor must commit this immediately after successful removal, with
    /// no intervening mutation or fallible work. No player inventory is involved.
    pub fn prepareQuarryDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source: Identity, destination_id: Identity, material: BlockType, schedule: quarry_jobs.Schedule) Error!deliveries.Delivery {
        if (!material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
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
        self.refreshBalanceIncident(delivery.intent.destination);
        self.commitChanged();
    }

    pub fn handover(self: *State, id: u64) Error!Transition {
        if (self.delivery_state.records.get(id)) |delivery| {
            if (delivery.work == .quarry) return error.QuarryTimingRequired;
            if (delivery.work == .construction) return error.ConstructionTimingRequired;
            if (delivery.work == .warehouse_haul or delivery.work == .log_pile_haul) return error.WarehouseHaulTimingRequired;
            if (delivery.work == .workbench_haul or delivery.work == .direct_workbench_haul) return error.WorkbenchHaulTimingRequired;
            if (delivery.work == .food_haul) return error.WarehouseHaulTimingRequired;
        }
        return self.handoverAccepted(id);
    }

    /// Low-level timed cargo primitive. Automatic balancing must use the
    /// authoritative prepareBalancedWarehouseHaulDelivery entry point below.
    pub fn prepareWarehouseHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, dispatch_ms: u64) Error!deliveries.Delivery {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        if (source_id.eql(destination_id)) return error.SameWarehouse;
        const source = self.get(source_id) orelse return error.MissingWarehouse;
        const destination = self.get(destination_id) orelse return error.MissingWarehouse;
        if (!source.enabled or !destination.enabled) return error.Stopped;
        if (material != source.material or material != destination.material or !material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
        if (!warehouseDirectionAllowed(source.role, destination.role)) return error.InvalidRole;
        if (!supply_geometry.inWarehouseRange(self.world_size, source.geometry, destination.geometry)) return error.SourceOutOfRange;
        if (dispatch_ms < source.next_warehouse_dispatch_ms) return error.DispatchCooldown;
        _ = try std.math.add(u64, dispatch_ms, warehouse_haul_jobs.dispatch_interval_ms);
        if (source.stock == 0) return error.EmptyStock;
        if (!destination.canAdd(1) or ((source.role != .normal or destination.role != .normal) and destination.demand() == 0)) return error.CapacityExceeded;
        if (source.obligations == std.math.maxInt(u32) or destination.obligations == std.math.maxInt(u32)) return error.Busy;
        const pair = supply_geometry.bestWarehousePair(self.world_size, source.geometry, destination.geometry) catch return error.InvalidJobSchedule;
        const schedule: warehouse_haul_jobs.Schedule = .{
            .pickup = pair.pickup,
            .dropoff = pair.dropoff,
            .dispatch_ms = dispatch_ms,
            .arrival_ms = try std.math.add(u64, dispatch_ms, pair.haul.milliseconds),
            .food_cost = pair.haul.food,
        };
        try self.ensureRevision();
        try source.ensureRevision();
        try destination.ensureRevision();
        try self.delivery_state.prepare(allocator);
        try self.haul_work.prepare(allocator);
        return .{ .id = id, .intent = intent, .cargo = 1, .remaining_promise = 1, .work = .{ .warehouse_haul = schedule } };
    }

    pub fn commitWarehouseHaulDelivery(self: *State, delivery: deliveries.Delivery) void {
        const source = self.getPtr(delivery.intent.source).?;
        const destination = self.getPtr(delivery.intent.destination).?;
        source.stock -= 1;
        destination.incoming += 1;
        source.obligations += 1;
        destination.obligations += 1;
        source.revision += 1;
        destination.revision += 1;
        source.next_warehouse_dispatch_ms = delivery.work.warehouse_haul.dispatch_ms + warehouse_haul_jobs.dispatch_interval_ms;
        self.delivery_state.install(delivery);
        self.haul_work.install(delivery.id, delivery.work.warehouse_haul);
        self.refreshBalanceIncident(delivery.intent.source);
        self.refreshBalanceIncident(delivery.intent.destination);
        self.commitChanged();
    }

    /// Automatic admission composes current neighbor/fill policy with the same
    /// one-block timed ledger transition. Preparation only reserves capacity.
    pub fn prepareBalancedWarehouseHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, dispatch_ms: u64) Error!deliveries.Delivery {
        return self.prepareBalancedWarehouseHaul(allocator, id, source_id, destination_id, material, dispatch_ms, null);
    }

    /// Only a scheduler that completed this pair's resumable witness query in
    /// the current topology may bypass its synchronous neighbor examination.
    /// Stock and promise edits do not invalidate this geometry evidence.
    pub fn prepareWitnessedBalancedWarehouseHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, dispatch_ms: u64, proof: balance.NeighborProof) Error!deliveries.Delivery {
        if (!proof.source.eql(source_id) or !proof.destination.eql(destination_id) or proof.generation != self.balance_topology.generation) return error.BalanceNotReady;
        return self.prepareBalancedWarehouseHaul(allocator, id, source_id, destination_id, material, dispatch_ms, proof);
    }

    fn prepareBalancedWarehouseHaul(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, dispatch_ms: u64, proof: ?balance.NeighborProof) Error!deliveries.Delivery {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        if (source_id.eql(destination_id)) return error.SameWarehouse;
        const source = self.get(source_id) orelse return error.MissingWarehouse;
        const destination = self.get(destination_id) orelse return error.MissingWarehouse;
        if (!source.enabled or !destination.enabled) return error.Stopped;
        if (material != source.material or material != destination.material or !material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
        if (!warehouseDirectionAllowed(source.role, destination.role)) return error.InvalidRole;
        if (!supply_geometry.inWarehouseRange(self.world_size, source.geometry, destination.geometry)) return error.SourceOutOfRange;
        if (dispatch_ms < source.next_warehouse_dispatch_ms) return error.DispatchCooldown;
        if (source.stock == 0) return error.EmptyStock;
        if (!destination.canAdd(1)) return error.CapacityExceeded;
        const decision = (try self.normalHaulDecision(source, destination, proof != null)) orelse
            return self.prepareWarehouseHaulDelivery(allocator, id, source_id, destination_id, material, dispatch_ms);
        const delivery = try self.prepareWarehouseHaulDelivery(allocator, id, source_id, destination_id, material, dispatch_ms);
        if (decision.after_dispatch == .active) {
            const pair = balance_pairs.Pair.init(source_id, destination_id);
            const first = self.get(pair.first).?;
            const second = self.get(pair.second).?;
            try self.balance_state.prepare(allocator, pair, first.balance_configuration_revision, second.balance_configuration_revision);
        }
        return delivery;
    }

    pub fn normalHaulDecision(self: *const State, source: Record, destination: Record, witnessed: bool) Error!?balance.Decision {
        if (source.role != .normal or destination.role != .normal) return null;
        if (!witnessed and !self.balance_topology.normalNeighbors(balance.Node.fromRecord(source), balance.Node.fromRecord(destination))) return error.BalanceNotReady;
        const pair = balance_pairs.Pair.init(source.identity, destination.identity);
        const desired: balance_pairs.Direction = if (pair.first.eql(source.identity)) .first_to_second else .second_to_first;
        const retained = self.activeBalanceDirection(pair);
        if (retained != null and retained.? != desired) return error.BalanceNotReady;
        const decision = balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination), if (retained != null) .active else .idle);
        if (!decision.may_dispatch) return error.BalanceNotReady;
        return decision;
    }

    pub fn commitBalancedWarehouseHaulDelivery(self: *State, delivery: deliveries.Delivery) void {
        self.commitWarehouseHaulDelivery(delivery);
        const source = self.get(delivery.intent.source).?;
        const destination = self.get(delivery.intent.destination).?;
        if (source.role != .normal or destination.role != .normal or source.active == 0) return;
        const pair = balance_pairs.Pair.init(source.identity, destination.identity);
        if (balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination), .active).retained == .active) {
            for ([_]Record{ source, destination }) |record| {
                if (self.balance_state.configuration(record.identity) != record.balance_configuration_revision) {
                    self.balance_state.clearEndpoint(record.identity, record.balance_configuration_revision);
                }
            }
            self.balance_state.activateAssumeCapacity(pair, if (pair.first.eql(source.identity)) .first_to_second else .second_to_first);
        } else self.balance_state.clearPair(pair);
    }

    pub fn startBalancedWarehouseHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, dispatch_ms: u64) Error!Transition {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |existing| return if (existing.work == .warehouse_haul) .replayed else error.ConflictingDelivery;
        self.commitBalancedWarehouseHaulDelivery(try self.prepareBalancedWarehouseHaulDelivery(allocator, id, source_id, destination_id, material, dispatch_ms));
        return .applied;
    }

    pub fn startWarehouseHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, dispatch_ms: u64) Error!Transition {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |existing| return if (existing.work == .warehouse_haul) .replayed else error.ConflictingDelivery;
        self.commitWarehouseHaulDelivery(try self.prepareWarehouseHaulDelivery(allocator, id, source_id, destination_id, material, dispatch_ms));
        return .applied;
    }

    pub fn rebuildHaulWork(self: *State, allocator: std.mem.Allocator) Error!void {
        var arrivals: warehouse_haul_jobs.FoodArrivals = .{};
        errdefer arrivals.deinit(allocator);
        var tasks = self.delivery_state.records.valueIterator();
        while (tasks.next()) |task| {
            if (task.work != .food_haul) continue;
            const destination = task.intent.destination.id;
            try arrivals.prepare(allocator, destination);
            arrivals.install(allocator, destination, .{ .id = task.id, .at = task.work.food_haul.schedule.arrival_ms }, task.remaining_promise);
        }
        try self.haul_work.rebuild(allocator, self.delivery_state.records);
        self.food_arrivals.deinit(allocator);
        self.food_arrivals = arrivals;
    }

    /// Prepare claims, cargo and queue space while the food payment is still a
    /// preview. The executor validates the basket's live registration/export
    /// eligibility and commits its payment plan before installing this record.
    pub fn prepareFoodHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, haul: deliveries.FoodHaul) Error!deliveries.Delivery {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = .food_crate, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        if (source_id.eql(destination_id)) return error.SameWarehouse;
        if (source_id.id == 0 or source_id.world_session != self.world_session) return error.InvalidIdentity;
        try self.ensureRevision();
        const destination = self.get(destination_id) orelse return error.MissingWarehouse;
        if (!destination.enabled) return error.Stopped;
        if (destination.material != .food_crate) return error.InvalidMaterial;
        if (destination.obligations == std.math.maxInt(u32)) return error.Busy;
        try destination.ensureRevision();

        const schedule = haul.schedule;
        const tick: food.Tick = .at(.{ .milliseconds = schedule.dispatch_ms });
        if (self.nextFoodArrival(destination_id, schedule.dispatch_ms) != null) return error.InvalidTime;
        const receiver = try destination.foodAt(tick);
        const threshold: food.Threshold = if (destination.role == .requesting) .one_third else .majority;
        if (haul.threshold != threshold) return error.InvalidDeliveryState;
        const shipment = try haul.projection();
        const delivered = shipment.delivered.?.units;
        const receiver_debit = haul.payment.receiver.count();
        if (receiver_debit > receiver.units.count()) return error.InvalidDeliveryState;

        var source: ?Record = null;
        var directed = true;
        if (source_id.kind == .warehouse) {
            var from = self.get(source_id) orelse return error.MissingWarehouse;
            if (!from.enabled) return error.Stopped;
            if (!warehouseDirectionAllowed(from.role, destination.role)) return error.InvalidRole;
            if (schedule.dispatch_ms < from.next_warehouse_dispatch_ms) return error.DispatchCooldown;
            if (from.obligations == std.math.maxInt(u32)) return error.Busy;
            try from.ensureRevision();
            if (self.nextFoodArrival(source_id, schedule.dispatch_ms) != null) return error.InvalidTime;
            const state = try from.foodAt(tick);
            const expected = state.crateAt(0) orelse return error.EmptyStock;
            if (expected.units != haul.intended.units) return error.InvalidQuantity;
            from.next_warehouse_dispatch_ms = try std.math.add(u64, schedule.dispatch_ms, warehouse_haul_jobs.dispatch_interval_ms);
            directed = from.role != .normal or destination.role != .normal;
            source = from;
        }
        if (directed and !destination.foodCapacity().needsRestock(receiver.units, destination.food_incoming)) return error.CapacityExceeded;
        const remaining = food.Units.init(receiver.units.count() - receiver_debit);
        const room = destination.foodCapacity().admissionRoom(remaining, destination.food_incoming, .zero);
        if (delivered.count() > room.count()) return error.CapacityExceeded;

        const delivery: deliveries.Delivery = .{
            .id = id,
            .intent = intent,
            .cargo = @intCast(shipment.departing.units.count()),
            .remaining_promise = @intCast(delivered.count()),
            .work = .{ .food_haul = haul },
        };
        try delivery.validate(try std.math.add(u64, id, 1));
        var projected_destination = destination;
        projected_destination.food_stock = receiver;
        try validateFoodHaulLeg(self.world_size, source, projected_destination, delivery);
        try self.delivery_state.prepare(allocator);
        try self.haul_work.prepareFood(allocator);
        try self.food_arrivals.prepare(allocator, destination_id.id);
        return delivery;
    }

    /// The executor prunes the old directions before starting the combined
    /// payment and reservation. Test fresh fill only after both are visible.
    pub fn commitFoodHaulDelivery(self: *State, allocator: std.mem.Allocator, delivery: deliveries.Delivery, now: food.Tick) void {
        const schedule = delivery.work.food_haul.schedule;
        const destination = self.getPtr(delivery.intent.destination).?;
        destination.reserveFood(.{ .units = .init(delivery.remaining_promise) }, now) catch unreachable;
        destination.obligations += 1;
        if (delivery.intent.source.kind == .warehouse) {
            const source = self.getPtr(delivery.intent.source).?;
            source.obligations += 1;
            source.revision += 1;
            source.next_warehouse_dispatch_ms = schedule.dispatch_ms + warehouse_haul_jobs.dispatch_interval_ms;
        }
        self.delivery_state.install(delivery);
        self.haul_work.installFood(delivery.id, schedule);
        self.food_arrivals.install(allocator, delivery.intent.destination.id, .{ .id = delivery.id, .at = schedule.arrival_ms }, delivery.remaining_promise);
        if (delivery.intent.source.kind == .warehouse) self.refreshBalanceIncident(delivery.intent.source);
        self.refreshBalanceIncident(delivery.intent.destination);
        self.commitChanged();
    }

    pub fn nextFoodArrival(self: *const State, destination: Identity, now_ms: u64) ?warehouse_haul_jobs.Event {
        if (destination.kind != .warehouse or destination.world_session != self.world_session) return null;
        const event = self.food_arrivals.peek(destination.id) orelse return null;
        return if (event.at <= now_ms and self.get(destination) != null) event else null;
    }

    pub fn completeFoodHaulDelivery(self: *State, allocator: std.mem.Allocator, event: warehouse_haul_jobs.Event, now_ms: u64) Error!Transition {
        if (now_ms < event.at) return error.NotDue;
        if (event.id == 0) return error.InvalidDeliveryId;
        const delivery = self.delivery_state.records.get(event.id) orelse {
            if (event.id < self.delivery_state.next_id) return .replayed;
            return error.MissingDelivery;
        };
        if (delivery.work != .food_haul or delivery.work.food_haul.schedule.arrival_ms != event.at) return error.InvalidDeliveryState;
        const destination = self.getPtr(delivery.intent.destination) orelse return error.MissingWarehouse;
        const first = self.food_arrivals.peek(destination.identity.id) orelse return error.InvalidDeliveryState;
        if (first.id != event.id or first.at != event.at) return error.NotDue;
        if (destination.obligations == 0 or destination.material != .food_crate) return error.InvalidDeliveryState;
        const source = if (delivery.intent.source.kind == .warehouse) self.getPtr(delivery.intent.source) orelse return error.MissingWarehouse else null;
        if (source) |from| {
            if (from.obligations == 0 or from.material != .food_crate) return error.InvalidDeliveryState;
            try from.ensureRevision();
        }
        try self.ensureRevision();
        const arrival_tick: food.Tick = .at(.{ .milliseconds = event.at });
        var next = destination.*;
        try next.receiveFood(.{ .units = .init(delivery.remaining_promise) }, arrival_tick);
        self.pruneWarehouseFoodBalance(destination.identity, arrival_tick);
        destination.* = next;
        destination.obligations -= 1;
        if (source) |from| {
            from.obligations -= 1;
            from.revision += 1;
        }
        self.food_arrivals.pop(allocator, destination.identity.id, delivery.remaining_promise);
        self.haul_work.removeFood(event.id);
        self.delivery_state.retire(event.id);
        self.refreshBalanceIncident(destination.identity);
        self.commitChanged();
        return .applied;
    }

    /// The executor retains the event until handover commits, parking a failed
    /// attempt without allocation. Zero-length trips use the same transition.
    pub fn advanceWarehouseHaulEvent(self: *State, event: warehouse_haul_jobs.Event, now_ms: u64) Error!Transition {
        if (now_ms < event.at) return error.NotDue;
        if (event.id == 0) return error.InvalidDeliveryId;
        const delivery = self.delivery_state.records.get(event.id) orelse {
            if (event.id < self.delivery_state.next_id) return .replayed;
            return error.MissingDelivery;
        };
        const schedule = if (delivery.work == .log_pile_haul and delivery.intent.destination.kind == .warehouse)
            delivery.work.log_pile_haul
        else
            delivery.warehouseHaulSchedule() orelse return error.InvalidDeliveryState;
        if (schedule.arrival_ms != event.at) return error.InvalidDeliveryState;
        return self.handoverAccepted(event.id);
    }

    /// The executor keeps the pile stock, payment and any bench input change
    /// in preparation until this cargo and arrival have room to commit.
    pub fn prepareLogPileHaulDelivery(self: *State, allocator: std.mem.Allocator, source: Identity, root: Cell, destination: Identity, bench: ?WorkbenchGeometry, dispatch_ms: u64) Error!deliveries.Delivery {
        if (source.world_session != self.world_session or !deliveries.logPileEndpoints(source, destination)) return error.InvalidIdentity;
        const schedule = if (destination.kind == .warehouse) warehouse: {
            const record = self.get(destination) orelse return error.MissingWarehouse;
            if (!record.enabled) return error.Stopped;
            if (record.material != .tree_trunk) return error.InvalidMaterial;
            if (!record.canAdd(1)) return error.CapacityExceeded;
            if (record.obligations == std.math.maxInt(u32)) return error.Busy;
            try record.ensureRevision();
            break :warehouse try log_pile_haul.warehouseSchedule(self.world_size, root, record.geometry, dispatch_ms);
        } else try log_pile_haul.workbenchSchedule(self.world_size, root, bench orelse return error.InvalidIdentity, dispatch_ms);
        try self.ensureRevision();
        try self.delivery_state.prepare(allocator);
        try self.haul_work.prepare(allocator);
        return .{
            .id = self.delivery_state.next_id,
            .intent = .{ .source = source, .destination = destination, .material = .tree_trunk, .quantity = 1 },
            .cargo = 1,
            .remaining_promise = 1,
            .work = .{ .log_pile_haul = schedule },
        };
    }

    pub fn commitLogPileHaulDelivery(self: *State, delivery: deliveries.Delivery) void {
        if (delivery.intent.destination.kind == .warehouse) {
            const destination = self.getPtr(delivery.intent.destination).?;
            destination.incoming += 1;
            destination.obligations += 1;
            destination.revision += 1;
            self.refreshBalanceIncident(destination.identity);
        }
        self.delivery_state.install(delivery);
        self.haul_work.install(delivery.id, delivery.work.log_pile_haul);
        self.commitChanged();
    }

    /// The executor prepares the matching bench transition and transport cost
    /// before committing this warehouse leg in the same turn.
    pub fn prepareWorkbenchHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, bench: WorkbenchGeometry, dispatch_ms: u64) Error!deliveries.Delivery {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        const direction = intent.workbenchDirection() orelse return error.InvalidIdentity;
        const bench_id = if (direction == .inbound) destination_id else source_id;
        if (bench_id.id == 0 or bench_id.lifetime != bench_id.id or bench_id.world_session != self.world_session) return error.InvalidIdentity;
        const warehouse = self.get(if (direction == .inbound) source_id else destination_id) orelse return error.MissingWarehouse;
        if (!warehouse.enabled) return error.Stopped;
        if (material != warehouse.material or !material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
        switch (direction) {
            .inbound => if (warehouse.stock == 0) return error.EmptyStock,
            .outbound => if (warehouse.demand() == 0 or !warehouse.canAdd(1)) return error.CapacityExceeded,
        }
        if (warehouse.obligations == std.math.maxInt(u32)) return error.Busy;
        const schedule = try workbench_jobs.route(self.world_size, bench, warehouse.geometry, direction, dispatch_ms);
        try self.ensureRevision();
        try warehouse.ensureRevision();
        try self.delivery_state.prepare(allocator);
        try self.haul_work.prepare(allocator);
        return .{ .id = id, .intent = intent, .cargo = 1, .remaining_promise = 1, .work = .{ .workbench_haul = schedule } };
    }

    pub fn commitWorkbenchHaulDelivery(self: *State, delivery: deliveries.Delivery) void {
        const direction = delivery.intent.workbenchDirection().?;
        const warehouse = self.getPtr(if (direction == .inbound) delivery.intent.source else delivery.intent.destination).?;
        switch (direction) {
            .inbound => warehouse.stock -= 1,
            .outbound => warehouse.incoming += 1,
        }
        warehouse.obligations += 1;
        warehouse.revision += 1;
        self.delivery_state.install(delivery);
        self.haul_work.install(delivery.id, delivery.work.workbench_haul);
        self.refreshBalanceIncident(warehouse.identity);
        self.commitChanged();
    }

    /// The service prepares both benches and payment before installing the
    /// common cargo and its deadline. Direct cargo has no warehouse owner.
    pub fn prepareDirectWorkbenchHaulDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, destination_id: Identity, material: BlockType, source: WorkbenchGeometry, destination: WorkbenchGeometry, dispatch_ms: u64) Error!deliveries.Delivery {
        const intent: deliveries.Intent = .{ .source = source_id, .destination = destination_id, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        if (source_id.world_session != self.world_session or !deliveries.directWorkbenchEndpoints(source_id, destination_id)) return error.InvalidIdentity;
        if (!workbench_production.isProduct(material)) return error.InvalidMaterial;
        const schedule = try direct_workbench_geometry.benchSchedule(self.world_size, source, destination, dispatch_ms);
        try self.ensureRevision();
        try self.delivery_state.prepare(allocator);
        try self.haul_work.prepare(allocator);
        return .{ .id = id, .intent = intent, .cargo = 1, .remaining_promise = 1, .work = .{ .direct_workbench_haul = schedule } };
    }

    pub fn commitDirectWorkbenchHaulDelivery(self: *State, delivery: deliveries.Delivery) void {
        self.delivery_state.install(delivery);
        self.haul_work.install(delivery.id, delivery.work.direct_workbench_haul);
        self.commitChanged();
    }

    pub fn prepareDirectWorkbenchHaulHandover(self: *State, event: warehouse_haul_jobs.Event, now_ms: u64) Error!?deliveries.Delivery {
        const delivery = (try self.dueTimedHaul(event, now_ms)) orelse return null;
        if (delivery.work != .direct_workbench_haul) return error.InvalidDeliveryState;
        return delivery;
    }

    pub fn prepareLogPileBenchHandover(self: *State, event: warehouse_haul_jobs.Event, now_ms: u64) Error!?deliveries.Delivery {
        const delivery = (try self.dueTimedHaul(event, now_ms)) orelse return null;
        if (delivery.work != .log_pile_haul or delivery.intent.destination.kind != .workbench) return error.InvalidDeliveryState;
        return delivery;
    }

    pub fn commitHaulHandoverWithoutWarehouse(self: *State, delivery: deliveries.Delivery) void {
        self.delivery_state.retire(delivery.id);
        self.commitChanged();
    }

    /// A null result means this delivery has already retired. The caller
    /// retains the deadline until both legs have committed.
    pub fn prepareWorkbenchHaulHandover(self: *State, event: warehouse_haul_jobs.Event, now_ms: u64) Error!?deliveries.Delivery {
        const delivery = (try self.dueTimedHaul(event, now_ms)) orelse return null;
        if (delivery.work != .workbench_haul) return error.InvalidDeliveryState;
        const direction = delivery.intent.workbenchDirection() orelse return error.InvalidDeliveryState;
        const warehouse = self.get(if (direction == .inbound) delivery.intent.source else delivery.intent.destination) orelse return error.MissingWarehouse;
        if (warehouse.obligations == 0 or warehouse.material != delivery.intent.material) return error.InvalidDeliveryState;
        if (direction == .outbound and (warehouse.incoming == 0 or warehouse.stock >= warehouse.physicalCapacity())) return error.InvalidDeliveryState;
        try warehouse.ensureRevision();
        return delivery;
    }

    fn dueTimedHaul(self: *const State, event: warehouse_haul_jobs.Event, now_ms: u64) Error!?deliveries.Delivery {
        if (now_ms < event.at) return error.NotDue;
        if (event.id == 0) return error.InvalidDeliveryId;
        const delivery = self.delivery_state.records.get(event.id) orelse {
            if (event.id < self.delivery_state.next_id) return null;
            return error.MissingDelivery;
        };
        const schedule = delivery.timedHaulSchedule() orelse return error.InvalidDeliveryState;
        if (schedule.arrival_ms != event.at) return error.InvalidDeliveryState;
        try delivery.validate(self.delivery_state.next_id);
        try self.ensureRevision();
        return delivery;
    }

    pub fn commitWorkbenchHaulHandover(self: *State, delivery: deliveries.Delivery) void {
        const direction = delivery.intent.workbenchDirection().?;
        const warehouse = self.getPtr(if (direction == .inbound) delivery.intent.source else delivery.intent.destination).?;
        if (direction == .outbound) {
            warehouse.incoming -= 1;
            warehouse.stock += 1;
        }
        warehouse.obligations -= 1;
        warehouse.revision += 1;
        self.delivery_state.retire(delivery.id);
        if (direction == .outbound) self.refreshBalanceIncident(warehouse.identity);
        self.commitChanged();
    }

    /// Source stock, refund room, exclusive target and site occupancy are one
    /// acceptance. The service has already confirmed live support/site geometry.
    pub fn prepareConstructionDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, site: Identity, material: BlockType, schedule: construction_jobs.Schedule) Error!deliveries.Delivery {
        if (source_id.kind != .warehouse) return error.MissingWarehouse;
        return self.prepareConstructionCargo(allocator, id, source_id, site, material, schedule);
    }

    /// The service prepares the producer's debit and shared departure alongside
    /// this claim. Bench cargo holds no space for a potential return.
    pub fn prepareDirectWorkbenchConstructionDelivery(self: *State, allocator: std.mem.Allocator, id: u64, source_id: Identity, site: Identity, material: BlockType, schedule: construction_jobs.Schedule) Error!deliveries.Delivery {
        if (source_id.kind != .workbench) return error.InvalidIdentity;
        return self.prepareConstructionCargo(allocator, id, source_id, site, material, schedule);
    }

    fn prepareConstructionCargo(self: *State, allocator: std.mem.Allocator, id: u64, source: Identity, site: Identity, material: BlockType, schedule: construction_jobs.Schedule) Error!deliveries.Delivery {
        if (site.world_session != self.world_session or !deliveries.constructionEndpoints(source, site)) return error.InvalidIdentity;
        const intent: deliveries.Intent = .{ .source = source, .destination = site, .material = material, .quantity = 1 };
        if (try self.delivery_state.existing(id, intent)) |_| return error.ConflictingDelivery;
        try schedule.validate(self.world_size);
        try self.ensureRevision();
        if (source.kind == .warehouse) {
            const warehouse = self.get(source) orelse return error.MissingWarehouse;
            if (!warehouse.enabled) return error.Stopped;
            if (warehouse.material != material or !material.canStoreAsWarehouseBlock()) return error.InvalidMaterial;
            if (warehouse.stock == 0) return error.EmptyStock;
            if (warehouse.obligations == std.math.maxInt(u32)) return error.Busy;
            try warehouse.ensureRevision();
        } else if (!workbench_production.isProduct(material)) return error.InvalidMaterial;
        if (self.construction_work.count(site) == std.math.maxInt(u32)) return error.Busy;
        try self.delivery_state.prepare(allocator);
        try self.construction_work.prepare(allocator, site, schedule.cell_index);
        return .{ .id = id, .intent = intent, .cargo = 1, .remaining_promise = 0, .work = .{ .construction = schedule } };
    }

    pub fn commitConstructionDelivery(self: *State, allocator: std.mem.Allocator, delivery: deliveries.Delivery) void {
        if (delivery.intent.source.kind == .warehouse) {
            const source = self.getPtr(delivery.intent.source).?;
            source.stock -= 1;
            source.refund_slots += 1;
            source.obligations += 1;
            source.revision += 1;
        }
        self.delivery_state.install(delivery);
        self.construction_work.install(allocator, delivery.id, delivery.intent.destination, delivery.work.construction);
        if (delivery.intent.source.kind == .warehouse) self.refreshBalanceIncident(delivery.intent.source);
        self.commitChanged();
    }

    /// Prepare before changing physical construction progress. There must be no
    /// fallible work between a successful fulfillment and terminal accounting.
    pub fn prepareConstructionFinish(self: *State, id: u64) Error!deliveries.Delivery {
        const delivery = self.delivery_state.records.get(id) orelse return error.MissingDelivery;
        if (delivery.work != .construction or delivery.cargo != 1 or delivery.remaining_promise != 0) return error.InvalidDeliveryState;
        try self.ensureRevision();
        if (delivery.intent.source.kind == .warehouse) if (self.get(delivery.intent.source)) |source| {
            if (source.refund_slots == 0 or source.obligations == 0 or source.material != delivery.intent.material) return error.InvalidDeliveryState;
            try source.ensureRevision();
        };
        return delivery;
    }

    /// Stop/A=0 and stock above the active target do not affect reserved refunds.
    /// A needed refund loses its original registration rather than crediting a
    /// successor. Valid task-owned cargo may still install after source removal.
    pub fn commitConstructionFinish(self: *State, delivery: deliveries.Delivery, refund: bool) void {
        if (delivery.intent.source.kind == .warehouse) if (self.getPtr(delivery.intent.source)) |source| {
            source.refund_slots -= 1;
            source.obligations -= 1;
            if (refund) source.stock += 1;
            source.revision += 1;
        };
        self.construction_work.finish(delivery.intent.destination, delivery.work.construction.cell_index);
        self.delivery_state.retire(delivery.id);
        if (delivery.intent.source.kind == .warehouse) self.refreshBalanceIncident(delivery.intent.source);
        self.commitChanged();
    }

    pub fn rebuildConstructionWork(self: *State, allocator: std.mem.Allocator) Error!void {
        try self.construction_work.rebuild(allocator, self.delivery_state.records);
        var records = self.records.valueIterator();
        while (records.next()) |record| record.refund_slots = 0;
        var jobs = self.delivery_state.records.valueIterator();
        while (jobs.next()) |job| {
            if (job.work != .construction or job.intent.source.kind != .warehouse) continue;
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
        const source = if (delivery.intent.source.kind == .warehouse) self.getPtr(delivery.intent.source) orelse return error.MissingWarehouse else null;
        const destination = self.getPtr(delivery.intent.destination) orelse return error.MissingWarehouse;
        const quantity = delivery.intent.quantity;
        if (quantity == 0 or delivery.cargo != quantity or delivery.remaining_promise != quantity or destination.incoming < quantity or
            (if (source) |from| from.obligations == 0 or from.material != delivery.intent.material else delivery.work == .quarry and self.quarry_work.get(delivery.intent.source.id).obligations == 0) or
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
        } else if (delivery.work == .quarry) self.quarry_work.finishHandover(delivery.intent.source.id);
        destination.obligations -= 1;
        destination.revision += 1;
        self.delivery_state.retire(id);
        self.refreshBalanceIncident(destination.identity);
        self.commitChanged();
        return .applied;
    }

    /// Capture/load validation is allowed to scan task records; ordinary stock
    /// mutations and handovers use only local aggregates and matching records.
    pub fn validate(self: *const State, allocator: std.mem.Allocator) Error!void {
        if (self.next_id == 0 or self.records.count() > self.record_limit) return error.InvalidIdentity;
        try self.delivery_state.validate();
        try self.balance_state.validate();
        var pair_entries = self.balance_state.iterator();
        while (pair_entries.next()) |entry| {
            if (!entry.pair.canonical()) return error.InvalidBalanceState;
            const first = self.get(entry.pair.first) orelse return error.InvalidBalanceState;
            const second = self.get(entry.pair.second) orelse return error.InvalidBalanceState;
            if (self.activeBalanceDirection(entry.pair) == null) continue;
            if (!self.balance_topology.normalNeighbors(balance.Node.fromRecord(first), balance.Node.fromRecord(second))) return error.InvalidBalanceState;
        }
        var accounting: std.AutoHashMapUnmanaged(u64, Accounting) = .empty;
        defer accounting.deinit(allocator);
        try accounting.ensureTotalCapacity(allocator, self.records.count());
        var construction_count: usize = 0;
        var haul_count: usize = 0;
        var jobs = self.delivery_state.records.valueIterator();
        while (jobs.next()) |delivery| if (delivery.work == .construction) {
            construction_count += 1;
        } else if (delivery.warehouseDispatchSchedule() != null) {
            haul_count += 1;
        };
        const targets = try allocator.alloc(construction_jobs.Target, construction_count);
        defer allocator.free(targets);
        const dispatches = try allocator.alloc(warehouse_haul_jobs.ValidationDispatch, haul_count);
        defer allocator.free(dispatches);
        var target_count: usize = 0;
        var dispatch_count: usize = 0;
        var food_count: usize = 0;
        var records = self.records.iterator();
        while (records.next()) |entry| {
            const record = entry.value_ptr.*;
            try record.validate();
            if (record.material == .food_crate) food_count += 1;
            try record.geometry.validate(self.world_size);
            if (entry.key_ptr.* != record.identity.id or record.identity.id >= self.next_id or record.identity.world_session != self.world_session) return error.InvalidIdentity;
            accounting.putAssumeCapacityNoClobber(record.identity.id, .{});
        }
        if (food_count != self.food_count) return error.InvalidStock;
        var accepted = self.delivery_state.records.valueIterator();
        while (accepted.next()) |delivery| {
            if (delivery.intent.source.id == 0 or delivery.intent.source.lifetime == 0 or
                delivery.intent.destination.id == 0 or delivery.intent.destination.lifetime == 0 or
                delivery.intent.source.world_session != self.world_session or delivery.intent.destination.world_session != self.world_session) return error.InvalidIdentity;
            if (delivery.quarrySchedule()) |job| try job.validate(self.world_size, delivery.intent.material);
            if (delivery.intent.source.eql(delivery.intent.destination)) return error.InvalidDeliveryState;
            if (delivery.constructionSchedule()) |job| {
                try job.validate(self.world_size);
                targets[target_count] = .{ .site = delivery.intent.destination, .cell_index = job.cell_index };
                target_count += 1;
                if (delivery.intent.source.kind == .workbench) continue;
                if (delivery.intent.source.id >= self.next_id) return error.InvalidIdentity;
                if (self.get(delivery.intent.source)) |source| {
                    if (source.material != delivery.intent.material) return error.InvalidMaterial;
                    const from = accounting.getPtr(source.identity.id).?;
                    from.obligations = std.math.add(u32, from.obligations, 1) catch return error.InvalidObligations;
                    from.refund_slots = std.math.add(u32, from.refund_slots, 1) catch return error.InvalidObligations;
                }
                continue;
            }
            if (delivery.directWorkbenchHaulSchedule()) |schedule| {
                try schedule.validate(self.world_size);
                continue;
            }
            if (delivery.work == .log_pile_haul and delivery.intent.destination.kind == .workbench) {
                try delivery.work.log_pile_haul.validate(self.world_size);
                continue;
            }
            if (delivery.workbenchHaulSchedule()) |schedule| {
                const direction = delivery.intent.workbenchDirection().?;
                const warehouse = self.get(if (direction == .inbound) delivery.intent.source else delivery.intent.destination) orelse return error.MissingWarehouse;
                if (warehouse.material != delivery.intent.material) return error.InvalidMaterial;
                try workbench_jobs.validateWarehouseLeg(self.world_size, warehouse.geometry, direction, schedule);
                const leg = accounting.getPtr(warehouse.identity.id).?;
                leg.obligations = std.math.add(u32, leg.obligations, 1) catch return error.InvalidObligations;
                if (direction == .outbound) leg.incoming = std.math.add(u32, leg.incoming, delivery.remaining_promise) catch return error.InvalidObligations;
                continue;
            }
            const destination = self.get(delivery.intent.destination) orelse return error.MissingWarehouse;
            if (destination.material != delivery.intent.material) return error.InvalidMaterial;
            if (delivery.work == .food_haul) {
                const source = if (delivery.intent.source.kind == .warehouse) self.get(delivery.intent.source) orelse return error.MissingWarehouse else null;
                try validateFoodHaulLeg(self.world_size, source, destination, delivery.*);
                if (source) |from_record| {
                    const from = accounting.getPtr(from_record.identity.id).?;
                    from.obligations = std.math.add(u32, from.obligations, 1) catch return error.InvalidObligations;
                }
            } else if (delivery.work == .log_pile_haul) {
                try log_pile_haul.validateWarehouseLeg(self.world_size, destination.geometry, delivery.work.log_pile_haul);
            } else if (delivery.work != .quarry) {
                const source = self.get(delivery.intent.source) orelse return error.MissingWarehouse;
                if (source.material != delivery.intent.material) return error.InvalidMaterial;
                if (delivery.warehouseHaulSchedule()) |job| {
                    try validateWarehouseHaulSchedule(self.world_size, source.geometry, destination.geometry, source.next_warehouse_dispatch_ms, job);
                }
                const from = accounting.getPtr(source.identity.id).?;
                from.obligations = std.math.add(u32, from.obligations, 1) catch return error.InvalidObligations;
            }
            if (delivery.warehouseDispatchSchedule()) |schedule| {
                dispatches[dispatch_count] = .{ .source = delivery.intent.source.id, .dispatch_ms = schedule.dispatch_ms };
                dispatch_count += 1;
            }
            const to = accounting.getPtr(destination.identity.id).?;
            to.obligations = std.math.add(u32, to.obligations, 1) catch return error.InvalidObligations;
            const incoming = if (delivery.work == .food_haul) &to.food_incoming else &to.incoming;
            incoming.* = std.math.add(u32, incoming.*, delivery.remaining_promise) catch return error.InvalidObligations;
        }
        std.mem.sort(construction_jobs.Target, targets, {}, construction_jobs.Target.less);
        for (targets[0..targets.len -| 1], targets[@min(1, targets.len)..]) |first, second| {
            if (std.meta.eql(first, second)) return error.TargetClaimed;
        }
        try warehouse_haul_jobs.validateDispatches(dispatches);
        records = self.records.iterator();
        while (records.next()) |entry| {
            const counts = accounting.get(entry.key_ptr.*).?;
            if (entry.value_ptr.incoming != counts.incoming or entry.value_ptr.food_incoming.count() != counts.food_incoming or
                entry.value_ptr.obligations != counts.obligations or entry.value_ptr.refund_slots != counts.refund_slots) return error.InvalidObligations;
        }
    }
};

test "food warehouse packs aggregate stock and decays while stopped with no active pallets" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const geometry = try Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 2, 1 });
    const record = try state.register(a, geometry, .food_crate);
    const warehouse = state.getPtr(record.identity).?;
    const tick_one: food.Tick = .at(.{ .milliseconds = 30_000 });
    const tick_two: food.Tick = .at(.{ .milliseconds = 60_000 });
    for (0..10) |_| try warehouse.putFood(try food.Crate.init(.init(750)), .zero);
    try std.testing.expectEqual(7500, warehouse.food_stock.units.count());
    try std.testing.expectEqual(8, warehouse.packedStock());
    try std.testing.expectEqual(500, warehouse.food_stock.crateAt(7).?.units.count());
    try std.testing.expectEqual(0, warehouse.stock);
    try std.testing.expectEqual(0, warehouse.demand());
    try std.testing.expectEqual(0, warehouse.admissionRoom());
    try std.testing.expectError(error.InvalidMaterial, warehouse.put(.food_crate, 1));
    try std.testing.expectError(error.InvalidMaterial, warehouse.take(1));

    _ = try warehouse.setActive(0);
    _ = try warehouse.setEnabled(false);
    try std.testing.expect(!warehouse.canManage());
    try std.testing.expect(try warehouse.settleFood(tick_one));
    try std.testing.expectEqual(7100, warehouse.food_stock.units.count());
    try std.testing.expectEqual(100, warehouse.food_stock.crateAt(7).?.units.count());
    const slots = layout.Layout.init(geometry);
    const last = geometry.worldCell(state.world_size, slots.slotAt(0, 7).?).?;
    try std.testing.expect(state.occupied(record.identity, last));
    try std.testing.expect(!try warehouse.settleFood(tick_one));
    try std.testing.expectError(error.CapacityExceeded, warehouse.putFood(try food.Crate.init(.init(1)), tick_one));
    const taken = try warehouse.takeFood(tick_one);
    try std.testing.expectEqual(1000, taken.crate.units.count());
    try std.testing.expectEqual(tick_one, taken.settled_tick);
    const later = try warehouse.takeFood(tick_two);
    try std.testing.expectEqual(1000, later.crate.units.count());
    try std.testing.expectEqual(4750, warehouse.food_stock.units.count());
    try std.testing.expectEqual(tick_two, later.settled_tick);
    try std.testing.expect(try warehouse.settleFood(.at(.{ .milliseconds = 1_000_000_000 })));
    try std.testing.expect(warehouse.canManage());
    _ = try state.unregister(a, record.identity);
    try std.testing.expectEqual(0, state.food_count);
}

test "food warehouse reservations use projected units and survive Stop and active reduction" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const geometry = try Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 1, 1 });
    const record = try state.register(a, geometry, .food_crate);
    const warehouse = state.getPtr(record.identity).?;
    const full = try food.Crate.init(.init(1000));
    const load = try food.Crate.init(.init(900));
    const boundary: food.Tick = .at(.{ .milliseconds = 30_000 });
    for (0..3) |_| try warehouse.putFood(full, .zero);
    try warehouse.putFood(try food.Crate.init(.init(500)), .zero);
    try std.testing.expectEqual(food.directed_minimum_deficit, warehouse.foodDirectedDeficit().count());
    var over = warehouse.*;
    try over.putFood(try food.Crate.init(.init(1)), .zero);
    try std.testing.expectEqual(food.directed_minimum_deficit - 1, over.foodDirectedDeficit().count());
    try std.testing.expect(!over.foodCapacity().needsRestock(over.food_stock.units, over.food_incoming));
    try warehouse.reserveFood(load, .zero);
    try std.testing.expectEqual(0, warehouse.foodDirectedDeficit().count());
    try std.testing.expectEqual(1600, warehouse.foodAdmissionRoom().count());
    over = warehouse.*;
    try over.putFood(full, .zero);
    const before = over;
    try std.testing.expectError(error.CapacityExceeded, over.putFood(load, .zero));
    try std.testing.expectEqualDeep(before, over);

    _ = try warehouse.setActive(0);
    _ = try warehouse.setEnabled(false);
    try std.testing.expectError(error.Stopped, warehouse.reserveFood(load, boundary));
    try warehouse.receiveFood(load, boundary);
    try std.testing.expectEqual(4200, warehouse.food_stock.units.count());
    try std.testing.expectEqual(food.Units.zero, warehouse.food_incoming);
    try std.testing.expectError(error.InvalidObligations, warehouse.receiveFood(load, boundary));
    try warehouse.validate();
    try state.validate(a);
}

test "food freight prunes a direction that reached its stop gap before editing an endpoint" {
    const a = std.testing.allocator;
    var state = State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 10, 40, 31 }, .{ 1, 1 }), .food_crate);
    const destination = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 20, 40, 31 }, .{ 1, 1 }), .food_crate);
    const stock = state.getPtr(source.identity).?;
    try stock.putFood(try .init(.init(1000)), .zero);
    try stock.putFood(try .init(.init(300)), .zero);
    try state.getPtr(destination.identity).?.putFood(try .init(.init(1000)), .zero);
    const pair = balance_pairs.Pair.init(source.identity, destination.identity);
    try state.restoreBalancePair(a, pair, .first_to_second);

    const tick: food.Tick = .at(.{ .milliseconds = 60_000 });
    try std.testing.expectEqual(null, state.activeBalanceDirectionAt(pair, tick));
    state.pruneWarehouseFoodBalance(source.identity, tick);
    const before = stock.*;
    try stock.putFood(try .init(.init(50)), tick);
    state.warehouseChanged(before);
    try std.testing.expectEqual(null, state.balance_state.direction(pair));
    try std.testing.expectEqual(1150, stock.food_stock.units.count());
}

test "food freight follows a queued arrival through the stop threshold before reanchoring its peer" {
    const a = std.testing.allocator;
    const wire = @import("persistence/warehouses.zig");
    for ([_]bool{ false, true }) |late| {
        var state = State.init(7, .{ 128, 128, 128 });
        defer state.deinit(a);
        const source = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 64, 40, 31 }, .{ 5, 2 }), .food_crate);
        const destination = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 84, 40, 31 }, .{ 5, 2 }), .food_crate);
        const from = state.getPtr(source.identity).?;
        const to = state.getPtr(destination.identity).?;
        for (0..6) |_| try from.putFood(try .init(.init(1000)), .zero);
        try from.putFood(try .init(.init(if (late) 500 else 400)), .zero);
        for (0..5) |_| try to.putFood(try .init(.init(1000)), .zero);
        try to.putFood(try .init(.init(if (late) 200 else 250)), .zero);
        const basket: Identity = .{ .world_session = 7, .kind = .gatherer, .id = 9, .lifetime = 9 };
        const route = supply_geometry.basketRoute(state.world_size, .{ 45, 40, 31 }, source.geometry).?;
        const tariff: food.Units = .init(@intCast(route.haul.food));
        const shipment = try state.prepareFoodHaulDelivery(a, 1, basket, source.identity, .{
            .schedule = .{ .pickup = route.pickup, .dropoff = route.dropoff, .dispatch_ms = 30_000 - route.haul.milliseconds, .arrival_ms = 30_000, .food_cost = tariff.count() },
            .intended = try .init(.init(950)),
            .payment = .{ .cost = tariff, .external = tariff },
            .threshold = .majority,
        });
        state.commitFoodHaulDelivery(a, shipment, .zero);
        try std.testing.expectEqual(900, from.food_incoming.count());
        const pair = balance_pairs.Pair.init(source.identity, destination.identity);
        try state.restoreBalancePair(a, pair, .first_to_second);
        try std.testing.expectEqual(late, state.activeBalanceDirectionAt(pair, .at(.{ .milliseconds = 30_000 })) != null);
        const time: food.Time = .{ .milliseconds = if (late) 60_000 else 30_000 };
        const tick: food.Tick = .at(time);

        const before_boundary = try wire.encodeStateAt(a, &state, .{}, .zero);
        defer a.free(before_boundary);
        var restored = try wire.decodeStateAt(a, before_boundary, state.world_size, 8, .{}, tick);
        defer restored.deinit(a);
        try std.testing.expectEqual(0, restored.balance_state.count());
        try std.testing.expectEqual(1, restored.delivery_state.records.count());

        state.pruneWarehouseFoodBalance(destination.identity, tick);
        const before = to.*;
        try to.spendFood(.init(100), tick);
        state.warehouseChanged(before);
        try std.testing.expectEqual(null, state.balance_state.direction(pair));
        const event = state.nextFoodArrival(source.identity, time.milliseconds).?;
        try std.testing.expectEqual(Transition.applied, try state.completeFoodHaulDelivery(a, event, time.milliseconds));
        try std.testing.expectEqual(null, state.balance_state.direction(pair));
        try state.validate(a);
    }
}

test "food warehouse cannot move stock through the whole-block cargo path" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const first = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 1, 1 }), .food_crate);
    const second = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 20, 10, 31 }, .{ 1, 1 }), .food_crate);
    try state.getPtr(first.identity).?.putFood(try food.Crate.init(.init(1000)), .zero);
    try std.testing.expectError(error.InvalidMaterial, state.startDelivery(a, 1, first.identity, second.identity, .food_crate, 1));
    try std.testing.expectError(error.InvalidMaterial, state.startWarehouseHaulDelivery(a, 1, first.identity, second.identity, .food_crate, 0));
    try std.testing.expectError(error.InvalidMaterial, state.startBalancedWarehouseHaulDelivery(a, 1, first.identity, second.identity, .food_crate, 0));
    try std.testing.expectEqual(1000, state.get(first.identity).?.food_stock.units.count());
    try std.testing.expectEqual(0, state.delivery_state.records.count());
    try std.testing.expect(balance.eligiblePair(state.world_size[0], balance.Node.fromRecord(first), balance.Node.fromRecord(second)));
}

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
        .food_cost = quarry_jobs.mining_food,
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

fn testBalanceIdle() !State {
    const a = std.testing.allocator;
    var state = State.init(11, .{ 32768, 32768, 128 });
    errdefer state.deinit(a);
    const source = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 100, 100, 20 }, .{ 5, 5 }), .dirt);
    const destination = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 200, 100, 20 }, .{ 5, 5 }), .dirt);
    try state.getPtr(source.identity).?.put(.dirt, 51);
    try state.getPtr(destination.identity).?.put(.dirt, 40);
    return state;
}

fn testBalanceActive() !State {
    const a = std.testing.allocator;
    var state = try testBalanceIdle();
    errdefer state.deinit(a);
    _ = try state.startBalancedWarehouseHaulDelivery(a, 1, state.records.get(1).?.identity, state.records.get(2).?.identity, .dirt, 0);
    const event = state.haul_work.peek().?;
    _ = try state.advanceWarehouseHaulEvent(event, event.at);
    state.haul_work.pop();
    return state;
}

test "warehouse balance retains active direction between flights and stops at five points" {
    const a = std.testing.allocator;
    var state = try testBalanceActive();
    defer state.deinit(a);
    const source = state.records.get(1).?.identity;
    const destination = state.records.get(2).?.identity;
    const pair = balance_pairs.Pair.init(source, destination);
    try std.testing.expectEqual(@as(u32, 0), state.delivery_state.records.count());
    try std.testing.expectEqual(balance_pairs.Direction.first_to_second, state.activeBalanceDirection(pair).?);
    var reopened = try state.clone(a);
    defer reopened.deinit(a);
    _ = try reopened.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, 100000);
    try std.testing.expectEqual(@as(usize, 1), reopened.balance_state.count());
    _ = try reopened.startBalancedWarehouseHaulDelivery(a, 3, source, destination, .dirt, 101000);
    try std.testing.expectEqual(@as(u16, 48), reopened.get(source).?.stock);
    try std.testing.expectEqual(@as(u16, 43), reopened.get(destination).?.stock + reopened.get(destination).?.incoming);
    try std.testing.expectEqual(@as(usize, 0), reopened.balance_state.count());
    try std.testing.expectError(error.BalanceNotReady, reopened.startBalancedWarehouseHaulDelivery(a, 4, source, destination, .dirt, 102000));
    try reopened.validate(a);
    // The same nine-point gap with no retained state cannot start.
    state.balance_state.clearPair(pair);
    try std.testing.expectError(error.BalanceNotReady, state.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, 100000));
}

test "warehouse balance repeated claim rebuilds invalidate paused geometry and witness queries" {
    const a = std.testing.allocator;
    var state = try testBalanceActive();
    defer state.deinit(a);
    const source = state.records.get(1).?;
    const destination = state.records.get(2).?;
    for (0..3) |_| {
        const previous_generation = state.balance_topology.generation;
        var query = state.balance_topology.query(supply_geometry.warehouseCenter(state.world_size[0], source.geometry), balance.range_squared);
        var witnesses = state.balance_topology.witnesses(balance.Node.fromRecord(source), balance.Node.fromRecord(destination));
        try state.rebuildClaims(a);
        // Assert the invalidation contract before touching either old cursor.
        try std.testing.expect(previous_generation != state.balance_topology.generation);
        try std.testing.expectEqual(std.meta.Tag(balance.Query.Step).invalidated, std.meta.activeTag(query.step()));
        try std.testing.expectEqual(balance.WitnessQuery.Step.invalidated, witnesses.step());
        try std.testing.expectEqual(@as(usize, 1), state.balance_state.count());
        try state.validate(a);
    }
}

test "warehouse balance stock and promise edits stop incident pairs without stock availability resets" {
    const a = std.testing.allocator;
    var state = try testBalanceActive();
    defer state.deinit(a);
    const source = state.records.get(1).?.identity;
    const destination = state.records.get(2).?.identity;
    const pair = balance_pairs.Pair.init(source, destination);
    const provider = try state.registerWithRole(a, try Geometry.fromMinimum(state.world_size, .{ 500, 500, 20 }, .{ 5, 5 }), .dirt, .providing);
    try state.getPtr(provider.identity).?.put(.dirt, 50);
    _ = try state.startDelivery(a, 2, provider.identity, source, .dirt, 50);
    const before_source = state.get(source).?;
    _ = try state.getPtr(source).?.take(50);
    state.warehouseChanged(before_source);
    try std.testing.expectEqual(@as(u16, 0), state.get(source).?.stock);
    try std.testing.expect(state.activeBalanceDirection(pair) != null);
    try std.testing.expectError(error.EmptyStock, state.startBalancedWarehouseHaulDelivery(a, 3, source, destination, .dirt, 100000));
    try std.testing.expect(state.activeBalanceDirection(pair) != null);
    const before_destination = state.get(destination).?;
    try state.getPtr(destination).?.put(.dirt, 4);
    state.warehouseChanged(before_destination);
    try std.testing.expectEqual(@as(usize, 0), state.balance_state.count());
    try state.validate(a);
}

test "warehouse balance configuration toggles clear directions and preserve the departure clock" {
    const a = std.testing.allocator;
    for (0..3) |edit| {
        var state = try testBalanceActive();
        defer state.deinit(a);
        const source = state.records.get(1).?.identity;
        const destination = state.records.get(2).?.identity;
        const before = state.get(source).?;
        const record = state.getPtr(source).?;
        switch (edit) {
            0 => _ = try record.setRole(.requesting),
            1 => _ = try record.setEnabled(false),
            else => _ = try record.setActive(24),
        }
        state.warehouseChanged(before);
        const changed = record.*;
        switch (edit) {
            0 => _ = try record.setRole(.normal),
            1 => _ = try record.setEnabled(true),
            else => _ = try record.setActive(25),
        }
        state.warehouseChanged(changed);
        try std.testing.expectEqual(@as(usize, 0), state.balance_state.count());
        try std.testing.expectEqual(before.next_warehouse_dispatch_ms, record.next_warehouse_dispatch_ms);
        try std.testing.expectError(error.BalanceNotReady, state.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, 100000));
        try state.validate(a);
    }
}

test "warehouse balance topology toggles reset suppressed pairs while far topology preserves them" {
    const a = std.testing.allocator;
    var state = try testBalanceActive();
    defer state.deinit(a);
    const source = state.records.get(1).?.identity;
    const destination = state.records.get(2).?.identity;
    const pair = balance_pairs.Pair.init(source, destination);
    const far = try state.register(a, try Geometry.fromMinimum(state.world_size, .{ 10000, 10000, 20 }, .{ 1, 1 }), .dirt);
    try std.testing.expect(state.activeBalanceDirection(pair) != null);
    const far_before = state.get(far.identity).?;
    _ = try state.getPtr(far.identity).?.setEnabled(false);
    state.warehouseChanged(far_before);
    const far_stopped = state.get(far.identity).?;
    _ = try state.getPtr(far.identity).?.setEnabled(true);
    state.warehouseChanged(far_stopped);
    try std.testing.expect(state.activeBalanceDirection(pair) != null);
    const relay = try state.registerWithRole(a, try Geometry.fromMinimum(state.world_size, .{ 150, 100, 20 }, .{ 1, 1 }), .dirt, .requesting);
    const before = state.get(relay.identity).?;
    _ = try state.getPtr(relay.identity).?.setRole(.normal);
    state.warehouseChanged(before);
    const relay_normal = state.get(relay.identity).?;
    _ = try state.getPtr(relay.identity).?.setRole(.requesting);
    state.warehouseChanged(relay_normal);
    try std.testing.expectEqual(@as(usize, 0), state.balance_state.count());
    try std.testing.expectError(error.BalanceNotReady, state.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, 100000));
    try state.validate(a);
}

test "warehouse balance rejected admissions and allocation failures never activate or debit" {
    const a = std.testing.allocator;
    var checked: usize = 0;
    for (0..24) |fail_index| {
        var state = try testBalanceIdle();
        defer state.deinit(a);
        const source = state.records.get(1).?.identity;
        const destination = state.records.get(2).?.identity;
        const source_before = state.get(source).?;
        const destination_before = state.get(destination).?;
        const revision = state.revision;
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        _ = state.startBalancedWarehouseHaulDelivery(failing.allocator(), 1, source, destination, .dirt, 0) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqualDeep(source_before, state.get(source).?);
            try std.testing.expectEqualDeep(destination_before, state.get(destination).?);
            try std.testing.expectEqual(revision, state.revision);
            try std.testing.expectEqual(@as(usize, 0), state.balance_state.count());
            try std.testing.expectEqual(@as(u64, 1), state.delivery_state.next_id);
            checked += 1;
            continue;
        };
        break;
    }
    try std.testing.expect(checked >= 6);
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
    try std.testing.expectError(error.InvalidRole, state.registerWithRole(a, geometry, .clay, @fromBackingInt(@intCast(255))));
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
    expected.balance_configuration_revision += 1;
    try std.testing.expectEqualDeep(expected, record.*);
    try std.testing.expect(!try record.setRole(.requesting));
    try std.testing.expectError(error.InvalidRole, record.setRole(@fromBackingInt(@intCast(3))));
    try std.testing.expectEqualDeep(expected, record.*);
    try std.testing.expectError(error.Busy, record.changeMaterial(.dirt));
    record.role = @fromBackingInt(@intCast(254));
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
        state.commitQuarryDelivery(try state.prepareQuarryDelivery(a, 1, quarry, source.identity, .crushed_stone, .{ .source_cell = .{ 5, 10, 20 }, .source_material = .stone, .endpoint = .{ 9, 10, 20 }, .actual_start_ms = 0, .assigned_start_ms = 0, .extraction_due_ms = extraction, .arrival_due_ms = extraction + 2000, .haul_ms = 2000, .food_cost = 38 }));
        const site: Identity = .{ .world_session = 7, .kind = .construction, .id = 1, .lifetime = 1 };
        const travel = try @import("supply_geometry.zig").haul(state.world_size, .{ 11, 10, 20 }, .{ 20, 10, 20 });
        state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 2, source.identity, site, .crushed_stone, .{ .target_cell = .{ 20, 10, 20 }, .cell_index = 0, .pickup = .{ 11, 10, 20 }, .dispatch_ms = 0, .arrival_ms = travel.milliseconds, .finish_ms = travel.milliseconds + 3000, .food_cost = construction_jobs.foodCost(travel.food) }));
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

test "warehouse haul shared source cooldown commits only successful one-block dispatches" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 2, 1 });
    const first = try testRegister(&state, .{ 30, 10, 20 }, .{ 1, 1 });
    const second = try testRegister(&state, .{ 40, 10, 20 }, .{ 1, 1 });
    try state.getPtr(source.identity).?.put(.dirt, 4);
    _ = try state.getPtr(source.identity).?.setRole(.providing);
    try std.testing.expectEqual(Transition.applied, try state.startWarehouseHaulDelivery(a, 1, source.identity, first.identity, .dirt, 0));
    try std.testing.expectEqual(Transition.replayed, try state.startWarehouseHaulDelivery(a, 1, source.identity, first.identity, .dirt, 400));
    const saved = state.get(source.identity).?;
    const revision = state.revision;
    try std.testing.expectEqual(@as(u64, 1000), saved.next_warehouse_dispatch_ms);
    try std.testing.expectError(error.DispatchCooldown, state.startWarehouseHaulDelivery(a, 2, source.identity, second.identity, .dirt, 999));
    try std.testing.expectEqualDeep(saved, state.get(source.identity).?);
    try std.testing.expectEqual(revision, state.revision);
    try std.testing.expectError(error.ConflictingDelivery, state.startDelivery(a, 1, source.identity, first.identity, .dirt, 1));
    try std.testing.expectError(error.WarehouseHaulTimingRequired, state.handover(1));
    _ = try state.getPtr(source.identity).?.setActive(0);
    _ = try state.getPtr(source.identity).?.setEnabled(false);
    try std.testing.expectError(error.Stopped, state.startWarehouseHaulDelivery(a, 2, source.identity, second.identity, .dirt, 1000));
    _ = try state.getPtr(source.identity).?.setEnabled(true);
    _ = try state.startWarehouseHaulDelivery(a, 2, source.identity, second.identity, .dirt, 1000);
    try std.testing.expectEqual(@as(u64, 2000), state.get(source.identity).?.next_warehouse_dispatch_ms);
    try std.testing.expectEqual(@as(u16, 2), state.get(source.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 1), state.get(first.identity).?.incoming);
    try std.testing.expectEqual(@as(u16, 1), state.get(second.identity).?.incoming);
    try std.testing.expectEqual(@as(usize, 2), state.haul_work.deadlines.items.len);
    try state.validate(a);
    _ = try state.startWarehouseHaulDelivery(a, 3, source.identity, first.identity, .dirt, 10000);
    try std.testing.expectEqual(@as(u64, 11000), state.get(source.identity).?.next_warehouse_dispatch_ms);
    try std.testing.expectError(error.DispatchCooldown, state.startWarehouseHaulDelivery(a, 4, source.identity, second.identity, .dirt, 10000));
    try state.validate(a);
}

test "warehouse haul survives Stop role capacity edits and cloned arrival exactly once" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
    const destination = try testRegister(&state, .{ 30, 10, 25 }, .{ 1, 1 });
    try state.getPtr(source.identity).?.put(.dirt, 1);
    _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 123);
    const accepted = state.delivery_state.records.get(1).?;
    try std.testing.expectEqual(@as(u16, 1), accepted.cargo);
    try std.testing.expectEqual(@as(u16, 1), accepted.remaining_promise);
    _ = try state.getPtr(source.identity).?.setEnabled(false);
    _ = try state.getPtr(source.identity).?.setRole(.requesting);
    _ = try state.getPtr(destination.identity).?.setActive(0);
    _ = try state.getPtr(destination.identity).?.setEnabled(false);
    _ = try state.getPtr(destination.identity).?.setRole(.providing);
    try state.validate(a);
    var reopened = try state.clone(a);
    defer reopened.deinit(a);
    const event = reopened.haul_work.peek().?;
    try std.testing.expectError(error.NotDue, reopened.advanceWarehouseHaulEvent(event, event.at - 1));
    try std.testing.expectEqual(Transition.applied, try reopened.advanceWarehouseHaulEvent(event, event.at + 1000));
    reopened.haul_work.pop();
    try std.testing.expectEqual(Transition.replayed, try reopened.advanceWarehouseHaulEvent(event, event.at + 1000));
    try std.testing.expectEqual(Transition.replayed, try reopened.handover(1));
    try std.testing.expectEqual(@as(u16, 1), reopened.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), reopened.get(destination.identity).?.incoming);
    try std.testing.expectEqual(@as(u32, 0), reopened.get(source.identity).?.obligations);
    try std.testing.expectEqual(@as(u32, 0), reopened.get(destination.identity).?.obligations);
    try std.testing.expectEqual(@as(u64, 1123), reopened.get(source.identity).?.next_warehouse_dispatch_ms);
    try std.testing.expect(reopened.haul_work.peek() == null);
    try reopened.validate(a);
    try std.testing.expectEqualDeep(accepted, state.delivery_state.records.get(1).?);
}

test "workbench haul uses real warehouse stock and promises across Stop and rebuild" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
    const destination = try testRegister(&state, .{ 30, 10, 25 }, .{ 1, 1 });
    // Registration IDs may match across typed endpoints.
    const bench: Identity = .{ .world_session = state.world_session, .kind = .workbench, .id = 1, .lifetime = 1 };
    const geometry: WorkbenchGeometry = .{ .middle = .{ 20, 12, 20 }, .front = .north };
    _ = try state.getPtr(source.identity).?.setRole(.requesting);
    _ = try state.getPtr(destination.identity).?.setRole(.providing);
    try state.getPtr(source.identity).?.put(.dirt, 2);
    try state.getPtr(destination.identity).?.put(.dirt, 3);
    state.getPtr(source.identity).?.next_warehouse_dispatch_ms = 1000;

    const inbound = try state.prepareWorkbenchHaulDelivery(a, 1, source.identity, bench, .dirt, geometry, 123);
    try std.testing.expectEqual(@as(u16, 2), state.get(source.identity).?.stock);
    try std.testing.expectEqual(@as(u32, 0), state.delivery_state.records.count());
    state.commitWorkbenchHaulDelivery(inbound);
    // Neither the warehouse's existing deadline nor the first ingredient
    // shipment imposes warehouse-to-warehouse pacing on ingredient freight.
    state.commitWorkbenchHaulDelivery(try state.prepareWorkbenchHaulDelivery(a, 2, source.identity, bench, .dirt, geometry, 123));
    const outbound = try state.prepareWorkbenchHaulDelivery(a, 3, bench, destination.identity, .dirt, geometry, 123);
    state.commitWorkbenchHaulDelivery(outbound);

    try std.testing.expectEqual(@as(u16, 0), state.get(source.identity).?.stock);
    try std.testing.expectEqual(@as(u32, 2), state.get(source.identity).?.obligations);
    try std.testing.expectEqual(@as(u64, 1000), state.get(source.identity).?.next_warehouse_dispatch_ms);
    try std.testing.expectEqual(@as(u16, 1), state.get(destination.identity).?.incoming);
    try std.testing.expectEqual(@as(u32, 1), state.get(destination.identity).?.obligations);
    try std.testing.expectError(error.CapacityExceeded, state.prepareWorkbenchHaulDelivery(a, 4, bench, destination.identity, .dirt, geometry, 1123));
    try std.testing.expectError(error.WorkbenchHaulTimingRequired, state.handover(outbound.id));
    try std.testing.expectError(error.InvalidDeliveryState, state.advanceWarehouseHaulEvent(.{ .id = outbound.id, .at = outbound.work.workbench_haul.arrival_ms }, outbound.work.workbench_haul.arrival_ms));

    _ = try state.getPtr(source.identity).?.setEnabled(false);
    _ = try state.getPtr(destination.identity).?.setActive(0);
    _ = try state.getPtr(destination.identity).?.setEnabled(false);
    _ = try state.getPtr(destination.identity).?.setRole(.requesting);
    try state.validate(a);
    var reopened = try state.clone(a);
    defer reopened.deinit(a);
    var count: usize = 0;
    while (reopened.haul_work.peek()) |event| {
        try std.testing.expectError(error.NotDue, reopened.prepareWorkbenchHaulHandover(event, event.at - 1));
        const due = (try reopened.prepareWorkbenchHaulHandover(event, event.at)).?;
        reopened.commitWorkbenchHaulHandover(due);
        reopened.haul_work.pop();
        try std.testing.expectEqual(null, try reopened.prepareWorkbenchHaulHandover(event, event.at));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(u16, 0), reopened.get(source.identity).?.stock);
    try std.testing.expectEqual(@as(u32, 0), reopened.get(source.identity).?.obligations);
    try std.testing.expectEqual(@as(u16, 4), reopened.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), reopened.get(destination.identity).?.incoming);
    try std.testing.expectEqual(@as(u32, 0), reopened.get(destination.identity).?.obligations);
    try reopened.validate(a);
}

test "workbench haul preparation and restore validation reject inconsistent cargo" {
    const a = std.testing.allocator;
    for (0..3) |fail_index| {
        var state = testState();
        defer state.deinit(a);
        const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
        const bench: Identity = .{ .world_session = state.world_session, .kind = .workbench, .id = 1, .lifetime = 1 };
        const geometry: WorkbenchGeometry = .{ .middle = .{ 20, 12, 20 }, .front = .north };
        try state.getPtr(source.identity).?.put(.dirt, 1);
        const before = state.get(source.identity).?;
        const revision = state.revision;
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, state.prepareWorkbenchHaulDelivery(failing.allocator(), 1, source.identity, bench, .dirt, geometry, 123));
        try std.testing.expectEqualDeep(before, state.get(source.identity).?);
        try std.testing.expectEqual(revision, state.revision);
        try std.testing.expectEqual(@as(u64, 1), state.delivery_state.next_id);
        try std.testing.expectEqual(null, state.haul_work.peek());

        const accepted = try state.prepareWorkbenchHaulDelivery(a, 1, source.identity, bench, .dirt, geometry, 123);
        state.commitWorkbenchHaulDelivery(accepted);
        const record = state.delivery_state.records.getPtr(1).?;
        record.intent.destination.lifetime += 1;
        try std.testing.expectError(error.InvalidDeliveryState, state.validate(a));
        record.* = accepted;
        const schedule = &record.work.workbench_haul;
        schedule.pickup = .{ 9, 10, 20 };
        const travel = try supply_geometry.haul(state.world_size, schedule.pickup, schedule.dropoff);
        schedule.arrival_ms = schedule.dispatch_ms + travel.milliseconds;
        schedule.food_cost = travel.food;
        try std.testing.expectError(error.InvalidJobSchedule, state.validate(a));
        record.* = accepted;
        try state.validate(a);
    }
}

test "warehouse haul accepts replacement registration lifetimes and rejects stale identities" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const old_source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
    const old_destination = try testRegister(&state, .{ 30, 10, 20 }, .{ 1, 1 });
    var source = old_source.identity;
    var destination = old_destination.identity;
    source.lifetime = 101;
    destination.lifetime = 202;
    state.records.getPtr(source.id).?.identity = source;
    state.records.getPtr(destination.id).?.identity = destination;
    try state.rebuildClaims(a);
    try state.getPtr(source).?.put(.dirt, 2);
    const before = state.get(source).?;
    try std.testing.expectError(error.MissingWarehouse, state.startWarehouseHaulDelivery(a, 1, old_source.identity, destination, .dirt, 0));
    try std.testing.expectError(error.MissingWarehouse, state.startWarehouseHaulDelivery(a, 1, source, old_destination.identity, .dirt, 0));
    try std.testing.expectEqualDeep(before, state.get(source).?);
    _ = try state.startWarehouseHaulDelivery(a, 1, source, destination, .dirt, 0);
    try std.testing.expectEqual(Transition.replayed, try state.startWarehouseHaulDelivery(a, 1, source, destination, .dirt, 0));
    try std.testing.expectError(error.ConflictingDelivery, state.startWarehouseHaulDelivery(a, 1, old_source.identity, destination, .dirt, 0));
    try std.testing.expectError(error.ConflictingDelivery, state.startWarehouseHaulDelivery(a, 1, source, old_destination.identity, .dirt, 0));
    try state.validate(a);
    var reopened = try state.clone(a);
    defer reopened.deinit(a);
    const event = reopened.haul_work.peek().?;
    _ = try reopened.advanceWarehouseHaulEvent(event, event.at);
    reopened.haul_work.pop();
    try std.testing.expectEqual(Transition.replayed, try reopened.advanceWarehouseHaulEvent(event, event.at));
    try std.testing.expectEqual(@as(u16, 1), reopened.get(source).?.stock);
    try std.testing.expectEqual(@as(u16, 1), reopened.get(destination).?.stock);
    try std.testing.expect(reopened.get(old_source.identity) == null);
    try std.testing.expect(reopened.get(old_destination.identity) == null);
    try reopened.validate(a);
}

test "warehouse haul validates durable cooldown against retired latest dispatch and live predecessor" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
    const near = try testRegister(&state, .{ 12, 10, 20 }, .{ 1, 1 });
    const far = try testRegister(&state, .{ 30, 10, 20 }, .{ 1, 1 });
    for ([_]u64{ 1, 999 }) |invalid| {
        state.getPtr(source.identity).?.next_warehouse_dispatch_ms = invalid;
        try std.testing.expectError(error.InvalidJobSchedule, state.validate(a));
    }
    state.getPtr(source.identity).?.next_warehouse_dispatch_ms = 0;
    try state.getPtr(source.identity).?.put(.dirt, 2);
    _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, far.identity, .dirt, 0);
    _ = try state.startWarehouseHaulDelivery(a, 2, source.identity, near.identity, .dirt, 1000);
    const latest = state.haul_work.peek().?;
    try std.testing.expectEqual(@as(u64, 2), latest.id);
    _ = try state.advanceWarehouseHaulEvent(latest, 1000);
    state.haul_work.pop();
    try std.testing.expect(!state.delivery_state.records.contains(2));
    try std.testing.expect(state.delivery_state.records.contains(1));
    try state.validate(a);
    for ([_]u64{ 1001, 1500, 1999 }) |invalid| {
        state.getPtr(source.identity).?.next_warehouse_dispatch_ms = invalid;
        try std.testing.expectError(error.InvalidJobSchedule, state.validate(a));
    }
    for ([_]u64{ 1000, 2000, 2500 }) |valid| {
        state.getPtr(source.identity).?.next_warehouse_dispatch_ms = valid;
        try state.validate(a);
    }
}

test "warehouse haul shared side cell is due at dispatch and retains cooldown without live cargo" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
    const destination = try testRegister(&state, .{ 12, 10, 20 }, .{ 1, 1 });
    try state.getPtr(source.identity).?.put(.dirt, 2);
    _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 0);
    const job = state.delivery_state.records.get(1).?.warehouseHaulSchedule().?;
    try std.testing.expectEqualDeep(Cell{ 11, 10, 20 }, job.pickup);
    try std.testing.expectEqualDeep(job.pickup, job.dropoff);
    try std.testing.expectEqual(@as(u64, 0), job.arrival_ms);
    try std.testing.expectEqual(@as(u64, 0), job.food_cost);
    const event = state.haul_work.peek().?;
    _ = try state.advanceWarehouseHaulEvent(event, 0);
    state.haul_work.pop();
    var reopened = try state.clone(a);
    defer reopened.deinit(a);
    try std.testing.expect(reopened.haul_work.peek() == null);
    try std.testing.expectError(error.RetiredDelivery, reopened.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 0));
    try std.testing.expectError(error.DispatchCooldown, reopened.startWarehouseHaulDelivery(a, 2, source.identity, destination.identity, .dirt, 999));
    _ = try reopened.startWarehouseHaulDelivery(a, 2, source.identity, destination.identity, .dirt, 1000);
    _ = try reopened.advanceWarehouseHaulEvent(reopened.haul_work.peek().?, 1000);
    reopened.haul_work.pop();
    try std.testing.expectEqual(@as(u16, 2), reopened.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), reopened.get(destination.identity).?.incoming);
    try reopened.validate(a);
}

test "warehouse haul allowed role directions and directed target preserve normal buffer admissions" {
    const a = std.testing.allocator;
    for ([_]Role{ .normal, .requesting, .providing }) |source_role| for ([_]Role{ .normal, .requesting, .providing }) |destination_role| {
        var state = testState();
        defer state.deinit(a);
        const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
        const destination = try testRegister(&state, .{ 30, 10, 20 }, .{ 1, 1 });
        _ = try state.getPtr(source.identity).?.setRole(source_role);
        _ = try state.getPtr(destination.identity).?.setRole(destination_role);
        try state.getPtr(source.identity).?.put(.dirt, 2);
        try state.getPtr(destination.identity).?.put(.dirt, 3);
        const allowed = source_role != .requesting and destination_role != .providing;
        if (!allowed) {
            try std.testing.expectError(error.InvalidRole, state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 0));
            try std.testing.expectEqual(@as(u64, 0), state.get(source.identity).?.next_warehouse_dispatch_ms);
            continue;
        }
        _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 0);
        try std.testing.expectEqual(@as(u16, 0), state.get(destination.identity).?.demand());
        if (source_role == .normal and destination_role == .normal) {
            _ = try state.startWarehouseHaulDelivery(a, 2, source.identity, destination.identity, .dirt, 1000);
        } else try std.testing.expectError(error.CapacityExceeded, state.startWarehouseHaulDelivery(a, 2, source.identity, destination.identity, .dirt, 1000));
        try state.validate(a);
    };
}

test "warehouse haul refuses failed allocation overflow and tampered immutable schedules before accounting" {
    const a = std.testing.allocator;
    for (0..3) |fail_index| {
        var state = testState();
        defer state.deinit(a);
        const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
        const destination = try testRegister(&state, .{ 30, 10, 20 }, .{ 1, 1 });
        try state.getPtr(source.identity).?.put(.dirt, 2);
        const before_source = state.get(source.identity).?;
        const before_destination = state.get(destination.identity).?;
        const revision = state.revision;
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, state.startWarehouseHaulDelivery(failing.allocator(), 1, source.identity, destination.identity, .dirt, 0));
        try std.testing.expectEqualDeep(before_source, state.get(source.identity).?);
        try std.testing.expectEqualDeep(before_destination, state.get(destination.identity).?);
        try std.testing.expectEqual(revision, state.revision);
        try std.testing.expectEqual(@as(u64, 1), state.delivery_state.next_id);
        try std.testing.expectError(error.Overflow, state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, std.math.maxInt(u64)));
        try std.testing.expectEqualDeep(before_source, state.get(source.identity).?);
        _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 0);
        const saved = state.delivery_state.records.get(1).?;
        const job = &state.delivery_state.records.getPtr(1).?.work.warehouse_haul;
        job.food_cost += 1;
        try std.testing.expectError(error.InvalidJobSchedule, state.validate(a));
        state.delivery_state.records.getPtr(1).?.* = saved;
        state.getPtr(source.identity).?.next_warehouse_dispatch_ms = 999;
        try std.testing.expectError(error.InvalidJobSchedule, state.validate(a));
        state.getPtr(source.identity).?.next_warehouse_dispatch_ms = 1000;
        try state.validate(a);
    }
}

test "warehouse haul parked failure preserves cargo while independent arrival finishes" {
    const a = std.testing.allocator;
    var state = testState();
    defer state.deinit(a);
    const source = try testRegister(&state, .{ 10, 10, 20 }, .{ 1, 1 });
    const destination = try testRegister(&state, .{ 30, 10, 20 }, .{ 1, 1 });
    const healthy_source = try testRegister(&state, .{ 50, 10, 20 }, .{ 1, 1 });
    const healthy_destination = try testRegister(&state, .{ 70, 10, 20 }, .{ 1, 1 });
    try state.getPtr(source.identity).?.put(.dirt, 1);
    try state.getPtr(healthy_source.identity).?.put(.dirt, 1);
    _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 0);
    _ = try state.startWarehouseHaulDelivery(a, 2, healthy_source.identity, healthy_destination.identity, .dirt, 0);
    state.getPtr(source.identity).?.revision = std.math.maxInt(u64);
    const blocked = state.haul_work.peek().?;
    try std.testing.expectEqual(@as(u64, 1), blocked.id);
    try std.testing.expectError(error.RevisionExhausted, state.advanceWarehouseHaulEvent(blocked, blocked.at));
    state.haul_work.pop();
    state.haul_work.park(blocked, state.revision);
    const healthy = state.haul_work.peek().?;
    _ = try state.advanceWarehouseHaulEvent(healthy, healthy.at);
    state.haul_work.pop();
    try std.testing.expectEqual(@as(u16, 1), state.get(healthy_destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 1), state.get(destination.identity).?.incoming);
    try std.testing.expectEqual(@as(u16, 1), state.delivery_state.records.get(1).?.cargo);
    try std.testing.expect(state.haul_work.peek() == null);
    try std.testing.expect(state.haul_work.nextParked().?.revision < state.revision);
    try state.validate(a);
    var reopened = try state.clone(a);
    defer reopened.deinit(a);
    try std.testing.expect(reopened.haul_work.nextParked() == null);
    try std.testing.expectEqual(blocked, reopened.haul_work.peek().?);
    state.getPtr(source.identity).?.revision -= 1;
    _ = try state.advanceWarehouseHaulEvent(state.haul_work.nextParked().?.event, blocked.at);
    state.haul_work.popParked();
    try std.testing.expectEqual(@as(u16, 1), state.get(destination.identity).?.stock);
    try std.testing.expectEqual(@as(u16, 0), state.get(destination.identity).?.incoming);
    try std.testing.expect(state.haul_work.nextParked() == null);
    try state.validate(a);
}

test "warehouse haul canonical route validation cost at 100000 live jobs" {
    if (@import("builtin").mode != .fast) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Fixture = struct { source: Geometry, destination: Geometry, schedule: warehouse_haul_jobs.Schedule };
    const world_size: Cell = .{ 16384, 128, 128 };
    const fixtures = try a.alloc(Fixture, 1000);
    defer a.free(fixtures);
    for (fixtures, 0..) |*fixture, index| {
        fixture.source = try Geometry.fromMinimum(world_size, .{ 16380, 20, 20 }, .{ 5, 5 });
        fixture.destination = try Geometry.fromMinimum(world_size, .{ @intCast(10 + index), @intCast(20 + index % 9 * 2), @intCast(20 + index % 6) }, .{ 5, 5 });
        const pair = try supply_geometry.bestWarehousePair(world_size, fixture.source, fixture.destination);
        fixture.schedule = .{ .pickup = pair.pickup, .dropoff = pair.dropoff, .dispatch_ms = 0, .arrival_ms = pair.haul.milliseconds, .food_cost = pair.haul.food };
    }
    const begin = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
    for (0..100) |_| for (fixtures) |fixture| {
        try validateWarehouseHaulSchedule(world_size, fixture.source, fixture.destination, 1000, fixture.schedule);
    };
    const elapsed = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds - begin;
    std.debug.print("\nwarehouse haul 100000 maximum-halo route validations CPU={d:.3}ms\n", .{@as(f64, @floatFromInt(elapsed)) / std.time.ns_per_ms});
}

test {
    _ = @import("warehouse_recognition.zig");
    _ = @import("warehouse_claims.zig");
    _ = @import("log_pile_tests.zig");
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
    state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 1, source.identity, site, .crushed_stone, .{ .target_cell = .{ 20, 10, 20 }, .cell_index = 0, .pickup = .{ 12, 10, 20 }, .dispatch_ms = 0, .arrival_ms = travel.milliseconds, .finish_ms = travel.milliseconds + 3000, .food_cost = construction_jobs.foodCost(travel.food) }));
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
    try std.testing.expectError(error.CapacityExceeded, state.prepareQuarryDelivery(a, 3, quarry, source.identity, .crushed_stone, .{ .source_cell = .{ 5, 10, 20 }, .source_material = .stone, .endpoint = .{ 9, 10, 20 }, .actual_start_ms = 0, .assigned_start_ms = 0, .extraction_due_ms = quarry_jobs.extractionMilliseconds(.stone).?, .arrival_due_ms = quarry_jobs.extractionMilliseconds(.stone).? + 2000, .haul_ms = 2000, .food_cost = 38 }));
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
