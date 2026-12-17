//! Complete workbench snapshots for the benches intersecting a subscribed chunk.
const WorldLayout = @import("engine").WorldLayout;
const workbench = @import("workbench_registration.zig");
const block_targeting = @import("block_targeting.zig");

pub const Identity = workbench.Identity;
pub const Snapshot = struct {
    identity: Identity,
    record: workbench.Record,
    revision: u64,
    npc_food_available: bool,
};

pub const Buffer = enum { input, output };
pub const Hit = union(enum) { member, input: usize, output: usize };

/// The base is always a target. At other heights only present goods are targets.
pub fn targetAt(layout: *const WorldLayout, record: workbench.Record, cell: workbench.Cell) ?Hit {
    if (!record.registered()) return null;
    for (cell, @as(workbench.Cell, layout.size_in_blocks)) |coord, limit| if (coord >= limit) return null;
    const geometry = record.geometry;
    switch (geometry.requirement(layout.size_in_blocks[0], cell) orelse return null) {
        .plank, .toolbox => return .member,
        .floor, .aisle => return null,
        .clearance => {},
    }
    const index = cell[2] - geometry.middle[2];
    const input = geometry.input(layout);
    if (cell[0] == input[0] and cell[1] == input[1] and index < @max(1, record.production.input.len)) return .{ .input = index };
    const output = geometry.output(layout);
    if (cell[0] == output[0] and cell[1] == output[1] and index < @max(1, record.production.output.len)) return .{ .output = index };
    return null;
}

pub fn withinReach(layout: *const WorldLayout, record: workbench.Record, viewpoint: [3]f64) bool {
    if (!record.registered()) return false;
    const geometry = record.geometry;
    for ([_]i8{ -2, -1, 0, 1, 2 }) |right| {
        const height = switch (right) {
            -2 => @max(1, record.production.input.len),
            2 => @max(1, record.production.output.len),
            else => 1,
        };
        for (0..height) |index| {
            if (block_targeting.withinReach(layout, viewpoint, geometry.cell(layout, right, 0, @intCast(index)).?)) return true;
        }
    }
    return false;
}
