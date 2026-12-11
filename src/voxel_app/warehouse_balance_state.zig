//! Durable normal-pair directions. Idle pairs occupy no edge storage. Compact
//! slots are private derived addresses, always bound to a complete registration.
const std = @import("std");
pub const Identity = @import("construction_state.zig").Identity;
pub const max_warehouses = 4096;
const words = (max_warehouses + 63) / 64;

pub const Direction = enum(u8) { first_to_second = 1, second_to_first = 2 };
pub const Pair = struct {
    first: Identity,
    second: Identity,

    pub fn init(a: Identity, b: Identity) Pair {
        return if (less(a, b)) .{ .first = a, .second = b } else .{ .first = b, .second = a };
    }

    pub fn less(a: Identity, b: Identity) bool {
        if (a.world_session != b.world_session) return a.world_session < b.world_session;
        if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        if (a.id != b.id) return a.id < b.id;
        return a.lifetime < b.lifetime;
    }

    pub fn canonical(self: Pair) bool {
        return less(self.first, self.second);
    }
};
pub const Entry = struct { pair: Pair, direction: Direction };
const Bits = struct {
    outgoing: [words]u64 = @splat(0),
    incoming: [words]u64 = @splat(0),
};
const Endpoint = struct {
    identity: ?Identity = null,
    configuration: u64 = 0,
    bits: ?*Bits = null,
};

pub const Store = struct {
    slots: std.AutoHashMapUnmanaged(Identity, u16) = .empty,
    endpoints: std.ArrayList(Endpoint) = .empty,
    active_count: usize = 0,

    pub fn deinit(self: *Store, a: std.mem.Allocator) void {
        for (self.endpoints.items) |endpoint| if (endpoint.bits) |bits| a.destroy(bits);
        self.endpoints.deinit(a);
        self.slots.deinit(a);
        self.* = .{};
    }

    pub fn estimatedOwnedBytes(self: Store) usize {
        var bytes = self.slots.capacity() * (@sizeOf(Identity) + @sizeOf(u16) + 1) + self.endpoints.capacity * @sizeOf(Endpoint);
        for (self.endpoints.items) |endpoint| if (endpoint.bits != null) {
            bytes += @sizeOf(Bits);
        };
        return bytes;
    }

    pub fn count(self: *const Store) usize {
        return self.active_count;
    }

    pub fn validate(self: *const Store) error{InvalidBalanceState}!void {
        if (self.endpoints.items.len > max_warehouses) return error.InvalidBalanceState;
        var registrations: usize = 0;
        var directions: usize = 0;
        for (self.endpoints.items, 0..) |endpoint, slot| {
            const identity = endpoint.identity orelse {
                if (endpoint.bits != null) return error.InvalidBalanceState;
                continue;
            };
            registrations += 1;
            if (identity.kind != .warehouse or identity.id == 0 or identity.lifetime == 0 or self.slots.get(identity) != @as(u16, @intCast(slot))) return error.InvalidBalanceState;
            const bits = endpoint.bits orelse continue;
            const own_mask = @as(u64, 1) << @as(u6, @intCast(slot % 64));
            if ((bits.outgoing[slot / 64] | bits.incoming[slot / 64]) & own_mask != 0) return error.InvalidBalanceState;
            for (bits.outgoing, bits.incoming, 0..) |outgoing, incoming, word| {
                if (outgoing & incoming != 0) return error.InvalidBalanceState;
                directions += @popCount(outgoing);
                var pending = outgoing | incoming;
                while (pending != 0) {
                    const offset: u6 = @intCast(@ctz(pending));
                    pending &= pending - 1;
                    const other = word * 64 + offset;
                    if (other >= self.endpoints.items.len or self.endpoints.items[other].identity == null) return error.InvalidBalanceState;
                    const mirror = self.endpoints.items[other].bits orelse return error.InvalidBalanceState;
                    const other_mask = @as(u64, 1) << offset;
                    if ((outgoing & other_mask != 0) != (mirror.incoming[slot / 64] & own_mask != 0) or
                        (incoming & other_mask != 0) != (mirror.outgoing[slot / 64] & own_mask != 0)) return error.InvalidBalanceState;
                }
            }
        }
        if (registrations != self.slots.count() or directions != self.active_count) return error.InvalidBalanceState;
    }

    pub fn configuration(self: *const Store, identity: Identity) ?u64 {
        const slot = self.slots.get(identity) orelse return null;
        return self.endpoints.items[slot].configuration;
    }

    fn ensureEndpoint(self: *Store, a: std.mem.Allocator, identity: Identity, configuration_revision: u64) !void {
        if (self.slots.contains(identity)) return;
        try self.slots.ensureUnusedCapacity(a, 1);
        const slot = for (self.endpoints.items, 0..) |endpoint, i| {
            if (endpoint.identity == null) break i;
        } else slot: {
            if (self.endpoints.items.len == max_warehouses) return error.Busy;
            try self.endpoints.ensureUnusedCapacity(a, 1);
            self.endpoints.appendAssumeCapacity(.{});
            break :slot self.endpoints.items.len - 1;
        };
        self.endpoints.items[slot].identity = identity;
        self.endpoints.items[slot].configuration = configuration_revision;
        self.slots.putAssumeCapacityNoClobber(identity, @intCast(slot));
    }

    /// Capacity-only preparation. Failure cannot create a direction.
    pub fn prepare(self: *Store, a: std.mem.Allocator, pair: Pair, first_configuration: u64, second_configuration: u64) !void {
        try self.ensureEndpoint(a, pair.first, first_configuration);
        try self.ensureEndpoint(a, pair.second, second_configuration);
        for ([_]Identity{ pair.first, pair.second }) |identity| {
            const endpoint = &self.endpoints.items[self.slots.get(identity).?];
            if (endpoint.bits == null) {
                const bits = try a.create(Bits);
                bits.* = .{};
                endpoint.bits = bits;
            }
        }
    }

    pub fn direction(self: *const Store, pair: Pair) ?Direction {
        const first = self.slots.get(pair.first) orelse return null;
        const second = self.slots.get(pair.second) orelse return null;
        const bits = self.endpoints.items[first].bits orelse return null;
        const mask = @as(u64, 1) << @as(u6, @intCast(second % 64));
        if (bits.outgoing[second / 64] & mask != 0) return .first_to_second;
        if (bits.incoming[second / 64] & mask != 0) return .second_to_first;
        return null;
    }

    pub fn activateAssumeCapacity(self: *Store, pair: Pair, direction_value: Direction) void {
        self.clearPair(pair);
        const first = self.slots.get(pair.first).?;
        const second = self.slots.get(pair.second).?;
        const source = if (direction_value == .first_to_second) first else second;
        const destination = if (direction_value == .first_to_second) second else first;
        self.endpoints.items[source].bits.?.outgoing[destination / 64] |= @as(u64, 1) << @as(u6, @intCast(destination % 64));
        self.endpoints.items[destination].bits.?.incoming[source / 64] |= @as(u64, 1) << @as(u6, @intCast(source % 64));
        self.active_count += 1;
    }

    pub fn clearPair(self: *Store, pair: Pair) void {
        if (self.direction(pair) == null) return;
        const first = self.slots.get(pair.first).?;
        const second = self.slots.get(pair.second).?;
        const first_bits = self.endpoints.items[first].bits.?;
        const second_bits = self.endpoints.items[second].bits.?;
        const first_mask = ~(@as(u64, 1) << @as(u6, @intCast(first % 64)));
        const second_mask = ~(@as(u64, 1) << @as(u6, @intCast(second % 64)));
        first_bits.outgoing[second / 64] &= second_mask;
        first_bits.incoming[second / 64] &= second_mask;
        second_bits.outgoing[first / 64] &= first_mask;
        second_bits.incoming[first / 64] &= first_mask;
        self.active_count -= 1;
    }

    pub fn incident(self: *const Store, identity: Identity) IncidentIterator {
        return .{ .store = self, .slot = self.slots.get(identity) };
    }

    pub const IncidentIterator = struct {
        store: *const Store,
        slot: ?u16,
        word: usize = 0,
        pending: u64 = 0,

        pub fn next(self: *IncidentIterator) ?Pair {
            const slot = self.slot orelse return null;
            const endpoint = self.store.endpoints.items[slot];
            const bits = endpoint.bits orelse return null;
            while (self.pending == 0) {
                if (self.word == words) return null;
                self.pending = bits.outgoing[self.word] | bits.incoming[self.word];
                self.word += 1;
            }
            const offset: u6 = @intCast(@ctz(self.pending));
            self.pending &= self.pending - 1;
            const other = (self.word - 1) * 64 + offset;
            return Pair.init(endpoint.identity.?, self.store.endpoints.items[other].identity.?);
        }
    };

    pub fn clearEndpoint(self: *Store, identity: Identity, configuration_revision: u64) void {
        const slot = self.slots.get(identity) orelse return;
        var pairs = self.incident(identity);
        while (pairs.next()) |pair| self.clearPair(pair);
        self.endpoints.items[slot].configuration = configuration_revision;
    }

    pub fn removeEndpoint(self: *Store, a: std.mem.Allocator, identity: Identity) void {
        const slot = self.slots.get(identity) orelse return;
        self.clearEndpoint(identity, 0);
        if (self.endpoints.items[slot].bits) |bits| a.destroy(bits);
        self.endpoints.items[slot] = .{};
        _ = self.slots.remove(identity);
    }

    pub fn iterator(self: *const Store) Iterator {
        return .{ .store = self };
    }

    pub const Iterator = struct {
        store: *const Store,
        slot: usize = 0,
        word: usize = 0,
        pending: u64 = 0,

        pub fn next(self: *Iterator) ?Entry {
            while (self.slot < self.store.endpoints.items.len) {
                const endpoint = self.store.endpoints.items[self.slot];
                if (endpoint.bits) |bits| {
                    while (self.pending == 0 and self.word < words) {
                        self.pending = bits.outgoing[self.word];
                        self.word += 1;
                    }
                    if (self.pending != 0) {
                        const offset: u6 = @intCast(@ctz(self.pending));
                        self.pending &= self.pending - 1;
                        const other = (self.word - 1) * 64 + offset;
                        const destination = self.store.endpoints.items[other].identity.?;
                        const pair = Pair.init(endpoint.identity.?, destination);
                        return .{ .pair = pair, .direction = if (pair.first.eql(endpoint.identity.?)) .first_to_second else .second_to_first };
                    }
                }
                self.slot += 1;
                self.word = 0;
                self.pending = 0;
            }
            return null;
        }
    };
};

test "balance direction slots bind full lifetimes and incident clearing stays symmetric" {
    const a = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(a);
    const first: Identity = .{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 4 };
    const second: Identity = .{ .world_session = 1, .kind = .warehouse, .id = 2, .lifetime = 6 };
    const third: Identity = .{ .world_session = 1, .kind = .warehouse, .id = 3, .lifetime = 7 };
    const one = Pair.init(first, second);
    const two = Pair.init(second, third);
    try store.prepare(a, one, 0, 0);
    try store.prepare(a, two, 0, 0);
    store.activateAssumeCapacity(one, .first_to_second);
    store.activateAssumeCapacity(two, .second_to_first);
    try std.testing.expectEqual(@as(usize, 2), store.count());
    store.clearEndpoint(second, 1);
    try std.testing.expectEqual(@as(usize, 0), store.count());
    store.removeEndpoint(a, first);
    var replacement = first;
    replacement.lifetime += 1;
    const changed = Pair.init(replacement, second);
    try store.prepare(a, changed, 0, 1);
    store.activateAssumeCapacity(changed, .second_to_first);
    try std.testing.expect(store.direction(one) == null);
    try std.testing.expectEqual(Direction.second_to_first, store.direction(changed).?);
    var entries = store.iterator();
    try std.testing.expectEqual(changed, entries.next().?.pair);
    try std.testing.expect(entries.next() == null);
}

test "balance direction native storage stays bounded with every endpoint participating" {
    const a = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(a);
    const first: Identity = .{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 1 };
    for (1..max_warehouses) |index| {
        const other: Identity = .{ .world_session = 1, .kind = .warehouse, .id = index + 1, .lifetime = index + 1 };
        const pair = Pair.init(first, other);
        try store.prepare(a, pair, 0, 0);
        store.activateAssumeCapacity(pair, .first_to_second);
    }
    const owned = store.estimatedOwnedBytes();
    try std.testing.expect(owned < 5 * 1024 * 1024);
    try std.testing.expectEqual(@as(usize, max_warehouses - 1), store.count());
    std.debug.print("\nwarehouse balance 4096 participating endpoints rows={d} native_estimate={d} bytes active={d}\n", .{ max_warehouses * @sizeOf(Bits), owned, store.count() });
    store.clearEndpoint(first, 1);
    try std.testing.expectEqual(@as(usize, 0), store.count());
}
