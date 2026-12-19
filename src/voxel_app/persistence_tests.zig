// Keep shared generation settings within the test module's import root.
test {
    _ = @import("persistence/tests.zig");
    _ = @import("persistence/warehouses.zig");
    _ = @import("persistence/extraction_zones.zig");
    _ = @import("persistence/food.zig");
}

test "player inventory save eligibility matches every carried material capability" {
    const std = @import("std");
    const format = @import("persistence/format.zig");
    const BlockType = @import("engine").voxel_chunk.BlockType;
    for (std.enums.values(BlockType)) |material| {
        const player: format.Player = .{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .inventory = @backingInt(material) };
        if (material.canCarryInInventory()) {
            const bytes = try format.encodePlayer(player);
            try std.testing.expectEqual(player.inventory, (try format.decodePlayer(&bytes)).inventory);
        } else {
            try std.testing.expectError(error.InvalidFormat, format.encodePlayer(player));
        }
    }
}
