//! Compact canonical warehouse and accepted-cargo records. This codec is shared
//! by capture and recovery; it never stores derived claims or rendered cubes.
const std = @import("std");
const format = @import("format.zig");
const food = @import("../food.zig");
const food_wire = @import("food.zig");
const gatherer_records = @import("gatherers.zig");
const model = @import("../warehouse_state.zig");
const deliveries = @import("../warehouse_deliveries.zig");
const quarry_jobs = @import("../quarry_jobs.zig");
const construction_jobs = @import("../construction_jobs.zig");
const warehouse_haul_jobs = @import("../warehouse_haul_jobs.zig");
const workbench_jobs = @import("../workbench_jobs.zig");
const log_pile_haul = @import("../log_pile_haul.zig");
const supply_geometry = @import("../supply_geometry.zig");
const balance = @import("../warehouse_balance.zig");
const balance_state = @import("../warehouse_balance_state.zig");
pub const Limits = struct {
    max_warehouses: usize = 4096,
    max_deliveries: usize = deliveries.default_active_limit,
    // Full tasks and all modeled pair directions need 18,333,237 bytes. The
    // compact dense fallback preserves the unchanged 64 MiB save working cap.
    max_bytes: usize = 18 * 1024 * 1024,
};
const legacy_header_size = 48;
const header_size = 53;
const legacy_record_size = 51;
const role_record_size = 52;
const record_size = 60;
const payload_size = 74;
const construction_size = 60;
const warehouse_haul_size = 48;
const food_haul_size = warehouse_haul_size + 11;
const food_haul_magic = "ZGWARE11";
const direct_workbench_haul_magic = "ZGWARE12";
const workbench_construction_magic = "ZGWARE13";
const log_pile_haul_magic = "ZGWARE14";
const warehouse_food_haul: u8 = 6;
const gatherer_food_haul: u8 = 7;
const direct_workbench_haul: u8 = 8;
const workbench_construction: u8 = 9;
const pile_to_warehouse: u8 = 10;
const pile_to_workbench: u8 = 11;
const delivery_size = 48 + payload_size;

/// Whether this image's schema supports food freight records and reservations.
pub fn hasFoodFreight(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, food_haul_magic) or hasDirectWorkbenchFreight(bytes);
}

pub fn hasDirectWorkbenchFreight(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, direct_workbench_haul_magic) or hasWorkbenchConstruction(bytes);
}

pub fn hasWorkbenchConstruction(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, workbench_construction_magic) or std.mem.startsWith(u8, bytes, log_pile_haul_magic);
}

pub fn encodedSize(warehouse_count: usize, delivery_count: usize) !usize {
    return encodedSizeWithBalance(warehouse_count, delivery_count, 0);
}

fn maximumPairs(warehouses: usize) !usize {
    return (try std.math.mul(usize, warehouses, warehouses -| 1)) / 2;
}

const PairEncoding = struct { dense: bool, bytes: usize };
fn pairEncoding(warehouses: usize, pairs: usize) !PairEncoding {
    const maximum = try maximumPairs(warehouses);
    if (pairs > maximum or warehouses > 4096) return error.Capacity;
    const sparse = try std.math.mul(usize, pairs, 4);
    const dense = (try std.math.add(usize, maximum, 3)) / 4;
    return .{ .dense = dense < sparse, .bytes = @min(sparse, dense) };
}

pub fn encodedSizeWithBalance(warehouses: usize, tasks: usize, pairs: usize) !usize {
    return std.math.add(usize, header_size - legacy_header_size + (try pairEncoding(warehouses, pairs)).bytes, try encodedSizeFor(warehouses, tasks, record_size));
}

pub fn encodedSizeWithBalanceAndFood(warehouses: usize, tasks: usize, pairs: usize, food_count: usize) !usize {
    if (food_count > warehouses) return error.Capacity;
    return std.math.add(usize, try encodedSizeWithBalance(warehouses, tasks, pairs), try std.math.mul(usize, food_count, food_wire.storage_size));
}

pub fn activeBalancePairCount(state: *const model.State) usize {
    var count: usize = 0;
    var pairs = state.balance_state.iterator();
    while (pairs.next()) |entry| if (state.activeBalanceDirection(entry.pair) != null) {
        count += 1;
    };
    return count;
}

fn encodedSizeFor(warehouse_count: usize, delivery_count: usize, warehouse_size: usize) !usize {
    return std.math.add(usize, legacy_header_size, try std.math.add(usize, try std.math.mul(usize, warehouse_size, warehouse_count), try std.math.mul(usize, delivery_size, delivery_count)));
}

fn putIdentity(bytes: []u8, pos: *usize, identity: model.Identity) void {
    format.put(u64, bytes, pos, identity.id);
    format.put(u64, bytes, pos, identity.lifetime);
}
fn readIdentity(reader: *format.Reader, session: u64) !model.Identity {
    const identity: model.Identity = .{ .world_session = session, .kind = .warehouse, .id = try reader.int(u64), .lifetime = try reader.int(u64) };
    if (identity.id == 0 or identity.lifetime == 0) return error.InvalidWarehouse;
    return identity;
}
fn sortedKeys(a: std.mem.Allocator, map: anytype) ![]u64 {
    const result = try a.alloc(u64, map.count());
    var keys = map.keyIterator();
    var i: usize = 0;
    while (keys.next()) |key| : (i += 1) result[i] = key.*;
    std.mem.sort(u64, result, {}, std.sort.asc(u64));
    return result;
}

fn warehouseOrdinal(ids: []const u64, id: u64) !usize {
    var ordinal: usize = 0;
    var high = ids.len;
    while (ordinal < high) {
        const middle = ordinal + (high - ordinal) / 2;
        if (ids[middle] < id) ordinal = middle + 1 else high = middle;
    }
    if (ordinal == ids.len or ids[ordinal] != id) return error.InvalidBalancePair;
    return ordinal;
}

fn pairIndex(warehouses: usize, first: usize, second: usize) usize {
    return first * (2 * warehouses - first - 1) / 2 + second - first - 1;
}

fn encodePairs(a: std.mem.Allocator, bytes: []u8, state: *const model.State, ids: []const u64, encoding: PairEncoding, captured_tick: food.Tick) !void {
    const sparse = try a.alloc(u32, if (encoding.dense) 0 else bytes.len / 4);
    defer a.free(sparse);
    if (encoding.dense) @memset(bytes, 0);
    var pairs = state.balance_state.iterator();
    var count: usize = 0;
    while (pairs.next()) |entry| {
        const direction = state.activeBalanceDirectionAt(entry.pair, captured_tick) orelse continue;
        const first = try warehouseOrdinal(ids, entry.pair.first.id);
        const second = try warehouseOrdinal(ids, entry.pair.second.id);
        if (first >= second) return error.InvalidBalancePair;
        if (encoding.dense) {
            const index = pairIndex(ids.len, first, second);
            bytes[index / 4] |= @as(u8, @backingInt(direction)) << @as(u3, @intCast(index % 4 * 2));
        } else {
            sparse[count] = @as(u32, @intCast(first)) << 13 | @as(u32, @intCast(second)) << 1 | (@backingInt(direction) - 1);
        }
        count += 1;
    }
    if (!encoding.dense) {
        std.mem.sort(u32, sparse, {}, std.sort.asc(u32));
        var pos: usize = 0;
        for (sparse) |pair| format.put(u32, bytes, &pos, pair);
    }
}

pub fn encodeState(a: std.mem.Allocator, state: *const model.State, limits: Limits) ![]u8 {
    return encodeStateAt(a, state, limits, .zero);
}

pub fn encodeStateAt(a: std.mem.Allocator, state: *const model.State, limits: Limits, captured_tick: food.Tick) ![]u8 {
    if (state.records.count() > limits.max_warehouses or state.delivery_state.records.count() > limits.max_deliveries) return error.Capacity;
    if (try encodedSizeWithBalanceAndFood(state.records.count(), state.delivery_state.records.count(), 0, state.food_count) > limits.max_bytes) return error.Capacity;
    // Pair iteration assumes valid endpoint bits and identity slots. Validate
    // those invariants before even counting the effective active directions.
    try state.validate(a);
    var pair_count: usize = 0;
    var food_pair = false;
    var pairs = state.balance_state.iterator();
    while (pairs.next()) |entry| {
        if (state.activeBalanceDirectionAt(entry.pair, captured_tick) == null) continue;
        pair_count += 1;
        if (state.get(entry.pair.first).?.material == .food_crate) food_pair = true;
    }
    const encoding = try pairEncoding(state.records.count(), pair_count);
    const size = try encodedSizeWithBalanceAndFood(state.records.count(), state.delivery_state.records.count(), pair_count, state.food_count);
    if (size > limits.max_bytes) return error.Capacity;
    const warehouses = try sortedKeys(a, state.records);
    defer a.free(warehouses);
    const tasks = try sortedKeys(a, state.delivery_state.records);
    defer a.free(tasks);
    const bytes = try a.alloc(u8, size);
    errdefer a.free(bytes);
    var has_food_freight = food_pair;
    var has_direct_workbench_freight = false;
    var has_workbench_construction = false;
    var has_log_pile_hauls = false;
    var pos: usize = 8;
    format.put(u64, bytes, &pos, state.next_id);
    format.put(u64, bytes, &pos, state.revision);
    format.put(u64, bytes, &pos, state.delivery_state.next_id);
    format.put(u64, bytes, &pos, state.delivery_state.retired_count);
    format.put(u32, bytes, &pos, @intCast(warehouses.len));
    format.put(u32, bytes, &pos, @intCast(tasks.len));
    format.put(u8, bytes, &pos, @intFromBool(encoding.dense));
    format.put(u32, bytes, &pos, @intCast(pair_count));
    for (warehouses) |id| {
        const record = state.records.get(id).?;
        putIdentity(bytes, &pos, record.identity);
        for (record.geometry.origin) |coordinate| format.put(u32, bytes, &pos, coordinate);
        inline for (.{ "xmin", "xmax", "ymin", "ymax" }) |field| format.put(i8, bytes, &pos, @field(record.geometry.bounds, field));
        format.put(u8, bytes, &pos, @backingInt(record.material));
        format.put(u16, bytes, &pos, record.stock);
        format.put(u16, bytes, &pos, record.incoming);
        format.put(u8, bytes, &pos, record.active);
        format.put(u8, bytes, &pos, @intFromBool(record.enabled));
        format.put(u32, bytes, &pos, record.obligations);
        format.put(u64, bytes, &pos, record.revision);
        format.put(u8, bytes, &pos, @backingInt(record.role));
        format.put(u64, bytes, &pos, record.next_warehouse_dispatch_ms);
        if (record.material == .food_crate) {
            const stored = try food_wire.encodeStorage(.{ .stock = record.food_stock, .incoming = record.food_incoming }, captured_tick, record.foodCapacity(), .zero);
            @memcpy(bytes[pos..][0..food_wire.storage_size], &stored);
            pos += food_wire.storage_size;
        }
    }
    for (tasks) |id| {
        const task = state.delivery_state.records.get(id).?;
        has_food_freight = has_food_freight or task.work == .food_haul;
        has_direct_workbench_freight = has_direct_workbench_freight or task.work == .direct_workbench_haul;
        const direct_construction = task.work == .construction and task.intent.source.kind == .workbench;
        has_workbench_construction = has_workbench_construction or direct_construction;
        has_log_pile_hauls = has_log_pile_hauls or task.work == .log_pile_haul;
        format.put(u64, bytes, &pos, task.id);
        format.put(u8, bytes, &pos, switch (task.work) {
            .transfer => 0,
            .quarry => 1,
            .construction => if (direct_construction) workbench_construction else 2,
            .warehouse_haul => 3,
            .workbench_haul => if (task.intent.source.kind == .warehouse) 4 else 5,
            .food_haul => if (task.intent.source.kind == .warehouse) warehouse_food_haul else gatherer_food_haul,
            .direct_workbench_haul => direct_workbench_haul,
            .log_pile_haul => if (task.intent.destination.kind == .warehouse) pile_to_warehouse else pile_to_workbench,
        });
        putIdentity(bytes, &pos, task.intent.source);
        putIdentity(bytes, &pos, task.intent.destination);
        format.put(u8, bytes, &pos, @backingInt(task.intent.material));
        format.put(u16, bytes, &pos, task.intent.quantity);
        format.put(u16, bytes, &pos, task.cargo);
        format.put(u16, bytes, &pos, task.remaining_promise);
        if (task.quarrySchedule()) |job| {
            format.put(u8, bytes, &pos, @backingInt(job.source_material));
            for (job.source_cell) |coordinate| format.put(u32, bytes, &pos, coordinate);
            for (job.endpoint) |coordinate| format.put(u32, bytes, &pos, coordinate);
            inline for (.{ "actual_start_ms", "assigned_start_ms", "extraction_due_ms", "arrival_due_ms", "haul_ms", "food_cost" }) |field| format.put(u64, bytes, &pos, @field(job, field));
            format.put(u8, bytes, &pos, @backingInt(job.phase));
        } else if (task.constructionSchedule()) |job| {
            for (job.target_cell) |coordinate| format.put(u32, bytes, &pos, coordinate);
            format.put(u32, bytes, &pos, job.cell_index);
            for (job.pickup) |coordinate| format.put(u32, bytes, &pos, coordinate);
            inline for (.{ "dispatch_ms", "arrival_ms", "finish_ms", "food_cost" }) |field| format.put(u64, bytes, &pos, @field(job, field));
            @memset(bytes[pos..][0 .. payload_size - construction_size], 0);
            pos += payload_size - construction_size;
        } else if (task.timedHaulSchedule()) |job| {
            if (task.work == .food_haul) try validateFoodDispatchTick(job, captured_tick);
            for (job.pickup) |coordinate| format.put(u32, bytes, &pos, coordinate);
            for (job.dropoff) |coordinate| format.put(u32, bytes, &pos, coordinate);
            inline for (.{ "dispatch_ms", "arrival_ms", "food_cost" }) |field| format.put(u64, bytes, &pos, @field(job, field));
            const size_used: usize = if (task.work == .food_haul) size: {
                const haul = task.work.food_haul;
                format.put(u16, bytes, &pos, @intCast(haul.intended.units.count()));
                format.put(u32, bytes, &pos, haul.payment.external.count());
                format.put(u32, bytes, &pos, haul.payment.receiver.count());
                format.put(u8, bytes, &pos, @backingInt(haul.threshold));
                break :size food_haul_size;
            } else warehouse_haul_size;
            @memset(bytes[pos..][0 .. payload_size - size_used], 0);
            pos += payload_size - size_used;
        } else {
            @memset(bytes[pos..][0..payload_size], 0);
            pos += payload_size;
        }
    }
    const magic = if (has_log_pile_hauls) log_pile_haul_magic else if (has_workbench_construction) workbench_construction_magic else if (has_direct_workbench_freight) direct_workbench_haul_magic else if (has_food_freight) food_haul_magic else "ZGWARE10";
    @memcpy(bytes[0..8], magic);
    try encodePairs(a, bytes[pos..], state, warehouses, encoding, captured_tick);
    pos += encoding.bytes;
    std.debug.assert(pos == bytes.len);
    return bytes;
}

fn readMaterial(reader: *format.Reader) !model.BlockType {
    const raw = try reader.int(u8);
    const material = std.enums.fromInt(model.BlockType, raw) orelse return error.InvalidWarehouse;
    if (!material.canStoreInWarehouse()) return error.InvalidWarehouse;
    return material;
}
fn readBool(reader: *format.Reader) !bool {
    return switch (try reader.int(u8)) {
        0 => false,
        1 => true,
        else => error.InvalidWarehouse,
    };
}

const Header = struct {
    has_roles: bool,
    has_warehouse_hauls: bool,
    has_workbench_hauls: bool = false,
    local_tariffs: bool = false,
    has_food_hauls: bool = false,
    has_direct_workbench_hauls: bool = false,
    has_workbench_construction: bool = false,
    has_log_pile_hauls: bool = false,
    food_count: usize = 0,
    next_id: u64,
    revision: u64,
    delivery_next_id: u64,
    retired_count: u64,
    warehouse_count: u32,
    delivery_count: u32,
    pair_count: u32 = 0,
    dense_pairs: bool = false,
    pair_bytes: usize = 0,

    fn read(reader: *format.Reader, limits: Limits) !Header {
        if (reader.bytes.len > limits.max_bytes) return error.Capacity;
        const magic = try reader.take(8);
        const food_hauls = hasFoodFreight(magic);
        const local_tariffs = food_hauls or std.mem.eql(u8, magic, "ZGWARE10");
        const has_food = local_tariffs or std.mem.eql(u8, magic, "ZGWARE09");
        const has_workbench_hauls = has_food or std.mem.eql(u8, magic, "ZGWARE08");
        const has_pairs = has_workbench_hauls or std.mem.eql(u8, magic, "ZGWARE07");
        const warehouse_size: usize = if (has_pairs or std.mem.eql(u8, magic, "ZGWARE06")) record_size else if (std.mem.eql(u8, magic, "ZGWARE05")) role_record_size else if (std.mem.eql(u8, magic, "ZGWARE04")) legacy_record_size else return error.InvalidWarehouse;
        var self: Header = .{
            .has_roles = warehouse_size >= role_record_size,
            .has_warehouse_hauls = warehouse_size == record_size,
            .has_workbench_hauls = has_workbench_hauls,
            .local_tariffs = local_tariffs,
            .has_food_hauls = food_hauls,
            .has_direct_workbench_hauls = hasDirectWorkbenchFreight(magic),
            .has_workbench_construction = hasWorkbenchConstruction(magic),
            .has_log_pile_hauls = std.mem.eql(u8, magic, log_pile_haul_magic),
            .next_id = try reader.int(u64),
            .revision = try reader.int(u64),
            .delivery_next_id = try reader.int(u64),
            .retired_count = try reader.int(u64),
            .warehouse_count = try reader.int(u32),
            .delivery_count = try reader.int(u32),
        };
        if (has_pairs) {
            self.dense_pairs = try readBool(reader);
            self.pair_count = try reader.int(u32);
            const encoding = pairEncoding(self.warehouse_count, self.pair_count) catch return error.InvalidBalancePair;
            if (encoding.dense != self.dense_pairs) return error.InvalidBalancePair;
            self.pair_bytes = encoding.bytes;
        }
        if (self.warehouse_count > limits.max_warehouses or self.delivery_count > limits.max_deliveries) return error.InvalidWarehouse;
        const ordinary_size = try std.math.add(usize, (if (has_pairs) header_size - legacy_header_size else @as(usize, 0)) + self.pair_bytes, try encodedSizeFor(self.warehouse_count, self.delivery_count, warehouse_size));
        if (has_food) {
            if (reader.bytes.len < ordinary_size) return error.InvalidWarehouse;
            const food_bytes = reader.bytes.len - ordinary_size;
            if ((!local_tariffs and food_bytes == 0) or food_bytes % food_wire.storage_size != 0) return error.InvalidWarehouse;
            self.food_count = food_bytes / food_wire.storage_size;
            if (self.food_count > self.warehouse_count) return error.InvalidWarehouse;
        } else if (reader.bytes.len != ordinary_size) return error.InvalidWarehouse;
        return self;
    }

    fn checkDeliveryOffset(self: Header, reader: *const format.Reader) !void {
        if (reader.bytes.len - reader.pos != self.pair_bytes + @as(usize, self.delivery_count) * delivery_size) return error.InvalidWarehouse;
    }
};

const IndexedPair = struct { first: usize, second: usize, direction: balance_state.Direction };
const PairReader = struct {
    bytes: []const u8,
    header: Header,
    pos: usize = 0,
    found: usize = 0,
    first: usize = 0,
    second: usize = 1,
    previous: ?u32 = null,

    fn init(reader: *format.Reader, header: Header) !PairReader {
        const bytes = try reader.take(header.pair_bytes);
        if (header.dense_pairs) {
            const maximum = try maximumPairs(header.warehouse_count);
            if (maximum % 4 != 0 and bytes.len != 0 and bytes[bytes.len - 1] >> @as(u3, @intCast(maximum % 4 * 2)) != 0) return error.InvalidBalancePair;
        }
        return .{ .bytes = bytes, .header = header };
    }

    fn next(self: *PairReader) !?IndexedPair {
        if (!self.header.dense_pairs) {
            if (self.pos == self.bytes.len) return null;
            const raw = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
            self.pos += 4;
            if (raw >> 25 != 0 or (self.previous != null and raw >> 1 <= self.previous.?)) return error.InvalidBalancePair;
            self.previous = raw >> 1;
            const result: IndexedPair = .{ .first = raw >> 13, .second = raw >> 1 & 4095, .direction = if (raw & 1 == 0) .first_to_second else .second_to_first };
            if (result.first >= result.second or result.second >= self.header.warehouse_count) return error.InvalidBalancePair;
            return result;
        }
        const maximum = try maximumPairs(self.header.warehouse_count);
        while (self.pos < maximum) {
            const first = self.first;
            const second = self.second;
            const raw = self.bytes[self.pos / 4] >> @as(u3, @intCast(self.pos % 4 * 2)) & 3;
            self.pos += 1;
            self.second += 1;
            if (self.second == self.header.warehouse_count) {
                self.first += 1;
                self.second = self.first + 1;
            }
            if (raw == 3) return error.InvalidBalancePair;
            if (raw == 0) continue;
            self.found += 1;
            if (self.found > self.header.pair_count) return error.InvalidBalancePair;
            return .{ .first = first, .second = second, .direction = if (raw == 1) .first_to_second else .second_to_first };
        }
        if (self.found != self.header.pair_count) return error.InvalidBalancePair;
        return null;
    }
};

fn readWarehouse(reader: *format.Reader, session: u64, header: Header, captured_tick: food.Tick) !model.Record {
    var record: model.Record = .{ .identity = try readIdentity(reader, session), .geometry = undefined, .material = undefined, .active = undefined };
    for (&record.geometry.origin) |*coordinate| coordinate.* = try reader.int(u32);
    inline for (.{ "xmin", "xmax", "ymin", "ymax" }) |field| @field(record.geometry.bounds, field) = try reader.int(i8);
    record.material = try readMaterial(reader);
    record.stock = try reader.int(u16);
    record.incoming = try reader.int(u16);
    record.active = try reader.int(u8);
    record.enabled = try readBool(reader);
    record.obligations = try reader.int(u32);
    record.revision = try reader.int(u64);
    if (header.has_roles) {
        record.role = @fromBackingInt(@intCast(try reader.int(u8)));
        if (!record.role.isValid()) return error.InvalidRole;
    }
    if (header.has_warehouse_hauls) record.next_warehouse_dispatch_ms = try reader.int(u64);
    if (record.material == .food_crate) {
        if (header.food_count == 0) return error.InvalidWarehouse;
        try record.geometry.bounds.validate();
        const stored = try food_wire.readStorage(reader, captured_tick, record.foodCapacity(), .zero);
        if (!header.has_food_hauls and stored.incoming != .zero) return error.InvalidObligations;
        record.food_stock = stored.stock;
        record.food_incoming = stored.incoming;
    }
    return record;
}

/// Old accepted jobs stored a travel annotation under unlimited food. Check it
/// against the original tariff before converting that annotation. Acceptance,
/// cargo ownership, and deadlines are unchanged and do not replay on reload.
fn migrateTravelFood(world_size: model.Cell, pickup: model.Cell, dropoff: model.Cell, old_food: u64) !u64 {
    const travel = supply_geometry.haul(world_size, pickup, dropoff) catch return error.InvalidJobSchedule;
    const dz = @as(i64, dropoff[2]) - pickup[2];
    const vertical = @abs(dz);
    const horizontal = travel.milliseconds / 500 - 2 * vertical;
    const legacy_food = 10 * (horizontal + vertical * @as(u64, if (dz > 0) 5 else 2));
    if (old_food != legacy_food) return error.InvalidJobSchedule;
    return travel.food;
}

fn readDelivery(reader: *format.Reader, session: u64, header: Header, world_size: model.Cell) !deliveries.Delivery {
    const id = try reader.int(u64);
    const kind = try reader.int(u8);
    const max_kind: u8 = if (header.has_log_pile_hauls) pile_to_workbench else if (header.has_workbench_construction) workbench_construction else if (header.has_direct_workbench_hauls) direct_workbench_haul else if (header.has_food_hauls) gatherer_food_haul else if (header.has_workbench_hauls) 5 else if (header.has_warehouse_hauls) 3 else 2;
    if (kind > max_kind) return error.InvalidWarehouse;
    var source = try readIdentity(reader, session);
    switch (kind) {
        1 => source.kind = .quarry,
        5, direct_workbench_haul, workbench_construction => source.kind = .workbench,
        gatherer_food_haul => source.kind = .gatherer,
        pile_to_warehouse, pile_to_workbench => source.kind = .log_pile,
        else => {},
    }
    var destination = try readIdentity(reader, session);
    switch (kind) {
        2, workbench_construction => destination.kind = .construction,
        4, direct_workbench_haul, pile_to_workbench => destination.kind = .workbench,
        else => {},
    }
    if ((source.kind == .warehouse and source.id >= header.next_id) or
        (destination.kind == .warehouse and destination.id >= header.next_id) or source.eql(destination)) return error.InvalidWarehouse;
    const material = try readMaterial(reader);
    const is_food = kind == warehouse_food_haul or kind == gatherer_food_haul;
    if (is_food and material != .food_crate or !is_food and !material.canStoreAsWarehouseBlock()) return error.InvalidDeliveryState;
    const quantity = try reader.int(u16);
    var task: deliveries.Delivery = .{ .id = id, .intent = .{ .source = source, .destination = destination, .material = material, .quantity = quantity }, .cargo = try reader.int(u16), .remaining_promise = try reader.int(u16) };
    if (kind == 1) {
        const raw = try reader.int(u8);
        if (!format.validBlockMaterial(raw)) return error.InvalidWarehouse;
        var job: quarry_jobs.Schedule = undefined;
        job.source_material = @fromBackingInt(@intCast(raw));
        for (&job.source_cell) |*coordinate| coordinate.* = try reader.int(u32);
        for (&job.endpoint) |*coordinate| coordinate.* = try reader.int(u32);
        inline for (.{ "actual_start_ms", "assigned_start_ms", "extraction_due_ms", "arrival_due_ms", "haul_ms", "food_cost" }) |field| @field(job, field) = try reader.int(u64);
        job.phase = switch (try reader.int(u8)) {
            0 => .extracting,
            1 => .hauling,
            else => return error.InvalidWarehouse,
        };
        if (!header.local_tariffs) job.food_cost = quarry_jobs.foodCost(try migrateTravelFood(world_size, job.source_cell, job.endpoint, job.food_cost));
        task.work = .{ .quarry = job };
    } else if (kind == 2 or kind == workbench_construction) {
        var job: construction_jobs.Schedule = undefined;
        for (&job.target_cell) |*coordinate| coordinate.* = try reader.int(u32);
        job.cell_index = try reader.int(u32);
        for (&job.pickup) |*coordinate| coordinate.* = try reader.int(u32);
        inline for (.{ "dispatch_ms", "arrival_ms", "finish_ms", "food_cost" }) |field| @field(job, field) = try reader.int(u64);
        if (!std.mem.allEqual(u8, try reader.take(payload_size - construction_size), 0)) return error.InvalidWarehouse;
        if (!header.local_tariffs) job.food_cost = construction_jobs.foodCost(try migrateTravelFood(world_size, job.pickup, job.target_cell, job.food_cost));
        task.work = .{ .construction = job };
    } else if (kind >= 3) {
        var job: warehouse_haul_jobs.Schedule = undefined;
        for (&job.pickup) |*coordinate| coordinate.* = try reader.int(u32);
        for (&job.dropoff) |*coordinate| coordinate.* = try reader.int(u32);
        inline for (.{ "dispatch_ms", "arrival_ms", "food_cost" }) |field| @field(job, field) = try reader.int(u64);
        if (!header.local_tariffs) job.food_cost = try migrateTravelFood(world_size, job.pickup, job.dropoff, job.food_cost);
        if (is_food) {
            const intended = try food.Crate.init(.init(try reader.int(u16)));
            const cost = std.math.cast(u32, job.food_cost) orelse return error.InvalidJobSchedule;
            const external: food.Units = .init(try reader.int(u32));
            const receiver: food.Units = .init(try reader.int(u32));
            const threshold: food.Threshold = switch (try reader.int(u8)) {
                0 => .majority,
                1 => .one_third,
                else => return error.InvalidDeliveryState,
            };
            task.work = .{ .food_haul = .{ .schedule = job, .intended = intended, .payment = .{ .cost = .init(cost), .external = external, .receiver = receiver }, .threshold = threshold } };
        } else task.work = switch (kind) {
            3 => .{ .warehouse_haul = job },
            direct_workbench_haul => .{ .direct_workbench_haul = job },
            pile_to_warehouse, pile_to_workbench => .{ .log_pile_haul = job },
            else => .{ .workbench_haul = job },
        };
        const used: usize = if (is_food) food_haul_size else warehouse_haul_size;
        if (!std.mem.allEqual(u8, try reader.take(payload_size - used), 0)) return error.InvalidWarehouse;
    } else if (!std.mem.allEqual(u8, try reader.take(payload_size), 0)) return error.InvalidWarehouse;
    return task;
}

fn validateFoodDispatchTick(schedule: warehouse_haul_jobs.Schedule, captured_tick: food.Tick) !void {
    const dispatch_tick: food.Tick = .at(.{ .milliseconds = schedule.dispatch_ms });
    if (dispatch_tick.elapsedSince(captured_tick) != 0) return error.InvalidJobSchedule;
}

/// World sessions are deliberately renewed after restart. Persistent task and
/// registration identities keep their stable id/lifetime within the new session.
pub fn decodeState(a: std.mem.Allocator, bytes: []const u8, world_size: [3]u32, session: u64, limits: Limits) !model.State {
    return decodeStateAt(a, bytes, world_size, session, limits, .zero);
}

pub fn decodeStateAt(a: std.mem.Allocator, bytes: []const u8, world_size: [3]u32, session: u64, limits: Limits, captured_tick: food.Tick) !model.State {
    var state = model.State.init(session, world_size);
    state.record_limit = limits.max_warehouses;
    state.delivery_state.record_limit = limits.max_deliveries;
    errdefer state.deinit(a);
    if (bytes.len == 0) return state;
    var reader: format.Reader = .{ .bytes = bytes };
    const header = try Header.read(&reader, limits);
    // Nonempty pairs need all witnesses checked before any durable pair rows
    // are allocated. Legacy and idle images use the ordinary model validation
    // below, without decoding and validating their complete cargo image twice.
    if (header.pair_count != 0) try validateAt(a, bytes, world_size, limits, captured_tick);
    state.next_id = header.next_id;
    state.revision = header.revision;
    state.delivery_state.next_id = header.delivery_next_id;
    state.delivery_state.retired_count = header.retired_count;
    state.food_count = header.food_count;
    const ids = try a.alloc(u64, if (header.pair_count != 0) header.warehouse_count else 0);
    defer a.free(ids);
    try state.records.ensureTotalCapacity(a, header.warehouse_count);
    var previous: u64 = 0;
    for (0..header.warehouse_count) |index| {
        const record = try readWarehouse(&reader, session, header, captured_tick);
        if (record.identity.id <= previous) return error.InvalidWarehouse;
        previous = record.identity.id;
        if (ids.len != 0) ids[index] = record.identity.id;
        state.records.putAssumeCapacityNoClobber(record.identity.id, record);
    }
    try header.checkDeliveryOffset(&reader);
    try state.delivery_state.records.ensureTotalCapacity(a, header.delivery_count);
    previous = 0;
    for (0..header.delivery_count) |_| {
        const task = try readDelivery(&reader, session, header, world_size);
        if (task.work == .food_haul) try validateFoodDispatchTick(task.work.food_haul.schedule, captured_tick);
        if (task.id <= previous) return error.InvalidWarehouse;
        previous = task.id;
        state.delivery_state.records.putAssumeCapacityNoClobber(task.id, task);
    }
    // Validate the ledger before installing pairs. Pair installation performs
    // its own eligibility/witness checks; a later full State.validate would
    // repeat those checks for every pair without checking different facts.
    try state.rebuildConstructionWork(a);
    try state.validate(a);
    try state.rebuildClaims(a);
    try state.rebuildHaulWork(a);
    var pairs = try PairReader.init(&reader, header);
    while (try pairs.next()) |pair| {
        const first = state.records.get(ids[pair.first]).?;
        const second = state.records.get(ids[pair.second]).?;
        const endpoints: balance_state.Pair = .{ .first = first.identity, .second = second.identity };
        if (first.material == .food_crate) {
            const source, const destination = if (pair.direction == .first_to_second) .{ first, second } else .{ second, first };
            if (!state.activeFoodDirectionAt(source, destination, captured_tick)) continue;
        }
        try state.restoreBalancePair(a, endpoints, pair.direction);
    }
    try reader.done();
    try state.balance_state.validate();
    try state.quarry_work.rebuild(a, state.delivery_state.records);
    return state;
}

const ValidationWarehouse = struct {
    record: model.Record,
    incoming: u32 = 0,
    food_incoming: u32 = 0,
    obligations: u32 = 0,
    refund_slots: u32 = 0,
    arrivals: [warehouse_haul_jobs.FoodArrivals.tick_slots]u32 = @splat(0),

    fn batches(self: *const ValidationWarehouse) ?warehouse_haul_jobs.FoodArrivals.BatchIterator {
        if (self.food_incoming == 0) return null;
        return .{ .units = &self.arrivals, .tick = @backingInt(self.record.food_stock.settled_tick) };
    }
};

fn validateBalancePair(records: []const ValidationWarehouse, topology: *const balance.Index, world_size: model.Cell, pair: IndexedPair, header: Header) !void {
    const first = records[pair.first].record;
    const second = records[pair.second].record;
    const first_node = balance.Node.fromRecord(first);
    const second_node = balance.Node.fromRecord(second);
    if (!balance.eligibleNormalPair(world_size[0], first_node, second_node)) return error.InvalidBalancePair;
    const from = &records[if (pair.direction == .first_to_second) pair.first else pair.second];
    const to = &records[if (pair.direction == .first_to_second) pair.second else pair.first];
    if (from.record.material == .food_crate) {
        // A clock-only WAL transaction can retain the stock image through
        // several ticks. Its direction must be valid at the saved anchors;
        // hydration applies subsequent spoilage before restoring a direction.
        const tick: food.Tick = @fromBackingInt(@max(@backingInt(from.record.food_stock.settled_tick), @backingInt(to.record.food_stock.settled_tick)));
        if (!header.has_food_hauls or !model.activeFoodDirectionWithArrivals(from.record, to.record, from.batches(), to.batches(), tick)) return error.InvalidBalancePair;
    } else if (balance.check(balance.Fill.fromRecord(from.record), balance.Fill.fromRecord(to.record), .active).retained != .active) return error.InvalidBalancePair;
    if (!topology.normalNeighbors(first_node, second_node)) return error.InvalidBalancePair;
}
const ValidationClaim = struct { chunk: model.claims_module.ChunkCoords, warehouse: u32 };
const ValidationTarget = struct {
    site: u64,
    lifetime: u64,
    cell_index: u32,

    fn less(_: void, lhs: ValidationTarget, rhs: ValidationTarget) bool {
        if (lhs.site != rhs.site) return lhs.site < rhs.site;
        if (lhs.lifetime != rhs.lifetime) return lhs.lifetime < rhs.lifetime;
        return lhs.cell_index < rhs.cell_index;
    }
};

fn findWarehouse(records: []ValidationWarehouse, identity: model.Identity) ?*ValidationWarehouse {
    var low: usize = 0;
    var high = records.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (records[middle].record.identity.id < identity.id) low = middle + 1 else high = middle;
    }
    if (low == records.len or !records[low].record.identity.eql(identity)) return null;
    return &records[low];
}

fn claimLess(_: void, lhs: ValidationClaim, rhs: ValidationClaim) bool {
    for (lhs.chunk, rhs.chunk) |left, right| {
        if (left != right) return left < right;
    }
    return lhs.warehouse < rhs.warehouse;
}

/// Check the same warehouse-envelope compatibility as rebuildClaims without
/// retaining layouts, per-chunk hash tables or growing reference arrays.
fn validateClaims(a: std.mem.Allocator, records: []const ValidationWarehouse, world_size: model.Cell) !void {
    const claims = try a.alloc(ValidationClaim, try std.math.mul(usize, records.len, model.claims_module.max_chunks_per_warehouse));
    defer a.free(claims);
    var count: usize = 0;
    for (records, 0..) |entry, index| {
        const touched = try model.claims_module.chunks(world_size, entry.record.geometry);
        for (touched.coords[0..touched.count]) |chunk| {
            claims[count] = .{ .chunk = chunk, .warehouse = @intCast(index) };
            count += 1;
        }
    }
    std.mem.sort(ValidationClaim, claims[0..count], {}, claimLess);
    var first: usize = 0;
    for (claims[0..count], 0..) |claim, index| {
        if (!std.meta.eql(claim.chunk, claims[first].chunk)) first = index;
        for (claims[first..index]) |other| {
            if (!model.claims_module.compatible(world_size, records[claim.warehouse].record.geometry, records[other.warehouse].record.geometry)) return error.ConflictingClaim;
        }
    }
}

/// Validate a borrowed canonical image for Store creation, capture and WAL
/// recovery. Only service restore needs a second live ledger and deadline heap.
/// Sorted IDs allow streaming cargo with bounded warehouse aggregate scratch.
/// A compact construction target array checks uniqueness without live indexes.
pub fn validate(a: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits) !void {
    return validateAt(a, bytes, world_size, limits, .zero);
}

pub fn validateAt(a: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits, captured_tick: food.Tick) !void {
    return validateImage(a, bytes, world_size, limits, captured_tick, null);
}

pub const FoodCapture = struct {
    time: food.Time,
    gatherers: []const u8,

    /// The containing global schema has already validated the sorted records.
    /// Only accepted basket routes need a lookup, with no second index or copy.
    fn validateHaul(self: FoodCapture, task: deliveries.Delivery) !void {
        const schedule = task.work.food_haul.schedule;
        if (schedule.dispatch_ms > self.time.milliseconds) return error.InvalidJobSchedule;
        if (task.intent.source.kind != .gatherer) return;
        const source = task.intent.source.id;
        var lo: usize = 0;
        var hi = self.gatherers.len / gatherer_records.record_size;
        while (lo < hi) {
            const middle = lo + (hi - lo) / 2;
            const offset = middle * gatherer_records.record_size;
            var reader: format.Reader = .{ .bytes = self.gatherers[offset..][0..gatherer_records.record_size] };
            const record = try gatherer_records.read(&reader, self.time);
            if (record.id < source) {
                lo = middle + 1;
            } else if (record.id > source) {
                hi = middle;
            } else {
                if (!std.meta.eql(record.position, schedule.pickup)) return error.InvalidGatherer;
                return;
            }
        }
        return error.InvalidGatherer;
    }
};

pub fn validateCapture(a: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits, capture: FoodCapture) !void {
    return validateImage(a, bytes, world_size, limits, .at(capture.time), capture);
}

/// The prior transaction already checked this image. If the gatherer snapshot
/// changes, verify the surviving cross-image references without native scratch.
pub fn validateRetainedGatherers(bytes: []const u8, world_size: model.Cell, limits: Limits, capture: FoodCapture) !void {
    var reader: format.Reader = .{ .bytes = bytes };
    const header = try Header.read(&reader, limits);
    reader.pos = bytes.len - header.pair_bytes - @as(usize, header.delivery_count) * delivery_size;
    for (0..header.delivery_count) |_| {
        if (reader.bytes[reader.pos + 8] == gatherer_food_haul) {
            const task = try readDelivery(&reader, 0, header, world_size);
            try capture.validateHaul(task);
        } else reader.pos += delivery_size;
    }
}

fn validateImage(a: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits, captured_tick: food.Tick, capture: ?FoodCapture) !void {
    if (bytes.len == 0) return;
    var reader: format.Reader = .{ .bytes = bytes };
    const header = try Header.read(&reader, limits);
    if (header.next_id == 0) return error.InvalidIdentity;
    if (header.delivery_next_id == 0 or header.retired_count >= header.delivery_next_id or
        header.delivery_next_id - header.retired_count - 1 != header.delivery_count) return error.InvalidDeliveryState;
    const records = try a.alloc(ValidationWarehouse, header.warehouse_count);
    defer a.free(records);
    var previous: u64 = 0;
    for (records) |*entry| {
        entry.* = .{ .record = try readWarehouse(&reader, 0, header, captured_tick) };
        const record = entry.record;
        if (record.identity.id <= previous) return error.InvalidWarehouse;
        previous = record.identity.id;
        try record.validate();
        try record.geometry.validate(world_size);
        if (record.identity.id >= header.next_id) return error.InvalidIdentity;
    }
    try header.checkDeliveryOffset(&reader);
    {
        // Header.read established exact fixed-width bounds. Count only the new
        // kinds so quarry-only worlds retain warehouse-sized validation scratch.
        var construction_count: usize = 0;
        var haul_count: usize = 0;
        for (0..header.delivery_count) |index| {
            switch (reader.bytes[reader.pos + index * delivery_size + 8]) {
                2, workbench_construction => construction_count += 1,
                3, warehouse_food_haul => haul_count += 1,
                else => {},
            }
        }
        const targets = try a.alloc(ValidationTarget, construction_count);
        defer a.free(targets);
        const dispatches = try a.alloc(warehouse_haul_jobs.ValidationDispatch, haul_count);
        defer a.free(dispatches);
        var target_index: usize = 0;
        var dispatch_index: usize = 0;
        previous = 0;
        for (0..header.delivery_count) |_| {
            const task = try readDelivery(&reader, 0, header, world_size);
            if (task.id <= previous) return error.InvalidWarehouse;
            previous = task.id;
            try task.validate(header.delivery_next_id);
            if (task.directWorkbenchHaulSchedule()) |job| {
                try job.validate(world_size);
                if (capture) |snapshot| {
                    if (job.dispatch_ms > snapshot.time.milliseconds) return error.InvalidJobSchedule;
                }
                continue;
            }
            if (task.work == .log_pile_haul) {
                const job = task.work.log_pile_haul;
                try job.validate(world_size);
                if (capture) |snapshot| if (job.dispatch_ms > snapshot.time.milliseconds) return error.InvalidJobSchedule;
                if (task.intent.destination.kind == .workbench) continue;
            }
            if (task.workbenchHaulSchedule()) |job| {
                const direction = task.intent.workbenchDirection().?;
                const inbound = direction == .inbound;
                const warehouse = findWarehouse(records, if (inbound) task.intent.source else task.intent.destination) orelse return error.MissingWarehouse;
                if (warehouse.record.material != task.intent.material) return error.InvalidMaterial;
                try workbench_jobs.validateWarehouseLeg(world_size, warehouse.record.geometry, direction, job);
                warehouse.obligations = std.math.add(u32, warehouse.obligations, 1) catch return error.InvalidObligations;
                if (!inbound) warehouse.incoming = std.math.add(u32, warehouse.incoming, task.remaining_promise) catch return error.InvalidObligations;
                continue;
            }
            if (task.constructionSchedule()) |job| {
                try job.validate(world_size);
                targets[target_index] = .{ .site = task.intent.destination.id, .lifetime = task.intent.destination.lifetime, .cell_index = job.cell_index };
                target_index += 1;
                if (task.intent.source.kind == .workbench) {
                    if (capture) |snapshot| if (job.dispatch_ms > snapshot.time.milliseconds) return error.InvalidJobSchedule;
                    continue;
                }
                // Exceptional source destruction does not transfer its refund
                // hold or obligation to a newer warehouse at the same ID.
                const source = findWarehouse(records, task.intent.source) orelse continue;
                if (source.record.material != task.intent.material) return error.InvalidMaterial;
                source.obligations = std.math.add(u32, source.obligations, 1) catch return error.InvalidObligations;
                source.refund_slots = std.math.add(u32, source.refund_slots, 1) catch return error.InvalidObligations;
                continue;
            }
            if (task.quarrySchedule()) |job| try job.validate(world_size, task.intent.material);
            const destination = findWarehouse(records, task.intent.destination) orelse return error.MissingWarehouse;
            if (destination.record.material != task.intent.material) return error.InvalidMaterial;
            if (task.work == .food_haul) {
                try validateFoodDispatchTick(task.work.food_haul.schedule, captured_tick);
                const source = if (task.intent.source.kind == .warehouse) findWarehouse(records, task.intent.source) orelse return error.MissingWarehouse else null;
                try model.validateFoodHaulLeg(world_size, if (source) |from| from.record else null, destination.record, task);
                if (capture) |snapshot| try snapshot.validateHaul(task);
                if (source) |from| from.obligations = std.math.add(u32, from.obligations, 1) catch return error.InvalidObligations;
                const tick: food.Tick = .at(.{ .milliseconds = task.work.food_haul.schedule.arrival_ms });
                const arrival = &destination.arrivals[@backingInt(tick) % destination.arrivals.len];
                arrival.* = std.math.add(u32, arrival.*, task.remaining_promise) catch return error.InvalidObligations;
            } else if (task.work == .log_pile_haul) {
                try log_pile_haul.validateWarehouseLeg(world_size, destination.record.geometry, task.work.log_pile_haul);
            } else if (task.quarrySchedule() == null) {
                const source = findWarehouse(records, task.intent.source) orelse return error.MissingWarehouse;
                if (source.record.material != task.intent.material) return error.InvalidMaterial;
                if (task.warehouseHaulSchedule()) |job| {
                    try model.validateWarehouseHaulSchedule(world_size, source.record.geometry, destination.record.geometry, source.record.next_warehouse_dispatch_ms, job);
                }
                source.obligations = std.math.add(u32, source.obligations, 1) catch return error.InvalidObligations;
            }
            if (task.warehouseDispatchSchedule()) |schedule| {
                dispatches[dispatch_index] = .{ .source = task.intent.source.id, .dispatch_ms = schedule.dispatch_ms };
                dispatch_index += 1;
            }
            destination.obligations = std.math.add(u32, destination.obligations, 1) catch return error.InvalidObligations;
            const incoming = if (task.work == .food_haul) &destination.food_incoming else &destination.incoming;
            incoming.* = std.math.add(u32, incoming.*, task.remaining_promise) catch return error.InvalidObligations;
        }
        std.debug.assert(target_index == targets.len);
        std.debug.assert(dispatch_index == dispatches.len);
        try warehouse_haul_jobs.validateDispatches(dispatches);
        std.mem.sort(ValidationTarget, targets, {}, ValidationTarget.less);
        for (targets, 0..) |target, index| {
            if (index != 0 and std.meta.eql(targets[index - 1], target)) return error.TargetClaimed;
        }
    }
    {
        var topology = balance.Index.init(world_size[0]);
        defer topology.deinit(a);
        if (header.pair_count != 0) try topology.rebuildBorrowed(a, world_size[0], records);
        var pairs = try PairReader.init(&reader, header);
        while (try pairs.next()) |pair| try validateBalancePair(records, &topology, world_size, pair, header);
    }
    try reader.done();
    for (records) |*entry| {
        if (entry.record.incoming != entry.incoming or entry.record.food_incoming.count() != entry.food_incoming or entry.record.obligations != entry.obligations) return error.InvalidObligations;
        entry.record.refund_slots = std.math.cast(u16, entry.refund_slots) orelse return error.InvalidObligations;
        try entry.record.validate();
    }
    try validateClaims(a, records, world_size);
}

test "food warehouse image preserves a stopped balance and clock anchor alongside ordinary cargo" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const storage = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 1, 1 }), .food_crate);
    const first = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 31 }, .{ 1, 1 }), .dirt);
    const second = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 30, 10, 31 }, .{ 1, 1 }), .dirt);
    const tick_one: food.Tick = .at(.{ .milliseconds = 30_000 });
    const tick_two: food.Tick = .at(.{ .milliseconds = 60_000 });
    const record = state.getPtr(storage.identity).?;
    try record.putFood(try food.Crate.init(.init(1000)), tick_one);
    try record.putFood(try food.Crate.init(.init(1)), tick_one);
    _ = try record.setEnabled(false);
    _ = try record.setActive(0);
    try state.getPtr(first.identity).?.put(.dirt, 4);
    _ = try state.startDelivery(a, 1, first.identity, second.identity, .dirt, 2);
    const bytes = try encodeStateAt(a, &state, .{}, tick_two);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, "ZGWARE10", bytes[0..8]);
    try std.testing.expectEqual(try encodedSize(3, 1) + food_wire.storage_size, bytes.len);
    try validateAt(a, bytes, state.world_size, .{}, tick_two);
    var restored = try decodeStateAt(a, bytes, state.world_size, 9, .{}, tick_two);
    defer restored.deinit(a);
    const loaded = restored.records.getPtr(storage.identity.id).?;
    try std.testing.expectEqual(9, loaded.identity.world_session);
    try std.testing.expectEqual(1, restored.food_count);
    try std.testing.expectEqualDeep(record.food_stock, loaded.food_stock);
    try std.testing.expect(!loaded.enabled);
    try std.testing.expectEqual(0, loaded.active);
    try std.testing.expectEqual(950, (try loaded.takeFood(tick_two)).crate.units.count());
    try std.testing.expectError(error.EmptyStock, loaded.takeFood(tick_two));
    try std.testing.expectEqual(.applied, try restored.handover(1));
    try std.testing.expectEqual(2, restored.records.get(second.identity.id).?.stock);

    try std.testing.expectError(error.InvalidFoodStorage, validateAt(a, bytes, state.world_size, .{}, .zero));
    try std.testing.expectError(error.InvalidFoodStorage, decodeStateAt(a, bytes, state.world_size, 9, .{}, .zero));
    try std.testing.expectError(error.InvalidFoodStorage, encodeStateAt(a, &state, .{}, .zero));
    const malformed = try a.dupe(u8, bytes);
    defer a.free(malformed);
    const storage_at = header_size + record_size;
    std.mem.writeInt(u32, malformed[storage_at + 2 ..][0..4], 6001, .little);
    try std.testing.expectError(error.InvalidFoodStorage, validateAt(a, malformed, state.world_size, .{}, tick_two));
    @memcpy(malformed, bytes);
    std.mem.writeInt(u32, malformed[storage_at + 14 ..][0..4], 1, .little);
    try std.testing.expectError(error.InvalidObligations, validateAt(a, malformed, state.world_size, .{}, tick_two));
    @memcpy(malformed, bytes);
    const cargo_material = header_size + 3 * record_size + food_wire.storage_size + 41;
    malformed[cargo_material] = @backingInt(model.BlockType.food_crate);
    try std.testing.expectError(error.InvalidDeliveryState, validateAt(a, malformed, state.world_size, .{}, tick_two));
    const legacy = malformed[0 .. malformed.len - food_wire.storage_size];
    @memcpy(legacy[0..8], "ZGWARE08");
    @memcpy(legacy[storage_at..], bytes[storage_at + food_wire.storage_size ..]);
    try std.testing.expectError(error.InvalidWarehouse, validateAt(a, legacy, state.world_size, .{}, tick_two));
}

test "food freight image validates the paired basket, tariff and edible promise and rebuilds deadlines" {
    const a = std.testing.allocator;
    const gatherers = @import("../gatherer_state.zig");
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const warehouse = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 64, 40, 31 }, .{ 1, 1 }), .food_crate);
    const destination = state.getPtr(warehouse.identity).?;
    try destination.putFood(try .init(.init(1000)), .zero);
    try destination.putFood(try .init(.init(1)), .zero);

    const basket: gatherers.Record = .{ .id = 19, .position = .{ 45, 40, 31 }, .enabled = false, .outstanding_trips = 1 };
    const source: model.Identity = .{ .world_session = state.world_session, .kind = .gatherer, .id = basket.id, .lifetime = basket.id };
    const route = supply_geometry.basketRoute(state.world_size, basket.position, warehouse.geometry).?;
    const arrival_ms = 30_000;
    const launch: deliveries.FoodHaul = .{
        .schedule = .{ .pickup = route.pickup, .dropoff = route.dropoff, .dispatch_ms = arrival_ms - route.haul.milliseconds, .arrival_ms = arrival_ms, .food_cost = route.haul.food },
        .payment = .{ .cost = .init(@intCast(route.haul.food)) },
        .intended = try .init(.init(1000)),
        .threshold = .majority,
    };
    const delivery = try state.prepareFoodHaulDelivery(a, 1, source, warehouse.identity, launch);
    state.commitFoodHaulDelivery(a, delivery, .zero);
    try std.testing.expectEqual(914, delivery.remaining_promise);
    try std.testing.expectEqual(964, delivery.cargo);
    try std.testing.expectEqual(914, destination.food_incoming.count());
    try std.testing.expect(try destination.setEnabled(false));
    try std.testing.expect(try destination.setActive(0));
    try std.testing.expect(!destination.canManage());

    const time: food.Time = .{ .milliseconds = 60_000 };
    const tick: food.Tick = .at(time);
    const bytes = try encodeStateAt(a, &state, .{}, tick);
    defer a.free(bytes);
    try std.testing.expect(hasFoodFreight(bytes));
    const records = try gatherer_records.encode(basket, time);
    const capture: FoodCapture = .{ .time = time, .gatherers = &records };
    try validateCapture(a, bytes, state.world_size, .{}, capture);
    try validateRetainedGatherers(bytes, state.world_size, .{}, capture);
    try std.testing.expectError(error.InvalidGatherer, validateCapture(a, bytes, state.world_size, .{}, .{ .time = time, .gatherers = &.{} }));
    var moved = basket;
    moved.position[0] += 1;
    const moved_records = try gatherer_records.encode(moved, time);
    try std.testing.expectError(error.InvalidGatherer, validateCapture(a, bytes, state.world_size, .{}, .{ .time = time, .gatherers = &moved_records }));
    try std.testing.expectError(error.InvalidGatherer, validateRetainedGatherers(bytes, state.world_size, .{}, .{ .time = time, .gatherers = &moved_records }));
    try std.testing.expectError(error.InvalidJobSchedule, validateCapture(a, bytes, state.world_size, .{}, .{ .time = .{ .milliseconds = launch.schedule.dispatch_ms - 1 }, .gatherers = &records }));

    const bad = try a.dupe(u8, bytes);
    defer a.free(bad);
    const delivery_pos = header_size + record_size + food_wire.storage_size;
    bad[delivery_pos + 46] ^= 1; // Promised units no longer match the cargo projection.
    try std.testing.expectError(error.InvalidDeliveryState, validateCapture(a, bad, state.world_size, .{}, capture));
    @memcpy(bad, bytes);
    var pos: usize = delivery_pos + 44;
    format.put(u16, bad, &pos, delivery.cargo - 1);
    format.put(u16, bad, &pos, delivery.remaining_promise - 1);
    pos = delivery_pos + 48 + 40;
    format.put(u64, bad, &pos, launch.schedule.food_cost + 1); // Conserved units, wrong geometry tariff.
    try std.testing.expectError(error.InvalidJobSchedule, validateCapture(a, bad, state.world_size, .{}, capture));
    @memcpy(bad, bytes);
    @memcpy(bad[0..8], "ZGWARE10");
    try std.testing.expectError(error.InvalidObligations, validateCapture(a, bad, state.world_size, .{}, capture));

    var restored = try decodeStateAt(a, bytes, state.world_size, 8, .{}, tick);
    defer restored.deinit(a);
    const id = restored.records.get(warehouse.identity.id).?.identity;
    const event = restored.nextFoodArrival(id, time.milliseconds).?;
    try std.testing.expectEqual(@as(?warehouse_haul_jobs.Event, event), restored.haul_work.peek());
    try std.testing.expectEqual(model.Transition.applied, try restored.completeFoodHaulDelivery(a, event, time.milliseconds));
    try std.testing.expectEqual(model.Transition.replayed, try restored.completeFoodHaulDelivery(a, event, time.milliseconds));
    const result = restored.getPtr(id).?;
    try std.testing.expectEqual(1864, result.food_stock.units.count());
    try std.testing.expectEqual(food.Units.zero, result.food_incoming);
    try std.testing.expectEqual(0, result.obligations);
    try std.testing.expectEqual(null, restored.haul_work.peek());
    try std.testing.expect(try result.settleFood(tick));
    try std.testing.expectEqual(1764, result.food_stock.units.count());
    try restored.validate(a);
}

test "food freight capture persists active balance until projected spoilage closes the gap" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 40, 31 }, .{ 1, 1 }), .food_crate);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 40, 31 }, .{ 1, 1 }), .food_crate);
    try state.getPtr(source.identity).?.putFood(try .init(.init(400)), .zero);
    try state.getPtr(destination.identity).?.putFood(try .init(.init(100)), .zero);
    const pair = balance_state.Pair.init(source.identity, destination.identity);
    try state.restoreBalancePair(a, pair, .first_to_second);
    for ([_]u64{ 3, 4 }) |ticks| {
        const time: food.Time = .{ .milliseconds = ticks * food.decay_interval_ms };
        const boundary: food.Tick = .at(time);
        const bytes = try encodeStateAt(a, &state, .{}, boundary);
        defer a.free(bytes);
        const active = ticks == 3;
        try std.testing.expectEqual(active, hasFoodFreight(bytes));
        try validateCapture(a, bytes, state.world_size, .{}, .{ .time = time, .gatherers = &.{} });
        var restored = try decodeStateAt(a, bytes, state.world_size, 8, .{}, boundary);
        defer restored.deinit(a);
        try std.testing.expectEqual(@as(usize, @intFromBool(active)), activeBalancePairCount(&restored));
    }
}

test "warehouse codec restores one cargo promise cut under a fresh session" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const first = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 2, 2 }), .dirt);
    const second = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 31 }, .{ 2, 2 }), .dirt);
    try state.getPtr(first.identity).?.put(.dirt, 12);
    _ = try state.startDelivery(a, 1, first.identity, second.identity, .dirt, 6);
    _ = try state.getPtr(second.identity).?.setActive(0);
    _ = try state.getPtr(second.identity).?.setEnabled(false);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    try std.testing.expect(restored.get(second.identity) == null);
    const destination = restored.records.get(second.identity.id).?;
    try std.testing.expect(!destination.enabled and destination.active == 0 and destination.stock == 0 and destination.incoming == 6);
    try std.testing.expect(restored.claims.claimed(state.world_size[0], .{ 19, 9, 36 }));
    _ = try restored.handover(1);
    _ = try restored.handover(1);
    try std.testing.expectEqual(@as(u16, 6), restored.records.get(second.identity.id).?.stock);
    try std.testing.expectEqual(@as(u16, 0), restored.records.get(second.identity.id).?.incoming);
    const final_bytes = try encodeState(a, &restored, .{});
    defer a.free(final_bytes);
    var final = try decodeState(a, final_bytes, state.world_size, 9, .{});
    defer final.deinit(a);
    try std.testing.expectEqual(@as(u64, 1), final.delivery_state.retired_count);
}

test "warehouse role changes preserve incoming outgoing and stopped promises across reopen" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    var warehouses: [3]model.Record = undefined;
    for (&warehouses, 0..) |*record, index| {
        record.* = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ @intCast(10 + index * 10), 10, 31 }, .{ 1, 1 }), .clay);
        try state.getPtr(record.identity).?.put(.clay, 2);
    }
    _ = try state.startDelivery(a, 1, warehouses[0].identity, warehouses[1].identity, .clay, 1);
    _ = try state.startDelivery(a, 2, warehouses[1].identity, warehouses[2].identity, .clay, 1);
    const record = state.getPtr(warehouses[1].identity).?;
    const before = record.*;
    _ = try record.setRole(.requesting);
    _ = try record.setEnabled(false);
    var expected = before;
    expected.role = .requesting;
    expected.enabled = false;
    expected.revision += 2;
    expected.balance_configuration_revision += 2;
    try std.testing.expectEqualDeep(expected, record.*);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try validate(a, bytes, state.world_size, .{});
    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    expected.identity.world_session = 8;
    expected.balance_configuration_revision = 0;
    try std.testing.expectEqualDeep(expected, restored.records.get(expected.identity.id).?);
    for ([_]u64{ 1, 2, 2, 1 }) |id| _ = try restored.handover(id);
    const final = restored.records.get(expected.identity.id).?;
    try std.testing.expectEqual(model.Role.requesting, final.role);
    try std.testing.expect(!final.enabled);
    try std.testing.expectEqual(@as(u16, 2), final.stock);
    try std.testing.expectEqual(@as(u16, 0), final.incoming);
    try std.testing.expectEqual(@as(u32, 0), final.obligations);
    try std.testing.expectEqual(@as(u16, 3), restored.records.get(warehouses[2].identity.id).?.stock);
    try restored.validate(a);
}

test "warehouse role codec reads legacy Normal and rejects unknown role bytes" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const first = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 1, 1 }), .clay, .providing);
    const second = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 31 }, .{ 1, 1 }), .clay, .requesting);
    try state.getPtr(first.identity).?.put(.clay, 2);
    _ = try state.startDelivery(a, 1, first.identity, second.identity, .clay, 1);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    for ([_]u8{ 3, 127, 255 }) |raw| {
        bytes[header_size + legacy_record_size] = raw;
        try std.testing.expectError(error.InvalidRole, decodeState(a, bytes, state.world_size, 8, .{}));
        try std.testing.expectError(error.InvalidRole, validate(a, bytes, state.world_size, .{}));
    }
    const legacy = try a.alloc(u8, bytes.len - (header_size - legacy_header_size) - 2 * (record_size - legacy_record_size));
    defer a.free(legacy);
    @memcpy(legacy[0..legacy_header_size], bytes[0..legacy_header_size]);
    @memcpy(legacy[0..8], "ZGWARE04");
    for (0..2) |index| @memcpy(legacy[legacy_header_size + index * legacy_record_size ..][0..legacy_record_size], bytes[header_size + index * record_size ..][0..legacy_record_size]);
    @memcpy(legacy[legacy_header_size + 2 * legacy_record_size ..], bytes[header_size + 2 * record_size ..]);
    try validate(a, legacy, state.world_size, .{});
    var restored = try decodeState(a, legacy, state.world_size, 8, .{});
    defer restored.deinit(a);
    try std.testing.expectEqual(model.Role.normal, restored.records.get(first.identity.id).?.role);
    try std.testing.expectEqual(model.Role.normal, restored.records.get(second.identity.id).?.role);
    const upgraded = try encodeState(a, &restored, .{});
    defer a.free(upgraded);
    try std.testing.expectEqualSlices(u8, "ZGWARE10", upgraded[0..8]);
    var reopened = try decodeState(a, upgraded, state.world_size, 9, .{});
    defer reopened.deinit(a);
    _ = try reopened.handover(1);
    try std.testing.expectEqual(@as(u16, 1), reopened.records.get(second.identity.id).?.stock);
}

test "warehouse legacy role images retain unscheduled cargo and restore no dispatch cooldown" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 1, 1 }), .clay, .providing);
    const destination = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 20 }, .{ 1, 1 }), .clay, .requesting);
    try state.getPtr(source.identity).?.put(.clay, 2);
    _ = try state.startDelivery(a, 1, source.identity, destination.identity, .clay, 1);
    state.getPtr(source.identity).?.next_warehouse_dispatch_ms = 1555;
    const current = try encodeState(a, &state, .{});
    defer a.free(current);
    for ([_]usize{ legacy_record_size, role_record_size }) |warehouse_size| {
        const legacy = try a.alloc(u8, try encodedSizeFor(2, 1, warehouse_size));
        defer a.free(legacy);
        @memcpy(legacy[0..legacy_header_size], current[0..legacy_header_size]);
        @memcpy(legacy[0..8], if (warehouse_size == legacy_record_size) "ZGWARE04" else "ZGWARE05");
        for (0..2) |index| @memcpy(legacy[legacy_header_size + index * warehouse_size ..][0..warehouse_size], current[header_size + index * record_size ..][0..warehouse_size]);
        @memcpy(legacy[legacy_header_size + 2 * warehouse_size ..], current[header_size + 2 * record_size ..]);
        try validate(a, legacy, state.world_size, .{});
        var restored = try decodeState(a, legacy, state.world_size, 8, .{});
        defer restored.deinit(a);
        try std.testing.expectEqual(if (warehouse_size == legacy_record_size) model.Role.normal else .providing, restored.records.get(source.identity.id).?.role);
        try std.testing.expectEqual(@as(u64, 0), restored.records.get(source.identity.id).?.next_warehouse_dispatch_ms);
        try std.testing.expect(restored.delivery_state.records.get(1).?.work == .transfer);
        try std.testing.expectEqual(@as(usize, 0), restored.haul_work.deadlines.items.len);
        _ = try restored.handover(1);
        _ = try restored.handover(1);
        try std.testing.expectEqual(@as(u16, 1), restored.records.get(destination.identity.id).?.stock);
        // A legacy schema cannot introduce the new timed kind even with its
        // zeroed transfer payload and otherwise valid cargo accounting.
        legacy[legacy_header_size + 2 * warehouse_size + 8] = 3;
        try expectImageError(error.InvalidWarehouse, legacy, state.world_size);
    }
}

fn warehouseHaulFixture(a: std.mem.Allocator) !model.State {
    var state = model.State.init(7, .{ 128, 128, 128 });
    errdefer state.deinit(a);
    const source = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 1, 1 }), .dirt, .providing);
    const destination = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 13, 10, 20 }, .{ 1, 1 }), .dirt, .requesting);
    try state.getPtr(source.identity).?.put(.dirt, 4);
    _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .dirt, 100);
    return state;
}

fn warehouseHaulRoundtrip(a: std.mem.Allocator) !void {
    var state = try warehouseHaulFixture(a);
    defer state.deinit(a);
    const schedule = state.delivery_state.records.get(1).?.warehouseHaulSchedule().?;
    try std.testing.expect(schedule.arrival_ms < state.records.get(1).?.next_warehouse_dispatch_ms);
    // Current configuration may change without altering accepted route facts.
    _ = try state.records.getPtr(1).?.setRole(.requesting);
    _ = try state.records.getPtr(1).?.setEnabled(false);
    _ = try state.records.getPtr(2).?.setRole(.providing);
    _ = try state.records.getPtr(2).?.setEnabled(false);
    _ = try state.records.getPtr(2).?.setActive(0);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try std.testing.expectEqual(header_size + 2 * record_size + delivery_size, bytes.len);
    try std.testing.expectEqualSlices(u8, "ZGWARE10", bytes[0..8]);
    try std.testing.expectEqual(@as(u8, 3), bytes[header_size + 2 * record_size + 8]);
    try std.testing.expect(std.mem.allEqual(u8, bytes[bytes.len - 26 ..], 0));
    try validate(a, bytes, state.world_size, .{});
    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    try std.testing.expectEqualDeep(schedule, restored.delivery_state.records.get(1).?.warehouseHaulSchedule().?);
    try std.testing.expectEqual(@as(u64, 8), restored.delivery_state.records.get(1).?.intent.source.world_session);
    try std.testing.expectEqual(@as(usize, 1), restored.haul_work.deadlines.items.len);
    const event = restored.haul_work.peek().?;
    try std.testing.expectEqual(warehouse_haul_jobs.Event{ .id = 1, .at = schedule.arrival_ms }, event);
    try std.testing.expectError(error.NotDue, restored.advanceWarehouseHaulEvent(event, event.at - 1));
    try std.testing.expectEqual(@as(u16, 1), restored.records.get(2).?.incoming);
    try std.testing.expectEqual(model.Transition.applied, try restored.advanceWarehouseHaulEvent(event, event.at));
    restored.haul_work.pop();
    try std.testing.expectEqual(model.Transition.replayed, try restored.advanceWarehouseHaulEvent(event, event.at));
    try std.testing.expectEqual(@as(u16, 1), restored.records.get(2).?.stock);
    try std.testing.expectEqual(@as(u16, 0), restored.records.get(2).?.incoming);
    try std.testing.expectEqual(@as(u64, 1100), restored.records.get(1).?.next_warehouse_dispatch_ms);
    const completed = try encodeState(a, &restored, .{});
    defer a.free(completed);
    var final = try decodeState(a, completed, state.world_size, 9, .{});
    defer final.deinit(a);
    try std.testing.expectEqual(@as(u64, 1), final.delivery_state.retired_count);
    try std.testing.expectEqual(@as(usize, 0), final.haul_work.deadlines.items.len);
    try std.testing.expectEqual(@as(u64, 1100), final.records.get(1).?.next_warehouse_dispatch_ms);
    try std.testing.expectEqual(model.Transition.replayed, try final.advanceWarehouseHaulEvent(event, event.at));
    _ = try final.records.getPtr(1).?.setRole(.providing);
    _ = try final.records.getPtr(1).?.setEnabled(true);
    _ = try final.records.getPtr(2).?.setRole(.requesting);
    _ = try final.records.getPtr(2).?.setEnabled(true);
    _ = try final.records.getPtr(2).?.setActive(1);
    const from = final.records.get(1).?.identity;
    const to = final.records.get(2).?.identity;
    try std.testing.expectError(error.DispatchCooldown, final.startWarehouseHaulDelivery(a, 2, from, to, .dirt, 1099));
    try std.testing.expectEqual(model.Transition.applied, try final.startWarehouseHaulDelivery(a, 2, from, to, .dirt, 1100));
    try final.validate(a);
}

test "warehouse haul codec restores in-flight promises and post-handover cooldown exactly once under allocation failure" {
    try warehouseHaulRoundtrip(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, warehouseHaulRoundtrip, .{});
}

test "warehouse haul codec preserves independent registration lifetimes and restored handover" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const original_source = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 1, 1 }), .dirt, .providing);
    const original_destination = try state.registerWithRole(a, try model.Geometry.fromMinimum(state.world_size, .{ 13, 10, 20 }, .{ 1, 1 }), .dirt, .requesting);
    try state.getPtr(original_source.identity).?.put(.dirt, 4);
    state.records.getPtr(original_source.identity.id).?.identity.lifetime = 101;
    state.records.getPtr(original_destination.identity.id).?.identity.lifetime = 202;
    try state.rebuildClaims(a);
    const source = state.records.get(original_source.identity.id).?.identity;
    const destination = state.records.get(original_destination.identity.id).?.identity;
    try std.testing.expectError(error.MissingWarehouse, state.startWarehouseHaulDelivery(a, 1, original_source.identity, destination, .dirt, 100));
    try std.testing.expectError(error.MissingWarehouse, state.startWarehouseHaulDelivery(a, 1, source, original_destination.identity, .dirt, 100));
    _ = try state.startWarehouseHaulDelivery(a, 1, source, destination, .dirt, 100);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try validate(a, bytes, state.world_size, .{});
    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    const delivery = restored.delivery_state.records.get(1).?;
    try std.testing.expectEqual(@as(u64, 101), delivery.intent.source.lifetime);
    try std.testing.expectEqual(@as(u64, 202), delivery.intent.destination.lifetime);
    try std.testing.expect(restored.records.get(source.id).?.identity.eql(delivery.intent.source));
    try std.testing.expect(restored.records.get(destination.id).?.identity.eql(delivery.intent.destination));
    try std.testing.expectEqual(@as(u16, 3), restored.records.get(source.id).?.stock);
    try std.testing.expectEqual(@as(u16, 1), restored.records.get(destination.id).?.incoming);
    const roundtrip = try encodeState(a, &restored, .{});
    defer a.free(roundtrip);
    try std.testing.expectEqualSlices(u8, bytes, roundtrip);
    const event = restored.haul_work.peek().?;
    _ = try restored.advanceWarehouseHaulEvent(event, event.at);
    restored.haul_work.pop();
    _ = try restored.advanceWarehouseHaulEvent(event, event.at);
    try std.testing.expectEqual(@as(u16, 1), restored.records.get(destination.id).?.stock);
    try std.testing.expectEqual(@as(u16, 0), restored.records.get(destination.id).?.incoming);
    try std.testing.expectEqual(@as(u64, 101), restored.records.get(source.id).?.identity.lifetime);
    try std.testing.expectEqual(@as(u64, 202), restored.records.get(destination.id).?.identity.lifetime);
    try restored.validate(a);
}

test "warehouse haul codec rejects impossible cooldowns with live cargo and after retirement" {
    const a = std.testing.allocator;
    var state = try warehouseHaulFixture(a);
    defer state.deinit(a);
    for ([_]bool{ false, true }) |retired| {
        if (retired) {
            const event = state.haul_work.peek().?;
            _ = try state.advanceWarehouseHaulEvent(event, event.at);
            state.haul_work.pop();
        }
        const bytes = try encodeState(a, &state, .{});
        defer a.free(bytes);
        const changed = try a.dupe(u8, bytes);
        defer a.free(changed);
        for ([_]usize{ 0, 1 }) |warehouse| for ([_]u64{ 1, 999 }) |cooldown| {
            @memcpy(changed, bytes);
            var pos = header_size + warehouse * record_size + role_record_size;
            format.put(u64, changed, &pos, cooldown);
            try expectImageError(error.InvalidJobSchedule, changed, state.world_size);
        };
    }
}

test "warehouse haul codec validates source pacing inferred from a retired latest dispatch" {
    const a = std.testing.allocator;
    var state = try warehouseHaulFixture(a);
    defer state.deinit(a);
    const source = state.records.get(1).?.identity;
    const destination = state.records.get(2).?.identity;
    _ = try state.startWarehouseHaulDelivery(a, 2, source, destination, .dirt, 1100);
    const latest = state.delivery_state.records.get(2).?.warehouseHaulSchedule().?;
    _ = try state.advanceWarehouseHaulEvent(.{ .id = 2, .at = latest.arrival_ms }, latest.arrival_ms);
    try state.rebuildHaulWork(a);
    try std.testing.expectEqual(@as(u64, 1), state.delivery_state.retired_count);
    try std.testing.expectEqual(@as(u32, 1), state.delivery_state.records.count());
    try std.testing.expectEqual(@as(u64, 2100), state.records.get(1).?.next_warehouse_dispatch_ms);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try validate(a, bytes, state.world_size, .{});
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    for ([_]u64{ 1101, 1600, 2099 }) |cooldown| {
        @memcpy(changed, bytes);
        var pos: usize = header_size + role_record_size;
        format.put(u64, changed, &pos, cooldown);
        try expectImageError(error.InvalidJobSchedule, changed, state.world_size);
    }
}

test "warehouse haul codec rejects malformed custody coordinates travel cooldown and every padding byte" {
    const a = std.testing.allocator;
    var state = try warehouseHaulFixture(a);
    defer state.deinit(a);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    const task = header_size + 2 * record_size;
    const payload = task + 48;
    for ([_]struct { offset: usize, value: u8, expected: anyerror }{
        .{ .offset = task + 8, .value = 6, .expected = error.InvalidWarehouse },
        .{ .offset = task + 42, .value = 2, .expected = error.InvalidDeliveryState },
        .{ .offset = task + 44, .value = 0, .expected = error.InvalidDeliveryState },
        .{ .offset = task + 46, .value = 0, .expected = error.InvalidDeliveryState },
        .{ .offset = payload, .value = 128, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 12, .value = 128, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 24, .value = bytes[payload + 24] + 1, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 32, .value = bytes[payload + 32] + 1, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 40, .value = bytes[payload + 40] + 1, .expected = error.InvalidJobSchedule },
    }) |mutation| {
        @memcpy(changed, bytes);
        changed[mutation.offset] = mutation.value;
        try expectImageError(mutation.expected, changed, state.world_size);
    }
    for (payload + warehouse_haul_size..bytes.len) |padding| {
        @memcpy(changed, bytes);
        changed[padding] = 1;
        try expectImageError(error.InvalidWarehouse, changed, state.world_size);
    }
    @memcpy(changed, bytes);
    @memset(changed[header_size + role_record_size ..][0..8], 0);
    try expectImageError(error.InvalidJobSchedule, changed, state.world_size);
    @memcpy(changed, bytes);
    const pickup: model.Cell = .{ 9, 10, 20 };
    const dropoff: model.Cell = .{ 12, 10, 20 };
    const travel = try @import("../supply_geometry.zig").haul(state.world_size, pickup, dropoff);
    var pos: usize = payload;
    for (pickup) |coordinate| format.put(u32, changed, &pos, coordinate);
    for (dropoff) |coordinate| format.put(u32, changed, &pos, coordinate);
    format.put(u64, changed, &pos, 100);
    format.put(u64, changed, &pos, 100 + travel.milliseconds);
    format.put(u64, changed, &pos, travel.food);
    try expectImageError(error.InvalidJobSchedule, changed, state.world_size);
    @memcpy(changed, bytes);
    pos = payload + 24;
    format.put(u64, changed, &pos, std.math.maxInt(u64));
    try expectImageError(error.Overflow, changed, state.world_size);
}

test "warehouse haul image validation checks source pacing in exact compact scratch" {
    const a = std.testing.allocator;
    const Budget = @import("budget.zig").Budget;
    var state = try warehouseHaulFixture(a);
    defer state.deinit(a);
    const from = state.records.get(1).?.identity;
    const to = state.records.get(2).?.identity;
    _ = try state.startWarehouseHaulDelivery(a, 2, from, to, .dirt, 1100);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    const claim_bytes: usize = 2 * model.claims_module.max_chunks_per_warehouse * @sizeOf(ValidationClaim);
    const dispatch_bytes: usize = 2 * @sizeOf(warehouse_haul_jobs.ValidationDispatch);
    const temporary_bytes: usize = @max(claim_bytes, dispatch_bytes);
    const required = 2 * @sizeOf(ValidationWarehouse) + temporary_bytes;
    for ([_]usize{ required - 1, required }) |limit| {
        var meter = Budget.init(a, limit);
        if (limit == required) {
            try validate(meter.allocator(), bytes, state.world_size, .{});
            try std.testing.expectEqual(required, meter.stats().peak);
        } else try std.testing.expectError(error.OutOfMemory, validate(meter.allocator(), bytes, state.world_size, .{}));
        try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
    }
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    var pos: usize = header_size + 2 * record_size + delivery_size + 48 + 24;
    format.put(u64, changed, &pos, 600);
    format.put(u64, changed, &pos, 1100);
    try expectImageError(error.InvalidJobSchedule, changed, state.world_size);
    try std.testing.checkAllAllocationFailures(a, validate, .{ bytes, state.world_size, Limits{} });
}

fn quarryRoundtrip(a: std.mem.Allocator, malformed_checks: bool) !void {
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 20 }, .{ 1, 1 }), .crushed_stone);
    const job: quarry_jobs.Schedule = .{
        .source_cell = .{ 10, 10, 20 },
        .source_material = .stone,
        .endpoint = .{ 19, 10, 20 },
        .actual_start_ms = 100,
        .assigned_start_ms = 100,
        .extraction_due_ms = 18100,
        .arrival_due_ms = 22600,
        .haul_ms = 4500,
        .food_cost = 48,
    };
    const prepared = try state.prepareQuarryDelivery(a, 1, .{ .world_session = 7, .kind = .quarry, .id = 9, .lifetime = 9 }, destination.identity, .crushed_stone, job);
    state.commitQuarryDelivery(prepared);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try validate(a, bytes, state.world_size, .{});
    var decoded = try decodeState(a, bytes, state.world_size, 8, .{});
    defer decoded.deinit(a);
    try std.testing.expectEqualDeep(job, decoded.delivery_state.records.get(1).?.quarrySchedule().?);
    try std.testing.expectEqual(quarry_jobs.Counts{ .extracting = 1, .obligations = 1 }, decoded.quarry_work.get(9));
    try std.testing.expectEqual(@as(usize, 2), decoded.quarry_work.deadlines.items.len);
    try std.testing.expectEqual(@as(u64, 8), decoded.delivery_state.records.get(1).?.intent.source.world_session);
    const roundtrip = try encodeState(a, &decoded, .{});
    defer a.free(roundtrip);
    try std.testing.expectEqualSlices(u8, bytes, roundtrip);
    if (malformed_checks) {
        const malformed = try a.dupe(u8, bytes);
        defer a.free(malformed);
        const start = header_size + record_size;
        malformed[start + 8] = 6; // Unknown delivery kind.
        try std.testing.expectError(error.InvalidWarehouse, decodeState(a, malformed, state.world_size, 9, .{}));
        @memcpy(malformed, bytes);
        malformed[start + 48] = @backingInt(model.BlockType.water);
        try std.testing.expectError(error.InvalidJobSchedule, decodeState(a, malformed, state.world_size, 9, .{}));
        @memcpy(malformed, bytes);
        malformed[start + 121] = 2;
        try std.testing.expectError(error.InvalidWarehouse, decodeState(a, malformed, state.world_size, 9, .{}));
        @memcpy(malformed, bytes);
        malformed[start + 97] +%= 1; // Arrival must equal extraction plus paid travel.
        try std.testing.expectError(error.InvalidJobSchedule, decodeState(a, malformed, state.world_size, 9, .{}));
        @memcpy(malformed, bytes);
        const fee_at = start + 113;
        malformed[fee_at] = 90;
        try expectImageError(error.InvalidJobSchedule, malformed, state.world_size);
        @memcpy(malformed[0..8], "ZGWARE08");
        try validate(a, malformed, state.world_size, .{});
        var upgraded = try decodeState(a, malformed, state.world_size, 9, .{});
        defer upgraded.deinit(a);
        const saved = upgraded.delivery_state.records.get(1).?;
        try std.testing.expectEqualDeep(job, saved.quarrySchedule().?);
        try std.testing.expectEqual(@as(u16, 1), saved.cargo);
        try std.testing.expectEqual(@as(u16, 1), saved.remaining_promise);
        const rewritten = try encodeState(a, &upgraded, .{});
        defer a.free(rewritten);
        try std.testing.expectEqualSlices(u8, bytes, rewritten);
        malformed[fee_at] = 48;
        try expectImageError(error.InvalidJobSchedule, malformed, state.world_size);
    }
    while (decoded.quarry_work.peek()) |event| {
        _ = try decoded.advanceQuarryEvent(event, job.arrival_due_ms);
        decoded.quarry_work.pop();
    }
    try std.testing.expectEqual(@as(u16, 1), decoded.records.get(destination.identity.id).?.stock);
    try decoded.validate(a);
}

test "quarry job codec restores typed custody phase and deadlines and rejects malformed schedules under allocation failure" {
    try quarryRoundtrip(std.testing.allocator, true);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, quarryRoundtrip, .{false});
}

const construction_site: model.Identity = .{ .world_session = 7, .kind = .construction, .id = 901, .lifetime = 1901 };
const construction_schedule: construction_jobs.Schedule = .{
    .target_cell = .{ 20, 10, 21 },
    .cell_index = 17,
    .pickup = .{ 11, 10, 20 },
    .dispatch_ms = 100,
    .arrival_ms = 5600,
    .finish_ms = 8600,
    .food_cost = 48,
};

fn constructionFixture(a: std.mem.Allocator) !model.State {
    var state = model.State.init(7, .{ 128, 128, 128 });
    errdefer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 1, 1 }), .dirt);
    try state.getPtr(source.identity).?.put(.dirt, 6);
    state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 1, source.identity, construction_site, .dirt, construction_schedule));
    return state;
}

fn constructionRoundtrip(a: std.mem.Allocator) !void {
    var state = try constructionFixture(a);
    defer state.deinit(a);
    _ = try state.records.getPtr(1).?.setActive(0);
    _ = try state.records.getPtr(1).?.setEnabled(false);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try std.testing.expectEqual(header_size + record_size + delivery_size, bytes.len);
    try std.testing.expectEqualSlices(u8, "ZGWARE10", bytes[0..8]);
    try std.testing.expectEqual(@as(u8, 2), bytes[header_size + record_size + 8]);
    try std.testing.expect(std.mem.allEqual(u8, bytes[bytes.len - 14 ..], 0));
    try validate(a, bytes, state.world_size, .{});
    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    const task = restored.delivery_state.records.get(1).?;
    try std.testing.expectEqualDeep(construction_schedule, task.constructionSchedule().?);
    try std.testing.expectEqual(@as(u16, 1), task.cargo);
    try std.testing.expectEqual(@as(u16, 0), task.remaining_promise);
    try std.testing.expectEqual(@as(u64, 8), task.intent.source.world_session);
    try std.testing.expectEqual(@as(u64, 8), task.intent.destination.world_session);
    try std.testing.expectEqual(model.Record{
        .identity = task.intent.source,
        .geometry = state.records.get(1).?.geometry,
        .material = .dirt,
        .stock = 5,
        .refund_slots = 1,
        .active = 0,
        .enabled = false,
        .obligations = 1,
        .revision = state.records.get(1).?.revision,
    }, restored.records.get(1).?);
    try std.testing.expectEqual(@as(u32, 1), restored.construction_work.count(task.intent.destination));
    try std.testing.expect(restored.construction_work.claimed(task.intent.destination, construction_schedule.cell_index));
    try std.testing.expectEqual(@as(usize, 1), restored.construction_work.deadlines.items.len);
    try std.testing.expectEqual(construction_jobs.Event{ .id = 1, .at = construction_schedule.finish_ms }, restored.construction_work.peek().?);
    const roundtrip = try encodeState(a, &restored, .{});
    defer a.free(roundtrip);
    try std.testing.expectEqualSlices(u8, bytes, roundtrip);
    restored.commitConstructionFinish(try restored.prepareConstructionFinish(1), true);
    restored.construction_work.pop();
    try restored.validate(a);
    try std.testing.expectEqual(@as(u16, 6), restored.records.get(1).?.stock);
    try std.testing.expectEqual(@as(u16, 0), restored.records.get(1).?.refund_slots);
    const completed = try encodeState(a, &restored, .{});
    defer a.free(completed);
    var final = try decodeState(a, completed, state.world_size, 9, .{});
    defer final.deinit(a);
    try std.testing.expectEqual(@as(u64, 1), final.delivery_state.retired_count);
    try std.testing.expectEqual(@as(usize, 0), final.construction_work.deadlines.items.len);
}

test "construction job codec renews identities and rebuilds full-source refund room under allocation failure" {
    try constructionRoundtrip(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, constructionRoundtrip, .{});
}

fn expectImageError(expected: anyerror, bytes: []const u8, world_size: model.Cell) !void {
    try std.testing.expectError(expected, validate(std.testing.allocator, bytes, world_size, .{}));
    try std.testing.expectError(expected, decodeState(std.testing.allocator, bytes, world_size, 9, .{}));
}

fn workbenchFreightRoundtrip(a: std.mem.Allocator, malformed_checks: bool) !void {
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 20, 34 }, .{ 1, 1 }), .crushed_stone);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 12, 22, 38 }, .{ 1, 1 }), .plain_concrete);
    const bench: model.Identity = .{ .world_session = 7, .kind = .workbench, .id = 109, .lifetime = 109 };
    const geometry: @import("../workbench_registration.zig").Geometry = .{ .middle = .{ 70, 20, 40 }, .front = .north };
    try state.getPtr(source.identity).?.put(.crushed_stone, 1);
    const inbound = try state.prepareWorkbenchHaulDelivery(a, 1, source.identity, bench, .crushed_stone, geometry, 100);
    state.commitWorkbenchHaulDelivery(inbound);
    const outbound = try state.prepareWorkbenchHaulDelivery(a, 2, bench, destination.identity, .plain_concrete, geometry, 200);
    state.commitWorkbenchHaulDelivery(outbound);
    _ = try state.getPtr(destination.identity).?.setEnabled(false);

    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try std.testing.expectEqual(try encodedSize(2, 2), bytes.len);
    try std.testing.expectEqualSlices(u8, "ZGWARE10", bytes[0..8]);
    const inbound_start = header_size + 2 * record_size;
    const outbound_start = inbound_start + delivery_size;
    try std.testing.expectEqual(@as(u8, 4), bytes[inbound_start + 8]);
    try std.testing.expectEqual(@as(u8, 5), bytes[outbound_start + 8]);
    try validate(a, bytes, state.world_size, .{});
    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    for ([_]deliveries.Delivery{ inbound, outbound }) |delivery| {
        var expected = delivery;
        expected.intent.source.world_session = 8;
        expected.intent.destination.world_session = 8;
        try std.testing.expectEqualDeep(expected, restored.delivery_state.records.get(expected.id).?);
    }
    try std.testing.expectEqual(@as(usize, 2), restored.haul_work.deadlines.items.len);
    try std.testing.expectEqual(@as(u32, 1), restored.records.get(source.identity.id).?.obligations);
    try std.testing.expectEqual(@as(u32, 1), restored.records.get(destination.identity.id).?.obligations);
    try std.testing.expectEqual(@as(u16, 1), restored.records.get(destination.identity.id).?.incoming);

    if (malformed_checks) {
        const scratch = try preparationMemoryBound(bytes, .{});
        var meter = @import("budget.zig").Budget.init(a, scratch);
        try validate(meter.allocator(), bytes, state.world_size, .{});
        try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
        const changed = try a.dupe(u8, bytes);
        defer a.free(changed);
        @memcpy(changed[0..8], "ZGWARE07");
        try expectImageError(error.InvalidWarehouse, changed, state.world_size);
        for ([_]struct { offset: usize, expected: anyerror }{
            .{ .offset = inbound_start + 33, .expected = error.InvalidDeliveryState }, // Bench lifetime.
            .{ .offset = inbound_start + 46, .expected = error.InvalidDeliveryState }, // Input promise.
            .{ .offset = inbound_start + 80, .expected = error.InvalidJobSchedule }, // Arrival.
            .{ .offset = outbound_start + 33, .expected = error.MissingWarehouse }, // Warehouse lifetime.
            .{ .offset = outbound_start + 88, .expected = error.InvalidJobSchedule }, // Food.
            .{ .offset = outbound_start + 121, .expected = error.InvalidWarehouse }, // Padding.
            .{ .offset = header_size + record_size + 35, .expected = error.InvalidObligations }, // Warehouse promise.
        }) |fault| {
            @memcpy(changed, bytes);
            changed[fault.offset] ^= 1;
            try expectImageError(fault.expected, changed, state.world_size);
        }
    }
}

test "workbench freight codec preserves both typed legs within the existing delivery and scratch bounds" {
    try workbenchFreightRoundtrip(std.testing.allocator, true);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, workbenchFreightRoundtrip, .{false});
}

test "direct workbench construction codec shares site claims without holding warehouse refund stock" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const warehouse = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 45, 20, 40 }, .{ 1, 1 }), .planks);
    state.getPtr(warehouse.identity).?.stock = 2;
    const producer: model.Identity = .{ .world_session = 7, .kind = .workbench, .id = 109, .lifetime = 109 };
    const site: model.Identity = .{ .world_session = 7, .kind = .construction, .id = 4, .lifetime = 21 };
    const direct: construction_jobs.Schedule = .{
        .target_cell = .{ 30, 20, 45 },
        .cell_index = 0,
        .pickup = .{ 10, 20, 40 },
        .dispatch_ms = 1_000,
        .arrival_ms = 16_000,
        .finish_ms = 19_000,
        .food_cost = 110,
    };
    var warehouse_schedule = direct;
    warehouse_schedule.cell_index = 1;
    const warehouse_delivery = try state.prepareConstructionDelivery(a, 1, warehouse.identity, site, .planks, warehouse_schedule);
    state.commitConstructionDelivery(a, warehouse_delivery);
    try std.testing.expectError(error.TargetClaimed, state.prepareDirectWorkbenchConstructionDelivery(a, 2, producer, site, .planks, warehouse_schedule));
    var direct_delivery = try state.prepareDirectWorkbenchConstructionDelivery(a, 2, producer, site, .planks, direct);
    state.commitConstructionDelivery(a, direct_delivery);
    const captured: FoodCapture = .{ .time = .{ .milliseconds = 18_000 }, .gatherers = &.{} };
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try std.testing.expectEqual(try encodedSize(1, 2), bytes.len);
    try std.testing.expect(hasWorkbenchConstruction(bytes));
    try validateCapture(a, bytes, state.world_size, .{}, captured);
    try std.testing.expectError(error.InvalidJobSchedule, validateCapture(a, bytes, state.world_size, .{}, .{ .time = .{ .milliseconds = 999 }, .gatherers = &.{} }));

    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    direct_delivery.intent.source.world_session = 8;
    direct_delivery.intent.destination.world_session = 8;
    const reopened_site = direct_delivery.intent.destination;
    try std.testing.expectEqualDeep(direct_delivery, restored.delivery_state.records.get(2).?);
    try std.testing.expectEqual(2, restored.construction_work.count(reopened_site));
    try std.testing.expect(restored.construction_work.claimed(reopened_site, 0));
    try std.testing.expect(restored.construction_work.claimed(reopened_site, 1));
    try std.testing.expectEqual(1, restored.records.get(warehouse.identity.id).?.refund_slots);
    try std.testing.expectEqual(1, restored.records.get(warehouse.identity.id).?.obligations);
    try std.testing.expectEqual(direct.finish_ms, restored.construction_work.peek().?.at);
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    @memcpy(changed[0..8], direct_workbench_haul_magic);
    try expectImageError(error.InvalidWarehouse, changed, state.world_size);
    const direct_start = header_size + record_size + delivery_size;
    for ([_]struct { offset: usize, expected: anyerror }{
        .{ .offset = 17, .expected = error.InvalidDeliveryState }, // Producer lifetime.
        .{ .offset = 46, .expected = error.InvalidDeliveryState }, // A construction trip has no ingredient promise.
        .{ .offset = 60, .expected = error.TargetClaimed }, // Competing site claim.
        .{ .offset = 92, .expected = error.InvalidJobSchedule }, // Installation deadline.
        .{ .offset = 121, .expected = error.InvalidWarehouse }, // Padding.
    }) |fault| {
        @memcpy(changed, bytes);
        changed[direct_start + fault.offset] ^= 1;
        try expectImageError(fault.expected, changed, state.world_size);
    }
}

test "direct workbench freight codec preserves both lifetimes and restores its deadline beside warehouse freight" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const warehouse = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 45, 20, 40 }, .{ 1, 1 }), .planks);
    const source: model.Identity = .{ .world_session = 7, .kind = .workbench, .id = 109, .lifetime = 109 };
    const destination: model.Identity = .{ .world_session = 7, .kind = .workbench, .id = 105, .lifetime = 105 };
    const Geometry = @import("../workbench_registration.zig").Geometry;
    const source_geometry: Geometry = .{ .middle = .{ 10, 20, 40 }, .front = .north };
    const destination_geometry: Geometry = .{ .middle = .{ 20, 20, 40 }, .front = .north };
    const warehouse_trip = try state.prepareWorkbenchHaulDelivery(a, 1, source, warehouse.identity, .planks, source_geometry, 0);
    state.commitWorkbenchHaulDelivery(warehouse_trip);
    var direct_trip = try state.prepareDirectWorkbenchHaulDelivery(a, 2, source, destination, .planks, source_geometry, destination_geometry, 1_000);
    state.commitDirectWorkbenchHaulDelivery(direct_trip);
    const schedule = direct_trip.work.direct_workbench_haul;
    const captured: FoodCapture = .{ .time = .{ .milliseconds = 1_000 }, .gatherers = &.{} };
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    try std.testing.expectEqual(try encodedSize(1, 2), bytes.len);
    try std.testing.expect(hasDirectWorkbenchFreight(bytes));
    try validateCapture(a, bytes, state.world_size, .{}, captured);
    try std.testing.expectError(error.InvalidJobSchedule, validateCapture(a, bytes, state.world_size, .{}, .{ .time = .{ .milliseconds = 999 }, .gatherers = &.{} }));

    var restored = try decodeState(a, bytes, state.world_size, 8, .{});
    defer restored.deinit(a);
    direct_trip.intent.source.world_session = 8;
    direct_trip.intent.destination.world_session = 8;
    try std.testing.expectEqualDeep(direct_trip, restored.delivery_state.records.get(2).?);
    try std.testing.expectEqual(@as(usize, 2), restored.haul_work.deadlines.items.len);
    const event = restored.haul_work.peek().?;
    try std.testing.expectEqual(warehouse_haul_jobs.Event{ .id = 2, .at = schedule.arrival_ms }, event);
    try std.testing.expectError(error.NotDue, restored.prepareDirectWorkbenchHaulHandover(event, event.at - 1));
    try std.testing.expectError(error.WorkbenchHaulTimingRequired, restored.handover(event.id));
    restored.commitHaulHandoverWithoutWarehouse((try restored.prepareDirectWorkbenchHaulHandover(event, event.at)).?);
    try std.testing.expectEqual(null, try restored.prepareDirectWorkbenchHaulHandover(event, event.at));
    try std.testing.expectEqual(@as(u64, 1), restored.delivery_state.retired_count);
    try std.testing.expectEqual(@as(u32, 1), restored.records.get(warehouse.identity.id).?.obligations);

    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    @memcpy(changed[0..8], food_haul_magic);
    try expectImageError(error.InvalidWarehouse, changed, state.world_size);
    const direct_start = header_size + record_size + delivery_size;
    for ([_]struct { offset: usize, expected: anyerror }{
        .{ .offset = 17, .expected = error.InvalidDeliveryState }, // Producer lifetime.
        .{ .offset = 33, .expected = error.InvalidDeliveryState }, // Consumer lifetime.
        .{ .offset = 46, .expected = error.InvalidDeliveryState }, // Ingredient promise.
        .{ .offset = 88, .expected = error.InvalidJobSchedule }, // Paid tariff.
    }) |fault| {
        @memcpy(changed, bytes);
        changed[direct_start + fault.offset] ^= 1;
        try expectImageError(fault.expected, changed, state.world_size);
    }
}

test "construction job codec rejects malformed tags custody coordinates directional costs deadlines padding and refund capacity" {
    const a = std.testing.allocator;
    var state = try constructionFixture(a);
    defer state.deinit(a);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    const task = header_size + record_size;
    const payload = task + 48;
    for ([_]struct { offset: usize, value: u8, expected: anyerror }{
        .{ .offset = task + 8, .value = 6, .expected = error.InvalidWarehouse },
        .{ .offset = task + 42, .value = 2, .expected = error.InvalidDeliveryState },
        .{ .offset = task + 44, .value = 0, .expected = error.InvalidDeliveryState },
        .{ .offset = task + 46, .value = 1, .expected = error.InvalidDeliveryState },
        .{ .offset = payload, .value = 128, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 16, .value = 128, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 28, .value = 101, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 36, .value = bytes[payload + 36] + 1, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 44, .value = bytes[payload + 44] + 1, .expected = error.InvalidJobSchedule },
        .{ .offset = payload + 52, .value = 90, .expected = error.InvalidJobSchedule },
        .{ .offset = header_size + 33, .value = 6, .expected = error.InvalidStock },
        .{ .offset = header_size + 39, .value = 0, .expected = error.InvalidObligations },
    }) |mutation| {
        @memcpy(changed, bytes);
        changed[mutation.offset] = mutation.value;
        try expectImageError(mutation.expected, changed, state.world_size);
    }
    for (payload + construction_size..bytes.len) |padding| {
        @memcpy(changed, bytes);
        changed[padding] = 1;
        try expectImageError(error.InvalidWarehouse, changed, state.world_size);
    }
    @memcpy(changed, bytes);
    @memcpy(changed[payload..][0..12], bytes[payload + 16 ..][0..12]);
    @memcpy(changed[payload + 16 ..][0..12], bytes[payload..][0..12]);
    try expectImageError(error.InvalidJobSchedule, changed, state.world_size);
    @memcpy(changed, bytes);
    @memcpy(changed[0..8], "ZGWARE03");
    try expectImageError(error.InvalidWarehouse, changed, state.world_size);
    const original = state.delivery_state.records.get(1).?;
    for ([_]enum { transfer_work, quarry_source, warehouse_destination }{ .transfer_work, .quarry_source, .warehouse_destination }) |mutation| {
        const delivery = state.delivery_state.records.getPtr(1).?;
        delivery.* = original;
        switch (mutation) {
            .transfer_work => delivery.work = .transfer,
            .quarry_source => delivery.intent.source.kind = .quarry,
            .warehouse_destination => delivery.intent.destination.kind = .warehouse,
        }
        try std.testing.expectError(error.InvalidDeliveryState, encodeState(a, &state, .{}));
    }
    state.delivery_state.records.getPtr(1).?.* = original;
    state.records.getPtr(1).?.refund_slots = 0;
    try std.testing.expectError(error.InvalidObligations, encodeState(a, &state, .{}));
}

test "construction codec checks target uniqueness on borrowed images and mutable local state" {
    const a = std.testing.allocator;
    var state = try constructionFixture(a);
    defer state.deinit(a);
    var second = construction_schedule;
    second.cell_index += 1;
    state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 2, state.records.get(1).?.identity, construction_site, .dirt, second));
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    var pos: usize = header_size + record_size + delivery_size + 48 + 12;
    format.put(u32, changed, &pos, construction_schedule.cell_index);
    try expectImageError(error.TargetClaimed, changed, state.world_size);
    state.delivery_state.records.getPtr(2).?.work.construction.cell_index = construction_schedule.cell_index;
    try std.testing.expectError(error.TargetClaimed, encodeState(a, &state, .{}));
    // The lifetime is part of a target claim, even when numeric site IDs match.
    state.delivery_state.records.getPtr(2).?.intent.destination.lifetime += 1;
    const separate_lifetimes = try encodeState(a, &state, .{});
    defer a.free(separate_lifetimes);
    try validate(a, separate_lifetimes, state.world_size, .{});
    var restored = try decodeState(a, separate_lifetimes, state.world_size, 8, .{});
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(u32, 2), restored.construction_work.targets.count());
}

test "construction codec preserves cargo after original source destruction without reserving a replacement lifetime" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |replacement| {
        var state = try constructionFixture(a);
        defer state.deinit(a);
        if (replacement) {
            const record = state.records.getPtr(1).?;
            record.identity.lifetime += 1;
            record.material = .clay;
            record.stock = 6;
            record.obligations = 0;
        } else try std.testing.expect(state.records.remove(1));
        try state.rebuildConstructionWork(a);
        try state.rebuildClaims(a);
        const bytes = try encodeState(a, &state, .{});
        defer a.free(bytes);
        try validate(a, bytes, state.world_size, .{});
        var restored = try decodeState(a, bytes, state.world_size, 8, .{});
        defer restored.deinit(a);
        try std.testing.expectEqual(@as(u32, 1), restored.delivery_state.records.count());
        if (replacement) try std.testing.expectEqual(@as(u16, 0), restored.records.get(1).?.refund_slots);
        restored.commitConstructionFinish(try restored.prepareConstructionFinish(1), true);
        restored.construction_work.pop();
        try restored.validate(a);
        if (replacement) {
            try std.testing.expectEqual(model.BlockType.clay, restored.records.get(1).?.material);
            try std.testing.expectEqual(@as(u16, 6), restored.records.get(1).?.stock);
        }
    }
}

test "construction streamed validation checks target claims within its exact scratch budget without live indexes" {
    const a = std.testing.allocator;
    const Budget = @import("budget.zig").Budget;
    const geometry = @import("../supply_geometry.zig");
    const count = 512;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    state.next_id = 2; // The original source registration was destroyed.
    for (0..count) |index| {
        var schedule = construction_schedule;
        schedule.target_cell = .{ @intCast(20 + index % 16), @intCast(20 + index / 16), 21 };
        const travel = try geometry.haul(state.world_size, schedule.pickup, schedule.target_cell);
        schedule.arrival_ms = schedule.dispatch_ms + travel.milliseconds;
        schedule.finish_ms = schedule.arrival_ms + construction_jobs.installation_ms;
        schedule.food_cost = construction_jobs.foodCost(travel.food);
        var site = construction_site;
        site.id += index;
        site.lifetime += index;
        try state.delivery_state.prepare(a);
        state.delivery_state.install(.{
            .id = index + 1,
            .intent = .{ .source = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 }, .destination = site, .material = .dirt, .quantity = 1 },
            .cargo = 1,
            .remaining_promise = 0,
            .work = .{ .construction = schedule },
        });
    }
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    const required = count * @sizeOf(ValidationTarget);
    for ([_]usize{ required - 1, required }) |limit| {
        var meter = Budget.init(a, limit);
        if (limit == required) {
            try validate(meter.allocator(), bytes, state.world_size, .{});
            try std.testing.expectEqual(required, meter.stats().peak);
        } else try std.testing.expectError(error.OutOfMemory, validate(meter.allocator(), bytes, state.world_size, .{}));
        try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
    }
    try std.testing.expect(required <= try preparationMemoryBound(bytes, .{}));
    try std.testing.checkAllAllocationFailures(a, validate, .{ bytes, state.world_size, Limits{} });
}

test "warehouse codec raw resources and workbench materials preserve stock accepted cargo and destination promises" {
    const a = std.testing.allocator;
    for ([_]model.BlockType{ .metal_ore, .limestone, .clay, .coal, .cement, .plain_concrete, .basket, .sapling }) |material| {
        var state = model.State.init(7, .{ 128, 128, 128 });
        defer state.deinit(a);
        const first = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 1, 1 }), material);
        const second = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 31 }, .{ 1, 1 }), material);
        try state.getPtr(first.identity).?.put(material, 5);
        try state.getPtr(second.identity).?.put(material, 1);
        _ = try state.startDelivery(a, 1, first.identity, second.identity, material, 2);
        const bytes = try encodeState(a, &state, .{});
        defer a.free(bytes);
        try std.testing.expectEqual(header_size + 2 * record_size + delivery_size, bytes.len);
        var restored = try decodeState(a, bytes, state.world_size, 8, .{});
        defer restored.deinit(a);
        const source = restored.records.get(first.identity.id).?;
        const destination = restored.records.get(second.identity.id).?;
        const task = restored.delivery_state.records.get(1).?;
        try std.testing.expectEqual(material, source.material);
        try std.testing.expectEqual(material, destination.material);
        try std.testing.expectEqual(material, task.intent.material);
        try std.testing.expectEqual(@as(u16, 3), source.stock);
        try std.testing.expectEqual(@as(u16, 1), destination.stock);
        try std.testing.expectEqual(@as(u16, 2), destination.incoming);
        try std.testing.expectEqual(@as(u16, 2), task.cargo);
        try std.testing.expectEqual(@as(u16, 2), task.remaining_promise);
        try std.testing.expectEqual(@as(u32, 1), source.obligations);
        try std.testing.expectEqual(@as(u32, 1), destination.obligations);
        try std.testing.expectEqual(@as(u64, 8), task.intent.source.world_session);
        try std.testing.expectEqual(@as(u64, 8), task.intent.destination.world_session);
        const roundtrip = try encodeState(a, &restored, .{});
        defer a.free(roundtrip);
        try std.testing.expectEqualSlices(u8, bytes, roundtrip);
        _ = try restored.handover(1);
        _ = try restored.handover(1);
        try std.testing.expectEqual(@as(u16, 3), restored.records.get(second.identity.id).?.stock);
        try std.testing.expectEqual(@as(u16, 0), restored.records.get(second.identity.id).?.incoming);
        const completed = try encodeState(a, &restored, .{});
        defer a.free(completed);
        var final = try decodeState(a, completed, state.world_size, 9, .{});
        defer final.deinit(a);
        try std.testing.expectEqual(material, final.records.get(second.identity.id).?.material);
        try std.testing.expectEqual(@as(u16, 3), final.records.get(second.identity.id).?.stock);
        try std.testing.expectEqual(@as(u64, 1), final.delivery_state.retired_count);
    }
}

test "warehouse codec material bytes accept only supported warehouse materials" {
    for (0..256) |raw| {
        const bytes = [_]u8{@intCast(raw)};
        var reader: format.Reader = .{ .bytes = &bytes };
        switch (raw) {
            2, 5, 6, 8...14, 16...19, 23...28, 31 => try std.testing.expectEqual(raw, @backingInt(try readMaterial(&reader))),
            else => try std.testing.expectError(error.InvalidWarehouse, readMaterial(&reader)),
        }
    }
}

fn allocationRoundtrip(a: std.mem.Allocator) !void {
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const first = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 31, 31, 31 }, .{ 2, 2 }), .pallet);
    const second = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 63, 31, 31 }, .{ 2, 2 }), .pallet);
    try state.getPtr(first.identity).?.put(.pallet, 8);
    _ = try state.startDelivery(a, 1, first.identity, second.identity, .pallet, 3);
    const encoded = try encodeState(a, &state, .{});
    defer a.free(encoded);
    try validate(a, encoded, state.world_size, .{});
    var decoded = try decodeState(a, encoded, state.world_size, 8, .{});
    defer decoded.deinit(a);
    _ = try decoded.handover(1);
    try decoded.validate(a);
}

test "warehouse capture codec owns no partial state after every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationRoundtrip, .{});
}

test "warehouse codec rejects malformed aggregates task highwaters duplicate ids and truncation" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    _ = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 10 }, .{ 1, 1 }), .dirt);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    for (0..bytes.len) |cut| {
        if (cut == 0) continue; // Empty initial state is an explicit valid representation.
        if (decodeState(a, bytes[0..cut], state.world_size, 8, .{})) |decoded| {
            var bad = decoded;
            bad.deinit(a);
            return error.AcceptedTruncatedWarehouse;
        } else |_| {}
    }
    const malformed = try a.dupe(u8, bytes);
    defer a.free(malformed);
    // Incoming and obligations cannot exist without a matching accepted task.
    malformed[header_size + 35] = 1;
    try std.testing.expectError(error.InvalidObligations, decodeState(a, malformed, state.world_size, 8, .{}));
    @memcpy(malformed, bytes);
    var pos: usize = 24; // delivery next_id
    format.put(u64, malformed, &pos, 2);
    try std.testing.expectError(error.InvalidDeliveryState, decodeState(a, malformed, state.world_size, 8, .{}));
    @memcpy(malformed, bytes);
    malformed[header_size] = 0; // nonzero sorted registration ids
    try std.testing.expectError(error.InvalidWarehouse, decodeState(a, malformed, state.world_size, 8, .{}));
    try std.testing.expectError(error.Capacity, decodeState(a, bytes, state.world_size, 8, .{ .max_bytes = bytes.len - 1 }));
}

test "warehouse sparse codec retires completed tasks before their endpoint unregisters" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 1, 1 }), .dirt);
    const first = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 70 }, .{ 1, 1 }), .dirt);
    const second = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 30, 10, 70 }, .{ 1, 1 }), .dirt);
    try state.getPtr(source.identity).?.put(.dirt, 2);
    _ = try state.startDelivery(a, 1, source.identity, first.identity, .dirt, 1);
    _ = try state.startDelivery(a, 2, source.identity, second.identity, .dirt, 1);
    _ = try state.handover(2);
    _ = try state.getPtr(second.identity).?.setEnabled(false);
    _ = try state.getPtr(second.identity).?.take(1);
    _ = try state.unregister(a, second.identity);
    const bytes = try encodeState(a, &state, .{});
    defer a.free(bytes);
    var decoded = try decodeState(a, bytes, state.world_size, 8, .{});
    defer decoded.deinit(a);
    try std.testing.expect(decoded.delivery_state.records.get(2) == null);
    try std.testing.expectEqual(@as(u64, 1), decoded.delivery_state.retired_count);
    try std.testing.expectEqual(@as(u32, 1), decoded.delivery_state.records.count());
    try std.testing.expectEqual(model.Transition.replayed, try decoded.handover(2));
    try std.testing.expect(decoded.records.get(second.identity.id) == null);
    _ = try decoded.handover(1);
    try std.testing.expectEqual(@as(u64, 2), decoded.delivery_state.retired_count);
    const malformed = try a.dupe(u8, bytes);
    defer a.free(malformed);
    @memset(malformed[header_size + 2 * record_size + 8 ..][0..8], 0);
    try std.testing.expectError(error.InvalidWarehouse, decodeState(a, malformed, state.world_size, 8, .{}));
}

test "warehouse sparse codec restore work depends on live count rather than ID age and detects missing cargo" {
    const a = std.testing.allocator;
    var state = model.State.init(7, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 20 }, .{ 1, 1 }), .crushed_stone);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 20 }, .{ 1, 1 }), .crushed_stone);
    try state.getPtr(source.identity).?.put(.crushed_stone, 3);
    _ = try state.startDelivery(a, 1, source.identity, destination.identity, .crushed_stone, 1);
    _ = try state.startDelivery(a, 2, source.identity, destination.identity, .crushed_stone, 1);
    _ = try state.handover(2);
    const schedule: quarry_jobs.Schedule = .{
        .source_cell = .{ 30, 10, 20 },
        .source_material = .stone,
        .endpoint = .{ 21, 10, 20 },
        .actual_start_ms = 100,
        .assigned_start_ms = 100,
        .extraction_due_ms = 18100,
        .arrival_due_ms = 22600,
        .haul_ms = 4500,
        .food_cost = 48,
    };
    state.commitQuarryDelivery(try state.prepareQuarryDelivery(a, 3, .{ .world_session = 7, .kind = .quarry, .id = 9, .lifetime = 9 }, destination.identity, .crushed_stone, schedule));
    const young = try encodeState(a, &state, .{});
    defer a.free(young);

    // Model the same two live jobs after almost u64-max lifetime admissions.
    // Neither allocation nor rebuilding may walk the absent issued IDs.
    var task = state.delivery_state.records.fetchRemove(3).?.value;
    const old_id = std.math.maxInt(u64) - 1;
    task.id = old_id;
    try state.delivery_state.records.put(a, old_id, task);
    state.delivery_state.next_id = std.math.maxInt(u64);
    state.delivery_state.retired_count = std.math.maxInt(u64) - 3;
    try state.quarry_work.rebuild(a, state.delivery_state.records);
    const aged = try encodeState(a, &state, .{});
    defer a.free(aged);
    try std.testing.expectEqual(young.len, aged.len);
    var young_allocations: usize = 0;
    var young_bytes: usize = 0;
    for ([_][]const u8{ young, aged }, 0..) |bytes, index| {
        var counted = std.testing.FailingAllocator.init(a, .{});
        var restored = try decodeState(counted.allocator(), bytes, state.world_size, 8, .{});
        errdefer restored.deinit(counted.allocator());
        const allocations = counted.allocations;
        const allocated_bytes = counted.allocated_bytes;
        if (index == 0) {
            young_allocations = allocations;
            young_bytes = allocated_bytes;
        } else {
            try std.testing.expectEqual(young_allocations, allocations);
            try std.testing.expectEqual(young_bytes, allocated_bytes);
            try std.testing.expectError(error.DeliveryIdExhausted, restored.startDelivery(a, std.math.maxInt(u64), restored.records.get(1).?.identity, restored.records.get(2).?.identity, .crushed_stone, 1));
        }
        try std.testing.expectEqual(@as(u32, 2), restored.delivery_state.records.count());
        try std.testing.expectEqual(@as(usize, 2), restored.quarry_work.deadlines.items.len);
        try std.testing.expectEqual(model.Transition.replayed, try restored.handover(2));
        try std.testing.expectError(error.RetiredDelivery, restored.startDelivery(a, 2, restored.records.get(1).?.identity, restored.records.get(2).?.identity, .crushed_stone, 1));
        restored.deinit(counted.allocator());
        try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    }

    const malformed = try a.dupe(u8, aged);
    defer a.free(malformed);
    // Losing an active record cannot silently turn its cargo into retirement.
    var pos: usize = 44;
    format.put(u32, malformed, &pos, 1);
    try std.testing.expectError(error.InvalidDeliveryState, decodeState(a, malformed[0 .. malformed.len - delivery_size], state.world_size, 8, .{}));
    // Even a matching retired count cannot erase the destination's promise.
    pos = 32;
    format.put(u64, malformed, &pos, state.delivery_state.retired_count + 1);
    try std.testing.expectError(error.InvalidObligations, decodeState(a, malformed[0 .. malformed.len - delivery_size], state.world_size, 8, .{}));
    @memcpy(malformed, aged);
    malformed[header_size + 2 * record_size + 44] = 0; // Live cargo cannot be zero.
    try std.testing.expectError(error.InvalidDeliveryState, decodeState(a, malformed, state.world_size, 8, .{}));
    @memcpy(malformed, aged);
    @memcpy(malformed[0..8], "ZGWARE02");
    try std.testing.expectError(error.InvalidWarehouse, decodeState(a, malformed, state.world_size, 8, .{}));
}

const validation_world_size: model.Cell = .{ 256, 256, 128 };

fn validationFixture(a: std.mem.Allocator) ![]u8 {
    var state = model.State.init(7, validation_world_size);
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 31, 31, 31 }, .{ 2, 2 }), .crushed_stone);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 95, 31, 31 }, .{ 2, 2 }), .crushed_stone);
    const wrapped = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 255, 95, 31 }, .{ 2, 2 }), .crushed_stone);
    try state.getPtr(source.identity).?.put(.crushed_stone, 5);
    _ = try state.startDelivery(a, 1, source.identity, destination.identity, .crushed_stone, 2);
    state.commitQuarryDelivery(try state.prepareQuarryDelivery(a, 2, .{ .world_session = 7, .kind = .quarry, .id = 9, .lifetime = 9 }, destination.identity, .crushed_stone, .{
        .source_cell = .{ 80, 31, 31 },
        .source_material = .stone,
        .endpoint = .{ 94, 31, 31 },
        .actual_start_ms = 100,
        .assigned_start_ms = 100,
        .extraction_due_ms = 18100,
        .arrival_due_ms = 25100,
        .haul_ms = 7000,
        .food_cost = 58,
        .phase = .hauling,
    }));
    _ = try state.startDelivery(a, 3, source.identity, wrapped.identity, .crushed_stone, 1);
    _ = try state.handover(3);
    state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 4, source.identity, construction_site, .crushed_stone, .{
        .target_cell = .{ 40, 31, 32 },
        .cell_index = 17,
        .pickup = .{ 33, 31, 31 },
        .dispatch_ms = 100,
        .arrival_ms = 4600,
        .finish_ms = 7600,
        .food_cost = 44,
    }));
    _ = try state.startWarehouseHaulDelivery(a, 5, source.identity, destination.identity, .crushed_stone, 100);
    _ = try state.getPtr(destination.identity).?.setEnabled(false);
    _ = try state.getPtr(destination.identity).?.setActive(0);
    return encodeState(a, &state, .{});
}

fn expectValidationAgreement(bytes: []const u8) !void {
    const a = std.testing.allocator;
    const streamed = if (validate(a, bytes, validation_world_size, .{})) |_| true else |_| false;
    const restored = if (decodeState(a, bytes, validation_world_size, 8, .{})) |value| result: {
        var state = value;
        state.deinit(a);
        break :result true;
    } else |_| false;
    try std.testing.expectEqual(restored, streamed);
}

test "warehouse streamed image validation agrees with mixed-kind restore on custody geometry phases gaps and byte corruption" {
    const a = std.testing.allocator;
    const bytes = try validationFixture(a);
    defer a.free(bytes);
    try validate(a, bytes, validation_world_size, .{});
    try expectValidationAgreement(&.{});
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    for (bytes, 0..) |byte, index| {
        for ([_]u8{ 1, 0x80, 0xff }) |mask| {
            changed[index] = byte ^ mask;
            try expectValidationAgreement(changed);
        }
        changed[index] = byte;
    }
    for (1..bytes.len) |cut| try expectValidationAgreement(bytes[0..cut]);
    // Matching row counts cannot disguise duplicate IDs or incompatible claims.
    @memcpy(changed[header_size + record_size ..][0..16], changed[header_size..][0..16]);
    try std.testing.expectError(error.InvalidWarehouse, validate(a, changed, validation_world_size, .{}));
    @memcpy(changed, bytes);
    @memcpy(changed[header_size + 2 * record_size + 16 ..][0..16], changed[header_size + 16 ..][0..16]);
    try std.testing.expectError(error.ConflictingClaim, validate(a, changed, validation_world_size, .{}));
    try expectValidationAgreement(changed);
    @memcpy(changed, bytes);
    const tasks = header_size + 3 * record_size;
    @memcpy(changed[tasks + delivery_size ..][0..8], changed[tasks..][0..8]);
    try std.testing.expectError(error.InvalidWarehouse, validate(a, changed, validation_world_size, .{}));
    try expectValidationAgreement(changed);
}

test "warehouse legacy and idle images retain independent restore validation without pair preflight" {
    const a = std.testing.allocator;
    var state = model.State.init(7, validation_world_size);
    defer state.deinit(a);
    const first = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 1, 1 }), .dirt);
    const second = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 30, 10, 31 }, .{ 1, 1 }), .dirt);
    try state.getPtr(first.identity).?.put(.dirt, 5);
    try state.getPtr(second.identity).?.put(.dirt, 1);
    _ = try state.startDelivery(a, 1, first.identity, second.identity, .dirt, 2);
    const current = try encodeState(a, &state, .{});
    defer a.free(current);
    for ([_]usize{ legacy_record_size, role_record_size, record_size, record_size }, 0..) |warehouse_size, version| {
        const wire_header_size: usize = if (version == 3) header_size else legacy_header_size;
        const bytes = try a.alloc(u8, wire_header_size + 2 * warehouse_size + delivery_size);
        defer a.free(bytes);
        @memcpy(bytes[0..wire_header_size], current[0..wire_header_size]);
        @memcpy(bytes[0..8], ([_][]const u8{ "ZGWARE04", "ZGWARE05", "ZGWARE06", "ZGWARE07" })[version]);
        for (0..2) |index| @memcpy(bytes[wire_header_size + index * warehouse_size ..][0..warehouse_size], current[header_size + index * record_size ..][0..warehouse_size]);
        @memcpy(bytes[wire_header_size + 2 * warehouse_size ..], current[header_size + 2 * record_size ..]);
        try validate(a, bytes, state.world_size, .{});
        try expectValidationAgreement(bytes);
        for (bytes, 0..) |byte, index| {
            for ([_]u8{ 1, 0x80, 0xff }) |mask| {
                bytes[index] = byte ^ mask;
                try expectValidationAgreement(bytes);
            }
            bytes[index] = byte;
        }
        for (1..bytes.len) |cut| try expectValidationAgreement(bytes[0..cut]);
    }
}

test "warehouse streamed validation releases its arrays on allocation failure and fits its exact scratch boundary" {
    const a = std.testing.allocator;
    const bytes = try validationFixture(a);
    defer a.free(bytes);
    try std.testing.checkAllAllocationFailures(a, validate, .{ bytes, validation_world_size, Limits{} });
    const Budget = @import("budget.zig").Budget;
    const required = 3 * (@sizeOf(ValidationWarehouse) + model.claims_module.max_chunks_per_warehouse * @sizeOf(ValidationClaim));
    for ([_]usize{ required - 1, required }) |limit| {
        var meter = Budget.init(a, limit);
        if (limit == required) {
            try validate(meter.allocator(), bytes, validation_world_size, .{});
            try std.testing.expectEqual(required, meter.stats().peak);
            try std.testing.expectEqual(@as(u64, 0), meter.stats().rejections);
        } else {
            try std.testing.expectError(error.OutOfMemory, validate(meter.allocator(), bytes, validation_world_size, .{}));
            try std.testing.expectEqual(@as(u64, 1), meter.stats().rejections);
        }
        try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
    }
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.Capacity, validate(failing.allocator(), bytes, validation_world_size, .{ .max_bytes = bytes.len - 1 }));
    try std.testing.expectError(error.InvalidWarehouse, validate(failing.allocator(), bytes, validation_world_size, .{ .max_warehouses = 2 }));
    try std.testing.expectError(error.InvalidWarehouse, validate(failing.allocator(), bytes, validation_world_size, .{ .max_deliveries = 1 }));
    var empty = model.State.init(7, validation_world_size);
    defer empty.deinit(a);
    const empty_bytes = try encodeState(a, &empty, .{});
    defer a.free(empty_bytes);
    // The production cap does not allocate room for nonexistent tasks.
    try validate(failing.allocator(), empty_bytes, validation_world_size, .{});
    var decoded_empty = try decodeState(failing.allocator(), empty_bytes, validation_world_size, 8, .{});
    defer decoded_empty.deinit(failing.allocator());
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

/// Additional peak beside the frozen and replacement byte images. Encoding's
/// aggregates, target claims and dispatches are freed before its sorted IDs.
/// Store image validation retains warehouse aggregates beside compact task
/// checks or at most eight claim references per warehouse. No live ledger or
/// deadline heap is reconstructed for image validation.
pub fn preparationMemoryBound(bytes: []const u8, limits: Limits) !usize {
    if (bytes.len == 0) return 0;
    var reader: format.Reader = .{ .bytes = bytes };
    const header = try Header.read(&reader, limits);
    return preparationScratchBound(header.warehouse_count, header.delivery_count, header.pair_count);
}

/// Count-only form admits capture before its encoded snapshot is allocated.
pub fn preparationMemoryBoundCounts(warehouses: usize, tasks: usize, limits: Limits) !usize {
    return preparationMemoryBoundCountsWithBalance(warehouses, tasks, 0, limits);
}

pub fn preparationMemoryBoundCountsWithBalance(warehouses: usize, tasks: usize, pairs: usize, limits: Limits) !usize {
    return preparationMemoryBoundCountsWithBalanceAndFood(warehouses, tasks, pairs, 0, limits);
}

pub fn preparationMemoryBoundCountsWithBalanceAndFood(warehouses: usize, tasks: usize, pairs: usize, food_count: usize, limits: Limits) !usize {
    if (warehouses > limits.max_warehouses or tasks > limits.max_deliveries or try encodedSizeWithBalanceAndFood(warehouses, tasks, pairs, food_count) > limits.max_bytes) return error.Capacity;
    return preparationScratchBound(warehouses, tasks, pairs);
}

fn preparationScratchBound(warehouses: usize, tasks: usize, pairs: usize) !usize {
    const aggregate = try std.math.add(usize, try model.validationMemoryBound(warehouses), try std.math.mul(usize, tasks, @max(@sizeOf(construction_jobs.Target), @sizeOf(warehouse_haul_jobs.ValidationDispatch))));
    const encoding = try pairEncoding(warehouses, pairs);
    const sorted_ids = try std.math.add(usize, try std.math.mul(usize, try std.math.add(usize, warehouses, tasks), @sizeOf(u64)), if (encoding.dense) 0 else encoding.bytes);
    const warehouse_aggregates = try std.math.mul(usize, warehouses, @sizeOf(ValidationWarehouse));
    const warehouse_claims = try std.math.mul(usize, warehouses, model.claims_module.max_chunks_per_warehouse * @sizeOf(ValidationClaim));
    const task_checks = try std.math.mul(usize, tasks, @max(@sizeOf(ValidationTarget), @sizeOf(warehouse_haul_jobs.ValidationDispatch)));
    const topology = if (pairs != 0) try balance.Index.memoryBound(warehouses) else 0;
    const image_validation = try std.math.add(usize, warehouse_aggregates, @max(warehouse_claims, task_checks, topology));
    return @max(aggregate, sorted_ids, image_validation);
}

fn balanceFixture(a: std.mem.Allocator, count: usize) !model.State {
    var state = model.State.init(7, .{ 256, 256, 128 });
    errdefer state.deinit(a);
    _ = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 31 }, .{ 5, 5 }), .dirt);
    _ = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 40, 10, 31 }, .{ 5, 5 }), .dirt);
    for (2..count) |index| _ = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ @intCast(10 + index * 10), 50, 31 }, .{ 1, 1 }), .clay);
    state.records.getPtr(1).?.identity.lifetime = 101;
    state.records.getPtr(2).?.identity.lifetime = 202;
    try state.rebuildClaims(a);
    const source = state.records.get(1).?.identity;
    const destination = state.records.get(2).?.identity;
    try state.getPtr(source).?.put(.dirt, 42);
    try state.getPtr(destination).?.put(.dirt, 30);
    _ = try state.startBalancedWarehouseHaulDelivery(a, 1, source, destination, .dirt, 100);
    const event = state.haul_work.peek().?;
    _ = try state.advanceWarehouseHaulEvent(event, event.at);
    state.haul_work.pop();
    return state;
}

fn balanceRoundtrip(a: std.mem.Allocator) !void {
    for ([_]usize{ 2, 12 }) |count| {
        var state = try balanceFixture(a, count);
        defer state.deinit(a);
        try std.testing.expectEqual(@as(u32, 0), state.delivery_state.records.count());
        const bytes = try encodeState(a, &state, .{});
        defer a.free(bytes);
        try std.testing.expectEqual(@as(u8, @intFromBool(count == 2)), bytes[48]);
        try validate(a, bytes, state.world_size, .{});
        var restored = try decodeState(a, bytes, state.world_size, 8, .{});
        defer restored.deinit(a);
        const source = restored.records.get(1).?.identity;
        const destination = restored.records.get(2).?.identity;
        const pair = balance_state.Pair.init(source, destination);
        try std.testing.expectEqual(@as(u64, 101), source.lifetime);
        try std.testing.expectEqual(@as(u64, 202), destination.lifetime);
        try std.testing.expectEqual(balance_state.Direction.first_to_second, restored.activeBalanceDirection(pair).?);
        // The same ten-point gap cannot start an idle pair, but its durable
        // active direction may issue the next one-block departure.
        var idle = try restored.clone(a);
        defer idle.deinit(a);
        idle.balance_state.clearPair(pair);
        if (idle.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, 20_000)) |_| return error.TestUnexpectedResult else |err| {
            if (err == error.OutOfMemory) return err;
            try std.testing.expectEqual(error.BalanceNotReady, err);
        }
        _ = try restored.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, 20_000);
        try std.testing.expectEqual(@as(u32, 1), restored.delivery_state.records.count());
        const changed = idle.getPtr(source).?;
        _ = try changed.setRole(.providing);
        _ = try changed.setRole(.normal);
        const reset = try encodeState(a, &idle, .{});
        defer a.free(reset);
        var reset_state = try decodeState(a, reset, idle.world_size, 9, .{});
        defer reset_state.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), activeBalancePairCount(&reset_state));
    }
}

test "warehouse balance codec preserves active ten point gap without cargo and defaults idle under allocation failure" {
    try balanceRoundtrip(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, balanceRoundtrip, .{});
}

test "warehouse balance encoder validates dangling in-memory direction bits before pair iteration" {
    const a = std.testing.allocator;
    var state = try balanceFixture(a, 2);
    defer state.deinit(a);
    const slot = state.balance_state.slots.get(state.records.get(1).?.identity).?;
    // There are only two endpoints. Iterating this bit before validating it
    // would dereference a nonexistent endpoint instead of rejecting the state.
    state.balance_state.endpoints.items[slot].bits.?.outgoing[0] |= @as(u64, 1) << 63;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.InvalidBalanceState, encodeState(failing.allocator(), &state, .{}));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "warehouse balance sparse and dense images reject invalid directions padding ordinals duplicates and configuration" {
    const a = std.testing.allocator;
    for ([_]usize{ 2, 12 }) |count| {
        var state = try balanceFixture(a, count);
        defer state.deinit(a);
        const bytes = try encodeState(a, &state, .{});
        defer a.free(bytes);
        const changed = try a.dupe(u8, bytes);
        defer a.free(changed);
        const payload = header_size + count * record_size;
        for ([_]u8{ 2, 3, 0x80 }) |raw| {
            changed[payload] = raw;
            if (count == 12 and raw == 2) continue; // Original sparse ordinal 1.
            try expectImageError(error.InvalidBalancePair, changed, state.world_size);
            @memcpy(changed, bytes);
        }
        @memcpy(changed, bytes);
        // Flip the direction while retaining valid canonical endpoints.
        changed[payload] = if (count == 2) 2 else bytes[payload] ^ 1;
        try expectImageError(error.InvalidBalancePair, changed, state.world_size);
        @memcpy(changed, bytes);
        changed[header_size + legacy_record_size] = @backingInt(model.Role.requesting);
        try expectImageError(error.InvalidBalancePair, changed, state.world_size);
        @memcpy(changed, bytes);
        changed[header_size + 37] = 0; // Zero-active endpoint.
        try expectImageError(error.InvalidBalancePair, changed, state.world_size);
        if (count == 12) {
            const duplicate = try a.alloc(u8, bytes.len + 4);
            defer a.free(duplicate);
            @memcpy(duplicate[0..bytes.len], bytes);
            @memcpy(duplicate[bytes.len..], bytes[payload..][0..4]);
            var pos: usize = 49;
            format.put(u32, duplicate, &pos, 2);
            try expectImageError(error.InvalidBalancePair, duplicate, state.world_size);
        }
    }
    try std.testing.expectError(error.Capacity, encodedSizeWithBalance(4096, 0, (try maximumPairs(4096)) + 1));
    try std.testing.expectError(error.Capacity, encodedSizeWithBalance(4097, 0, 0));
}

test "warehouse balance dense reader checks every pair code count and unused tail bit" {
    const header: Header = .{ .has_roles = true, .has_warehouse_hauls = true, .next_id = 6, .revision = 0, .delivery_next_id = 1, .retired_count = 0, .warehouse_count = 5, .delivery_count = 0, .pair_count = 3, .dense_pairs = true, .pair_bytes = 3 };
    const valid = [_]u8{ 1 | 2 << 2, 0, 1 };
    var reader: format.Reader = .{ .bytes = &valid };
    var pairs = try PairReader.init(&reader, header);
    try std.testing.expectEqual(IndexedPair{ .first = 0, .second = 1, .direction = .first_to_second }, (try pairs.next()).?);
    try std.testing.expectEqual(IndexedPair{ .first = 0, .second = 2, .direction = .second_to_first }, (try pairs.next()).?);
    try std.testing.expectEqual(IndexedPair{ .first = 2, .second = 4, .direction = .first_to_second }, (try pairs.next()).?);
    try std.testing.expect(try pairs.next() == null);
    for (0..10) |index| {
        var changed = valid;
        changed[index / 4] |= @as(u8, 3) << @as(u3, @intCast(index % 4 * 2));
        reader = .{ .bytes = &changed };
        pairs = try PairReader.init(&reader, header);
        while (pairs.next()) |value| {
            if (value == null) return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.InvalidBalancePair, err);
    }
    for (4..8) |bit| {
        var changed = valid;
        changed[2] |= @as(u8, 1) << @as(u3, @intCast(bit));
        reader = .{ .bytes = &changed };
        try std.testing.expectError(error.InvalidBalancePair, PairReader.init(&reader, header));
    }
    var changed_header = header;
    changed_header.pair_count = 2;
    reader = .{ .bytes = &valid };
    pairs = try PairReader.init(&reader, changed_header);
    _ = try pairs.next();
    _ = try pairs.next();
    try std.testing.expectError(error.InvalidBalancePair, pairs.next());
}

test "warehouse balance capture bounds all participating endpoints without enumerating idle pairs" {
    const Budget = @import("budget.zig").Budget;
    var meter = Budget.init(std.testing.allocator, 128 * 1024 * 1024);
    const a = meter.allocator();
    {
        var state = model.State.init(11, .{ 2048, 2048, 2048 });
        defer state.deinit(a);
        var identities: [4096]model.Identity = undefined;
        for (&identities, 0..) |*identity, index| {
            const minimum: model.Cell = .{ @intCast(31 + index % 16 * 64), @intCast(31 + index / 16 % 16 * 64), @intCast(31 + index / 256 * 64) };
            const record = try state.register(a, try model.Geometry.fromMinimum(state.world_size, minimum, .{ 5, 5 }), .dirt);
            identity.* = record.identity;
            try state.getPtr(record.identity).?.put(.dirt, if (index % 2 == 0) 41 else 31);
        }
        for (0..identities.len / 2) |index| try state.restoreBalancePair(a, balance_state.Pair.init(identities[index * 2], identities[index * 2 + 1]), .first_to_second);
        try std.testing.expectEqual(@as(usize, 2048), activeBalancePairCount(&state));
        const retained = meter.stats().used;
        meter.peak.store(retained, .release);
        const encode_start = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
        const bytes = try encodeState(a, &state, .{});
        defer a.free(bytes);
        const encode_ns = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds - encode_start;
        const replacement = try a.dupe(u8, bytes);
        defer a.free(replacement);
        const validate_start = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
        try validate(a, bytes, state.world_size, .{});
        const validate_ns = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds - validate_start;
        const transient = meter.stats().peak - retained;
        const admitted = 2 * bytes.len + try preparationMemoryBound(bytes, .{});
        try std.testing.expectEqual(@as(usize, 254_005), bytes.len);
        try std.testing.expectEqual(@as(u8, 0), bytes[48]);
        try std.testing.expect(transient <= admitted);
        std.debug.print("\nwarehouse balance capacity warehouses=4096 pairs=2048 encoded_bytes={d} native_retained_bytes={d} pair_owned_bound_bytes={d} capture_peak_bytes={d} admitted_capture_bytes={d} encode_cpu_ms={d:.3} validate_cpu_ms={d:.3}\n", .{ bytes.len, retained, state.balance_state.estimatedOwnedBytes(), transient, admitted, @as(f64, @floatFromInt(encode_ns)) / 1e6, @as(f64, @floatFromInt(validate_ns)) / 1e6 });
    }
    try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
    try std.testing.expectEqual(@as(u64, 0), meter.stats().rejections);
}

test "warehouse historical 4096 capture and validation stay within their transient bound" {
    const Budget = @import("budget.zig").Budget;
    var meter = Budget.init(std.testing.allocator, 128 * 1024 * 1024);
    const a = meter.allocator();
    {
        var state = model.State.init(11, .{ 2048, 2048, 2048 });
        const limits: Limits = .{ .max_deliveries = 4096, .max_bytes = 2 * 1024 * 1024 };
        state.delivery_state.record_limit = limits.max_deliveries;
        defer state.deinit(a);
        var identities: [4096]model.Identity = undefined;
        for (&identities, 0..) |*identity, index| {
            const minimum: model.Cell = .{ @intCast(31 + index % 16 * 64), @intCast(31 + index / 16 % 16 * 64), @intCast(31 + index / 256 * 64) };
            const record = try state.register(a, try model.Geometry.fromMinimum(state.world_size, minimum, .{ 5, 5 }), .dirt);
            identity.* = record.identity;
            try state.getPtr(record.identity).?.put(.dirt, 2);
        }
        for (identities, 0..) |identity, index| {
            _ = try state.startDelivery(a, index + 1, identity, identities[(index + 1) % identities.len], .dirt, 1);
        }
        const retained = meter.stats().used;
        meter.peak.store(retained, .release);
        const encoded = try encodeState(a, &state, limits);
        defer a.free(encoded);
        const encoding_peak = meter.stats().peak - retained;
        // Capture owns one frozen byte image while Store prepares its immutable
        // replacement and validates the image without rebuilding live jobs.
        const replacement = try a.dupe(u8, encoded);
        defer a.free(replacement);
        try validate(a, encoded, state.world_size, limits);
        const transient = meter.stats().peak - retained;
        const admitted = 2 * encoded.len + try preparationMemoryBound(encoded, limits);
        try std.testing.expect(transient <= admitted);
        try std.testing.expectEqual(@as(usize, 745525), encoded.len);
        std.debug.print("\nwarehouse capture capacity retained_bytes={d} encoded_bytes={d} encoding_peak_extra_bytes={d} validation_peak_extra_bytes={d} admitted_extra_bytes={d}\n", .{ retained, encoded.len, encoding_peak, transient, admitted });
    }
    try std.testing.expectEqual(@as(usize, 0), meter.stats().used);
    try std.testing.expectEqual(@as(u64, 0), meter.stats().rejections);
}

test "warehouse production worldwide capacity admits exactly and restores within unchanged save bounds" {
    const Budget = @import("budget.zig").Budget;
    const limits: Limits = .{};
    const world_size: [3]u32 = .{ 2048, 2048, 2048 };
    try std.testing.expectEqual(@as(usize, 4096), limits.max_warehouses);
    try std.testing.expectEqual(@as(usize, 131_072), limits.max_deliveries);
    try std.testing.expectEqual(@as(usize, 16_236_597), try encodedSize(limits.max_warehouses, limits.max_deliveries));
    const maximum_pairs = try maximumPairs(limits.max_warehouses);
    try std.testing.expectEqual(@as(usize, 18_333_237), try encodedSizeWithBalance(limits.max_warehouses, limits.max_deliveries, maximum_pairs));
    try std.testing.expectEqual(@as(usize, 541_131), limits.max_bytes - try encodedSizeWithBalance(limits.max_warehouses, limits.max_deliveries, maximum_pairs));
    const maximum_capture = 2 * try encodedSizeWithBalance(limits.max_warehouses, limits.max_deliveries, maximum_pairs) + try preparationMemoryBoundCountsWithBalance(limits.max_warehouses, limits.max_deliveries, maximum_pairs, limits);
    try std.testing.expect(maximum_capture < (@import("coordinator.zig").Limits{}).working_bytes);
    // This is an allocation meter for the test, not a production budget change.
    var meter = Budget.init(std.testing.allocator, 128 * 1024 * 1024);
    const a = meter.allocator();
    const encoded = block: {
        var state = model.State.init(11, world_size);
        defer state.deinit(a);
        try std.testing.expectEqual(limits.max_deliveries, state.delivery_state.record_limit);
        try std.testing.expectEqual(@as(usize, 0), state.estimatedOwnedBytes());
        var identities: [4096]model.Identity = undefined;
        for (&identities, 0..) |*identity, index| {
            const minimum: model.Cell = .{ @intCast(31 + index % 16 * 64), @intCast(31 + index / 16 % 16 * 64), @intCast(31 + index / 256 * 64) };
            const record = try state.register(a, try model.Geometry.fromMinimum(world_size, minimum, .{ 5, 5 }), .dirt);
            identity.* = record.identity;
            try state.getPtr(record.identity).?.put(.dirt, 33);
        }
        for (0..limits.max_deliveries) |index| {
            const source = index % identities.len;
            _ = try state.startWarehouseHaulDelivery(a, index + 1, identities[source], identities[(source + 1) % identities.len], .dirt, index / identities.len * warehouse_haul_jobs.dispatch_interval_ms);
        }
        const source_before = state.get(identities[0]).?;
        const destination_before = state.get(identities[1]).?;
        const revision_before = state.revision;
        const next_id = state.delivery_state.next_id;
        try std.testing.expectError(error.Busy, state.startDelivery(a, next_id, identities[0], identities[1], .dirt, 1));
        try std.testing.expectEqual(next_id, state.delivery_state.next_id);
        try std.testing.expectEqual(revision_before, state.revision);
        try std.testing.expectEqualDeep(source_before, state.get(identities[0]).?);
        try std.testing.expectEqualDeep(destination_before, state.get(identities[1]).?);
        // A completed younger ID releases one slot immediately at the ceiling.
        const event = state.haul_work.peek().?;
        _ = try state.advanceWarehouseHaulEvent(event, event.at);
        state.haul_work.pop();
        _ = try state.startWarehouseHaulDelivery(a, next_id, identities[0], identities[1], .dirt, 32_000);
        try std.testing.expectEqual(@as(u64, 1), state.delivery_state.retired_count);
        try state.validate(a);
        const allocations_before_parking = meter.stats().allocations;
        while (state.haul_work.peek()) |pending| {
            state.haul_work.pop();
            state.haul_work.park(pending, state.revision);
        }
        try std.testing.expectEqual(limits.max_deliveries, state.haul_work.parked.len);
        try std.testing.expectEqual(allocations_before_parking, meter.stats().allocations);

        const retained = meter.stats().used;
        meter.peak.store(retained, .release);
        const bytes = try encodeState(a, &state, limits);
        errdefer a.free(bytes);
        const replacement = try a.dupe(u8, bytes);
        defer a.free(replacement);
        try validate(a, bytes, world_size, limits);
        const transient = meter.stats().peak - retained;
        const admitted = 2 * bytes.len + try preparationMemoryBound(bytes, limits);
        try std.testing.expect(transient <= admitted);
        try std.testing.expect(admitted < (@import("coordinator.zig").Limits{}).working_bytes);
        try std.testing.expectError(error.Capacity, preparationMemoryBoundCounts(limits.max_warehouses, limits.max_deliveries + 1, limits));
        try std.testing.expectError(error.Capacity, encodeState(a, &state, .{ .max_bytes = bytes.len - 1 }));
        std.debug.print("\nwarehouse production capacity live={d} warehouses={d} native_retained_bytes={d} native_estimate_bytes={d} encoded_bytes={d} transient_peak_bytes={d} admitted_transient_bytes={d} save_working_limit_bytes={d}\n", .{
            state.delivery_state.records.count(), state.records.count(), retained, state.estimatedOwnedBytes(), bytes.len, transient, admitted, (@import("coordinator.zig").Limits{}).working_bytes,
        });
        break :block bytes;
    };
    defer a.free(encoded);
    const restore_baseline = meter.stats().used;
    meter.peak.store(restore_baseline, .release);
    var restored = try decodeState(a, encoded, world_size, 22, .{});
    defer restored.deinit(a);
    const restore_retained = meter.stats().used - restore_baseline;
    try std.testing.expect(restore_retained <= restored.estimatedOwnedBytes() + 128);
    try std.testing.expectEqual(limits.max_deliveries, restored.delivery_state.record_limit);
    try std.testing.expectEqual(@as(u32, limits.max_deliveries), restored.delivery_state.records.count());
    try std.testing.expectEqual(limits.max_deliveries, restored.haul_work.deadlines.items.len);
    try std.testing.expectEqual(@as(usize, 0), restored.haul_work.parked.len);
    try std.testing.expect(restored.haul_work.parked.buffer.len >= limits.max_deliveries);
    std.debug.print("\nwarehouse production restore native_retained_bytes={d} native_estimate_bytes={d} peak_extra_bytes={d} heap_capacity={d} parked_capacity={d}\n", .{ restore_retained, restored.estimatedOwnedBytes(), meter.stats().peak - restore_baseline, restored.haul_work.deadlines.capacity, restored.haul_work.parked.buffer.len });
    try std.testing.expectEqual(@as(u64, limits.max_deliveries + 2), restored.delivery_state.next_id);
    try std.testing.expectEqual(@as(u64, 1), restored.delivery_state.retired_count);
    var stock: u64 = 0;
    var incoming: u64 = 0;
    var obligations: u64 = 0;
    var records = restored.records.valueIterator();
    while (records.next()) |record| {
        stock += record.stock;
        incoming += record.incoming;
        obligations += record.obligations;
    }
    try std.testing.expectEqual(@as(u64, 4096 * 33), stock + incoming);
    try std.testing.expectEqual(@as(u64, limits.max_deliveries), incoming);
    try std.testing.expectEqual(@as(u64, 2 * limits.max_deliveries), obligations);
    try std.testing.expectEqual(@as(u64, 0), meter.stats().rejections);
}
