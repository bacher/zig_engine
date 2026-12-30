//! A persistent test world with a caller-controlled clock.
const std = @import("std");
const service_module = @import("../world_data_service.zig");
const WorldDataService = service_module.WorldDataService;
const Client = service_module.Client;
const persistence = service_module.persistence;
const format = @import("../persistence/format.zig");
const storage = @import("../persistence/storage.zig");
const world = @import("../world.zig");
const WorldGenerator = @import("../world_generator.zig").WorldGenerator;
const WorldLayout = @import("engine").WorldLayout;
const world_clock = service_module.world_clock;
const zone_commands = service_module.extraction_zone_commands;
const chunk_size = @import("../consts.zig").CHUNK_SIZE;

const allocator = std.testing.allocator;
const io = std.testing.io;

pub const PersistenceFixture = struct {
    pub const Options = struct {
        limits: persistence.Limits = .{},
        /// Manual scheduling preserves test control over admissions. Accepted
        /// jobs and their deadlines still use the authority worker.
        scheduling: service_module.Testing.Scheduling = .manual,
        /// The legacy fixture uses a test balance in place of local food.
        food: service_module.Testing.Food = .logistics_fixture,
        players: []const format.Player = &.{},
        time: world_clock.Time = .{},
        dimensions: [3]u32 = .{ 4, 4, 4 },
        generator: WorldGenerator = .flat,
    };

    /// The store and service borrow pointers into this fixture. Keep its
    /// address stable and use stop/start or reopen to change either owner.
    directory: std.testing.TmpDir,
    path: [:0]u8,
    store: storage.Store = undefined,
    service: *WorldDataService = undefined,
    layout: WorldLayout,
    generator: WorldGenerator,
    scheduling: service_module.Testing.Scheduling,
    food: service_module.Testing.Food,
    state: enum { closed, stopped, running } = .closed,

    pub fn init(options: Options) !*PersistenceFixture {
        const layout = try WorldLayout.init(.{ .size_in_chunks = options.dimensions });
        const self = try allocator.create(PersistenceFixture);
        errdefer allocator.destroy(self);
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        const path = try directory.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(path);
        self.* = .{
            .directory = directory,
            .path = path,
            .layout = layout,
            .generator = options.generator,
            .scheduling = options.scheduling,
            .food = options.food,
        };
        errdefer self.close();

        var uuid: format.Uuid = undefined;
        try io.randomSecure(&uuid);
        const natural_settings = if (options.generator == .natural)
            format.encodeNaturalSettings(options.generator.natural.settings)
        else
            undefined;
        const seed, const settings: []const u8 = switch (options.generator) {
            .flat => .{ 0, &format.flat_settings },
            .flat_seeded => |seed| .{ seed, &format.flat_settings },
            .natural => |natural| .{ natural.seed, &natural_settings },
            .terrain => return error.UnsupportedGenerator,
        };
        const descriptor = try format.encodeDescriptor(allocator, .{
            .dimensions = options.dimensions,
            .generator_id = format.generator_id,
            .seed = seed,
            .settings = settings,
        });
        defer allocator.free(descriptor);
        const global = format.encodeGlobal(options.time);
        var player_bytes: std.ArrayList(u8) = .empty;
        defer player_bytes.deinit(allocator);
        for (options.players) |player| {
            const encoded = try player_bytes.addManyAsSlice(allocator, format.encodedPlayerSize(player));
            try format.writePlayerAt(player, encoded, .at(options.time));
        }
        self.store = try storage.Store.create(allocator, path, .{
            .world_uuid = uuid,
            .descriptor = descriptor,
            .global = &global,
            .players = player_bytes.items,
            .player_count = options.players.len,
        }, .{});
        self.state = .stopped;
        try self.start(options.limits);
        return self;
    }

    pub fn deinit(self: *PersistenceFixture) void {
        self.close();
        self.directory.cleanup();
        allocator.free(self.path);
        allocator.destroy(self);
    }

    /// Join the authority while retaining the open store for inspection or
    /// fault injection. All existing clients are invalidated.
    pub fn stop(self: *PersistenceFixture) void {
        if (self.state != .running) return;
        self.service.destroy();
        self.service = undefined;
        self.state = .stopped;
    }

    pub fn start(self: *PersistenceFixture, limits: persistence.Limits) !void {
        std.debug.assert(self.state == .stopped);
        self.service = try service_module.Testing.createPersistent(io, allocator, &self.layout, self.generator, &self.store, limits, self.scheduling, self.food);
        self.state = .running;
    }

    /// Let tests of a particular constructor restart on the same store.
    pub fn startUsing(self: *PersistenceFixture, limits: persistence.Limits, comptime create: anytype) !void {
        std.debug.assert(self.state == .stopped);
        self.service = try create(io, allocator, &self.layout, self.generator, &self.store, limits);
        self.state = .running;
    }

    fn close(self: *PersistenceFixture) void {
        self.stop();
        if (self.state == .closed) return;
        self.store.deinit();
        self.state = .closed;
    }

    /// Reopen the disk store through recovery and leave it stopped so tests
    /// can inspect it or choose a specific constructor for the next start.
    pub fn reopenStore(self: *PersistenceFixture) !void {
        self.close();
        self.store = try storage.Store.open(allocator, self.path, .{});
        self.state = .stopped;
    }

    /// Reopen only durable state. Call save first when testing an exact cut.
    pub fn reopen(self: *PersistenceFixture) !void {
        try self.reopenWithLimits(.{});
    }

    pub fn reopenWithLimits(self: *PersistenceFixture, limits: persistence.Limits) !void {
        try self.reopenStore();
        errdefer self.close();
        try self.start(limits);
    }

    pub fn save(self: *PersistenceFixture) !void {
        try std.testing.expectEqual(.complete, (try self.waitSave(self.service.requestSave(false))).phase);
    }

    pub fn waitSave(self: *PersistenceFixture, intent: u64) !persistence.Status {
        return waitForSave(self.service, intent);
    }

    pub fn waitForSave(service: *WorldDataService, intent: u64) !persistence.Status {
        const deadline = persistence.now(service.io) + 10 * std.time.ns_per_s;
        while (persistence.now(service.io) < deadline) {
            const status = service.persistenceStatus();
            if (status.intent_id == intent and !status.active and (status.phase == .complete or status.phase == .failed)) return status;
            try std.Io.sleep(service.io, .fromMilliseconds(1), .awake);
        }
        return error.TestSaveTimeout;
    }

    pub fn registerZone(client: *Client, request: zone_commands.Registration) !void {
        const registered = try client.tryRegisterExtractionZone(request);
        const result = try waitZoneResult(client, registered.command, request);
        try std.testing.expectEqual(.success, result.status);
        _ = client.acknowledgeExternalCommand(registered.command);
    }

    pub fn waitZoneResult(client: *Client, command: service_module.commands.Identity, request: zone_commands.Registration) !zone_commands.Result {
        const client_io = client.service.io;
        const deadline = persistence.now(client_io) + 10 * std.time.ns_per_s;
        while (true) {
            const retry = try client.tryRegisterExtractionZoneCommand(command, request);
            if (retry.outcome) |outcome| return outcome.extraction_zone;
            if (persistence.now(client_io) > deadline) return error.TestRegistrationTimeout;
            try std.Io.sleep(client_io, .fromMilliseconds(1), .awake);
        }
    }

    /// For a dedicated client whose block responses the caller can discard.
    pub fn operation(client: *Client, command: world.BlockOperation) !world.OperationStatus {
        return (try operationResult(client, command)).status;
    }

    pub fn operationResult(client: *Client, command: world.BlockOperation) !service_module.OperationResult {
        const id = try client.trySubmitOperation(command);
        const response_allocator = client.service.allocator;
        var replies: std.ArrayList(service_module.ChunkResponse) = .empty;
        defer {
            for (replies.items) |reply| reply.deinit(response_allocator);
            replies.deinit(response_allocator);
        }
        while (try client.waitResponses(&replies)) {
            for (replies.items) |reply| if (reply.operation) |result| if (result.request_id == id) return result;
            for (replies.items) |reply| reply.deinit(response_allocator);
            replies.clearRetainingCapacity();
        }
        return error.ServiceStopped;
    }

    /// Aim from the center of a block given in storage coordinates.
    pub fn viewpoint(layout: *const WorldLayout, at: [3]u32) [3]f64 {
        var result: [3]f64 = undefined;
        inline for (0..3) |axis| result[axis] = @as(f64, @floatFromInt(at[axis])) - @as(f64, @floatFromInt(layout.origin_chunk[axis] * chunk_size)) + 0.5;
        return result;
    }
};

test "persistence fixture can retry a failed store reopen" {
    const f = try PersistenceFixture.init(.{ .scheduling = .automatic, .food = .local_payment });
    defer f.deinit();
    const directory = f.directory.dir;
    const cell: [3]u32 = .{ 10, 10, 48 };
    const builder = try f.service.createClient();
    try std.testing.expectEqual(.success, try PersistenceFixture.operation(builder, .{
        .block = cell,
        .action = .{ .put = .snow },
    }));
    try f.save();
    f.stop();

    try directory.rename("world.base", directory, "world.base.held", io);
    try std.testing.expectError(error.MissingWorld, f.reopen());
    try directory.rename("world.base.held", directory, "world.base", io);
    try f.reopen();
    const restored = try f.service.createClient();
    const removed = try PersistenceFixture.operationResult(restored, .{ .block = cell, .action = .remove });
    try std.testing.expectEqual(.success, removed.status);
    try std.testing.expectEqual(.snow, removed.mined_type.?);
}
