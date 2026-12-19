//! Maps authoritative or predicted food quantities to container appearance.
const food = @import("food.zig");
const FoodContainerDraw = @import("engine").voxel_chunk.FoodContainerDraw;

const units_per_level = food.units_per_crate / 10;

pub fn fillLevel(units: food.Units) u4 {
    return @intCast(@min(10, (units.count() +| (units_per_level - 1)) / units_per_level));
}

/// Baskets remain drawable when empty. A crate at zero no longer has a model.
pub fn placedFill(draw: FoodContainerDraw, now: food.Tick) ?u4 {
    if (draw.material == .basket) return fillLevel(.init(draw.units));
    const item: food.CrateState = .{
        .crate = .{ .units = .init(draw.units) },
        .settled_tick = @fromBackingInt(draw.settled_tick),
    };
    const current = item.project(now) orelse return null;
    return fillLevel(current.crate.units);
}

test "food crate fill has ten nonempty levels and projects between surface updates" {
    const expectEqual = @import("std").testing.expectEqual;
    try expectEqual(0, fillLevel(.zero));
    for (1..11) |level| {
        const upper: u32 = @intCast(level * units_per_level);
        try expectEqual(@as(u4, @intCast(level)), fillLevel(.init(upper)));
        try expectEqual(@as(u4, @intCast(level)), fillLevel(.init(upper - units_per_level + 1)));
    }
    var draw: FoodContainerDraw = .{ .coords = .{ 0, 0, 0 }, .material = .food_crate, .units = 151, .settled_tick = 3 };
    try expectEqual(@as(?u4, 2), placedFill(draw, @fromBackingInt(4)));
    // Reconciliation with an authoritative sample at tick four preserves the level.
    draw.units = 101;
    draw.settled_tick = 4;
    try expectEqual(@as(?u4, 2), placedFill(draw, @fromBackingInt(4)));
    try expectEqual(@as(?u4, 1), placedFill(draw, @fromBackingInt(5)));
    try expectEqual(@as(?u4, null), placedFill(draw, @fromBackingInt(7)));
    draw.material = .basket;
    draw.units = 0;
    try expectEqual(@as(?u4, 0), placedFill(draw, @fromBackingInt(7)));
}
