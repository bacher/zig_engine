//! Timing for ordinary material extraction and whole-tree felling.
const std = @import("std");
const BlockType = @import("engine").voxel_chunk.BlockType;

pub const base_player_seconds: f64 = 3;
pub const npc_duration_multiplier: f64 = 3;
pub const player_felling_seconds: f64 = 10;
pub const npc_felling_seconds: f64 = npc_duration_multiplier * player_felling_seconds;

/// Timing is independent of mining eligibility and describes the source before
/// any yield conversion. Configuring a duration does not permit its removal.
pub fn speedModifier(material: BlockType) ?f64 {
    return switch (material) {
        .leaves => 6,
        .water, .snow, .sand => 3,
        .dirt, .grass, .crushed_stone, .clay => 2,
        .planks => 1.5,
        .tree_trunk, .rebar, .country_road_solid, .country_road_adaptive, .custom, .pallet, .toolbox, .cement, .coal, .basket, .food_crate => 1,
        .limestone => 2.0 / 3.0,
        .stone, .reinforced_concrete, .plain_concrete, .metal_ore => 0.5,
        .none, .packed_dirt, .deeprock, .living_trunk, .sapling => null,
    };
}

pub fn playerSeconds(material: BlockType) ?f64 {
    const modifier = speedModifier(material) orelse return null;
    return base_player_seconds / modifier;
}

pub fn npcSeconds(material: BlockType) ?f64 {
    const player_seconds = playerSeconds(material) orelse return null;
    return npc_duration_multiplier * player_seconds;
}

test "whole-tree felling has a separate duration from ordinary material extraction" {
    try std.testing.expectEqual(@as(f64, 10), player_felling_seconds);
    try std.testing.expectEqual(@as(f64, 30), npc_felling_seconds);
    try std.testing.expectEqual(null, playerSeconds(.living_trunk));
    try std.testing.expectEqual(null, npcSeconds(.living_trunk));
    try std.testing.expect(BlockType.living_trunk.miningPolicy() == .forbidden);
}

test "source extraction timing defines player durations and three times slower NPC work" {
    const Case = struct { material: BlockType, seconds: f64 };
    for ([_]Case{
        .{ .material = .leaves, .seconds = 0.5 },
        .{ .material = .water, .seconds = 1 },
        .{ .material = .snow, .seconds = 1 },
        .{ .material = .sand, .seconds = 1 },
        .{ .material = .dirt, .seconds = 1.5 },
        .{ .material = .grass, .seconds = 1.5 },
        .{ .material = .crushed_stone, .seconds = 1.5 },
        .{ .material = .clay, .seconds = 1.5 },
        .{ .material = .planks, .seconds = 2 },
        .{ .material = .tree_trunk, .seconds = 3 },
        .{ .material = .rebar, .seconds = 3 },
        .{ .material = .country_road_solid, .seconds = 3 },
        .{ .material = .country_road_adaptive, .seconds = 3 },
        .{ .material = .custom, .seconds = 3 },
        .{ .material = .pallet, .seconds = 3 },
        .{ .material = .toolbox, .seconds = 3 },
        .{ .material = .cement, .seconds = 3 },
        .{ .material = .basket, .seconds = 3 },
        .{ .material = .food_crate, .seconds = 3 },
        .{ .material = .coal, .seconds = 3 },
        .{ .material = .limestone, .seconds = 4.5 },
        .{ .material = .stone, .seconds = 6 },
        .{ .material = .reinforced_concrete, .seconds = 6 },
        .{ .material = .plain_concrete, .seconds = 6 },
        .{ .material = .metal_ore, .seconds = 6 },
    }) |case| {
        try std.testing.expectApproxEqAbs(case.seconds, playerSeconds(case.material).?, 0.000001);
        try std.testing.expectApproxEqAbs(3 * case.seconds, npcSeconds(case.material).?, 0.000001);
    }
}

test "raw resource extraction uses configured timing and invalid sources stay forbidden" {
    for ([_]BlockType{ .metal_ore, .limestone, .clay, .coal }) |material| {
        try std.testing.expect(playerSeconds(material) != null);
        try std.testing.expectEqual(material, material.minedType().?);
    }
    for ([_]BlockType{ .none, .packed_dirt, .deeprock, .sapling }) |material| {
        try std.testing.expectEqual(null, speedModifier(material));
        try std.testing.expectEqual(null, playerSeconds(material));
        try std.testing.expectEqual(null, npcSeconds(material));
        try std.testing.expect(material.miningPolicy() == .forbidden);
    }
}
