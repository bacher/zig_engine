//! Value-only production state. The world-data owner commits transfers and schedules deadlines.
const std = @import("std");
const BlockType = @import("block_rules.zig").BlockType;
const Time = @import("world_clock.zig").Time;

pub const buffer_capacity = 4;
pub const outbound_interval_ms = 1_000;

pub const Quantity = struct { material: BlockType, count: u8 };
pub const Worker = enum(u8) { player, npc };
pub const Food = union(enum) {
    unlimited,
    limited: u64,

    pub fn canPay(self: Food, cost: u64) bool {
        return switch (self) {
            .unlimited => true,
            .limited => |available| available >= cost,
        };
    }

    pub fn pay(self: *Food, cost: u64) bool {
        if (!self.canPay(cost)) return false;
        if (self.* == .limited) self.limited -= cost;
        return true;
    }
};

pub const Recipe = struct {
    inputs: []const Quantity,
    products: []const Quantity,
    player_duration_ms: u64,
    npc_food: u32,

    pub fn durationMilliseconds(self: Recipe, worker: Worker) u64 {
        return switch (worker) {
            .player => self.player_duration_ms,
            .npc => 3 * self.player_duration_ms,
        };
    }

    pub fn hasSingleInputUnit(self: Recipe) bool {
        return self.inputs.len == 1 and self.inputs[0].count == 1;
    }

    fn npcStartAllowance(self: Recipe) u64 {
        return @min(5_000, self.durationMilliseconds(.npc) / 2);
    }

    pub fn startAfterArrival(self: Recipe, accepted: Time, arrived: Time) Time {
        std.debug.assert(self.hasSingleInputUnit() and Time.order(arrived, accepted) != .gt);
        const allowance = self.npcStartAllowance();
        const earliest: Time = if (accepted.milliseconds >= allowance)
            .{ .milliseconds = accepted.milliseconds - allowance, .sub_ms_ns = accepted.sub_ms_ns }
        else
            .{};
        return Time.max(arrived, earliest);
    }
};

pub const RecipeId = enum(u8) {
    planks = 0,
    toolbox = 1,
    cement = 2,
    plain_concrete = 3,
    pallets = 4,
    basket = 5,
    toolbox_from_planks = 6,
    sapling = 7,

    pub fn recipe(self: RecipeId) Recipe {
        return switch (self) {
            .planks => .{
                .inputs = &.{.{ .material = .tree_trunk, .count = 1 }},
                .products = &.{.{ .material = .planks, .count = 2 }},
                .player_duration_ms = 10_000,
                .npc_food = 50,
            },
            .toolbox => .{
                .inputs = &.{.{ .material = .tree_trunk, .count = 1 }},
                .products = &.{.{ .material = .toolbox, .count = 1 }},
                .player_duration_ms = 10_000,
                .npc_food = 50,
            },
            .cement => .{
                .inputs = &.{.{ .material = .clay, .count = 1 }},
                .products = &.{.{ .material = .cement, .count = 1 }},
                .player_duration_ms = 10_000,
                .npc_food = 50,
            },
            .plain_concrete => .{
                .inputs = &.{ .{ .material = .crushed_stone, .count = 3 }, .{ .material = .cement, .count = 1 } },
                .products = &.{.{ .material = .plain_concrete, .count = 4 }},
                .player_duration_ms = 60_000,
                .npc_food = 200,
            },
            .pallets => .{
                .inputs = &.{.{ .material = .planks, .count = 1 }},
                .products = &.{.{ .material = .pallet, .count = 4 }},
                .player_duration_ms = 10_000,
                .npc_food = 50,
            },
            .basket => .{
                .inputs = &.{.{ .material = .planks, .count = 1 }},
                .products = &.{.{ .material = .basket, .count = 1 }},
                .player_duration_ms = 10_000,
                .npc_food = 50,
            },
            .toolbox_from_planks => .{
                .inputs = &.{.{ .material = .planks, .count = 1 }},
                .products = &.{.{ .material = .toolbox, .count = 1 }},
                .player_duration_ms = 5_000,
                .npc_food = 50,
            },
            .sapling => .{
                .inputs = &.{.{ .material = .tree_trunk, .count = 1 }},
                .products = &.{.{ .material = .sapling, .count = 1 }},
                .player_duration_ms = 10_000,
                .npc_food = 50,
            },
        };
    }
};

pub const Buffer = struct {
    materials: [buffer_capacity]BlockType = @splat(.none),
    len: u8 = 0,

    pub fn items(self: *const Buffer) []const BlockType {
        return self.materials[0..self.len];
    }

    pub fn count(self: *const Buffer, material: BlockType) u8 {
        var units: u8 = 0;
        for (self.items()) |item| units += @intFromBool(item == material);
        return units;
    }

    fn valid(self: *const Buffer) bool {
        if (self.len > buffer_capacity) return false;
        for (self.materials, 0..) |material, index| {
            if ((index < self.len) != (material != .none)) return false;
        }
        return true;
    }

    fn append(self: *Buffer, material: BlockType, units: u8) void {
        @memset(self.materials[self.len..][0..units], material);
        self.len += units;
    }

    fn take(self: *Buffer, index: usize) ?BlockType {
        if (index >= self.len) return null;
        const material = self.materials[index];
        self.len -= 1;
        std.mem.copyForwards(BlockType, self.materials[index..self.len], self.materials[index + 1 .. self.len + 1]);
        self.materials[self.len] = .none;
        return material;
    }

    fn takeMaterial(self: *Buffer, material: BlockType) bool {
        const index = std.mem.indexOfScalar(BlockType, self.items(), material) orelse return false;
        _ = self.take(index);
        return true;
    }
};

fn requiredUnits(quantities: []const Quantity, material: BlockType) u8 {
    for (quantities) |quantity| if (quantity.material == material) return quantity.count;
    return 0;
}

pub fn isProduct(material: BlockType) bool {
    for (std.enums.values(RecipeId)) |id| {
        if (requiredUnits(id.recipe().products, material) != 0) return true;
    }
    return false;
}

fn projectedInputFits(inputs: []const Quantity, present: *const Buffer, promised: *const Buffer, added: ?BlockType) bool {
    const split_evenly = inputs.len == 2 and inputs[0].count == 1 and inputs[1].count == 1;
    var matching: u8 = 0;
    var required_space: u8 = 0;
    for (inputs) |input| {
        const extra: u8 = @intFromBool(added == input.material);
        const projected = present.count(input.material) + promised.count(input.material) + extra;
        if (split_evenly and projected > 2) return false;
        matching += projected;
        required_space += @max(projected, input.count);
    }
    const total = present.len + promised.len + @as(u8, @intFromBool(added != null));
    return matching == total and required_space <= buffer_capacity;
}

fn addMilliseconds(time: Time, milliseconds: u64) ?Time {
    return .{
        .milliseconds = std.math.add(u64, time.milliseconds, milliseconds) catch return null,
        .sub_ms_ns = time.sub_ms_ns,
    };
}

fn batchDeadline(recipe: Recipe, worker: Worker, accepted: Time, started: Time) ?Time {
    if (!accepted.isValid() or !started.isValid()) return null;
    switch (Time.order(accepted, started)) {
        .lt => return null,
        .gt => {
            // The caller identifies the simple predecessor. Bound the assigned time at admission.
            if (worker != .npc or !recipe.hasSingleInputUnit()) return null;
            var latest_acceptance = started;
            latest_acceptance.advance(recipe.npcStartAllowance() * std.time.ns_per_ms);
            if (Time.order(accepted, latest_acceptance) == .gt) return null;
        },
        .eq => {},
    }
    return addMilliseconds(started, recipe.durationMilliseconds(worker));
}

pub const Batch = struct {
    recipe: RecipeId,
    worker: Worker,
    products: Buffer,
    accepted: Time,
    started: Time,
    deadline: Time,
    waiting_for_output: bool = false,

    fn valid(self: Batch) bool {
        const recipe = self.recipe.recipe();
        const deadline = batchDeadline(recipe, self.worker, self.accepted, self.started) orelse return false;
        if (Time.order(deadline, self.deadline) != .eq or !self.products.valid()) return false;
        var units: u8 = 0;
        for (recipe.products) |product| {
            if (self.products.count(product.material) != product.count) return false;
            units += product.count;
        }
        return units == self.products.len;
    }
};

pub const State = struct {
    recipe: ?RecipeId = null,
    input: Buffer = .{},
    output: Buffer = .{},
    /// Ingredient promises from all accepted suppliers.
    inbound: Buffer = .{},
    /// All outgoing cargo shares the same source obligation and cooldown.
    outbound_count: u32 = 0,
    next_outbound: Time = .{},
    batch: ?Batch = null,

    pub fn valid(self: *const State) bool {
        if (!self.input.valid() or !self.output.valid() or !self.inbound.valid() or !self.next_outbound.isValid()) return false;
        const recipe = self.recipe orelse return std.meta.eql(self.*, State{});
        const inputs = recipe.recipe().inputs;
        if (!projectedInputFits(inputs, &self.input, &self.inbound, null)) return false;
        for (inputs) |input| if (self.inbound.count(input.material) > input.count) return false;
        for (self.output.items()) |item| if (!isProduct(item)) return false;
        if (self.next_outbound.milliseconds < outbound_interval_ms and
            (self.outbound_count != 0 or Time.order(self.next_outbound, .{}) != .eq)) return false;
        if (self.batch) |batch| {
            if (batch.recipe != recipe or !batch.valid()) return false;
            if (batch.waiting_for_output and batch.products.len + self.output.len <= buffer_capacity) return false;
        }
        return true;
    }

    fn idleAndDrained(self: *const State) bool {
        return self.input.len == 0 and self.inbound.len == 0 and self.outbound_count == 0 and self.batch == null;
    }

    pub fn selectRecipe(self: *State, enabled: bool, recipe: RecipeId) !bool {
        if (self.recipe == recipe) return false;
        if (self.recipe != null) {
            if (enabled) return error.WorkbenchEnabled;
            if (!self.idleAndDrained()) return error.WorkbenchBusy;
        }
        self.recipe = recipe;
        return true;
    }

    pub fn canUnregister(self: *const State, enabled: bool) bool {
        return !enabled and self.idleAndDrained() and self.output.len == 0;
    }

    fn inputFits(self: *const State, material: BlockType) bool {
        const recipe = self.recipe orelse return false;
        return projectedInputFits(recipe.recipe().inputs, &self.input, &self.inbound, material);
    }

    pub fn depositInput(self: *State, material: BlockType) bool {
        if (!self.inputFits(material)) return false;
        self.input.append(material, 1);
        return true;
    }

    pub fn takeInput(self: *State, enabled: bool, index: usize) ?BlockType {
        if (enabled) return null;
        return self.input.take(index);
    }

    pub fn demand(self: *const State, enabled: bool, material: BlockType) u8 {
        if (!enabled) return 0;
        const recipe = self.recipe orelse return 0;
        return requiredUnits(recipe.recipe().inputs, material) -| (self.input.count(material) + self.inbound.count(material));
    }

    pub fn canReserveInbound(self: *const State, enabled: bool, material: BlockType) bool {
        return self.demand(enabled, material) != 0 and self.inputFits(material);
    }

    pub fn reserveInbound(self: *State, enabled: bool, material: BlockType) bool {
        if (!self.canReserveInbound(enabled, material)) return false;
        self.inbound.append(material, 1);
        return true;
    }

    pub fn arriveInbound(self: *State, material: BlockType) bool {
        if (!self.inbound.takeMaterial(material)) return false;
        self.input.append(material, 1);
        return true;
    }

    pub fn eligibleWorker(self: *const State, enabled: bool, food: Food) ?Worker {
        if (!enabled or self.batch != null) return null;
        const id = self.recipe orelse return null;
        const recipe = id.recipe();
        for (recipe.inputs) |input| if (self.input.count(input.material) < input.count) return null;
        return if (food.canPay(recipe.npc_food)) .npc else .player;
    }

    /// Recheck eligibility before committing inputs, payment and the frozen batch together.
    pub fn start(self: *State, enabled: bool, worker: Worker, accepted: Time, started: Time, food: *Food) bool {
        if (self.eligibleWorker(enabled, food.*) != worker) return false;
        const id = self.recipe.?;
        const recipe = id.recipe();
        const due = batchDeadline(recipe, worker, accepted, started) orelse return false;
        var products: Buffer = .{};
        for (recipe.products) |product| products.append(product.material, product.count);
        for (recipe.inputs) |input| {
            for (0..input.count) |_| {
                const consumed = self.input.takeMaterial(input.material);
                std.debug.assert(consumed);
            }
        }
        if (worker == .npc) {
            const paid = food.pay(recipe.npc_food);
            std.debug.assert(paid);
        }
        self.batch = .{ .recipe = id, .worker = worker, .products = products, .accepted = accepted, .started = started, .deadline = due };
        return true;
    }

    pub fn deadline(self: *const State) ?Time {
        const batch = self.batch orelse return null;
        return if (batch.waiting_for_output) null else batch.deadline;
    }

    /// Recheck when the deadline expires or stock leaves output. A blocked batch has no timer.
    pub fn settle(self: *State, now: Time) bool {
        const batch = if (self.batch) |*batch| batch else return false;
        if (Time.order(now, batch.deadline) == .lt) return false;
        if (self.output.len + batch.products.len > buffer_capacity) {
            if (batch.waiting_for_output) return false;
            batch.waiting_for_output = true;
            return true;
        }
        for (batch.products.items()) |product| self.output.append(product, 1);
        self.batch = null;
        return true;
    }

    pub fn takeOutput(self: *State, index: usize, now: Time) ?BlockType {
        const material = self.output.take(index) orelse return null;
        _ = self.settle(now);
        return material;
    }

    pub fn departOutput(self: *State, enabled: bool, index: usize, now: Time) ?BlockType {
        if (!enabled or Time.order(now, self.next_outbound) == .lt or self.outbound_count == std.math.maxInt(u32)) return null;
        const next = addMilliseconds(now, outbound_interval_ms) orelse return null;
        const material = self.takeOutput(index, now) orelse return null;
        self.next_outbound = next;
        self.outbound_count += 1;
        return material;
    }

    pub fn arriveOutbound(self: *State) bool {
        if (self.outbound_count == 0) return false;
        self.outbound_count -= 1;
        return true;
    }

    /// Call on the original registration when construction makes its definitive
    /// decision. A cancelled block may use whatever output space exists now.
    pub fn finishConstructionOutbound(self: *State, material: BlockType, refund: bool) ?bool {
        if (!isProduct(material) or !self.arriveOutbound()) return null;
        if (!refund or self.output.len == buffer_capacity) return false;
        self.output.append(material, 1);
        return true;
    }
};

test "workbench ingredient quotas preserve a full recipe in every arrival order" {
    const materials = [_]BlockType{ .crushed_stone, .cement, .tree_trunk, .clay, .dirt };
    const cases = [_]struct { required: [4]u8, maximum: [5]u8 }{
        .{ .required = .{ 1, 0, 0, 0 }, .maximum = .{ 4, 0, 0, 0, 0 } },
        .{ .required = .{ 2, 0, 0, 0 }, .maximum = .{ 4, 0, 0, 0, 0 } },
        .{ .required = .{ 3, 0, 0, 0 }, .maximum = .{ 4, 0, 0, 0, 0 } },
        .{ .required = .{ 4, 0, 0, 0 }, .maximum = .{ 4, 0, 0, 0, 0 } },
        .{ .required = .{ 1, 1, 0, 0 }, .maximum = .{ 2, 2, 0, 0, 0 } },
        .{ .required = .{ 1, 1, 1, 0 }, .maximum = .{ 2, 2, 2, 0, 0 } },
        .{ .required = .{ 2, 1, 0, 0 }, .maximum = .{ 3, 2, 0, 0, 0 } },
        .{ .required = .{ 3, 1, 0, 0 }, .maximum = .{ 3, 1, 0, 0, 0 } },
        .{ .required = .{ 2, 2, 0, 0 }, .maximum = .{ 2, 2, 0, 0, 0 } },
        .{ .required = .{ 2, 1, 1, 0 }, .maximum = .{ 2, 1, 1, 0, 0 } },
        .{ .required = .{ 1, 1, 1, 1 }, .maximum = .{ 1, 1, 1, 1, 0 } },
    };
    for (cases) |case| {
        var inputs: [4]Quantity = undefined;
        var input_count: usize = 0;
        var spare_slots: u8 = buffer_capacity;
        for (case.required, materials[0..4]) |count, material| {
            if (count == 0) continue;
            inputs[input_count] = .{ .material = material, .count = count };
            input_count += 1;
            spare_slots -= count;
        }
        // Five possible materials at each of five offers, enough to fill and overfill the buffer.
        for (0..std.math.pow(usize, materials.len, buffer_capacity + 1)) |order| {
            var remaining = order;
            var accepted: [materials.len]u8 = @splat(0);
            var present: Buffer = .{};
            var promised: Buffer = .{};
            var spare = spare_slots;
            for (0..buffer_capacity + 1) |offer| {
                const index = remaining % materials.len;
                remaining /= materials.len;
                const material = materials[index];
                const required = if (index < case.required.len) case.required[index] else 0;
                const uses_spare = accepted[index] >= required;
                const fits = accepted[index] < case.maximum[index] and (!uses_spare or spare != 0);
                try std.testing.expectEqual(fits, projectedInputFits(inputs[0..input_count], &present, &promised, material));
                if (!fits) continue;
                accepted[index] += 1;
                if (uses_spare) spare -= 1;
                const destination = if (offer % 2 == 0) &present else &promised;
                destination.append(material, 1);
            }
        }
    }
}

test "workbench catalog pays and commits one batch for the eligible worker" {
    const cases = [_]struct { id: RecipeId, inputs: []const BlockType, products: []const BlockType, duration: u64, cost: u64 }{
        .{ .id = .planks, .inputs = &.{.tree_trunk}, .products = &.{ .planks, .planks }, .duration = 10_000, .cost = 50 },
        .{ .id = .toolbox, .inputs = &.{.tree_trunk}, .products = &.{.toolbox}, .duration = 10_000, .cost = 50 },
        .{ .id = .cement, .inputs = &.{.clay}, .products = &.{.cement}, .duration = 10_000, .cost = 50 },
        .{ .id = .plain_concrete, .inputs = &.{ .crushed_stone, .crushed_stone, .crushed_stone, .cement }, .products = &.{ .plain_concrete, .plain_concrete, .plain_concrete, .plain_concrete }, .duration = 60_000, .cost = 200 },
        .{ .id = .pallets, .inputs = &.{.planks}, .products = &.{ .pallet, .pallet, .pallet, .pallet }, .duration = 10_000, .cost = 50 },
        .{ .id = .basket, .inputs = &.{.planks}, .products = &.{.basket}, .duration = 10_000, .cost = 50 },
        .{ .id = .toolbox_from_planks, .inputs = &.{.planks}, .products = &.{.toolbox}, .duration = 5_000, .cost = 50 },
        .{ .id = .sapling, .inputs = &.{.tree_trunk}, .products = &.{.sapling}, .duration = 10_000, .cost = 50 },
    };
    const now: Time = .{ .milliseconds = 2, .sub_ms_ns = 42 };
    for (cases) |case| {
        for ([_]Worker{ .player, .npc }) |worker| {
            var state: State = .{};
            try std.testing.expectEqual(null, state.eligibleWorker(true, .unlimited));
            try std.testing.expect(!state.depositInput(case.inputs[0]));
            try std.testing.expect(try state.selectRecipe(true, case.id));
            for (case.inputs) |input| try std.testing.expect(state.depositInput(input));
            try std.testing.expect(!state.depositInput(.dirt));

            const available = if (worker == .npc) case.cost else case.cost - 1;
            var food: Food = .{ .limited = available };
            const other: Worker = if (worker == .npc) .player else .npc;
            try std.testing.expect(!state.start(true, other, now, now, &food));
            try std.testing.expectEqual(available, food.limited);
            try std.testing.expectEqualSlices(BlockType, case.inputs, state.input.items());
            try std.testing.expect(state.start(true, worker, now, now, &food));
            try std.testing.expect(!state.start(true, worker, now, now, &food));
            try std.testing.expectEqual(if (worker == .npc) 0 else available, food.limited);
            try std.testing.expectEqual(0, state.input.len);
            try std.testing.expectEqual(case.id, state.batch.?.recipe);
            try std.testing.expectEqual(worker, state.batch.?.worker);
            const duration = case.duration * @as(u64, if (worker == .npc) 3 else 1);
            const due: Time = .{ .milliseconds = now.milliseconds + duration, .sub_ms_ns = now.sub_ms_ns };
            try std.testing.expectEqual(due, state.deadline().?);
            try std.testing.expect(state.valid());
            try std.testing.expect(!state.settle(.{ .milliseconds = due.milliseconds, .sub_ms_ns = due.sub_ms_ns - 1 }));
            try std.testing.expect(state.settle(due));
            try std.testing.expectEqualSlices(BlockType, case.products, state.output.items());
            try std.testing.expect(!state.settle(due));
        }
    }
}

test "workbench one-batch demand counts promises immediately and requires present inputs" {
    var state: State = .{ .recipe = .planks };
    try std.testing.expectEqual(1, state.demand(true, .tree_trunk));
    try std.testing.expect(state.reserveInbound(true, .tree_trunk));
    try std.testing.expectEqual(0, state.demand(true, .tree_trunk));
    try std.testing.expect(!state.reserveInbound(true, .tree_trunk));
    try std.testing.expectEqual(null, state.eligibleWorker(true, .unlimited));
    for (0..3) |_| try std.testing.expect(state.depositInput(.tree_trunk));
    try std.testing.expect(!state.depositInput(.tree_trunk));
    try std.testing.expect(state.arriveInbound(.tree_trunk));
    try std.testing.expect(!state.arriveInbound(.tree_trunk));
    try std.testing.expectEqual(4, state.input.count(.tree_trunk));
    try std.testing.expect(state.valid());
    const overpromised: State = .{
        .recipe = .planks,
        .inbound = .{ .materials = .{ .tree_trunk, .tree_trunk, .none, .none }, .len = 2 },
    };
    try std.testing.expect(!overpromised.valid());

    state = .{ .recipe = .plain_concrete };
    try std.testing.expect(state.reserveInbound(true, .cement));
    for (0..2) |_| try std.testing.expect(state.depositInput(.crushed_stone));
    try std.testing.expectEqual(1, state.demand(true, .crushed_stone));
    try std.testing.expectEqual(0, state.demand(true, .cement));
    try std.testing.expect(!state.depositInput(.cement));
    try std.testing.expect(state.reserveInbound(true, .crushed_stone));
    try std.testing.expect(state.arriveInbound(.cement));
    try std.testing.expectEqual(null, state.eligibleWorker(true, .unlimited));
    try std.testing.expect(state.arriveInbound(.crushed_stone));
    var food: Food = .unlimited;
    try std.testing.expect(state.start(true, .npc, .{}, .{}, &food));
    try std.testing.expectEqual(3, state.demand(true, .crushed_stone));
    try std.testing.expectEqual(1, state.demand(true, .cement));
    try std.testing.expectEqual(0, state.demand(false, .crushed_stone));
}

test "workbench stopped pickup preserves accepted inbound and running work" {
    var state: State = .{
        .recipe = .plain_concrete,
        .output = .{ .materials = @splat(.planks), .len = 4 },
    };
    for (0..3) |_| try std.testing.expect(state.depositInput(.crushed_stone));
    try std.testing.expect(state.depositInput(.cement));
    var food: Food = .unlimited;
    try std.testing.expect(state.start(true, .npc, .{}, .{}, &food));
    try std.testing.expect(state.depositInput(.cement));
    try std.testing.expect(state.reserveInbound(true, .crushed_stone));
    try std.testing.expect(!state.reserveInbound(false, .crushed_stone));
    try std.testing.expectEqual(null, state.takeInput(true, 0));
    try std.testing.expectEqual(BlockType.cement, state.takeInput(false, 0));
    try std.testing.expectEqual(1, state.inbound.len);
    try std.testing.expect(state.arriveInbound(.crushed_stone));
    try std.testing.expectEqual(BlockType.crushed_stone, state.takeInput(false, 0));
    try std.testing.expect(!state.canUnregister(false));
    try std.testing.expectError(error.WorkbenchBusy, state.selectRecipe(false, .planks));
    const due = state.deadline().?;
    try std.testing.expect(state.settle(due));
    try std.testing.expect(state.batch.?.waiting_for_output);
    try std.testing.expectEqual(null, state.deadline());
    try std.testing.expectEqual(null, state.eligibleWorker(false, food));
    try std.testing.expect(state.valid());
}

test "workbench replacement preserves output and blocked release publishes exactly once" {
    var state: State = .{
        .recipe = .planks,
        .output = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 },
    };
    try std.testing.expectError(error.WorkbenchEnabled, state.selectRecipe(true, .plain_concrete));
    try std.testing.expect(try state.selectRecipe(false, .plain_concrete));
    try std.testing.expect(!state.canUnregister(false));
    for (0..3) |_| try std.testing.expect(state.depositInput(.crushed_stone));
    try std.testing.expectError(error.WorkbenchBusy, state.selectRecipe(false, .planks));
    try std.testing.expect(state.depositInput(.cement));
    var food: Food = .{ .limited = 199 };
    try std.testing.expect(state.start(true, .player, .{}, .{}, &food));
    const due = state.deadline().?;
    try std.testing.expect(state.settle(due));
    try std.testing.expect(!state.settle(due));
    try std.testing.expectEqualSlices(BlockType, &.{.planks}, state.output.items());
    try std.testing.expectEqual(BlockType.planks, state.takeOutput(0, due));
    try std.testing.expectEqual(4, state.output.count(.plain_concrete));
    try std.testing.expectEqual(null, state.batch);
    try std.testing.expect(!state.settle(due));
    try std.testing.expectEqual(199, food.limited);
    for (0..4) |_| try std.testing.expectEqual(BlockType.plain_concrete, state.takeOutput(0, due));
    try std.testing.expect(state.canUnregister(false));
    try std.testing.expect(!state.canUnregister(true));
}

test "workbench outbound pacing survives in-flight trips and releases a blocked batch" {
    var state: State = .{
        .recipe = .plain_concrete,
        .output = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 },
    };
    for (0..3) |_| try std.testing.expect(state.depositInput(.crushed_stone));
    try std.testing.expect(state.depositInput(.cement));
    var food: Food = .unlimited;
    try std.testing.expect(state.start(true, .npc, .{}, .{}, &food));
    const due = state.deadline().?;
    try std.testing.expect(state.settle(due));
    try std.testing.expectEqual(BlockType.planks, state.departOutput(true, 0, due));
    try std.testing.expectEqual(null, state.batch);
    try std.testing.expectEqual(4, state.output.count(.plain_concrete));
    try std.testing.expectEqual(null, state.departOutput(true, 0, .{ .milliseconds = due.milliseconds + 999 }));
    try std.testing.expectEqual(BlockType.plain_concrete, state.takeOutput(0, due));
    for (1..4) |seconds| {
        const now: Time = .{ .milliseconds = due.milliseconds + 1000 * seconds };
        try std.testing.expectEqual(null, state.departOutput(false, 0, now));
        try std.testing.expectEqual(BlockType.plain_concrete, state.departOutput(true, 0, now));
        try std.testing.expectEqual(null, state.departOutput(true, 0, now));
    }
    try std.testing.expectEqual(4, state.outbound_count);
    try std.testing.expect(!state.canUnregister(false));
    try std.testing.expectError(error.WorkbenchBusy, state.selectRecipe(false, .planks));
    for (0..4) |_| try std.testing.expect(state.arriveOutbound());
    try std.testing.expect(!state.arriveOutbound());
    try std.testing.expect(state.canUnregister(false));
}

test "workbench player starts recheck food for each bench and require a fresh action" {
    var states: [2]State = @splat(.{ .recipe = .plain_concrete });
    var food: Food = .{ .limited = 199 };
    for (&states, 0..) |*state, index| {
        for (0..3) |_| try std.testing.expect(state.depositInput(.crushed_stone));
        try std.testing.expect(state.depositInput(.cement));
        const time: Time = .{ .milliseconds = 50 * index };
        try std.testing.expect(!state.start(false, .player, time, time, &food));
        try std.testing.expect(state.start(true, .player, time, time, &food));
        for (0..3) |_| try std.testing.expect(state.depositInput(.crushed_stone));
        try std.testing.expect(state.depositInput(.cement));
    }
    try std.testing.expectEqual(199, food.limited);
    try std.testing.expect(states[0].settle(.{ .milliseconds = 60_000 }));
    try std.testing.expect(!states[1].settle(.{ .milliseconds = 60_000 }));
    try std.testing.expect(states[1].settle(.{ .milliseconds = 60_050 }));
    for (&states) |*state| {
        try std.testing.expectEqual(4, state.output.count(.plain_concrete));
        try std.testing.expectEqual(Worker.player, state.eligibleWorker(true, food));
        try std.testing.expectEqual(null, state.batch);
    }
    food = .{ .limited = 200 };
    const now: Time = .{ .milliseconds = 60_050 };
    try std.testing.expect(!states[0].start(true, .player, now, now, &food));
    try std.testing.expect(states[0].start(true, .npc, now, now, &food));
    try std.testing.expectEqual(0, food.limited);
    try std.testing.expectEqual(240_050, states[0].deadline().?.milliseconds);
    try std.testing.expectEqual(Worker.player, states[1].eligibleWorker(true, food));
}

test "workbench timing preserves sub-millisecond acceptance and bounds compensation" {
    var state: State = .{ .recipe = .planks };
    try std.testing.expect(state.depositInput(.tree_trunk));
    var food: Food = .unlimited;
    const accepted: Time = .{ .milliseconds = 7_000, .sub_ms_ns = 10 };
    try std.testing.expect(!state.start(true, .npc, accepted, .{ .milliseconds = 2_000, .sub_ms_ns = 9 }, &food));
    const assigned: Time = .{ .milliseconds = 2_000, .sub_ms_ns = 10 };
    try std.testing.expect(state.start(true, .npc, accepted, assigned, &food));
    try std.testing.expectEqual(accepted, state.batch.?.accepted);
    try std.testing.expectEqual(assigned, state.batch.?.started);
    try std.testing.expectEqual(Time{ .milliseconds = 32_000, .sub_ms_ns = 10 }, state.deadline().?);
    try std.testing.expect(state.valid());

    state = .{ .recipe = .plain_concrete };
    for (0..3) |_| try std.testing.expect(state.depositInput(.crushed_stone));
    try std.testing.expect(state.depositInput(.cement));
    try std.testing.expect(!state.start(true, .npc, accepted, assigned, &food));
    const overflow: Time = .{ .milliseconds = std.math.maxInt(u64) };
    try std.testing.expect(!state.start(true, .npc, overflow, overflow, &food));
    try std.testing.expectEqual(4, state.input.len);
    try std.testing.expect(state.start(true, .npc, accepted, accepted, &food));
}
