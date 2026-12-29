//! Material capability for one quarry extraction followed by warehouse delivery.
const std = @import("std");
const BlockType = @import("engine").voxel_chunk.BlockType;
const timing = @import("extraction_timing.zig");

pub const Outcome = struct {
    material: BlockType,
    extraction_seconds: f64,
};

/// A configured duration alone does not grant removal or cargo eligibility.
/// Destination availability and demand are checked when work starts, not here.
pub fn forSource(source: BlockType) ?Outcome {
    // Quantity-bearing crates are recoverable by hand only.
    if (source == .food_crate) return null;
    const material = switch (source.miningPolicy()) {
        .yields => |material| material,
        .forbidden, .remove_without_item => return null,
    };
    if (!material.canStoreAsWarehouseBlock()) return null;
    const seconds = timing.npcSeconds(source) orelse return null;
    if (!std.math.isFinite(seconds) or seconds <= 0) return null;
    return .{ .material = material, .extraction_seconds = seconds };
}

test "quarry outcomes retain mining conversions and source material duration" {
    const Case = struct { source: BlockType, material: BlockType };
    for ([_]Case{
        .{ .source = .stone, .material = .crushed_stone },
        .{ .source = .tree_trunk, .material = .tree_trunk },
        .{ .source = .grass, .material = .dirt },
        .{ .source = .custom, .material = .country_road_adaptive },
        .{ .source = .metal_ore, .material = .metal_ore },
        .{ .source = .limestone, .material = .limestone },
        .{ .source = .clay, .material = .clay },
        .{ .source = .coal, .material = .coal },
        .{ .source = .cement, .material = .cement },
        .{ .source = .plain_concrete, .material = .plain_concrete },
        .{ .source = .basket, .material = .basket },
    }) |case| {
        const outcome = forSource(case.source).?;
        try std.testing.expectEqual(case.material, outcome.material);
        try std.testing.expectEqual(timing.npcSeconds(case.source).?, outcome.extraction_seconds);
    }
}

test "quarry outcomes reject living wood, no-item clearing, non-cargo yields, and immutable sources" {
    for ([_]BlockType{ .living_trunk, .leaves, .water, .deeprock, .packed_dirt, .none, .food_crate, .sapling }) |source| {
        try std.testing.expectEqual(null, forSource(source));
    }
}
