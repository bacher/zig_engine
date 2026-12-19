//! Versioned field encodings for food in player, chunk, warehouse and delivery
//! records. The enclosing record supplies its identity, geometry and capture time.
const std = @import("std");
const food = @import("../food.zig");
const format = @import("format.zig");

const item_version = 1;
const storage_version = 1;
const cargo_version = 1;
pub const item_size = 12;
pub const placed_item_size = item_size + @sizeOf(u64);
pub const storage_size = 18;
pub const cargo_size = 17;
pub const Error = format.Error || error{ InvalidFoodItem, InvalidFoodStorage, InvalidFoodCargo };

fn validateItem(item: food.CrateState, captured_tick: food.Tick) Error!void {
    if (!item.crate.isValid() or @backingInt(item.settled_tick) > @backingInt(captured_tick)) return error.InvalidFoodItem;
}

pub fn encodeItem(item: food.CrateState, captured_tick: food.Tick) Error![item_size]u8 {
    try validateItem(item, captured_tick);
    var bytes: [item_size]u8 = undefined;
    var pos: usize = 0;
    format.put(u16, &bytes, &pos, item_version);
    format.put(u16, &bytes, &pos, @intCast(item.crate.units.count()));
    format.put(u64, &bytes, &pos, @backingInt(item.settled_tick));
    std.debug.assert(pos == bytes.len);
    return bytes;
}

pub fn readItem(reader: *format.Reader, captured_tick: food.Tick) Error!food.CrateState {
    if (try reader.int(u16) != item_version) return error.UnsupportedVersion;
    const item: food.CrateState = .{
        .crate = .{ .units = .init(try reader.int(u16)) },
        .settled_tick = @fromBackingInt(try reader.int(u64)),
    };
    // An overdue crate can survive in a saved row awaiting its expiry transition.
    try validateItem(item, captured_tick);
    return item;
}

pub const PlacedItem = struct {
    item: food.CrateState,
    /// The committed chunk revision that placed this crate at the enclosing cell.
    lifetime: u64,
};

fn validateLifetime(lifetime: u64, chunk_revision: u64) Error!void {
    if (lifetime == 0 or lifetime > chunk_revision) return error.InvalidFoodItem;
}

pub fn encodePlacedItem(placed: PlacedItem, captured_tick: food.Tick, chunk_revision: u64) Error![placed_item_size]u8 {
    try validateLifetime(placed.lifetime, chunk_revision);
    var bytes: [placed_item_size]u8 = undefined;
    bytes[0..item_size].* = try encodeItem(placed.item, captured_tick);
    std.mem.writeInt(u64, bytes[item_size..], placed.lifetime, .little);
    return bytes;
}

pub fn readPlacedItem(reader: *format.Reader, captured_tick: food.Tick, chunk_revision: u64) Error!PlacedItem {
    const item = try readItem(reader, captured_tick);
    const lifetime = try reader.int(u64);
    try validateLifetime(lifetime, chunk_revision);
    return .{ .item = item, .lifetime = lifetime };
}

pub const Storage = struct {
    stock: food.WarehouseStock,
    incoming: food.Units,
};

fn validateStorage(storage: Storage, captured_tick: food.Tick, capacity: food.WarehouseCapacity, other_commitments: food.Units) Error!void {
    if (!capacity.isValid() or @backingInt(storage.stock.settled_tick) > @backingInt(captured_tick)) return error.InvalidFoodStorage;
    // Changing active pallets cannot invalidate stock or an accepted reservation.
    const physical = capacity.physical().count();
    if (@as(u64, storage.stock.units.count()) + storage.incoming.count() + other_commitments.count() > physical) return error.InvalidFoodStorage;
}

pub fn encodeStorage(storage: Storage, captured_tick: food.Tick, capacity: food.WarehouseCapacity, other_commitments: food.Units) Error![storage_size]u8 {
    try validateStorage(storage, captured_tick, capacity, other_commitments);
    var bytes: [storage_size]u8 = undefined;
    var pos: usize = 0;
    format.put(u16, &bytes, &pos, storage_version);
    format.put(u32, &bytes, &pos, storage.stock.units.count());
    format.put(u64, &bytes, &pos, @backingInt(storage.stock.settled_tick));
    format.put(u32, &bytes, &pos, storage.incoming.count());
    std.debug.assert(pos == bytes.len);
    return bytes;
}

pub fn readStorage(reader: *format.Reader, captured_tick: food.Tick, capacity: food.WarehouseCapacity, other_commitments: food.Units) Error!Storage {
    if (try reader.int(u16) != storage_version) return error.UnsupportedVersion;
    const stored: Storage = .{
        .stock = .{
            .units = .init(try reader.int(u32)),
            .settled_tick = @fromBackingInt(try reader.int(u64)),
        },
        .incoming = .init(try reader.int(u32)),
    };
    try validateStorage(stored, captured_tick, capacity, other_commitments);
    return stored;
}

pub const Cargo = struct {
    intended: food.Crate,
    payment: food.Payment,
    /// The acceptance-time rule, independent of later role changes.
    threshold: food.Threshold,
};

pub const CargoContext = struct {
    captured_at: food.Time,
    departure: food.Time,
    scheduled_arrival: food.Time,
    /// Recompute from the enclosing delivery's validated endpoints.
    travel: food.Travel,
};

fn projectCargo(cargo: Cargo, context: CargoContext) Error!food.Shipment {
    if (!context.captured_at.isValid() or food.Time.order(context.departure, context.captured_at) == .gt or
        cargo.payment.cost != context.travel.cost) return error.InvalidFoodCargo;
    const predicted_arrival = context.travel.arrival(context.departure) catch return error.InvalidFoodCargo;
    if (food.Time.order(predicted_arrival, context.scheduled_arrival) != .eq) return error.InvalidFoodCargo;
    const shipment = food.Shipment.project(cargo.intended, cargo.payment, context.departure, context.scheduled_arrival) catch return error.InvalidFoodCargo;
    if (!shipment.admits(cargo.threshold)) return error.InvalidFoodCargo;
    return shipment;
}

pub fn encodeCargo(cargo: Cargo, context: CargoContext) Error![cargo_size]u8 {
    _ = try projectCargo(cargo, context);
    var bytes: [cargo_size]u8 = undefined;
    var pos: usize = 0;
    format.put(u16, &bytes, &pos, cargo_version);
    format.put(u16, &bytes, &pos, @intCast(cargo.intended.units.count()));
    format.put(u32, &bytes, &pos, cargo.payment.cost.count());
    format.put(u32, &bytes, &pos, cargo.payment.external.count());
    format.put(u32, &bytes, &pos, cargo.payment.receiver.count());
    format.put(u8, &bytes, &pos, @backingInt(cargo.threshold));
    std.debug.assert(pos == bytes.len);
    return bytes;
}

pub const RestoredCargo = struct {
    cargo: Cargo,
    /// The enclosing delivery uses the edible arrival to reconcile its reservation.
    shipment: food.Shipment,
};

pub fn readCargo(reader: *format.Reader, context: CargoContext) Error!RestoredCargo {
    if (try reader.int(u16) != cargo_version) return error.UnsupportedVersion;
    const cargo: Cargo = .{
        .intended = .{ .units = .init(try reader.int(u16)) },
        .payment = .{
            .cost = .init(try reader.int(u32)),
            .external = .init(try reader.int(u32)),
            .receiver = .init(try reader.int(u32)),
        },
        .threshold = std.enums.fromInt(food.Threshold, try reader.int(u8)) orelse return error.InvalidFoodCargo,
    };
    return .{ .cargo = cargo, .shipment = try projectCargo(cargo, context) };
}

test "food item codec rejects malformed quantities anchors versions and placement lifetimes" {
    const capture: food.Tick = .at(.{ .milliseconds = 60_000 });
    const item: food.CrateState = .{ .crate = try .init(.init(51)), .settled_tick = .at(.{ .milliseconds = 29_999 }) };
    const bytes = try encodeItem(item, capture);
    var reader: format.Reader = .{ .bytes = &bytes };
    try std.testing.expectEqualDeep(item, try readItem(&reader, capture));
    try reader.done();

    for (0..bytes.len) |size| {
        reader = .{ .bytes = bytes[0..size] };
        try std.testing.expectError(error.InvalidFormat, readItem(&reader, capture));
    }
    for ([_]u16{ 0, 1001, std.math.maxInt(u16) }) |units| {
        var invalid = bytes;
        std.mem.writeInt(u16, invalid[2..4], units, .little);
        reader = .{ .bytes = &invalid };
        try std.testing.expectError(error.InvalidFoodItem, readItem(&reader, capture));
    }
    var wrong_version = bytes;
    std.mem.writeInt(u16, wrong_version[0..2], item_version + 1, .little);
    reader = .{ .bytes = &wrong_version };
    try std.testing.expectError(error.UnsupportedVersion, readItem(&reader, capture));
    var future = bytes;
    std.mem.writeInt(u64, future[4..12], @backingInt(capture) + 1, .little);
    reader = .{ .bytes = &future };
    try std.testing.expectError(error.InvalidFoodItem, readItem(&reader, capture));

    const placed: PlacedItem = .{ .item = item, .lifetime = 6 };
    const placed_bytes = try encodePlacedItem(placed, capture, 7);
    reader = .{ .bytes = &placed_bytes };
    try std.testing.expectEqualDeep(placed, try readPlacedItem(&reader, capture, 7));
    try reader.done();
    for ([_]u64{ 0, 8 }) |lifetime| {
        var invalid = placed_bytes;
        std.mem.writeInt(u64, invalid[item_size..], lifetime, .little);
        reader = .{ .bytes = &invalid };
        try std.testing.expectError(error.InvalidFoodItem, readPlacedItem(&reader, capture, 7));
        try std.testing.expectError(error.InvalidFoodItem, encodePlacedItem(.{ .item = item, .lifetime = lifetime }, capture, 7));
    }
}

test "food storage codec uses wide unit counts and validates physical commitments" {
    const capacity: food.WarehouseCapacity = .{ .physical_pallets = 25, .active_pallets = 0 };
    const capture: food.Tick = .at(.{ .milliseconds = 90_000 });
    const storage: Storage = .{
        .stock = .{ .units = .init(149_000), .settled_tick = capture },
        .incoming = .init(1000),
    };
    const bytes = try encodeStorage(storage, capture, capacity, .zero);
    var reader: format.Reader = .{ .bytes = &bytes };
    try std.testing.expectEqualDeep(storage, try readStorage(&reader, capture, capacity, .zero));
    try reader.done();

    for (0..bytes.len) |size| {
        reader = .{ .bytes = bytes[0..size] };
        try std.testing.expectError(error.InvalidFormat, readStorage(&reader, capture, capacity, .zero));
    }
    var future = bytes;
    std.mem.writeInt(u64, future[6..14], @backingInt(capture) + 1, .little);
    reader = .{ .bytes = &future };
    try std.testing.expectError(error.InvalidFoodStorage, readStorage(&reader, capture, capacity, .zero));
    var oversubscribed = bytes;
    std.mem.writeInt(u32, oversubscribed[14..18], std.math.maxInt(u32), .little);
    reader = .{ .bytes = &oversubscribed };
    try std.testing.expectError(error.InvalidFoodStorage, readStorage(&reader, capture, capacity, .zero));
    reader = .{ .bytes = &bytes };
    try std.testing.expectError(error.InvalidFoodStorage, readStorage(&reader, capture, capacity, .init(1)));
    reader = .{ .bytes = &bytes };
    try std.testing.expectError(error.InvalidFoodStorage, readStorage(&reader, capture, .{ .physical_pallets = 26, .active_pallets = 0 }, .zero));
    var wrong_version = bytes;
    std.mem.writeInt(u16, wrong_version[0..2], storage_version + 1, .little);
    reader = .{ .bytes = &wrong_version };
    try std.testing.expectError(error.UnsupportedVersion, readStorage(&reader, capture, capacity, .zero));
}

test "food cargo codec validates the tariff schedule and historical receiver gain" {
    const context: CargoContext = .{
        .captured_at = .{ .milliseconds = 100_000 },
        .departure = .{ .milliseconds = 30_000, .sub_ms_ns = 27 },
        .scheduled_arrival = .{ .milliseconds = 90_000, .sub_ms_ns = 27 },
        .travel = try .fromDisplacement(0, 60),
    };
    const cargo: Cargo = .{
        .intended = try .init(.init(500)),
        .payment = .{ .cost = .init(600), .external = .init(600), .receiver = .init(399) },
        .threshold = .one_third,
    };
    const bytes = try encodeCargo(cargo, context);
    var reader: format.Reader = .{ .bytes = &bytes };
    const restored = try readCargo(&reader, context);
    try reader.done();
    try std.testing.expectEqualDeep(cargo, restored.cargo);
    try std.testing.expectEqual(400, restored.shipment.delivered.?.units.count());

    for (0..bytes.len) |size| {
        reader = .{ .bytes = bytes[0..size] };
        try std.testing.expectError(error.InvalidFormat, readCargo(&reader, context));
    }
    const invalid_fields = [_]struct { offset: usize, value: u32 }{
        .{ .offset = 4, .value = 599 }, // Tariff.
        .{ .offset = 8, .value = 601 }, // Outside payment.
        .{ .offset = 12, .value = 400 }, // Receiver gain.
    };
    for (invalid_fields) |field| {
        var invalid = bytes;
        std.mem.writeInt(u32, invalid[field.offset..][0..4], field.value, .little);
        reader = .{ .bytes = &invalid };
        try std.testing.expectError(error.InvalidFoodCargo, readCargo(&reader, context));
    }
    var invalid = bytes;
    invalid[16] = @backingInt(food.Threshold.majority);
    reader = .{ .bytes = &invalid };
    try std.testing.expectError(error.InvalidFoodCargo, readCargo(&reader, context));
    invalid[16] = 2;
    reader = .{ .bytes = &invalid };
    try std.testing.expectError(error.InvalidFoodCargo, readCargo(&reader, context));
    invalid = bytes;
    std.mem.writeInt(u16, invalid[0..2], cargo_version + 1, .little);
    reader = .{ .bytes = &invalid };
    try std.testing.expectError(error.UnsupportedVersion, readCargo(&reader, context));

    var wrong_context = context;
    wrong_context.scheduled_arrival.sub_ms_ns -= 1;
    reader = .{ .bytes = &bytes };
    try std.testing.expectError(error.InvalidFoodCargo, readCargo(&reader, wrong_context));
    wrong_context = context;
    wrong_context.captured_at = .{ .milliseconds = 29_999 };
    try std.testing.expectError(error.InvalidFoodCargo, encodeCargo(cargo, wrong_context));
}

test "food fields reload at one world time with late arrival and separate boundary decay" {
    const capture: food.Time = .{ .milliseconds = 90_000, .sub_ms_ns = 790 };
    const clock_bytes = format.encodeGlobal(capture);
    const capacity: food.WarehouseCapacity = .{ .physical_pallets = 1, .active_pallets = 0 };
    const hand: food.CrateState = .{ .crate = try .init(.init(151)), .settled_tick = .zero };
    const placed: PlacedItem = .{ .item = .{ .crate = try .init(.init(51)), .settled_tick = .zero }, .lifetime = 26 };
    const storage: Storage = .{ .stock = .{ .units = .init(1001) }, .incoming = .init(900) };
    const cargo: Cargo = .{
        .intended = try .init(.init(1000)),
        .payment = .{ .cost = .init(200), .external = .init(200) },
        .threshold = .majority,
    };
    const context: CargoContext = .{
        .captured_at = capture,
        .departure = .{ .milliseconds = 10_000 },
        .scheduled_arrival = .{ .milliseconds = 60_000 },
        .travel = try .fromDisplacement(100, 0),
    };
    const hand_bytes = try encodeItem(hand, .at(capture));
    const placed_bytes = try encodePlacedItem(placed, .at(capture), 31);
    const stock_bytes = try encodeStorage(storage, .at(capture), capacity, .zero);
    const cargo_bytes = try encodeCargo(cargo, context);
    for (0..2) |_| {
        const restored_time = try format.decodeGlobal(&clock_bytes);
        try std.testing.expectEqualDeep(capture, restored_time);
        const tick: food.Tick = .at(restored_time);

        var reader: format.Reader = .{ .bytes = &hand_bytes };
        const restored_hand = try readItem(&reader, tick);
        try std.testing.expectEqualDeep(hand, restored_hand);
        try std.testing.expectEqual(1, restored_hand.project(tick).?.crate.units.count());

        reader = .{ .bytes = &placed_bytes };
        const restored_placed = try readPlacedItem(&reader, tick, 31);
        try std.testing.expectEqualDeep(placed, restored_placed);
        try std.testing.expectEqual(null, restored_placed.item.project(tick));

        var restored_context = context;
        restored_context.captured_at = restored_time;
        reader = .{ .bytes = &cargo_bytes };
        const restored_cargo = try readCargo(&reader, restored_context);
        reader = .{ .bytes = &stock_bytes };
        const restored_storage = try readStorage(&reader, tick, capacity, .zero);
        try std.testing.expectEqualDeep(storage, restored_storage);
        const arrival_units = restored_cargo.shipment.delivered.?.units;
        try std.testing.expectEqual(restored_storage.incoming, arrival_units);

        // At 60 s, existing stock and arriving cargo each have 900 left.
        // Once they merge, the repacked stock at 90 s loses 100.
        var stock_at_arrival = restored_storage.stock.project(.at(restored_context.scheduled_arrival));
        try std.testing.expectEqual(900, stock_at_arrival.units.count());
        stock_at_arrival.units = .init(stock_at_arrival.units.count() + arrival_units.count());
        try std.testing.expectEqual(1700, stock_at_arrival.project(tick).units.count());
    }
}
