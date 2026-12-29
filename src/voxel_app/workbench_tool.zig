//! Workbench interaction state and local checks against the visible authority snapshot.
const std = @import("std");
const WorldLayout = @import("engine").WorldLayout;
const commands = @import("workbench_commands.zig");
const stream = @import("workbench_stream.zig");
const registration = @import("workbench_registration.zig");
const production = @import("workbench_production.zig");
const interaction = @import("player_interaction.zig");
const Time = @import("world_clock.zig").Time;
const BlockType = @import("block_rules.zig").BlockType;

pub const transfer_seconds: f64 = 0.1;

pub const Tool = struct {
    dialog: ?commands.Target = null,
    recipe_choice: production.RecipeId = .planks,
    pending_dialog: ?struct { request_id: u64, close_on_success: bool, active: bool = true } = null,
    pending_player: ?u64 = null,
    error_message: ?[]const u8 = null,
    hold: ?Hold = null,

    pub const Hold = struct {
        source: interaction.Source,
        transfer: commands.Transfer,
        inventory_revision: u64,
        elapsed: f64 = 0,

        pub fn progress(self: Hold) f32 {
            return @floatCast(std.math.clamp(self.elapsed / transfer_seconds, 0, 1));
        }
    };

    pub fn close(self: *Tool) void {
        self.dialog = null;
        self.hold = null;
        self.error_message = null;
        if (self.pending_dialog) |*pending| pending.active = false;
    }

    pub fn release(self: *Tool, source: interaction.Source) void {
        if (self.hold) |hold| if (hold.source == source) {
            self.hold = null;
        };
    }

    pub fn acknowledgePlayer(self: *Tool, result: commands.Result, player_id: u64, carried: *interaction.Interaction) void {
        if (self.pending_player != result.request_id) return;
        if (result.player_inventory) |inventory| if (inventory.player_id == player_id) {
            carried.observeInventory(inventory);
        };
        if (carried.pending) |pending| {
            if (pending.request_id == result.request_id) carried.pending = null;
        }
        self.pending_player = null;
    }
};

pub const TransferPreview = union(enum) {
    available: commands.Transfer,
    rejected: commands.Rejection,
};

pub fn previewTransfer(layout: *const WorldLayout, snapshot: stream.Snapshot, aim_cell: registration.Cell, carrying: ?BlockType) TransferPreview {
    const record = snapshot.record;
    const hit = stream.targetAt(layout, record, aim_cell) orelse return .{ .rejected = .invalid_target };
    const buffer: stream.Buffer = switch (hit) {
        .member => return .{ .rejected = .invalid_target },
        .input => .input,
        .output => .output,
    };
    const target: commands.Target = .{ .identity = snapshot.identity, .aim_cell = aim_cell };
    if (carrying) |material| {
        if (buffer != .input) return .{ .rejected = .wrong_direction };
        const recipe = record.production.recipe orelse return .{ .rejected = .no_recipe };
        for (recipe.recipe().inputs) |input| {
            if (input.material == material) break;
        } else return .{ .rejected = .wrong_material };
        var preview = record.production;
        if (!preview.depositInput(material)) return .{ .rejected = .full };
        return .{ .available = .{ .target = target, .buffer = buffer, .direction = .put, .material = material } };
    }
    if (buffer == .input and record.phase != .stopped) return .{ .rejected = .enabled };
    const index, const stock = switch (hit) {
        .input => |index| .{ index, record.production.input },
        .output => |index| .{ index, record.production.output },
        .member => unreachable,
    };
    if (index >= stock.len) return .{ .rejected = .empty };
    return .{ .available = .{ .target = target, .buffer = buffer, .direction = .take, .material = stock.items()[index] } };
}

pub fn recipeLabel(recipe: production.RecipeId) [:0]const u8 {
    return switch (recipe) {
        .planks => "Planks",
        .toolbox => "Toolbox (from log)",
        .toolbox_from_planks => "Toolbox (from planks)",
        .cement => "Cement",
        .plain_concrete => "Plain concrete",
        .pallets => "Pallets",
        .basket => "Basket",
        .sapling => "Sapling",
    };
}

pub fn materialLabel(material: BlockType) []const u8 {
    return switch (material) {
        .tree_trunk => "Log",
        .planks => "Planks",
        .toolbox => "Toolbox",
        .clay => "Clay",
        .cement => "Cement",
        .crushed_stone => "Crushed stone",
        .plain_concrete => "Plain concrete",
        .pallet => "Pallet",
        .basket => "Basket",
        .sapling => "Sapling",
        else => unreachable, // Only materials from the workbench recipe catalog can enter a buffer.
    };
}

pub fn workOneBatchAvailable(snapshot: stream.Snapshot) bool {
    const production_state = &snapshot.record.production;
    return !snapshot.npc_food_available and production_state.eligibleWorker(snapshot.record.phase == .enabled, .{ .limited = 0 }) == .player;
}

pub const BatchProgress = struct { fraction: f32, remaining: f64 };

pub fn batchProgress(batch: production.Batch, now: Time) BatchProgress {
    const now_ns = @as(u128, now.milliseconds) * std.time.ns_per_ms + now.sub_ms_ns;
    const start_ns = @as(u128, batch.started.milliseconds) * std.time.ns_per_ms + batch.started.sub_ms_ns;
    const due_ns = @as(u128, batch.deadline.milliseconds) * std.time.ns_per_ms + batch.deadline.sub_ms_ns;
    const elapsed: f64 = @floatFromInt(@min(now_ns, due_ns) -| start_ns);
    const duration: f64 = @floatFromInt(due_ns - start_ns);
    return .{ .fraction = @floatCast(elapsed / duration), .remaining = @as(f64, @floatFromInt(due_ns -| now_ns)) / std.time.ns_per_s };
}

pub fn message(reason: commands.Rejection) []const u8 {
    return switch (reason) {
        .unknown_workbench => "This workbench is no longer available.",
        .out_of_reach => "Workbench is out of reach.",
        .invalid_target => "Aim at a workbench buffer to transfer a block.",
        .invalid_actor => "The current viewpoint is unavailable.",
        .inventory_mismatch => "Your carried block changed. Try again.",
        .wrong_direction => "Deposit ingredients in the input on the left. Take products from the output on the right.",
        .wrong_material => "That material does not match the selected recipe or the targeted block.",
        .empty => "There is nothing to take here.",
        .full => "No space for this ingredient after reserving room for the recipe and incoming deliveries.",
        .no_recipe => "Select a recipe in the workbench menu first.",
        .enabled => "Stop automatic work first.",
        .obligations => "Empty the input and wait for accepted batches and deliveries to finish.",
        .not_empty => "Empty both buffers first.",
        .not_ready => "Work one batch requires an enabled, idle workbench with all ingredients present and insufficient NPC food.",
        .busy => "The world is busy. Try again shortly.",
    };
}
