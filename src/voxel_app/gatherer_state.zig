//! Registered baskets and their observation-independent gathering schedule.
const std = @import("std");
const food = @import("food.zig");
const ClimateField = @import("world_environment.zig").ClimateField;
const Time = food.Time;

pub const Id = u64;
pub const max_records = 100_000;
const column_side = 32;
const radius = 3;
const diameter = 2 * radius + 1;
const max_columns = diameter * diameter;
const full_weight = 2 * column_side * column_side;
const fastest_cycle_seconds = 60;
const max_cycle_seconds = fastest_cycle_seconds * full_weight * max_columns * max_records;
const Column = [2]u32;
const Cell = [3]u32;

pub const ClimateSource = struct {
    world_columns: [2]u32,
    field: ?ClimateField = null,

    pub fn columnWeight(self: ClimateSource, column: Column) u16 {
        const field = self.field orelse return full_weight;
        const y_start = column[1] * column_side;
        const y_end = y_start + column_side;
        var weight: u16 = 0;
        for (0..column_side) |x| {
            const boundaries = field.boundaries(@as(i64, column[0]) * column_side + @as(i64, @intCast(x)));
            var lo: u32 = 0;
            for (ClimateField.bands, 0..) |climate, band| {
                const hi = if (band == boundaries.len) field.height else boundaries[band];
                const rows = @min(hi, y_end) -| @max(lo, y_start);
                weight += @as(u16, @intCast(rows)) * switch (climate) {
                    .frozen, .desert => @as(u16, 0),
                    .steppe => 1,
                    .temperate => 2,
                };
                lo = hi;
            }
        }
        return weight;
    }
};

const Area = struct {
    columns: [max_columns]Column = undefined,
    len: u8 = 0,

    fn around(center: Column, size: [2]u32) Area {
        var out: Area = .{};
        const first_x = @mod(@as(i64, center[0]) - radius, @as(i64, size[0]));
        const y_start = center[1] -| radius;
        const y_end = @min(center[1] + radius + 1, size[1]);
        for (y_start..y_end) |y| {
            for (0..@min(diameter, size[0])) |offset| {
                const x = @mod(first_x + @as(i64, @intCast(offset)), size[0]);
                out.columns[out.len] = .{ @intCast(x), @intCast(y) };
                out.len += 1;
            }
        }
        return out;
    }

    fn slice(self: *const Area) []const Column {
        return self.columns[0..self.len];
    }
};

pub const Projection = struct {
    units: food.Units,
    progress: f64,
    efficiency: f64,
    cycle_seconds: ?u64,
    remaining_ms: ?u64,
};

const CycleBoundary = struct {
    after_ns: u128,
    snapped: bool = false,
};

pub const Record = struct {
    id: Id,
    position: Cell,
    enabled: bool = true,
    units: food.Units = .zero,
    anchor: Time = .{},
    /// Completed fraction is progress_work / (progress_basis * ns_per_s).
    /// Changing the rate leaves this fraction intact.
    progress_work: u128 = 0,
    progress_basis: u64 = 1,
    /// Number of downward quantizations still reflected in this remainder.
    progress_roundings: u32 = 0,
    /// Most recent productive duration. A saved active rate must match overlap
    /// at restore, regardless of the basis needed to retain earned progress.
    basis_seconds: u64 = 0,
    /// Rebuilt from accepted food cargo. The basket protects its lifetime until handover.
    outstanding_trips: u32 = 0,

    efficiency: f64 = 0,
    cycle_seconds: ?u64 = null,

    pub fn isValidAt(self: Record, captured_at: Time) bool {
        return self.id != 0 and self.position[2] != 0 and self.units.count() <= food.units_per_crate and
            self.anchor.isValid() and captured_at.isValid() and Time.order(self.anchor, captured_at) != .gt and
            self.progress_work < cycleNs(self.progress_basis) and
            if (self.basis_seconds == 0) self.progress_work == 0 and self.progress_roundings == 0 else self.basis_seconds >= fastest_cycle_seconds and self.basis_seconds <= max_cycle_seconds;
    }

    pub fn project(self: Record, now: Time) Projection {
        var projected = self;
        projected.settle(now);
        return .{
            .units = projected.units,
            .progress = @as(f64, @floatFromInt(projected.progress_work)) / @as(f64, @floatFromInt(cycleNs(projected.progress_basis))),
            .efficiency = projected.efficiency,
            .cycle_seconds = projected.cycle_seconds,
            .remaining_ms = if (projected.cycle_seconds) |seconds|
                @intCast(ceilDiv(projected.cycleBoundary(seconds).after_ns, std.time.ns_per_ms))
            else
                null,
        };
    }

    pub fn foodUnits(self: Record, now: Time) food.Units {
        var projected = self;
        projected.settle(now);
        return projected.units;
    }

    pub fn foodUntilNextIncrease(self: Record, now: Time) struct { units: food.Units, next_increase: ?Time } {
        var projected = self;
        projected.settle(now);
        return .{
            .units = projected.units,
            .next_increase = if (projected.units.count() < food.units_per_crate) projected.deadline() else null,
        };
    }

    pub fn exportLoad(self: Record, now: Time) ?food.Crate {
        var projected = self;
        projected.settle(now);
        if (projected.units.count() < food.basket_export_minimum or
            (projected.enabled and !projected.matureExport())) return null;
        return food.Crate.init(projected.units) catch unreachable;
    }

    /// Harvest notifications handle smaller balances. A basket with enough
    /// stock can become exportable before its next harvest changes that stock.
    pub fn nextExport(self: Record, now: Time) ?Time {
        var projected = self;
        projected.settle(now);
        if (!projected.enabled or projected.units.count() < food.basket_export_minimum or projected.matureExport()) return null;
        const seconds = projected.cycle_seconds orelse return null;
        const work = 4 * cycleNs(projected.progress_basis) - 5 * projected.progress_work;
        const elapsed: u128 = @intCast(std.math.divCeil(u192, @as(u192, work) * seconds, 5 * @as(u192, projected.progress_basis)) catch unreachable);
        return nsToTime(toNs(now) + elapsed);
    }

    fn matureExport(self: Record) bool {
        return 5 * self.progress_work >= 4 * cycleNs(self.progress_basis);
    }

    pub fn nextHarvest(self: Record, now: Time) ?Time {
        var projected = self;
        projected.settle(now);
        return projected.deadline();
    }

    pub fn settle(self: *Record, now: Time) void {
        if (Time.order(now, self.anchor) != .gt) return;
        if (self.cycle_seconds) |seconds| {
            self.accrue(toNs(now) - toNs(self.anchor), seconds);
        } else if (!self.enabled) {
            const ticks = food.Tick.at(now).elapsedSince(.at(self.anchor));
            self.units = .init(@intCast(self.units.count() -| (ticks *| food.units_lost_per_tick)));
        }
        self.anchor = now;
    }

    fn accrue(self: *Record, elapsed_ns: u128, seconds: u64) void {
        const duration = cycleNs(seconds);
        if (self.progress_roundings != 0) {
            const boundary = self.cycleBoundary(seconds);
            if (boundary.snapped and elapsed_ns % duration == boundary.after_ns) {
                self.units = .init(food.units_per_crate);
                self.progress_work = 0;
                self.progress_basis = seconds;
                self.progress_roundings = 0;
                return;
            }
        }
        if (self.progress_basis == seconds or self.progress_work == 0) {
            const work = self.progress_work + elapsed_ns;
            if (work >= duration) self.units = .init(food.units_per_crate);
            self.progress_work = work % duration;
            self.progress_basis = seconds;
            return;
        }
        if (elapsed_ns >= duration) self.units = .init(food.units_per_crate);
        const elapsed = elapsed_ns % duration;
        if (elapsed == 0) return;
        const shared = std.math.gcd(self.progress_basis, seconds);
        const old_scale = seconds / shared;
        const new_scale = self.progress_basis / shared;
        const combined_basis = @as(u128, self.progress_basis) * old_scale;
        if (std.math.cast(u64, combined_basis)) |basis| {
            const full = cycleNs(basis);
            const combined = self.progress_work * old_scale + elapsed * new_scale;
            if (combined >= full) self.units = .init(food.units_per_crate);
            self.progress_work = combined % full;
            self.progress_basis = basis;
            return;
        }

        // Long sequences of unrelated cycle lengths can exceed the stored
        // denominator. Decide the harvest exactly before reducing the fraction.
        const full = @as(u192, combined_basis) * std.time.ns_per_s;
        const combined = @as(u192, self.progress_work) * old_scale + @as(u192, elapsed) * new_scale;
        if (combined >= full) self.units = .init(food.units_per_crate);
        const remainder = combined % full;
        const reduction = std.math.gcd(combined_basis, @as(u128, @intCast(remainder % combined_basis)));
        if (std.math.cast(u64, combined_basis / reduction)) |basis| {
            self.progress_work = @intCast(remainder / reduction);
            self.progress_basis = basis;
            return;
        }
        // Use the largest denominator divisible by the current rate, so further
        // accrual at this rate remains exact. Round the remainder down only here.
        // One discarded unit is less than 4e-8 ns at any supported rate.
        const max_basis = std.math.maxInt(u64);
        self.progress_basis = max_basis - max_basis % seconds;
        const scaled = @as(u256, remainder) * self.progress_basis;
        self.progress_work = @intCast(scaled / combined_basis);
        if (scaled != @as(u256, self.progress_work) * combined_basis) self.progress_roundings +|= 1;
    }

    fn deadline(self: Record) ?Time {
        const seconds = self.cycle_seconds orelse return null;
        const ns = toNs(self.anchor) + self.cycleBoundary(seconds).after_ns;
        return nsToTime(ns);
    }

    fn cycleBoundary(self: Record, seconds: u64) CycleBoundary {
        if (self.progress_work == 0) return .{ .after_ns = cycleNs(seconds) };
        const work = cycleNs(self.progress_basis) - self.progress_work;
        if (self.progress_basis == seconds) return .{ .after_ns = work };
        const fractional_ns = (work % self.progress_basis) * seconds;
        const whole_ns = (work / self.progress_basis) * seconds + fractional_ns / self.progress_basis;
        const remainder = fractional_ns % self.progress_basis;
        if (remainder == 0) return .{ .after_ns = whole_ns };
        // A compressed fraction is a lower bound. Resolve a possible exact
        // crossing only when its error can explain the gap and the gap is
        // below 1/4096 ns. Never turn that allowance into next-cycle progress.
        if (self.progress_roundings != 0 and whole_ns != 0 and remainder * 4096 < self.progress_basis) {
            const minimum_fallback_basis = std.math.maxInt(u64) - max_cycle_seconds;
            const loss_bound = (@as(u128, self.progress_roundings) * seconds) *| self.progress_basis;
            if (remainder * minimum_fallback_basis < loss_bound) return .{ .after_ns = whole_ns, .snapped = true };
        }
        return .{ .after_ns = whole_ns + 1 };
    }

    fn applyRate(self: *Record, rate: Rate) void {
        self.efficiency = rate.efficiency;
        self.cycle_seconds = rate.cycle_seconds;
        if (rate.cycle_seconds) |seconds| self.basis_seconds = seconds;
    }
};

fn cycleNs(seconds: u64) u128 {
    return @as(u128, seconds) * std.time.ns_per_s;
}

fn toNs(time: Time) u128 {
    return @as(u128, time.milliseconds) * std.time.ns_per_ms + time.sub_ms_ns;
}

fn nsToTime(ns: u128) ?Time {
    const ms = std.math.cast(u64, ns / std.time.ns_per_ms) orelse return null;
    return .{ .milliseconds = ms, .sub_ms_ns = @intCast(ns % std.time.ns_per_ms) };
}

fn ceilDiv(value: u128, divisor: u128) u128 {
    return (value + divisor - 1) / divisor;
}

const Share = struct {
    weight: u16 = 0,
    competitors: u32 = 1,
};

const Rate = struct {
    efficiency: f64 = 0,
    cycle_seconds: ?u64 = null,

    fn fromShares(shares: []const Share) Rate {
        // Bound the exact sum between two 64-bit fixed-point fractions.
        // In the ordinary case both bounds round to the same cycle length.
        const scale = 1 << 64;
        var lower: u128 = 0;
        var remainder_count: u8 = 0;
        for (shares) |share| {
            const numerator = @as(u128, share.weight) * scale;
            lower += numerator / share.competitors;
            remainder_count += @intFromBool(numerator % share.competitors != 0);
        }
        if (lower == 0) return .{};
        const full = @as(u128, shares.len) * full_weight * scale;
        const target = fastest_cycle_seconds * full;
        const min_seconds = roundedRatio(target, lower + remainder_count);
        const max_seconds = roundedRatio(target, lower);
        return .{
            .efficiency = @as(f64, @floatFromInt(lower)) / @as(f64, @floatFromInt(full)),
            .cycle_seconds = if (min_seconds == max_seconds) min_seconds else exactSeconds(shares, min_seconds, max_seconds),
        };
    }

    fn roundedRatio(numerator: u128, denominator: u128) u64 {
        return @intCast((2 * numerator + denominator) / (2 * denominator));
    }

    fn exactSeconds(shares: []const Share, min: u64, max: u64) u64 {
        // At most 49 ratios with denominators <= max_records, so the product
        // and both sides of the comparison fit even without reducing fractions.
        const Wide = u1024;
        var numerator: Wide = 0;
        var denominator: Wide = 1;
        for (shares) |share| {
            if (share.weight == 0) continue;
            numerator = numerator * share.competitors + denominator * share.weight;
            denominator *= share.competitors;
        }
        const target = 2 * fastest_cycle_seconds * full_weight * @as(Wide, shares.len) * denominator;
        var lo = min;
        var hi = max;
        while (lo < hi) {
            const mid = lo + (hi - lo + 1) / 2;
            if (target >= (2 * @as(Wide, mid) - 1) * numerator) lo = mid else hi = mid - 1;
        }
        return lo;
    }
};

const ColumnEntry = struct {
    weight: u16,
    enabled: u32 = 0,
    centers: std.ArrayList(Column) = .empty,
};

const CenterEntry = struct {
    area: Area,
    enabled: std.ArrayList(Id) = .empty,
    registered: u32 = 0,
    affected: bool = false,
};

const Entry = struct {
    record: Record,
    center_index: u32,
    chunk_index: u32,
    deadline: Time = .{},
    deadline_index: ?u32 = null,
};

pub const Changed = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque, Cell) void,
    food_changed: ?*const fn (*anyopaque, Cell, bool) void = null,

    fn noteFoodChange(self: Changed, record: *const Record, before: food.Units) void {
        if (record.units == before) return;
        if (self.food_changed) |notify| notify(self.context, record.position, record.units.count() > before.count());
    }
};

pub const PreparedRegistration = struct {
    positions: []const Cell,
};

pub const State = struct {
    next_id: Id = 1,
    records: std.AutoHashMapUnmanaged(Id, Entry) = .empty,
    by_cell: std.AutoHashMapUnmanaged(Cell, Id) = .empty,
    by_chunk: std.AutoHashMapUnmanaged(Cell, std.ArrayList(Id)) = .empty,
    chunk_revision: u64 = 0,
    centers: std.AutoHashMapUnmanaged(Column, CenterEntry) = .empty,
    columns: std.AutoHashMapUnmanaged(Column, ColumnEntry) = .empty,
    affected: std.ArrayList(Column) = .empty,
    deadlines: std.ArrayList(Id) = .empty,

    pending_cells: std.ArrayList(Cell) = .empty,
    pending_chunks: std.AutoHashMapUnmanaged(Cell, u32) = .empty,
    pending_centers: std.AutoHashMapUnmanaged(Column, u32) = .empty,
    pending_columns: std.AutoHashMapUnmanaged(Column, u32) = .empty,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var chunks = self.by_chunk.valueIterator();
        while (chunks.next()) |entry| entry.deinit(allocator);
        self.by_chunk.deinit(allocator);
        var centers = self.centers.valueIterator();
        while (centers.next()) |entry| entry.enabled.deinit(allocator);
        self.centers.deinit(allocator);
        var columns = self.columns.valueIterator();
        while (columns.next()) |entry| entry.centers.deinit(allocator);
        self.columns.deinit(allocator);
        self.affected.deinit(allocator);
        self.deadlines.deinit(allocator);
        self.pending_cells.deinit(allocator);
        self.pending_chunks.deinit(allocator);
        self.pending_centers.deinit(allocator);
        self.pending_columns.deinit(allocator);
        self.records.deinit(allocator);
        self.by_cell.deinit(allocator);
        self.* = .{};
    }

    pub fn get(self: *const State, id: Id) ?*const Record {
        const entry = self.records.getPtr(id) orelse return null;
        return &entry.record;
    }

    pub fn at(self: *const State, position: Cell) ?*const Record {
        return self.get(self.by_cell.get(position) orelse return null);
    }

    pub fn inChunk(self: *const State, chunk: Cell) []const Id {
        return if (self.by_chunk.get(chunk)) |ids| ids.items else &.{};
    }

    /// Reserve every index entry before terrain commits. A caller may abandon
    /// the plan; unused entries are discarded on the next preparation.
    pub fn prepareRegistration(self: *State, allocator: std.mem.Allocator, source: ClimateSource, positions: []const Cell) !PreparedRegistration {
        self.cancelRegistration(allocator);
        if (positions.len > max_records - self.records.count() or self.next_id > std.math.maxInt(Id) - positions.len)
            return error.GathererCapacity;
        errdefer self.cancelRegistration(allocator);
        try self.records.ensureUnusedCapacity(allocator, @intCast(positions.len));
        try self.by_cell.ensureUnusedCapacity(allocator, @intCast(positions.len));
        try self.pending_cells.ensureTotalCapacity(allocator, positions.len);
        try self.deadlines.ensureTotalCapacity(allocator, self.records.count() + positions.len);
        for (positions) |position| {
            const chunk = chunkOf(position);
            if (position[2] == 0 or chunk[0] >= source.world_columns[0] or chunk[1] >= source.world_columns[1])
                return error.InvalidGatherer;
            const cell = self.by_cell.getOrPutAssumeCapacity(position);
            if (cell.found_existing) return error.InvalidGatherer;
            cell.value_ptr.* = 0;
            self.pending_cells.appendAssumeCapacity(position);
            try increment(&self.pending_chunks, allocator, chunk);
            try increment(&self.pending_centers, allocator, centerOf(position));
        }

        var chunks = self.pending_chunks.iterator();
        while (chunks.next()) |pending| {
            const in_chunk = try self.by_chunk.getOrPut(allocator, pending.key_ptr.*);
            if (!in_chunk.found_existing) in_chunk.value_ptr.* = .empty;
            try in_chunk.value_ptr.ensureUnusedCapacity(allocator, pending.value_ptr.*);
        }
        var centers = self.pending_centers.iterator();
        while (centers.next()) |pending| {
            const column = pending.key_ptr.*;
            const center = try self.centers.getOrPut(allocator, column);
            if (!center.found_existing) {
                center.value_ptr.* = .{ .area = .around(column, source.world_columns) };
                for (center.value_ptr.area.slice()) |covered| try increment(&self.pending_columns, allocator, covered);
            }
            try center.value_ptr.enabled.ensureTotalCapacity(allocator, center.value_ptr.registered + pending.value_ptr.*);
        }
        var columns = self.pending_columns.iterator();
        while (columns.next()) |pending| {
            const in_column = try self.columns.getOrPut(allocator, pending.key_ptr.*);
            if (!in_column.found_existing) in_column.value_ptr.* = .{ .weight = source.columnWeight(pending.key_ptr.*) };
            try in_column.value_ptr.centers.ensureUnusedCapacity(allocator, pending.value_ptr.*);
        }
        try self.affected.ensureTotalCapacity(allocator, self.centers.count());
        return .{ .positions = positions };
    }

    pub fn cancelRegistration(self: *State, allocator: std.mem.Allocator) void {
        for (self.pending_cells.items) |cell| _ = self.by_cell.remove(cell);
        var chunks = self.pending_chunks.keyIterator();
        while (chunks.next()) |chunk| if (self.by_chunk.getPtr(chunk.*)) |entry| {
            if (entry.items.len != 0) continue;
            entry.deinit(allocator);
            _ = self.by_chunk.remove(chunk.*);
        };
        var centers = self.pending_centers.keyIterator();
        while (centers.next()) |center| if (self.centers.getPtr(center.*)) |entry| {
            if (entry.registered != 0) continue;
            entry.enabled.deinit(allocator);
            _ = self.centers.remove(center.*);
        };
        var columns = self.pending_columns.keyIterator();
        while (columns.next()) |column| if (self.columns.getPtr(column.*)) |entry| {
            if (entry.centers.items.len != 0) continue;
            entry.centers.deinit(allocator);
            _ = self.columns.remove(column.*);
        };
        self.clearPreparation();
    }

    fn clearPreparation(self: *State) void {
        self.pending_cells.clearRetainingCapacity();
        self.pending_chunks.clearRetainingCapacity();
        self.pending_centers.clearRetainingCapacity();
        self.pending_columns.clearRetainingCapacity();
    }

    /// A batch changes all overlap counts at one effective time and invalidates
    /// each affected center once, regardless of the number of changed columns.
    pub fn commitRegistration(self: *State, prepared: PreparedRegistration, now: Time, changed: ?Changed) Id {
        const first_id = self.next_id;
        for (prepared.positions) |position| {
            self.insertPrepared(.{ .id = self.next_id, .position = position, .anchor = now });
            self.next_id += 1;
        }
        var centers = self.pending_centers.iterator();
        while (centers.next()) |pending| {
            const center = self.centers.getPtr(pending.key_ptr.*).?;
            self.adjustCompetition(&center.area, pending.value_ptr.*, true);
        }
        self.clearPreparation();
        self.recomputeAffected(now, changed);
        if (changed) |notify| {
            for (prepared.positions) |position| {
                if (self.at(position).?.cycle_seconds == null) notify.changed(notify.context, position);
            }
        }
        return first_id;
    }

    fn insertPrepared(self: *State, record: Record) void {
        const position = record.position;
        const center_column = centerOf(position);
        const center = self.centers.getPtr(center_column).?;
        const chunk = self.by_chunk.getPtr(chunkOf(position)).?;
        if (center.registered == 0) {
            for (center.area.slice()) |column| self.columns.getPtr(column).?.centers.appendAssumeCapacity(center_column);
        }
        var installed = record;
        installed.efficiency = 0;
        installed.cycle_seconds = null;
        self.records.putAssumeCapacityNoClobber(installed.id, .{
            .record = installed,
            .chunk_index = @intCast(chunk.items.len),
            .center_index = @intCast(center.enabled.items.len),
        });
        self.by_cell.getPtr(position).?.* = installed.id;
        center.registered += 1;
        if (installed.enabled) center.enabled.appendAssumeCapacity(installed.id);
        chunk.appendAssumeCapacity(installed.id);
        self.chunk_revision +%= 1;
    }

    pub fn setEnabled(self: *State, id: Id, enabled: bool, now: Time, changed: ?Changed) bool {
        const entry = self.records.getPtr(id) orelse return false;
        const record = &entry.record;
        if (record.enabled == enabled) return true;
        const before = record.units;
        self.removeDeadline(entry);
        record.settle(now);
        record.enabled = enabled;
        const center = self.centers.getPtr(centerOf(record.position)).?;
        if (enabled) {
            entry.center_index = @intCast(center.enabled.items.len);
            center.enabled.appendAssumeCapacity(id);
        } else {
            _ = center.enabled.swapRemove(entry.center_index);
            if (entry.center_index < center.enabled.items.len) {
                self.records.getPtr(center.enabled.items[entry.center_index]).?.center_index = entry.center_index;
            }
            record.applyRate(.{});
        }
        self.adjustCompetition(&center.area, 1, enabled);
        self.recomputeAffected(now, changed);
        if (changed) |notify| {
            if (record.cycle_seconds == null) notify.changed(notify.context, record.position);
            notify.noteFoodChange(record, before);
        }
        return true;
    }

    pub fn take(self: *State, id: Id, now: Time) ?food.CrateState {
        const entry = self.records.getPtr(id) orelse return null;
        const record = &entry.record;
        self.removeDeadline(entry);
        record.settle(now);
        self.insertDeadline(entry);
        const crate = food.Crate.init(record.units) catch return null;
        record.units = .zero;
        return .{ .crate = crate, .settled_tick = .at(now) };
    }

    /// Payment has already checked the registration and its settled balance.
    pub fn commitFoodDebit(self: *State, id: Id, now: Time, units: food.Units) void {
        const entry = self.records.getPtr(id).?;
        self.removeDeadline(entry);
        entry.record.settle(now);
        entry.record.units = .init(entry.record.units.count() - units.count());
        self.insertDeadline(entry);
    }

    pub fn beginExport(self: *State, id: Id) void {
        self.records.getPtr(id).?.record.outstanding_trips += 1;
    }

    pub fn finishExport(self: *State, id: Id) void {
        self.records.getPtr(id).?.record.outstanding_trips -= 1;
    }

    pub fn unregister(self: *State, allocator: std.mem.Allocator, id: Id) bool {
        const entry = self.records.getPtr(id) orelse return false;
        if (entry.record.enabled or entry.record.outstanding_trips != 0) return false;
        const chunk_cell = chunkOf(entry.record.position);
        const chunk = self.by_chunk.getPtr(chunk_cell).?;
        _ = chunk.swapRemove(entry.chunk_index);
        self.chunk_revision +%= 1;
        if (entry.chunk_index < chunk.items.len) self.records.getPtr(chunk.items[entry.chunk_index]).?.chunk_index = entry.chunk_index;
        if (chunk.items.len == 0) {
            chunk.deinit(allocator);
            _ = self.by_chunk.remove(chunk_cell);
        }
        const center_column = centerOf(entry.record.position);
        const center = self.centers.getPtr(center_column).?;
        center.registered -= 1;
        if (center.registered == 0) {
            for (center.area.slice()) |column| {
                const covered = self.columns.getPtr(column).?;
                const index = for (covered.centers.items, 0..) |candidate, index| {
                    if (std.meta.eql(candidate, center_column)) break index;
                } else unreachable;
                _ = covered.centers.swapRemove(index);
                if (covered.centers.items.len == 0) {
                    covered.centers.deinit(allocator);
                    _ = self.columns.remove(column);
                }
            }
            center.enabled.deinit(allocator);
            _ = self.centers.remove(center_column);
        }
        _ = self.by_cell.remove(entry.record.position);
        return self.records.remove(id);
    }

    pub fn restore(self: *State, allocator: std.mem.Allocator, source: ClimateSource, records: []const Record, next_id: Id, now: Time) !void {
        if (next_id == 0 or records.len > max_records) return error.InvalidGatherer;
        var rebuilt: State = .{};
        errdefer rebuilt.deinit(allocator);
        const positions = try allocator.alloc(Cell, records.len);
        defer allocator.free(positions);
        for (records, positions) |record, *position| {
            if (!record.isValidAt(now) or record.id >= next_id) return error.InvalidGatherer;
            position.* = record.position;
        }
        _ = try rebuilt.prepareRegistration(allocator, source, positions);
        for (records) |record| {
            if (rebuilt.get(record.id) != null) return error.InvalidGatherer;
            rebuilt.insertPrepared(record);
        }
        rebuilt.clearPreparation();
        rebuilt.next_id = next_id;
        var centers = rebuilt.centers.valueIterator();
        while (centers.next()) |center| {
            if (center.enabled.items.len != 0) rebuilt.adjustCompetition(&center.area, @intCast(center.enabled.items.len), true);
        }
        for (rebuilt.affected.items) |column| {
            const center = rebuilt.centers.getPtr(column).?;
            center.affected = false;
            const rate = rebuilt.centerRate(center);
            for (center.enabled.items) |id| {
                const entry = rebuilt.records.getPtr(id).?;
                const record = &entry.record;
                if (rate.cycle_seconds) |seconds| {
                    if (seconds != record.basis_seconds) return error.InvalidGatherer;
                }
                record.applyRate(rate);
                rebuilt.insertDeadline(entry);
            }
        }
        rebuilt.affected.clearRetainingCapacity();
        self.deinit(allocator);
        self.* = rebuilt;
    }

    fn adjustCompetition(self: *State, area: *const Area, count: u32, enabled: bool) void {
        for (area.slice()) |column| {
            const entry = self.columns.getPtr(column).?;
            if (enabled) entry.enabled += count else entry.enabled -= count;
            for (entry.centers.items) |center_column| {
                const center = self.centers.getPtr(center_column).?;
                if (center.affected or center.enabled.items.len == 0) continue;
                center.affected = true;
                self.affected.appendAssumeCapacity(center_column);
            }
        }
    }

    fn centerRate(self: *const State, center: *const CenterEntry) Rate {
        var shares: [max_columns]Share = undefined;
        for (center.area.slice(), 0..) |column, index| {
            const entry = self.columns.getPtr(column).?;
            shares[index] = .{
                .weight = if (entry.enabled == 0) 0 else entry.weight,
                .competitors = @max(1, entry.enabled),
            };
        }
        return .fromShares(shares[0..center.area.len]);
    }

    fn recomputeAffected(self: *State, now: Time, changed: ?Changed) void {
        for (self.affected.items) |column| {
            const center = self.centers.getPtr(column).?;
            center.affected = false;
            const rate = self.centerRate(center);
            for (center.enabled.items) |id| {
                const entry = self.records.getPtr(id).?;
                const record = &entry.record;
                if (record.efficiency == rate.efficiency and record.cycle_seconds == rate.cycle_seconds) continue;
                const before = record.units;
                self.removeDeadline(entry);
                record.settle(now);
                record.applyRate(rate);
                self.insertDeadline(entry);
                if (changed) |notify| {
                    notify.changed(notify.context, record.position);
                    notify.noteFoodChange(record, before);
                }
            }
        }
        self.affected.clearRetainingCapacity();
    }

    pub fn nextDeadline(self: *const State) ?Time {
        if (self.deadlines.items.len == 0) return null;
        return self.records.getPtr(self.deadlines.items[0]).?.deadline;
    }

    /// Settle one due basket, even after several elapsed cycles. Overwriting
    /// stock makes intermediate harvests redundant in the absence of a transfer.
    pub fn settleNext(self: *State, now: Time) ?Id {
        return if (self.settleNextChanged(now)) |result| result.id else null;
    }

    pub const Settlement = struct { id: Id, changed: bool, increased: bool };

    pub fn settleNextChanged(self: *State, now: Time) ?Settlement {
        const due = self.nextDeadline() orelse return null;
        if (Time.order(due, now) == .gt) return null;
        const id = self.deadlines.items[0];
        const entry = self.records.getPtr(id).?;
        const before = entry.record.units.count();
        self.removeDeadline(entry);
        entry.record.settle(now);
        self.insertDeadline(entry);
        const after = entry.record.units.count();
        return .{ .id = id, .changed = before != after, .increased = before < after };
    }

    fn deadlineLess(self: *const State, a: Id, b: Id) bool {
        const order = Time.order(self.records.getPtr(a).?.deadline, self.records.getPtr(b).?.deadline);
        return order == .lt or (order == .eq and a < b);
    }

    fn swapDeadlines(self: *State, a: usize, b: usize) void {
        const items = self.deadlines.items;
        std.mem.swap(Id, &items[a], &items[b]);
        self.records.getPtr(items[a]).?.deadline_index = @intCast(a);
        self.records.getPtr(items[b]).?.deadline_index = @intCast(b);
    }

    fn fixDeadline(self: *State, start: usize) void {
        const items = self.deadlines.items;
        var at_index = start;
        while (at_index > 0) {
            const parent = (at_index - 1) / 2;
            if (!self.deadlineLess(items[at_index], items[parent])) break;
            self.swapDeadlines(at_index, parent);
            at_index = parent;
        }
        while (at_index * 2 + 1 < items.len) {
            var child = at_index * 2 + 1;
            if (child + 1 < items.len and self.deadlineLess(items[child + 1], items[child])) child += 1;
            if (!self.deadlineLess(items[child], items[at_index])) break;
            self.swapDeadlines(at_index, child);
            at_index = child;
        }
    }

    fn insertDeadline(self: *State, entry: *Entry) void {
        const deadline = entry.record.deadline() orelse return;
        std.debug.assert(entry.deadline_index == null);
        const index = self.deadlines.items.len;
        entry.deadline_index = @intCast(index);
        entry.deadline = deadline;
        self.deadlines.appendAssumeCapacity(entry.record.id);
        self.fixDeadline(index);
    }

    fn removeDeadline(self: *State, entry: *Entry) void {
        const index = entry.deadline_index orelse return;
        _ = self.deadlines.swapRemove(index);
        entry.deadline_index = null;
        if (index >= self.deadlines.items.len) return;
        self.records.getPtr(self.deadlines.items[index]).?.deadline_index = index;
        self.fixDeadline(index);
    }
};

fn increment(map: anytype, allocator: std.mem.Allocator, key: anytype) !void {
    const entry = try map.getOrPut(allocator, key);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* += 1;
}

fn chunkOf(position: Cell) Cell {
    return .{ position[0] / column_side, position[1] / column_side, position[2] / column_side };
}

fn centerOf(position: Cell) Column {
    return .{ position[0] / column_side, position[1] / column_side };
}

test "gatherer column spans match direct climate classification" {
    const climate: ClimateSource = .{
        .world_columns = .{ 128, 64 },
        .field = .{ .seed = 1234567, .width = 4096, .height = 2048, .displacement = 76 },
    };
    for ([_]u32{ 0, 7, 64, 127 }) |column_x| {
        for (0..climate.world_columns[1]) |column_y| {
            var weight: u16 = 0;
            for (0..column_side) |x| {
                for (0..column_side) |y| {
                    const cell_x = column_x * column_side + @as(u32, @intCast(x));
                    const cell_y = @as(u32, @intCast(column_y * column_side + y));
                    weight += switch (climate.field.?.at(cell_x, cell_y)) {
                        .temperate => @as(u16, 2),
                        .steppe => 1,
                        .frozen, .desert => 0,
                    };
                }
            }
            try std.testing.expectEqual(weight, climate.columnWeight(.{ column_x, @intCast(column_y) }));
        }
    }
}

test "gatherer rounds the entire climate-weighted cycle once" {
    try std.testing.expectEqual(@as(?u64, 60), Rate.fromShares(&.{.{ .weight = full_weight }}).cycle_seconds);
    try std.testing.expectEqual(@as(?u64, 120), Rate.fromShares(&.{.{ .weight = full_weight / 2 }}).cycle_seconds);
    try std.testing.expectEqual(null, Rate.fromShares(&.{.{}}).cycle_seconds);
    try std.testing.expectEqual(@as(?u64, 79), Rate.fromShares(&.{.{ .weight = 1556 }}).cycle_seconds);
    const mixed = Rate.fromShares(&.{.{ .weight = 1536, .competitors = 2 }});
    try std.testing.expectEqual(@as(?u64, 160), mixed.cycle_seconds);
    try std.testing.expectEqual(0.375, mixed.efficiency);
    // 245760 / (1643 + 263 / 299) is exactly 149.5 seconds.
    var near_tie = [_]Share{ .{ .weight = 1643 }, .{ .weight = 263, .competitors = 299 } };
    try std.testing.expectEqual(@as(?u64, 150), Rate.fromShares(&near_tie).cycle_seconds);
    near_tie[1].weight += 1;
    try std.testing.expectEqual(@as(?u64, 149), Rate.fromShares(&near_tie).cycle_seconds);
}

test "gatherers preserve overlap progress across the seam and elevations" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 4, 4 } };
    var state: State = .{};
    defer state.deinit(allocator);

    const first_position: Cell = .{ 0, 0, 10 };
    var prepared = try state.prepareRegistration(allocator, climate, &.{first_position});
    const first = state.commitRegistration(prepared, .{}, null);
    try std.testing.expectEqual(@as(usize, 16), state.columns.count());
    try std.testing.expectEqual(@as(?Time, .{ .milliseconds = 60_000 }), state.nextDeadline());

    const second_position: Cell = .{ 127, 0, 50 };
    prepared = try state.prepareRegistration(allocator, climate, &.{second_position});
    const second = state.commitRegistration(prepared, .{ .milliseconds = 30_000 }, null);
    try std.testing.expectEqual(first, state.at(first_position).?.id);
    try std.testing.expectEqualSlices(Id, &.{second}, state.inChunk(.{ 3, 0, 1 }));
    const first_view = state.get(first).?.project(.{ .milliseconds = 30_000 });
    try std.testing.expectEqual(0.5, first_view.progress);
    try std.testing.expectEqual(0.5, first_view.efficiency);
    try std.testing.expectEqual(@as(?u64, 60_000), first_view.remaining_ms);
    try std.testing.expectEqual(@as(?Time, .{ .milliseconds = 90_000 }), state.nextDeadline());

    const late: Time = .{ .milliseconds = 95_000 };
    try std.testing.expectEqual(first, state.settleNext(late));
    try std.testing.expectEqual(null, state.settleNext(late));
    try std.testing.expectEqual(@as(u32, 1000), state.get(first).?.units.count());
    try std.testing.expect(state.setEnabled(second, false, late, null));
    const after_stop = state.get(first).?.project(late);
    try std.testing.expectApproxEqAbs(5.0 / 120.0, after_stop.progress, 1e-15);
    try std.testing.expectEqual(@as(?u64, 57_500), after_stop.remaining_ms);
    try std.testing.expectEqual(1.0, after_stop.efficiency);

    try std.testing.expect(state.unregister(allocator, second));
    try std.testing.expectEqual(null, state.get(second));
    try std.testing.expectEqual(null, state.at(second_position));
    try std.testing.expectEqual(@as(usize, 0), state.inChunk(.{ 3, 0, 1 }).len);
    prepared = try state.prepareRegistration(allocator, climate, &.{second_position});
    const renewed = state.commitRegistration(prepared, late, null);
    try std.testing.expect(renewed > second);
    try std.testing.expectEqual(0.0, state.get(renewed).?.project(late).progress);
}

test "gatherer changes advance old rates before coalesced competition updates" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 16, 16 } };
    var state: State = .{};
    defer state.deinit(allocator);
    const Counter = struct {
        count: usize = 0,
        fn increment(context: *anyopaque, _: Cell) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
        }
    };
    var counter: Counter = .{};
    const changed: Changed = .{ .context = &counter, .changed = Counter.increment };
    const original: Cell = .{ 5 * 32, 5 * 32, 20 };
    const first = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{original}), .{}, changed);
    try std.testing.expectEqual(@as(usize, 1), counter.count);
    counter.count = 0;
    const new: []const Cell = &.{ .{ 6 * 32, 5 * 32, 20 }, .{ 6 * 32, 5 * 32, 24 } };
    const now: Time = .{ .milliseconds = 90_000 };
    const second = state.commitRegistration(try state.prepareRegistration(allocator, climate, new), now, changed);
    const first_view = state.get(first).?.project(now);
    try std.testing.expectEqual(@as(usize, 3), counter.count);
    try std.testing.expectEqual(@as(u32, 1000), first_view.units.count());
    try std.testing.expectEqual(0.5, first_view.progress);
    try std.testing.expectApproxEqAbs((7.0 + 42.0 / 3.0) / 49.0, first_view.efficiency, 1e-15);
    try std.testing.expectEqual(@as(?u64, 140), first_view.cycle_seconds);
    const second_view = state.get(second).?.project(now);
    try std.testing.expectApproxEqAbs((7.0 / 2.0 + 42.0 / 3.0) / 49.0, second_view.efficiency, 1e-15);
    try std.testing.expectEqual(@as(?u64, 168), second_view.cycle_seconds);
    try std.testing.expectEqual(0.0, second_view.progress);
}

test "gatherer freezes stopped progress and decays only after the stop boundary" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 4, 4 } };
    var state: State = .{};
    defer state.deinit(allocator);
    const id = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 0, 0, 10 }}), .{}, null);
    try std.testing.expectEqual(@as(?Id, id), state.settleNext(.{ .milliseconds = 60_000 }));
    try std.testing.expectEqual(@as(u32, 1000), state.take(id, .{ .milliseconds = 75_000 }).?.crate.units.count());
    try std.testing.expectEqual(0.25, state.get(id).?.project(.{ .milliseconds = 75_000 }).progress);
    try std.testing.expectEqual(null, state.take(id, .{ .milliseconds = 75_001 }));
    state.records.getPtr(id).?.record.units = .init(250);
    try std.testing.expectEqual(@as(?Id, id), state.settleNext(.{ .milliseconds = 120_000 }));
    try std.testing.expectEqual(@as(u32, 1000), state.get(id).?.units.count());
    const stop: Time = .{ .milliseconds = 150_000 };
    try std.testing.expect(state.setEnabled(id, false, stop, null));
    try std.testing.expectEqual(null, state.nextDeadline());
    const resumed_at: Time = .{ .milliseconds = 210_000 };
    const stopped = state.get(id).?.project(resumed_at);
    try std.testing.expectEqual(0.5, stopped.progress);
    try std.testing.expectEqual(@as(u32, 900), stopped.units.count());
    try std.testing.expectEqual(@as(u32, 900), state.take(id, resumed_at).?.crate.units.count());
    try std.testing.expect(state.setEnabled(id, true, resumed_at, null));
    try std.testing.expectEqual(@as(?Time, .{ .milliseconds = 240_000 }), state.nextDeadline());
    try std.testing.expectEqual(0.5, state.get(id).?.project(resumed_at).progress);
    try std.testing.expect(!state.unregister(allocator, id));
    try std.testing.expect(state.setEnabled(id, false, resumed_at, null));
    state.records.getPtr(id).?.record.outstanding_trips = 1;
    try std.testing.expect(!state.unregister(allocator, id));
    state.records.getPtr(id).?.record.outstanding_trips = 0;
    try std.testing.expect(state.unregister(allocator, id));
    try std.testing.expectEqual(@as(usize, 0), state.columns.count());
}

test "gatherer preparation is atomic and restore rejects incoherent active rates" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 4, 4 } };
    var state: State = .{};
    defer state.deinit(allocator);
    const cells: []const Cell = &.{ .{ 0, 0, 10 }, .{ 0, 0, 11 } };
    _ = try state.prepareRegistration(allocator, climate, cells);
    try std.testing.expectEqual(null, state.at(cells[0]));
    try std.testing.expectEqual(0, state.inChunk(.{ 0, 0, 0 }).len);
    try std.testing.expectError(error.InvalidGatherer, state.prepareRegistration(allocator, climate, &.{ cells[0], cells[0] }));
    try std.testing.expectEqual(0, state.by_cell.count());
    try std.testing.expectEqual(0, state.columns.count());
    const first = state.commitRegistration(try state.prepareRegistration(allocator, climate, cells), .{}, null);
    const capture: Time = .{ .milliseconds = 20_000, .sub_ms_ns = 3 };
    const first_saved = state.get(first).?.*;
    const second_saved = state.get(first + 1).?.*;
    try std.testing.expectError(error.InvalidGatherer, state.restore(allocator, climate, &.{first_saved}, state.next_id, capture));
    try state.restore(allocator, climate, &.{ first_saved, second_saved }, state.next_id, capture);
    try std.testing.expectEqualDeep(first_saved.project(capture), state.get(first).?.project(capture));
    try std.testing.expectEqual(@as(?Time, .{ .milliseconds = 120_000 }), state.nextDeadline());
}

test "failed gatherer batch preparation rolls back every sparse index" {
    const FailingBatch = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const climate: ClimateSource = .{ .world_columns = .{ 16, 16 } };
            var state: State = .{};
            defer state.deinit(allocator);
            const first = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 0, 0, 10 }}), .{}, null);
            const prior_columns = state.columns.count();
            const positions: []const Cell = &.{ .{ 32, 32, 10 }, .{ 32, 32, 40 } };
            const plan = state.prepareRegistration(allocator, climate, positions) catch |err| {
                try std.testing.expectEqual(prior_columns, state.columns.count());
                try std.testing.expectEqual(1, state.centers.count());
                try std.testing.expectEqual(1, state.by_chunk.count());
                try std.testing.expectEqual(1, state.by_cell.count());
                try std.testing.expectEqual(@as(?Time, .{ .milliseconds = 60_000 }), state.nextDeadline());
                try std.testing.expectEqual(first + 1, state.next_id);
                return err;
            };
            _ = state.commitRegistration(plan, .{}, null);
            try std.testing.expectEqual(3, state.records.count());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, FailingBatch.run, .{});
}

test "barren enabled gatherers stall without allocating deadlines" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{
        .world_columns = .{ 128, 64 },
        .field = .{ .seed = 1234567, .width = 4096, .height = 2048, .displacement = 0 },
    };
    var state: State = .{};
    defer state.deinit(allocator);
    const id = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 0, 0, 10 }}), .{}, null);
    const day_later: Time = .{ .milliseconds = 24 * 60 * 60 * 1000 };
    const stalled = state.get(id).?.project(day_later);
    try std.testing.expectEqual(0.0, stalled.efficiency);
    try std.testing.expectEqual(0.0, stalled.progress);
    try std.testing.expectEqual(.zero, stalled.units);
    try std.testing.expectEqual(null, stalled.remaining_ms);
    try std.testing.expectEqual(null, state.nextDeadline());
    try std.testing.expectEqual(null, state.settleNext(day_later));
}

test "repeated gatherer toggling cannot advance the harvest clock" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 4, 4 } };
    var state: State = .{};
    defer state.deinit(allocator);

    const position: Cell = .{ 0, 0, 10 };
    const harvest_at: Time = .{ .milliseconds = 60_000 };
    const first = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{position}), .{}, null);
    const now: Time = .{ .milliseconds = 500, .sub_ms_ns = 789 };
    for (0..100) |_| {
        try std.testing.expect(state.setEnabled(first, false, now, null));
        try std.testing.expect(state.setEnabled(first, true, now, null));
    }
    try std.testing.expectEqual(@as(?Time, harvest_at), state.nextDeadline());
    const second = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 0, 0, 11 }}), now, null);
    for (0..100) |_| {
        try std.testing.expect(state.setEnabled(second, false, now, null));
        try std.testing.expect(state.setEnabled(second, true, now, null));
    }
    try std.testing.expect(state.setEnabled(second, false, now, null));
    try std.testing.expectEqual(@as(?Time, harvest_at), state.nextDeadline());
}

test "gatherer harvests at the exact stop boundary after changing overlap rates" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 16, 16 } };
    var state: State = .{};
    defer state.deinit(allocator);

    const first = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 4 * 32, 5 * 32, 10 }}), .{}, null);
    const second = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 10 * 32, 5 * 32, 10 }}), .{ .milliseconds = 1_000 }, null);
    try std.testing.expectEqual(@as(?u64, 65), state.get(first).?.cycle_seconds);
    const changed_at: Time = .{ .milliseconds = 14_000 };
    try std.testing.expect(state.setEnabled(second, false, changed_at, null));
    const earned = state.get(first).?.*;
    for (0..100) |_| {
        try std.testing.expect(state.setEnabled(second, true, changed_at, null));
        try std.testing.expect(state.setEnabled(second, false, changed_at, null));
    }
    try std.testing.expectEqual(earned.progress_work, state.get(first).?.progress_work);
    try std.testing.expectEqual(earned.progress_basis, state.get(first).?.progress_basis);

    // 1/60 + 13/65 + 47/60 is exactly one cycle.
    const due: Time = .{ .milliseconds = 61_000 };
    const before_due: Time = .{ .milliseconds = 60_999, .sub_ms_ns = 999_999 };
    try std.testing.expectEqual(@as(?Time, due), state.nextDeadline());
    try std.testing.expectEqual(null, state.settleNext(before_due));
    try std.testing.expectEqual(.zero, state.get(first).?.project(before_due).units);
    try std.testing.expect(state.setEnabled(first, false, due, null));
    try std.testing.expectEqual(food.Units.init(1000), state.get(first).?.units);
    try std.testing.expectEqual(0.0, state.get(first).?.project(due).progress);
    try std.testing.expectEqual(null, state.nextDeadline());
}

test "gatherer fractional nanosecond completion rounds up to the next clock instant" {
    var record: Record = .{ .id = 1, .position = .{ 0, 0, 10 } };
    record.applyRate(.{ .cycle_seconds = 60 });
    record.settle(.{ .sub_ms_ns = 1 });
    record.applyRate(.{ .cycle_seconds = 100 });

    const due: Time = .{ .milliseconds = 100_000 };
    const before_due: Time = .{ .milliseconds = 99_999, .sub_ms_ns = 999_999 };
    try std.testing.expectEqual(@as(?Time, due), record.deadline());
    try std.testing.expectEqual(.zero, record.project(before_due).units);
    try std.testing.expectEqual(food.Units.init(1000), record.project(due).units);
}

test "gatherer bounds large progress denominators without granting work" {
    const basis = std.math.maxInt(u64) - 1;
    var record: Record = .{
        .id = 1,
        .position = .{ 0, 0, 10 },
        .progress_work = cycleNs(basis) / 2 + 1,
        .progress_basis = basis,
    };
    record.applyRate(.{ .cycle_seconds = 61 });
    record.settle(.{ .sub_ms_ns = 1 });
    try std.testing.expectEqual(0, record.progress_basis % 61);
    try std.testing.expectEqual(.zero, record.units);
    const scale = @as(u192, basis) * 61;
    const represented = @as(u192, record.progress_work) * scale;
    const exact = (@as(u192, cycleNs(basis) / 2 + 1) * 61 + basis) * record.progress_basis;
    try std.testing.expect(represented <= exact);
    try std.testing.expect(exact - represented < scale);
}

test "gatherer settles the exact stop boundary after compressing progress" {
    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 16, 16 } };
    var state: State = .{};
    defer state.deinit(allocator);
    const first = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{.{ 7 * 32, 7 * 32, 10 }}), .{}, null);
    const rates = [_]u64{ 61, 63, 62, 64, 66, 65, 68, 67, 71, 75, 81, 74, 79, 86, 95 };
    const shared_axes = [_][2]u32{
        .{ 1, 1 }, .{ 2, 2 }, .{ 1, 3 }, .{ 1, 6 }, .{ 3, 3 },
        .{ 2, 4 }, .{ 2, 6 }, .{ 2, 5 }, .{ 3, 5 }, .{ 4, 5 },
        .{ 5, 5 }, .{ 3, 6 }, .{ 4, 6 }, .{ 5, 6 }, .{ 6, 6 },
    };
    var now: Time = .{};
    for (0..2) |pass| {
        for (rates, shared_axes) |rate, shared| {
            const neighbor: Cell = .{ (14 - shared[0]) * 32, (14 - shared[1]) * 32, 10 };
            const second = state.commitRegistration(try state.prepareRegistration(allocator, climate, &.{neighbor}), now, null);
            try std.testing.expectEqual(@as(?u64, rate), state.get(first).?.cycle_seconds);
            now.milliseconds += if (pass == 0) 100 else 10 * rate - 100;
            try std.testing.expect(state.setEnabled(second, false, now, null));
            try std.testing.expect(state.unregister(allocator, second));
        }
    }
    try std.testing.expect(state.get(first).?.progress_roundings != 0);

    // Each pair contributes 1%, leaving exactly 51 seconds at the full rate.
    const due: Time = .{ .milliseconds = 61_770 };
    const before_due: Time = .{ .milliseconds = due.milliseconds - 1, .sub_ms_ns = std.time.ns_per_ms - 1 };
    try std.testing.expectEqual(@as(?Time, due), state.nextDeadline());
    try std.testing.expectEqual(null, state.settleNext(before_due));
    try std.testing.expectEqual(.zero, state.get(first).?.project(before_due).units);
    try std.testing.expect(state.setEnabled(first, false, due, null));
    try std.testing.expectEqual(food.Units.init(1000), state.get(first).?.units);
    try std.testing.expectEqual(0, state.get(first).?.progress_work);
    try std.testing.expectEqual(0, state.get(first).?.progress_roundings);
    try std.testing.expect(state.setEnabled(first, true, due, null));
    try std.testing.expectEqual(@as(?Time, .{ .milliseconds = 121_770 }), state.nextDeadline());
}

test "gatherer only snaps when compression can explain a sub-nanosecond gap" {
    const basis = std.math.maxInt(u64) - 15;
    const cases = [_]struct { basis: u64, remaining_work: u128, rate: u64, roundings: u32 }{
        // A tiny gap larger than the recorded compression error.
        .{ .basis = basis, .remaining_work = ceilDiv(basis, 60) + 100, .rate = 60, .roundings = 1 },
        // A half-nanosecond gap with a saturated error count still rounds up.
        .{ .basis = 2 * max_cycle_seconds, .remaining_work = 3, .rate = max_cycle_seconds, .roundings = std.math.maxInt(u32) },
    };
    for (cases) |case| {
        var record: Record = .{
            .id = 1,
            .position = .{ 0, 0, 10 },
            .progress_basis = case.basis,
            .progress_work = cycleNs(case.basis) - case.remaining_work,
            .progress_roundings = case.roundings,
        };
        record.applyRate(.{ .cycle_seconds = case.rate });
        try std.testing.expectEqual(@as(?Time, .{ .sub_ms_ns = 2 }), record.deadline());
        try std.testing.expectEqual(.zero, record.project(.{ .sub_ms_ns = 1 }).units);
        try std.testing.expectEqual(food.Units.init(1000), record.project(.{ .sub_ms_ns = 2 }).units);
    }
}

test "gatherer rate changes report food settled before replacing the harvest deadline" {
    const Probe = struct {
        count: usize = 0,
        position: Cell = undefined,
        increased: bool = false,

        fn changed(_: *anyopaque, _: Cell) void {}

        fn foodChanged(raw: *anyopaque, position: Cell, increased: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            self.position = position;
            self.increased = increased;
        }
    };

    const allocator = std.testing.allocator;
    const climate: ClimateSource = .{ .world_columns = .{ 4, 4 } };
    const first: Cell = .{ 20, 20, 20 };
    const second: Cell = .{ 21, 20, 20 };
    const harvest: Time = .{ .milliseconds = 60_000 };
    var baskets: State = .{};
    defer baskets.deinit(allocator);
    var probe: Probe = .{};
    const report: Changed = .{ .context = &probe, .changed = Probe.changed, .food_changed = Probe.foodChanged };
    const id = baskets.commitRegistration(try baskets.prepareRegistration(allocator, climate, &.{first}), .{}, report);
    _ = baskets.commitRegistration(try baskets.prepareRegistration(allocator, climate, &.{second}), harvest, report);
    try std.testing.expectEqual(1, probe.count);
    try std.testing.expectEqual(first, probe.position);
    try std.testing.expect(probe.increased);

    try std.testing.expect(baskets.setEnabled(id, false, harvest, report));
    try std.testing.expectEqual(1, probe.count);
    try std.testing.expect(baskets.setEnabled(id, true, .{ .milliseconds = 90_000 }, report));
    try std.testing.expectEqual(2, probe.count);
    try std.testing.expectEqual(first, probe.position);
    try std.testing.expect(!probe.increased);
}
