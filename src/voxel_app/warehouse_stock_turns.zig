//! Source-local object turns. The executor owns this disposable index; paid jobs
//! remain the inventory authority. A successful turn retains the next real link
//! position through empty stock. Rejected/blocked objects advance only a temporary
//! iterator, so one opportunity visits each retained link at most once.
//! Cursors restart on reopen like other ready queues; no saved obligations change.
const std = @import("std");
const warehouses = @import("warehouse_state.zig");
const construction = @import("construction_scheduler.zig");
const haul = @import("warehouse_haul_scheduler.zig");
const freight = @import("workbench_freight_scheduler.zig");
const Identity = warehouses.Identity;

pub const Candidate = union(enum) {
    construction: construction.StockCandidate,
    requester: haul.StockCandidate,
    workbench: freight.StockCandidate,
    pub fn object(self: Candidate) Identity {
        return switch (self) {
            .construction => |value| value.start.site,
            .requester => |value| value.start.destination,
            .workbench => |value| value.start.bench,
        };
    }
    pub fn source(self: Candidate) Identity {
        return switch (self) {
            inline else => |value| value.start.source,
        };
    }
};
pub const Step = union(enum) { pending, candidate: Candidate, empty, exhausted };
const Position = packed struct(u64) {
    const Group = enum(u2) { construction, requester, workbench };

    cursor: u62 = 0,
    group: Group = .construction,

    fn index(self: Position) usize {
        return @intCast(self.cursor);
    }

    fn withIndex(self: Position, cursor: usize) Position {
        return .{ .group = self.group, .cursor = @intCast(cursor) };
    }
};

const Choice = struct {
    object: Identity,
    token: union(enum) {
        construction: struct { target_ref: u64, cell_index: u32 },
        requester: u64,
        workbench: warehouses.BlockType,
    },
    fn from(contender: Candidate) Choice {
        return .{ .object = contender.object(), .token = switch (contender) {
            .construction => |value| .{ .construction = .{ .target_ref = value.target_ref, .cell_index = value.start.cell_index } },
            .requester => |value| .{ .requester = value.proof.generation },
            .workbench => |value| .{ .workbench = value.start.material },
        } };
    }
    fn candidate(self: Choice, source_identity: Identity, delivery_id: u64) Candidate {
        return switch (self.token) {
            .construction => |token| .{ .construction = .{ .target_ref = token.target_ref, .start = .{ .id = delivery_id, .source = source_identity, .site = self.object, .cell_index = token.cell_index } } },
            .requester => |generation| .{ .requester = .{ .start = .{ .id = delivery_id, .source = source_identity, .destination = self.object }, .proof = .{ .source = source_identity, .destination = self.object, .generation = generation } } },
            .workbench => |material| .{ .workbench = .{ .start = .{ .source = source_identity, .bench = self.object, .material = material } } },
        };
    }
};

/// A currently executing constructor is known even before its reverse link is
/// published. Keep one borrowed token until the same finite pass reaches it.
const Extra = struct {
    target_ref: u64,
    id: u64,
    lifetime: u64,
    fn candidate(self: Extra, constructors: *const construction.Scheduler, source_identity: Identity, delivery_id: u64) ?Candidate {
        const slot: u32 = @intCast(self.target_ref >> 32);
        const ordinal: u32 = @truncate(self.target_ref);
        if (slot >= constructors.sites.items.len) return null;
        const site = &constructors.sites.items[slot];
        if (site.identity.id != self.id or site.identity.lifetime != self.lifetime or ordinal >= site.discovered or site.retired or site.complete) return null;
        return .{ .construction = .{ .target_ref = self.target_ref, .start = .{ .id = delivery_id, .source = source_identity, .site = site.identity, .cell_index = site.targets[ordinal].index } } };
    }
};
const Round = struct {
    start: Position,
    position: Position,
    construction_links_revision: u64,
    workbench_links_revision: u64,
    haul_cursor: usize = 0,
    haul_pending: u64 = 0,
    pending: ?Choice = null,
    extra: ?Extra = null,
    wrapped: bool = false,
    haul_initialized: bool = false,
    extra_seen: bool = false,
    rejected: bool = false,
};
const Entry = struct {
    source: Identity,
    last: ?Identity = null,
    after: Position = .{},
    round: ?Round = null,
};

pub const State = struct {
    sources: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.sources.deinit(a);
        self.* = .{};
    }
    pub fn reserve(self: *State, a: std.mem.Allocator, limit: usize) !void {
        try self.sources.ensureTotalCapacity(a, @intCast(limit));
    }
    pub fn removed(self: *State, source_identity: Identity) void {
        const entry = self.sources.get(source_identity.id) orelse return;
        if (entry.source.eql(source_identity)) _ = self.sources.remove(source_identity.id);
    }

    /// Revisit a provisional pass after the source's payment balance increases.
    pub fn foodChanged(self: *State, source_identity: Identity) void {
        const entry = self.sources.getPtr(source_identity.id) orelse return;
        if (entry.source.eql(source_identity)) entry.round = null;
    }
    pub fn estimatedOwnedBytes(self: *const State) usize {
        return self.sources.capacity() * (@sizeOf(u64) + @sizeOf(Entry) + 1) + 32;
    }
    pub fn entryBytes() usize {
        return @sizeOf(Entry);
    }

    fn positionAfter(source_identity: Identity, object: Identity, fallback: Position, constructors: *const construction.Scheduler, haulers: *const haul.Scheduler, benches: *const freight.Scheduler) Position {
        const group: Position.Group, const slot: ?usize = switch (object.kind) {
            .construction => .{ .construction, constructors.stockPosition(source_identity, object) },
            .warehouse => .{ .requester, haulers.stockPosition(source_identity, object) },
            .workbench => .{ .workbench, benches.stockPosition(source_identity, object) },
            .quarry, .gatherer, .log_pile, .tree_cut_order => unreachable,
        };
        const position = slot orelse return fallback;
        return .{ .group = group, .cursor = @intCast(position + 1) };
    }

    fn roundStart(entry: *const Entry, constructors: *const construction.Scheduler, haulers: *const haul.Scheduler, benches: *const freight.Scheduler) Position {
        const position = if (entry.last) |last| positionAfter(entry.source, last, entry.after, constructors, haulers, benches) else entry.after;
        const span = switch (position.group) {
            .construction => constructors.stockSpan(entry.source) + 1, // An active constructor may seed one unlinked site.
            .requester => haulers.stockSpan(),
            .workbench => benches.stockSpan(entry.source),
        };
        return position.withIndex(@min(position.index(), span));
    }
    fn finished(entry: *Entry) Step {
        const rejected_any = entry.round.?.rejected;
        entry.round = null;
        return if (rejected_any) .exhausted else .empty;
    }

    /// One step visits at most one source/site link, requester row word/bit,
    /// or source/workbench link.
    /// A selected candidate stays borrowed until its resumable supplier check
    /// and ordinary authority return a verdict. Other sources remain runnable.
    pub fn step(self: *State, a: std.mem.Allocator, source_identity: Identity, seed: ?Candidate, constructors: *construction.Scheduler, haulers: *haul.Scheduler, benches: *freight.Scheduler, storage: *const warehouses.State, now_ms: u64) !Step {
        const result = try self.sources.getOrPut(a, source_identity.id);
        if (!result.found_existing or !result.value_ptr.source.eql(source_identity)) result.value_ptr.* = .{ .source = source_identity };
        const entry = result.value_ptr;
        if (entry.round == null) {
            const has_benches = benches.hasStockBenches(source_identity);
            if (seed) |candidate| {
                if (candidate == .construction and constructors.stockCandidateFresh(candidate.construction.start) and
                    constructors.soleStockSite(source_identity, candidate.object()) and !haulers.hasStockRequesters(source_identity) and !has_benches) return .empty;
                if (candidate == .requester and !constructors.hasStockSites(source_identity) and !haulers.multipleStockRequesters(source_identity) and !has_benches) return .empty;
                if (candidate == .workbench and !constructors.hasStockSites(source_identity) and !haulers.hasStockRequesters(source_identity) and
                    !benches.multipleStockBenches(source_identity) and benches.stockPosition(source_identity, candidate.object()) != null) return .empty;
            } else if (!constructors.hasStockSites(source_identity) and !haulers.multipleStockRequesters(source_identity) and !has_benches) return .empty;
            const position = roundStart(entry, constructors, haulers, benches);
            entry.round = .{
                .start = position,
                .position = position,
                .construction_links_revision = constructors.stockLinksRevision(source_identity),
                .workbench_links_revision = benches.stockLinksRevision(source_identity),
            };
        }
        const round = &entry.round.?;
        if (round.pending) |pending| return .{ .candidate = pending.candidate(source_identity, storage.delivery_state.next_id) };
        const construction_links_revision = constructors.stockLinksRevision(source_identity);
        const workbench_links_revision = benches.stockLinksRevision(source_identity);
        if (round.construction_links_revision != construction_links_revision or round.workbench_links_revision != workbench_links_revision) {
            // Swap-removal can move an unvisited object behind this cursor. Only
            // a positional edit at this actual source repairs the temporary
            // pass; append-only discovery never rewinds it. Retain the last
            // successful turn and rebase from that object in the edited row.
            const position = roundStart(entry, constructors, haulers, benches);
            var extra = round.extra;
            if (extra) |value| if (constructors.stockPosition(source_identity, .{ .world_session = source_identity.world_session, .kind = .construction, .id = value.id, .lifetime = value.lifetime }) != null) {
                extra = null;
            };
            round.* = .{
                .start = position,
                .position = position,
                .construction_links_revision = construction_links_revision,
                .workbench_links_revision = workbench_links_revision,
                .extra = extra,
                .rejected = round.rejected,
            };
            return .pending;
        }
        if (seed) |candidate| if (candidate == .construction and round.extra == null and !round.extra_seen and
            constructors.stockPosition(source_identity, candidate.object()) == null)
        {
            round.extra = .{ .target_ref = candidate.construction.target_ref, .id = candidate.object().id, .lifetime = candidate.object().lifetime };
        };
        // Folding EOF transitions is constant-time. Never walk a second link
        // in this call, and never restart the walk after a rejected contender.
        for (0..4) |_| {
            const cursor = round.position.index();
            const at_end = round.wrapped and round.position.group == round.start.group;
            if (at_end and cursor >= round.start.index()) return finished(entry);
            switch (round.position.group) {
                .construction => {
                    const span = constructors.stockSpan(source_identity);
                    if (cursor >= span) {
                        if (round.extra != null and !round.extra_seen and cursor <= span) {
                            round.extra_seen = true;
                            round.position = round.position.withIndex(span + 1);
                            if (round.extra.?.candidate(constructors, source_identity, storage.delivery_state.next_id)) |candidate| {
                                round.pending = .from(candidate);
                            }
                            return .pending;
                        }
                        if (at_end) return finished(entry);
                        round.position = .{ .group = .requester };
                        round.haul_initialized = false;
                        continue;
                    }
                    var query = constructors.stockClaimants(source_identity);
                    query.cursor = cursor;
                    const step_result = constructors.stepStockClaimant(storage, &query);
                    round.position = round.position.withIndex(query.cursor);
                    switch (step_result) {
                        .candidate => |candidate| round.pending = .from(.{ .construction = candidate }),
                        .skipped => {},
                        .done => round.position = round.position.withIndex(span),
                    }
                    return .pending;
                },
                .requester => {
                    if (!round.haul_initialized) {
                        round.haul_cursor = cursor / 64;
                        round.haul_pending = 0;
                        round.haul_initialized = true;
                    }
                    var query = haulers.stockClaimants(source_identity);
                    query.minimum = cursor;
                    query.cursor = round.haul_cursor;
                    query.pending = round.haul_pending;
                    const step_result = haulers.stepStockClaimant(storage, now_ms, &query);
                    switch (step_result) {
                        .candidate, .skipped => {
                            round.haul_cursor = query.cursor;
                            round.haul_pending = query.pending;
                            round.position = round.position.withIndex(if (query.pending != 0) (query.cursor - 1) * 64 + @ctz(query.pending) else query.cursor * 64);
                            if (step_result == .candidate) round.pending = .from(.{ .requester = step_result.candidate });
                            return .pending;
                        },
                        .discovering => {
                            round.haul_initialized = false;
                            return .pending;
                        },
                        .done => {
                            if (at_end) return finished(entry);
                            round.position = .{ .group = .workbench };
                        },
                    }
                },
                .workbench => {
                    var query = benches.stockClaimants(source_identity);
                    query.cursor = cursor;
                    const step_result = benches.stepStockClaimant(storage, now_ms, &query);
                    round.position = round.position.withIndex(query.cursor);
                    switch (step_result) {
                        .candidate => |candidate| {
                            round.pending = .from(.{ .workbench = candidate });
                            return .pending;
                        },
                        .skipped => return .pending,
                        .done => {
                            if (at_end) return finished(entry);
                            round.position = .{};
                            round.wrapped = true;
                        },
                    }
                },
            }
        }
        unreachable;
    }

    pub fn accepted(self: *State, source_identity: Identity, object: Identity, constructors: *const construction.Scheduler, haulers: *const haul.Scheduler, benches: *const freight.Scheduler) void {
        const entry = self.sources.getPtr(source_identity.id) orelse return;
        if (!entry.source.eql(source_identity)) return;
        if (entry.round) |round| if (round.pending != null and round.pending.?.object.eql(object)) {
            entry.after = round.position;
        };
        entry.after = positionAfter(source_identity, object, entry.after, constructors, haulers, benches);
        entry.last = object;
        entry.round = null;
    }
    /// Failure releases only this temporary candidate. It cannot consume the
    /// saved successful turn or make the next attempt rescan earlier objects.
    pub fn rejected(self: *State, source_identity: Identity, object: Identity) void {
        const entry = self.sources.getPtr(source_identity.id) orelse return;
        if (!entry.source.eql(source_identity) or entry.round == null) return;
        const round = &entry.round.?;
        if (round.pending != null and round.pending.?.object.eql(object)) {
            round.pending = null;
            round.rejected = true;
        }
    }
};
