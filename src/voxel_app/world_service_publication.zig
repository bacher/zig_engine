//! Worker-side chunk projection, byte-budget prefixes and mailbox handoff.
const std = @import("std");
const engine = @import("engine");
const ChunkCoords = engine.ChunkCoords;
const ChunkId = @import("consts.zig").ChunkId;
const WorldChunk = @import("world.zig").WorldChunk;
const Client = @import("world_service_client.zig").Client;
const protocol = @import("world_service_protocol.zig");
const ChunkResponse = protocol.ChunkResponse;
const ResponsePackage = protocol.ResponsePackage;
const PublicationBudget = @import("construction_publication_budget.zig").Budget;
const blueprint_runtime = @import("blueprint_runtime.zig");
const construction_stream = @import("construction_stream.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const extraction_zone_stream = @import("extraction_zone_stream.zig");
const food_payment = @import("food_payment.zig");
const log_pile = @import("log_pile.zig");
const log_pile_state = @import("log_pile_state.zig");
const rules = @import("block_rules.zig");
const warehouse_stream = @import("warehouse_stream.zig");
const workbench = @import("workbench_registration.zig");
const workbench_stream = @import("workbench_stream.zig");

/// The executor resolves saved dependencies and provides owned terrain copies.
pub const Terrain = struct {
    context: *anyopaque,
    require: *const fn (*anyopaque, ChunkId) bool,
    load: *const fn (*anyopaque, ChunkCoords) anyerror!WorldChunk,
    boundaries: *const fn (*anyopaque, ChunkCoords) anyerror!protocol.BoundaryMasks,
};

pub fn hasQueuedOperationReply(client: *const Client) bool {
    for (client.pending.responses.items) |response| if (response.operation != null) return true;
    return false;
}

pub fn blockResponse(coords: ChunkCoords, token: ?u64, chunk: WorldChunk, surface_revision: u64) ChunkResponse {
    return .{
        .coords = coords,
        .subscription_id = token,
        .chunk_revision = chunk.chunk_revision,
        .surface_revision = surface_revision,
        .data = .{ .blocks = .{ .chunk = chunk } },
    };
}

pub fn workbenchSnapshot(food: food_payment.Preview, world_session: u64, revision: u64, record: workbench.Record) workbench_stream.Snapshot {
    return .{
        .identity = .{ .world_session = world_session, .id = record.id },
        .record = record,
        .revision = revision,
        .npc_food_available = if (record.production.recipe) |recipe| food.canPayAt(.point(record.geometry.middle), recipe.recipe().npc_food) else false,
    };
}

fn hasLaterResponse(response: ChunkResponse, later_responses: []const ChunkResponse) bool {
    for (later_responses) |later| {
        if (@reduce(.And, later.coords == response.coords) and later.subscription_id == response.subscription_id) return true;
    }
    return false;
}

/// Synchronously borrows the executor's current projection inputs.
pub const Publisher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: *const engine.WorldLayout,
    world_session: u64,
    terrain: Terrain,
    modified_chunks: *const std.AutoHashMapUnmanaged(ChunkId, WorldChunk),
    surface_revisions: *const std.AutoHashMapUnmanaged(ChunkId, u64),
    blueprints: *const blueprint_runtime.State,
    workbenches: *const workbench.State,
    log_piles: *const log_pile_state.State,
    zones: *const extraction_zone_state.State,
    food: food_payment.Preview,
    budget: ?*PublicationBudget,
    blocked: *bool,
    construction_composition_revision: u64,
    warehouse_discovery_revision: u64,
    workbench_discovery_revision: u64,
    gatherer_revision: u64,

    fn zoneChunk(self: *const Publisher, coords: ChunkCoords) ?*const extraction_zone_state.Chunk {
        return self.zones.chunk(@bitCast(coords));
    }

    fn surfaceRevision(self: *const Publisher, coords: ChunkCoords) u64 {
        return self.surface_revisions.get(self.layout.encodeChunkCoords(coords)) orelse 0;
    }

    pub fn prepareChunks(self: *const Publisher, client: *Client) !void {
        self.clearStagedExtractionPublications(client);
        try self.prepareBlockSnapshots(client);
        self.prepareExtractionPublications(client) catch |err| {
            if (err != error.ConstructionPublicationCapacity) self.clearStagedExtractionPublications(client);
            return err;
        };
        try self.prepareBoundaries(client);
        try self.prepareDiscovery(client);
    }

    fn prepareBlockSnapshots(self: *const Publisher, client: *Client) !void {
        // Observer snapshots coalesce to the final authoritative state in this
        // batch. Retain the subscription intent until owned delivery is secured.
        var blocks = client.subscriptions.iterator();
        while (blocks.next()) |entry| {
            const sub = entry.value_ptr;
            if (sub.mode != .blocks or !sub.blocks_pending) continue;
            const coords = self.layout.decodeChunkId(entry.key_ptr.*);
            try client.pending.responses.ensureUnusedCapacity(self.allocator, 1);
            const chunk = try self.terrain.load(self.terrain.context, coords);
            client.pending.responses.appendAssumeCapacity(blockResponse(coords, sub.id, chunk, self.surfaceRevision(coords)));
            sub.blocks_pending = false;
        }
    }

    fn prepareBoundaries(self: *const Publisher, client: *Client) !void {
        // Certify final block snapshots against the final neighboring inputs too.
        for (client.pending.responses.items) |*response| {
            if (response.data != .blocks) continue;
            const current = self.modified_chunks.get(self.layout.encodeChunkCoords(response.coords));
            const revision = if (current) |chunk| chunk.chunk_revision else 0;
            if (response.chunk_revision != revision) continue;
            response.surface_revision = self.surfaceRevision(response.coords);
            const sub = client.subscriptions.getPtr(self.layout.encodeChunkCoords(response.coords)) orelse continue;
            if (sub.mode != .blocks or sub.id != response.subscription_id) continue;
            response.data.blocks.neighbors = try self.terrain.boundaries(self.terrain.context, response.coords);
            sub.boundaries_pending = false;
        }
        // Coalesce neighbor-only edits, including changes outside this client's
        // block subscriptions, without copying the unchanged block array again.
        var subscriptions = client.subscriptions.iterator();
        while (subscriptions.next()) |entry| {
            const sub = entry.value_ptr;
            if (sub.mode != .blocks or !sub.boundaries_pending) continue;
            const coords = self.layout.decodeChunkId(entry.key_ptr.*);
            const boundaries = try self.terrain.boundaries(self.terrain.context, coords);
            const chunk = self.modified_chunks.get(entry.key_ptr.*);
            try client.pending.responses.append(self.allocator, .{
                .coords = coords,
                .subscription_id = sub.id,
                .chunk_revision = if (chunk) |value| value.chunk_revision else 0,
                .surface_revision = self.surfaceRevision(coords),
                .data = .{ .boundaries = boundaries },
            });
            sub.boundaries_pending = false;
        }
    }

    fn prepareDiscovery(self: *const Publisher, client: *Client) !void {
        var discoveries = client.subscriptions.iterator();
        while (discoveries.next()) |entry| {
            const sub = entry.value_ptr;
            if (!sub.composition_pending and !sub.workbench_pending and !sub.log_piles_pending) continue;
            const coords = self.layout.decodeChunkId(entry.key_ptr.*);
            var found = false;
            for (client.pending.responses.items) |response| if (response.subscription_id == sub.id and @reduce(.And, response.coords == coords)) {
                found = true;
                break;
            };
            if (!found) {
                const chunk = self.modified_chunks.get(entry.key_ptr.*);
                try client.pending.responses.append(self.allocator, .{
                    .coords = coords,
                    .subscription_id = sub.id,
                    .chunk_revision = if (chunk) |value| value.chunk_revision else 0,
                    .surface_revision = self.surfaceRevision(coords),
                    .data = .acknowledgement,
                });
            }
        }
        var discovery_bytes: usize = 0;
        for (client.pending.responses.items, 0..) |*response, response_index| {
            if (response.data == .acknowledgement and response.subscription_id == null and response.operation != null) continue;
            if (hasLaterResponse(response.*, client.pending.responses.items[response_index + 1 ..])) {
                self.clearResponseComposition(response);
                continue;
            }
            const include_workbenches = self.workbenchDiscoveryPending(client, response);
            const include_log_piles = self.logPileDiscoveryPending(client, response);
            const stale_workbenches = response.workbench_refs != null and (!include_workbenches or response.workbench_revision != self.workbench_discovery_revision);
            const stale_log_piles = (response.log_piles != null) != include_log_piles or (include_log_piles and response.log_pile_revision != self.log_piles.revision);
            if (response.composition) |old| if (old.revision != self.construction_composition_revision or stale_workbenches or stale_log_piles) self.clearResponseComposition(response);
            if (self.zoneDeltaKeepsDiscovery(client, response)) continue;
            discovery_bytes += self.discoveryBytes(response.coords, self.discoveryZoneClaims(client, response).len, include_workbenches, include_log_piles);
        }
        if (self.budget) |budget| if (discovery_bytes > budget.limit) {
            self.blocked.* = true;
            for (client.pending.responses.items) |*response| self.clearResponseComposition(response);
            return error.ConstructionPublicationCapacity;
        };
        for (client.pending.responses.items, 0..) |*response, response_index| {
            if (hasLaterResponse(response.*, client.pending.responses.items[response_index + 1 ..])) continue;
            try self.composeResponseFor(client, response);
            const id = self.layout.encodeChunkCoords(response.coords);
            if (client.subscriptions.getPtr(id)) |sub| if (response.subscription_id == sub.id) {
                sub.composition_pending = false;
            };
        }
    }

    pub fn publishPending(self: *const Publisher, client: *Client) !void {
        const package = &client.pending;
        if (package.responses.items.len == 0 and package.blueprint_changes.items.len == 0 and package.construction_updates.items.len == 0 and package.warehouse_updates.items.len == 0 and package.regional_time == null) return;
        try self.publishClientPackage(client, package);
    }

    pub fn publishClientPackage(self: *const Publisher, client: *Client, package: *ResponsePackage) !void {
        package.world_session = self.world_session;
        const replies = &client.responses;
        replies.mutex.lockUncancelable(self.io);
        defer replies.mutex.unlock(self.io);
        if (replies.is_closed) return error.ServiceStopped;
        try replies.items.append(self.allocator, package.*);
        // Construction and all allocations succeeded. Only an owned packet's
        // eventual release wakes publication; failed preparation stays asleep.
        if (package.regional_gate) |gate| gate.waiting.store(true, .release);
        for (package.regional_jobs.items) |update| if (client.subscriptions.getPtr(update.region)) |sub| {
            if (sub.id == update.subscription_id) {
                sub.job_cursor = update.cursor;
            }
        };
        if (package.regional_time) |time| client.regional_time_sent = time;
        for (package.responses.items) |response| {
            const id = self.layout.encodeChunkCoords(response.coords);
            const sub = client.subscriptions.getPtr(id) orelse continue;
            if (sub.id != response.subscription_id) continue;
            if (response.workbench_refs != null) sub.workbench_pending = false;
            if (response.log_piles != null) sub.log_piles_pending = false;
            if (response.gatherer_refs) |refs| if (response.gatherer_revision == self.gatherer_revision) {
                sub.gatherer_pending = false;
                sub.gatherer_seen = refs.len != 0;
            };
            if (sub.mode != .blocks) continue;
            if (response.pallet_visuals != null) {
                sub.zone_pallets_sent = if (self.zoneChunk(response.coords)) |zone| zone.pallet_indices.items.len else 0;
            }
            if (response.data == .blocks) sub.terrain_sent = response.data.blocks.chunk.chunk_revision;
            if (response.zone_modes_revision != 0) sub.zone_modes_sent = response.zone_modes_revision;
            if (response.extraction_zone) |update| sub.zone_sent = switch (update) {
                inline else => |payload| payload.revision,
            };
        }
        package.* = .{};
        replies.not_empty.signal(self.io);
    }

    /// A burst of column subscriptions can exceed the shared byte cap even
    /// though every chunk fits. Transfer one complete terrain/zone pair, then
    /// retry the remaining chunks as the consumer releases their payloads.
    pub fn flushExtractionPrefix(self: *const Publisher, client: *Client) !bool {
        try self.flushConstructionPrefix(client);
        const pending = &client.pending.responses;
        const index = for (pending.items, 0..) |response, i| {
            if (response.extraction_zone) |update| if (update == .snapshot and response.operation == null) break i;
        } else {
            if (try self.flushLogPilePrefix(client)) return true;
            return self.flushWorkbenchDiscoveryPrefix(client);
        };
        const pair = pending.orderedRemove(index);
        const id = self.layout.encodeChunkCoords(pair.coords);
        const sub = client.subscriptions.getPtr(id).?;
        // If preparation fails, the next pass must rebuild the complete pair.
        sub.blocks_pending = true;
        self.clearStagedExtractionPublications(client);
        for (pending.items) |*remaining| self.clearResponseComposition(remaining);

        var prefix: ResponsePackage = .{ .world_session = self.world_session };
        defer prefix.deinit(self.allocator);
        prefix.responses.append(self.allocator, pair) catch |err| {
            pair.deinit(self.allocator);
            return err;
        };
        const response = &prefix.responses.items[0];
        response.data.blocks.neighbors = try self.terrain.boundaries(self.terrain.context, pair.coords);
        try self.composeResponseFor(client, response);
        try self.publishClientPackage(client, &prefix);
        sub.blocks_pending = hasQueuedOperationReply(client);
        sub.boundaries_pending = false;
        // A fresh pair supersedes earlier payloads for this subscription,
        // including a raw response staged before the ownership handoff.
        var retained: usize = 0;
        for (pending.items) |remaining| {
            if (remaining.subscription_id == pair.subscription_id and self.layout.encodeChunkCoords(remaining.coords) == id) {
                remaining.deinit(self.allocator);
                if (remaining.operation != null) {
                    pending.items[retained] = .{ .coords = remaining.coords, .subscription_id = pair.subscription_id, .chunk_revision = remaining.chunk_revision, .operation = remaining.operation, .data = .acknowledgement };
                    retained += 1;
                }
            } else {
                pending.items[retained] = remaining;
                retained += 1;
            }
        }
        pending.items.len = retained;
        sub.composition_pending = false;
        return true;
    }

    /// A pile can span more chunks than fit in one package. Certify one chunk
    /// against current terrain and leave command outcomes in their original order.
    fn flushLogPilePrefix(self: *const Publisher, client: *Client) !bool {
        const pending = &client.pending.responses;
        const coords = for (pending.items) |response| {
            const id = self.layout.encodeChunkCoords(response.coords);
            const sub = client.subscriptions.get(id) orelse continue;
            if (sub.id != response.subscription_id or !sub.log_piles_pending or self.log_piles.inChunk(@bitCast(response.coords)).len == 0) continue;
            // A zone transfer has its own terrain pairing and publication path.
            if (sub.mode == .blocks and self.zones.revisionAt(@bitCast(response.coords)) != sub.zone_sent) continue;
            if (self.budget) |budget| {
                if (self.discoveryBytes(response.coords, self.discoveryZoneClaims(client, &response).len, sub.workbench_pending, true) > budget.limit) continue;
            }
            break response.coords;
        } else return false;
        const id = self.layout.encodeChunkCoords(coords);
        const sub = client.subscriptions.getPtr(id).?;
        const revision = if (self.modified_chunks.get(id)) |chunk| chunk.chunk_revision else 0;
        const send_terrain = sub.mode == .blocks and sub.terrain_sent != revision;
        const staged_boundaries = for (pending.items) |response| {
            if (response.subscription_id == sub.id and @reduce(.And, response.coords == coords) and response.data == .boundaries) break true;
        } else false;
        const send_boundaries = sub.mode == .blocks and (send_terrain or sub.boundaries_pending or staged_boundaries);

        var prefix: ResponsePackage = .{ .world_session = self.world_session };
        defer prefix.deinit(self.allocator);
        try prefix.responses.ensureTotalCapacityPrecise(self.allocator, 1);
        prefix.responses.appendAssumeCapacity(.{ .coords = coords, .subscription_id = sub.id, .chunk_revision = revision, .surface_revision = self.surfaceRevision(coords), .data = .acknowledgement });

        self.clearStagedExtractionPublications(client);
        for (pending.items) |*response| self.clearResponseComposition(response);
        const response = &prefix.responses.items[0];
        try self.composeResponseFor(client, response);
        // Reserve the projection before copying dependency data. A held
        // package can postpone this chunk across several executor turns.
        if (send_boundaries) {
            const boundaries = try self.terrain.boundaries(self.terrain.context, coords);
            if (send_terrain) {
                const terrain = try self.terrain.load(self.terrain.context, coords);
                response.data = .{ .blocks = .{ .chunk = terrain, .neighbors = boundaries } };
                response.chunk_revision = terrain.chunk_revision;
            } else response.data = .{ .boundaries = boundaries };
        }
        try self.publishClientPackage(client, &prefix);
        // The client can replay pending edits onto this early image. Include
        // a current image in the package that retires their outcomes, including
        // when an edit in another chunk changes roads here.
        if (send_terrain) sub.blocks_pending = hasQueuedOperationReply(client);
        if (send_boundaries) sub.boundaries_pending = false;
        sub.composition_pending = false;

        var retained: usize = 0;
        for (pending.items) |queued| {
            const same_chunk = queued.subscription_id == sub.id and @reduce(.And, queued.coords == coords);
            const superseded = switch (queued.data) {
                .acknowledgement => queued.operation == null,
                .blocks => send_terrain,
                .boundaries => send_boundaries,
                .surface, .unreachable_chunk => false,
            };
            var remaining = queued;
            if (same_chunk and superseded) {
                if (queued.operation == null and queued.gatherer_refs == null) {
                    queued.deinit(self.allocator);
                    continue;
                }
                // The chunk image is already in the prefix. Keep any outcome
                // or independently owned gatherer payload in its queue slot.
                if (queued.data == .blocks) queued.data.blocks.chunk.deinit(self.allocator);
                remaining.data = .acknowledgement;
            }
            pending.items[retained] = remaining;
            retained += 1;
        }
        pending.items.len = retained;
        return true;
    }

    /// Initial terrain, surfaces, and discovery updates can each span several
    /// chunks. Under byte pressure, send one independent chunk with its discovery.
    fn flushWorkbenchDiscoveryPrefix(self: *const Publisher, client: *Client) !bool {
        const pending = &client.pending.responses;
        const index = for (pending.items, 0..) |response, i| {
            if (response.operation != null or response.extraction_zone != null or response.zone_modes_only) continue;
            const id = self.layout.encodeChunkCoords(response.coords);
            const sub = client.subscriptions.get(id) orelse continue;
            if (sub.id != response.subscription_id) continue;
            const workbenches = sub.workbench_pending and self.workbenchRefCount(id) != 0;
            if (!workbenches) continue;
            switch (response.data) {
                .acknowledgement => {},
                .blocks => if (sub.mode != .blocks or sub.terrain_sent != null) continue,
                .surface, .unreachable_chunk => if (sub.mode != .surface) continue,
                .boundaries => continue,
            }
            // Extraction preparation can stop before reaching this response.
            // Its absence of an attached zone update does not prove independence.
            if (sub.mode == .blocks and self.zones.revisionAt(@bitCast(response.coords)) != sub.zone_sent) continue;
            if (self.budget) |budget| {
                if (self.discoveryBytes(response.coords, self.discoveryZoneClaims(client, &response).len, sub.workbench_pending, sub.log_piles_pending) > budget.limit) continue;
            }
            const independent = for (pending.items, 0..) |other, j| {
                if (i != j and other.subscription_id == sub.id and @reduce(.And, other.coords == response.coords)) break false;
            } else true;
            if (independent) break i;
        } else return false;
        var prefix: ResponsePackage = .{ .world_session = self.world_session };
        defer prefix.deinit(self.allocator);
        try prefix.responses.ensureTotalCapacityPrecise(self.allocator, 1);
        const discovery = pending.orderedRemove(index);
        const id = self.layout.encodeChunkCoords(discovery.coords);
        const sub = client.subscriptions.getPtr(id).?;
        const has_terrain = discovery.data == .blocks;
        self.clearStagedExtractionPublications(client);
        for (pending.items) |*remaining| self.clearResponseComposition(remaining);

        prefix.responses.appendAssumeCapacity(discovery);
        errdefer {
            var retry = prefix.responses.pop().?;
            self.clearResponseComposition(&retry);
            pending.appendAssumeCapacity(retry);
        }
        const response = &prefix.responses.items[0];
        self.clearResponseComposition(response);
        if (has_terrain) {
            const revision = if (self.modified_chunks.get(id)) |chunk| chunk.chunk_revision else 0;
            if (response.chunk_revision != revision) {
                const terrain = try self.terrain.load(self.terrain.context, response.coords);
                response.data.blocks.chunk.deinit(self.allocator);
                response.* = blockResponse(response.coords, sub.id, terrain, self.surfaceRevision(response.coords));
            }
            response.surface_revision = self.surfaceRevision(response.coords);
            response.data.blocks.neighbors = try self.terrain.boundaries(self.terrain.context, response.coords);
        }
        try self.composeResponseFor(client, response);
        try self.publishClientPackage(client, &prefix);
        if (has_terrain) {
            sub.blocks_pending = hasQueuedOperationReply(client);
            sub.boundaries_pending = false;
        }
        sub.composition_pending = false;
        return true;
    }

    fn clearStagedExtractionPublications(self: *const Publisher, client: *Client) void {
        var retained: usize = 0;
        for (client.pending.responses.items) |*response| {
            if ((response.extraction_zone != null or response.zone_modes_only) and response.data == .acknowledgement and response.operation == null) {
                response.deinit(self.allocator);
                continue;
            }
            protocol.clearExtraction(response, self.allocator);
            client.pending.responses.items[retained] = response.*;
            retained += 1;
        }
        client.pending.responses.items.len = retained;
    }

    fn latestTerrainResponse(self: *const Publisher, client: *Client, id: ChunkId, token: u64) ?usize {
        var i = client.pending.responses.items.len;
        while (i != 0) {
            i -= 1;
            const response = &client.pending.responses.items[i];
            if (response.subscription_id == token and response.data == .blocks and self.layout.encodeChunkCoords(response.coords) == id) return i;
        }
        return null;
    }

    fn prepareExtractionPublications(self: *const Publisher, client: *Client) !void {
        var subscriptions = client.subscriptions.iterator();
        while (subscriptions.next()) |entry| {
            const sub = entry.value_ptr;
            const id = entry.key_ptr.*;
            const coords = self.layout.decodeChunkId(id);
            const canonical: [3]u32 = @bitCast(coords);
            if (sub.mode != .blocks) {
                const mode_revision = self.zones.modeRevisionAt(canonical);
                if (sub.composition_pending or sub.workbench_pending or sub.log_piles_pending or mode_revision == sub.zone_modes_sent) continue;
                const claims = self.zoneClaims(coords);
                try client.pending.responses.append(self.allocator, .{ .coords = coords, .subscription_id = sub.id, .zone_modes_revision = mode_revision, .zone_modes_only = true, .data = .acknowledgement });
                errdefer {
                    const failed = client.pending.responses.pop().?;
                    failed.deinit(self.allocator);
                }
                const response = &client.pending.responses.items[client.pending.responses.items.len - 1];
                try self.reserveExtractionResponse(response, claims.len * @sizeOf(extraction_zone_state.Record), 0);
                const records = try self.allocator.alloc(extraction_zone_state.Record, claims.len);
                for (records, claims) |*record, claim| record.* = self.zones.get(claim).?;
                response.extraction_zone_refs = records;
                continue;
            }
            const revision = self.zones.revisionAt(canonical);
            if (revision == sub.zone_sent) continue;
            // A current subscriber needs no terrain read, cell copy, or mesh
            // invalidation for a mode-only change. Reuse its paired terrain cut.
            if (sub.terrain_sent) |terrain_revision| if (extraction_zone_stream.deltaSummary(self.zones, canonical, sub.zone_sent)) |summary| if (summary.cells == 0 and self.latestTerrainResponse(client, id, sub.id) == null) {
                try client.pending.responses.append(self.allocator, .{ .coords = coords, .subscription_id = sub.id, .chunk_revision = terrain_revision, .surface_revision = self.surfaceRevision(coords), .data = .acknowledgement });
                errdefer {
                    const failed = client.pending.responses.pop().?;
                    failed.deinit(self.allocator);
                }
                const response = &client.pending.responses.items[client.pending.responses.items.len - 1];
                try self.reserveExtractionResponse(response, summary.bytes, 0);
                response.extraction_zone = .{ .delta = (try extraction_zone_stream.delta(self.allocator, self.zones, canonical, id, sub.id, terrain_revision, sub.zone_sent)).? };
                continue;
            };
            if (!self.terrain.require(self.terrain.context, id)) return error.DependencyPending;
            const raw = self.modified_chunks.getPtr(id) orelse return error.DependencyPending;
            const terrain_slot = self.latestTerrainResponse(client, id, sub.id);
            const terrain_revision = if (terrain_slot) |slot| client.pending.responses.items[slot].data.blocks.chunk.chunk_revision else sub.terrain_sent;
            const bytes = if (sub.zone_sent != 0 and terrain_revision != null) extraction_zone_stream.deltaBytes(self.zones, canonical, sub.zone_sent) else null;
            if (bytes) |owned_bytes| {
                const slot = terrain_slot orelse next: {
                    try client.pending.responses.append(self.allocator, .{
                        .coords = coords,
                        .subscription_id = sub.id,
                        .chunk_revision = raw.chunk_revision,
                        .surface_revision = self.surfaceRevision(coords),
                        .data = .acknowledgement,
                    });
                    break :next client.pending.responses.items.len - 1;
                };
                errdefer if (terrain_slot == null) {
                    const failed = client.pending.responses.pop().?;
                    failed.deinit(self.allocator);
                };
                const response = &client.pending.responses.items[slot];
                try self.reserveExtractionResponse(response, owned_bytes, 0);
                response.extraction_zone = .{ .delta = (try extraction_zone_stream.delta(self.allocator, self.zones, canonical, id, sub.id, terrain_revision.?, sub.zone_sent)).? };
                response.zone_cell_changes = raw.cell_changes;
                response.chunk_revision = raw.chunk_revision;
                continue;
            }

            // First interest, handoff and lost history all pair a fresh terrain
            // source with the complete zone layer in the same package.
            const slot = if (terrain_slot != null and terrain_revision == raw.chunk_revision)
                terrain_slot.?
            else next: {
                try client.pending.responses.ensureUnusedCapacity(self.allocator, 1);
                const chunk = try self.terrain.load(self.terrain.context, coords);
                const i = client.pending.responses.items.len;
                client.pending.responses.appendAssumeCapacity(blockResponse(coords, sub.id, chunk, self.surfaceRevision(coords)));
                break :next i;
            };
            const response = &client.pending.responses.items[slot];
            // Reserve only when a complete pair can fit after earlier packages
            // release their charges. Retrying a partial pair would wake itself.
            self.clearResponseComposition(response);
            try self.reserveExtractionResponse(response, extraction_zone_stream.snapshotBytes(self.zones, canonical), self.discoveryBytes(coords, 0, sub.workbench_pending, sub.log_piles_pending));
            response.extraction_zone = .{ .snapshot = try extraction_zone_stream.snapshot(self.allocator, self.zones, canonical, id, sub.id, raw.chunk_revision) };
            response.zone_cell_changes = raw.cell_changes;
        }
    }

    fn reserveExtractionResponse(self: *const Publisher, response: *ChunkResponse, bytes: usize, discovery_bytes: usize) !void {
        if (bytes == 0) return;
        const budget = self.budget orelse return;
        if (bytes +| discovery_bytes > budget.limit) self.blocked.* = true;
        try budget.reserveWithHeadroom(bytes, discovery_bytes);
        budget.retain();
        response.zone_budget = budget;
        response.zone_bytes = bytes;
    }

    pub fn flushConstructionPrefix(self: *const Publisher, client: *Client) !void {
        if (client.pending.blueprint_changes.items.len == 0 and client.pending.construction_updates.items.len == 0 and client.pending.warehouse_updates.items.len == 0) return;
        const prefix: ResponsePackage = .{
            .world_session = self.world_session,
            .blueprint_changes = client.pending.blueprint_changes,
            .construction_updates = client.pending.construction_updates,
            .warehouse_updates = client.pending.warehouse_updates,
            .publication_budget = client.pending.publication_budget,
            .publication_bytes = client.pending.publication_bytes,
        };
        try client.responses.tryPush(self.io, self.allocator, prefix);
        client.pending.blueprint_changes = .empty;
        client.pending.construction_updates = .empty;
        client.pending.warehouse_updates = .empty;
        client.pending.publication_budget = null;
        client.pending.publication_bytes = 0;
    }

    pub fn clearResponseComposition(self: *const Publisher, response: *ChunkResponse) void {
        if (response.warehouse_refs) |refs| self.allocator.free(refs);
        response.warehouse_refs = null;
        if (response.workbench_refs) |refs| self.allocator.free(refs);
        response.workbench_refs = null;
        if (response.extraction_zone_refs) |refs| self.allocator.free(refs);
        response.extraction_zone_refs = null;
        response.zone_modes_revision = 0;
        if (response.pallet_visuals) |cells| self.allocator.free(cells);
        response.pallet_visuals = null;
        if (response.log_piles) |piles| self.allocator.free(piles);
        response.log_piles = null;
        response.log_pile_revision = 0;
        if (response.composition) |*old| old.deinit(self.allocator);
        if (response.composition_budget) |budget| {
            budget.releaseBytes(response.composition_bytes);
            budget.release();
        }
        response.composition = null;
        response.composition_budget = null;
        response.composition_bytes = 0;
    }

    const Discovery = struct {
        sites: usize = 0,
        missing_site: bool = false,
        warehouses: []const warehouse_stream.Reference,
        workbenches: usize,
        pallets: usize,
        piles: []const log_pile_state.Id,

        fn ownedBytes(self: Discovery, zone_count: usize) usize {
            return self.sites * @sizeOf(construction_stream.SiteRef) +
                self.warehouses.len * @sizeOf(warehouse_stream.Reference) +
                self.workbenches * @sizeOf(workbench_stream.Snapshot) +
                zone_count * @sizeOf(extraction_zone_state.Record) +
                self.pallets * @sizeOf(u16) +
                self.piles.len * @sizeOf(log_pile.Record);
        }
    };

    fn discoverySources(self: *const Publisher, coords: ChunkCoords, include_workbenches: bool, include_log_piles: bool) Discovery {
        const id = self.layout.encodeChunkCoords(coords);
        var sources: Discovery = .{
            .warehouses = self.food.warehouses.claims.chunkReferences(@bitCast(coords)),
            .workbenches = if (include_workbenches) self.workbenchRefCount(id) else 0,
            .pallets = self.palletVisualCount(id),
            .piles = if (include_log_piles) self.log_piles.inChunk(@bitCast(coords)) else &.{},
        };
        for (self.blueprints.chunkInstances(id)) |instance_id| {
            const instance = self.blueprints.instances.get(instance_id) orelse {
                sources.missing_site = true;
                continue;
            };
            if (instance.active) sources.sites += 1;
        }
        return sources;
    }

    fn discoveryBytes(self: *const Publisher, coords: ChunkCoords, zone_count: usize, include_workbenches: bool, include_log_piles: bool) usize {
        return self.discoverySources(coords, include_workbenches, include_log_piles).ownedBytes(zone_count);
    }

    fn discoveryZoneClaims(self: *const Publisher, client: *const Client, response: *const ChunkResponse) []const extraction_zone_state.Id {
        const sub = client.subscriptions.get(self.layout.encodeChunkCoords(response.coords));
        if (sub != null and sub.?.id == response.subscription_id and sub.?.mode == .blocks) return &.{};
        return self.zoneClaims(response.coords);
    }

    fn workbenchDiscoveryPending(self: *const Publisher, client: *const Client, response: *const ChunkResponse) bool {
        const sub = client.subscriptions.get(self.layout.encodeChunkCoords(response.coords)) orelse return false;
        return sub.id == response.subscription_id and sub.workbench_pending;
    }

    fn logPileDiscoveryPending(self: *const Publisher, client: *const Client, response: *const ChunkResponse) bool {
        const sub = client.subscriptions.get(self.layout.encodeChunkCoords(response.coords)) orelse return false;
        return sub.id == response.subscription_id and sub.log_piles_pending;
    }

    // Claims are immutable between baselines. An edit confined to zone cells
    // cannot change terrain pallets; zone pallets can only be removed. Keep
    // the installed discovery while both sources and construction interest agree.
    fn zoneDeltaKeepsDiscovery(self: *const Publisher, client: *const Client, response: *const ChunkResponse) bool {
        if (response.zone_modes_only) return true;
        const update = response.extraction_zone orelse return false;
        if (response.data != .acknowledgement or update != .delta) return false;
        const sub = client.subscriptions.get(update.delta.chunk_id) orelse return false;
        const zone = self.zoneChunk(response.coords) orelse return false;
        return sub.id == response.subscription_id and !sub.composition_pending and !sub.workbench_pending and !sub.log_piles_pending and sub.zone_pallets_sent == zone.pallet_indices.items.len;
    }

    fn composeResponseFor(self: *const Publisher, client: *const Client, response: *ChunkResponse) !void {
        if (response.data == .acknowledgement and response.subscription_id == null and response.operation != null) return;
        if (self.zoneDeltaKeepsDiscovery(client, response)) return;
        return self.composeResponseWithClaims(response, self.discoveryZoneClaims(client, response), self.workbenchDiscoveryPending(client, response), self.logPileDiscoveryPending(client, response));
    }

    pub fn composeResponse(self: *const Publisher, response: *ChunkResponse) !void {
        return self.composeResponseWithClaims(response, self.zoneClaims(response.coords), true, true);
    }

    fn composeResponseWithClaims(self: *const Publisher, response: *ChunkResponse, zone_claims: []const extraction_zone_state.Id, include_workbenches: bool, include_log_piles: bool) !void {
        const id = self.layout.encodeChunkCoords(response.coords);
        // A saved edited chunk must be resident before its auxiliary source can
        // be published. Natural terrain never contains player-built pallets.
        if (!self.terrain.require(self.terrain.context, id)) return error.DependencyPending;
        const pallet_revision = if (self.modified_chunks.get(id)) |chunk| chunk.chunk_revision else 0;
        const log_pile_revision = self.log_piles.revision;
        const zone_count = if (response.extraction_zone_refs) |refs| refs.len else 0;
        const has_workbenches = response.workbench_refs != null;
        const workbenches_current = has_workbenches == include_workbenches and (!has_workbenches or response.workbench_revision == self.workbench_discovery_revision);
        const has_log_piles = response.log_piles != null;
        const log_piles_current = has_log_piles == include_log_piles and (!has_log_piles or response.log_pile_revision == log_pile_revision);
        if (response.composition) |old| if (old.revision == self.construction_composition_revision and response.warehouse_revision == self.warehouse_discovery_revision and workbenches_current and zone_count == zone_claims.len and response.pallet_visuals != null and response.pallet_visual_revision == pallet_revision and log_piles_current) return;
        const sources = self.discoverySources(response.coords, include_workbenches, include_log_piles);
        if (sources.missing_site) return error.UnknownConstruction;
        const bytes = sources.ownedBytes(zone_claims.len);
        if (self.budget) |budget| try budget.reserve(bytes);
        errdefer if (self.budget) |budget| budget.releaseBytes(bytes);
        const composition = try self.chunkComposition(id, sources.sites);
        errdefer {
            var owned = composition;
            owned.deinit(self.allocator);
        }
        const refs = try self.allocator.dupe(warehouse_stream.Reference, sources.warehouses);
        errdefer self.allocator.free(refs);
        const benches = if (include_workbenches) try self.workbenchSnapshots(id, sources.workbenches) else null;
        errdefer if (benches) |snapshots| self.allocator.free(snapshots);
        const zone_refs = try self.allocator.alloc(extraction_zone_state.Record, zone_claims.len);
        errdefer self.allocator.free(zone_refs);
        for (zone_claims, zone_refs) |zone_id, *record| record.* = self.zones.get(zone_id).?;
        const pallets = try self.allocator.alloc(u16, sources.pallets);
        errdefer self.allocator.free(pallets);
        var index: usize = 0;
        if (self.modified_chunks.get(id)) |chunk| if (chunk.content == .blocks) {
            for (std.mem.asBytes(&chunk.content.blocks.blocks), 0..) |material, cell| if (material == @backingInt(rules.BlockType.pallet)) {
                pallets[index] = @intCast(cell);
                index += 1;
            };
        };
        if (self.zoneChunk(response.coords)) |zone| {
            for (zone.pallet_indices.items) |cell| {
                pallets[index] = cell;
                index += 1;
            }
        }
        std.debug.assert(index == pallets.len);
        const piles: ?[]log_pile.Record = if (include_log_piles) projections: {
            const records = try self.allocator.alloc(log_pile.Record, sources.piles.len);
            for (sources.piles, records) |pile_id, *projection| {
                projection.* = self.log_piles.get(pile_id).?;
                projection.next_dispatch_ms = 0;
            }
            break :projections records;
        } else null;
        self.clearResponseComposition(response);
        response.extraction_zone_refs = zone_refs;
        response.zone_modes_revision = self.zones.modeRevisionAt(@bitCast(response.coords));
        response.warehouse_refs = refs;
        response.warehouse_revision = self.warehouse_discovery_revision;
        response.workbench_refs = benches;
        response.workbench_revision = self.workbench_discovery_revision;
        response.pallet_visuals = pallets;
        response.pallet_visual_revision = pallet_revision;
        response.log_piles = piles;
        response.log_pile_revision = if (piles != null) log_pile_revision else 0;
        response.composition = composition;
        if (self.budget) |budget| {
            budget.retain();
            response.composition_budget = budget;
            response.composition_bytes = bytes;
        }
    }

    fn zoneClaims(self: *const Publisher, coords: ChunkCoords) []const extraction_zone_state.Id {
        const entry = self.zoneChunk(coords) orelse return &.{};
        return entry.claims.items;
    }

    fn palletVisualCount(self: *const Publisher, id: ChunkId) usize {
        var count: usize = 0;
        if (self.modified_chunks.get(id)) |chunk| {
            if (chunk.content == .blocks)
                count = std.mem.count(u8, std.mem.asBytes(&chunk.content.blocks.blocks), &.{@backingInt(rules.BlockType.pallet)});
        }
        if (self.zoneChunk(self.layout.decodeChunkId(id))) |zone| count += zone.pallet_indices.items.len;
        return count;
    }

    fn workbenchRefCount(self: *const Publisher, chunk: ChunkId) usize {
        var count: usize = 0;
        var refs = self.workbenches.chunkReferences(chunk);
        while (refs.next()) |entry| count += @intFromBool(entry.record.registered());
        return count;
    }

    fn workbenchSnapshots(self: *const Publisher, chunk: ChunkId, count: usize) ![]workbench_stream.Snapshot {
        const snapshots = try self.allocator.alloc(workbench_stream.Snapshot, count);
        var refs = self.workbenches.chunkReferences(chunk);
        var index: usize = 0;
        while (refs.next()) |entry| {
            if (!entry.record.registered()) continue;
            snapshots[index] = workbenchSnapshot(self.food, self.world_session, self.workbench_discovery_revision, entry.record);
            index += 1;
        }
        return snapshots;
    }

    fn chunkComposition(self: *const Publisher, id: ChunkId, count: usize) !construction_stream.ChunkComposition {
        const sites = try self.allocator.alloc(construction_stream.SiteRef, count);
        errdefer self.allocator.free(sites);
        var cursor: usize = 0;
        for (self.blueprints.chunkInstances(id)) |instance_id| {
            const instance = self.blueprints.instances.get(instance_id) orelse return error.UnknownConstruction;
            if (!instance.active) continue;
            const group = if (instance.groupIndex(id)) |slot| instance.target_groups[slot] else null;
            sites[cursor] = .{
                .identity = construction_stream.instanceIdentity(self.world_session, instance),
                .site_revision = instance.revision,
                .transferred = if (group) |value| value.transferred else false,
                .terrain_revision = if (group) |value| value.terrain_revision else 0,
            };
            cursor += 1;
        }
        return .{ .revision = self.construction_composition_revision, .sites = sites };
    }
};
