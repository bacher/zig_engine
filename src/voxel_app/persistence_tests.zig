// Keep shared generation settings within the test module's import root.
test {
    _ = @import("persistence/tests.zig");
    _ = @import("persistence/warehouses.zig");
    _ = @import("persistence/extraction_zones.zig");
    _ = @import("persistence/food.zig");
    _ = @import("persistence/gatherers.zig");
}

test "player inventory save eligibility matches every carried material capability" {
    const std = @import("std");
    const format = @import("persistence/format.zig");
    const BlockType = @import("engine").voxel_chunk.BlockType;
    for (std.enums.values(BlockType)) |material| {
        const player: format.Player = .{
            .id = 1,
            .feet = .{ 0, 0, 0 },
            .yaw = 0,
            .pitch = 0,
            .inventory = @backingInt(material),
            .crate = if (material == .food_crate) .{ .crate = .{ .units = .init(651) }, .settled_tick = .zero } else null,
        };
        const bytes = try std.testing.allocator.alloc(u8, format.encodedPlayerSize(player));
        defer std.testing.allocator.free(bytes);
        if (material.canCarryInInventory()) {
            try format.writePlayer(player, bytes);
            try std.testing.expectEqualDeep(player, try format.decodePlayer(bytes));
        } else {
            try std.testing.expectError(error.InvalidFormat, format.writePlayer(player, bytes));
        }
    }
}
