//! Source-local turns for direct consumers. The executor owns this disposable
//! index; accepted jobs remain the inventory authority. One retained cursor per
//! actual source survives empty stock. Selection streams existing reverse links
//! one edge/word per scheduler examination, without a per-edge claimant table.
//! Like other ready queues these cursors restart on reopen; they are not saved
//! policy or obligations. In particular, depleting stock never resets a turn.
const std = @import("std");
const warehouses = @import("warehouse_state.zig");
const construction = @import("construction_scheduler.zig");
const haul = @import("warehouse_haul_scheduler.zig");
const Identity = warehouses.Identity;

pub const Candidate = union(enum) {
    construction: construction.StockCandidate,
    requester: haul.StockCandidate,

    pub fn object(self: Candidate) Identity {
        return switch (self) {
            .construction => |candidate| candidate.start.site,
            .requester => |candidate| candidate.start.destination,
        };
    }
};
pub const Step = union(enum) { pending, candidate: Candidate, empty, exhausted };

fn less(a: Identity, b: Identity) bool {
    if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
    if (a.id != b.id) return a.id < b.id;
    if (a.lifetime != b.lifetime) return a.lifetime < b.lifetime;
    return a.world_session < b.world_session;
}

/// A paused selection retains just its object and borrowed scheduler token.
/// Source identity and delivery ID are supplied by the authoritative executor
/// at dispatch, rather than duplicated in every buffered candidate/proof.
const Choice = struct {
    object: Identity,
    token: union(enum) {
        construction: struct { target_ref: u64, cell_index: u32 },
        requester: u64, // retained neighbor proof generation
    },

    fn from(contender: Candidate) Choice {
        return .{ .object = contender.object(), .token = switch (contender) {
            .construction => |value| .{ .construction = .{ .target_ref = value.target_ref, .cell_index = value.start.cell_index } },
            .requester => |value| .{ .requester = value.proof.generation },
        } };
    }
    fn candidate(self: Choice, source: Identity, delivery_id: u64) Candidate {
        return switch (self.token) {
            .construction => |token| .{ .construction = .{ .target_ref = token.target_ref, .start = .{
                .id = delivery_id,
                .source = source,
                .site = self.object,
                .cell_index = token.cell_index,
            } } },
            .requester => |generation| .{ .requester = .{ .start = .{
                .id = delivery_id,
                .source = source,
                .destination = self.object,
            }, .proof = .{ .source = source, .destination = self.object, .generation = generation } } },
        };
    }
};
const Round = struct {
    construction_cursor: usize = 0,
    haul_cursor: usize = 0,
    haul_pending: u64 = 0,
    phase: enum { construction, requester, done } = .construction,
    best: ?Choice = null,
    has_construction: bool = false,

    fn consider(self: *Round, last: ?Identity, skipped: ?Identity, contender: Candidate) void {
        const object = contender.object();
        if (skipped) |floor| if (!turnLess(last, floor, object)) return;
        if (contender == .construction) self.has_construction = true;
        if (self.best) |best| {
            // Prefer the lowest object after the last winner; if that suffix
            // is empty, wrap to the lowest object. Several cells at one site
            // have the same identity and therefore never gain extra turns.
            if (!turnLess(last, object, best.object)) return;
        }
        self.best = .from(contender);
    }
};
fn turnLess(last: ?Identity, a: Identity, b: Identity) bool {
    const a_after = last == null or less(last.?, a);
    const b_after = last == null or less(last.?, b);
    return if (a_after != b_after) a_after else less(a, b);
}
const Entry = struct { source: Identity, last: ?Identity = null, skipped: ?Identity = null, round: ?Round = null };

pub const State = struct {
    sources: std.AutoHashMapUnmanaged(u64, Entry) = .empty,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.sources.deinit(a);
        self.* = .{};
    }
    pub fn reserve(self: *State, a: std.mem.Allocator, limit: usize) !void {
        try self.sources.ensureTotalCapacity(a, @intCast(limit));
    }
    pub fn removed(self: *State, source: Identity) void {
        const entry = self.sources.get(source.id) orelse return;
        if (entry.source.eql(source)) _ = self.sources.remove(source.id);
    }
    pub fn estimatedOwnedBytes(self: *const State) usize {
        return self.sources.capacity() * (@sizeOf(u64) + @sizeOf(Entry) + 1) + 32;
    }
    pub fn entryBytes() usize {
        return @sizeOf(Entry);
    }

    /// Each call advances at most one retained source link / bitset word. The
    /// caller charges its ordinary scheduling examination and keeps the paid
    /// admission untouched while this source's own query is unfinished.
    pub fn step(self: *State, a: std.mem.Allocator, source: Identity, seed: ?Candidate, constructors: *construction.Scheduler, haulers: *haul.Scheduler, storage: *const warehouses.State, now_ms: u64) !Step {
        const result = try self.sources.getOrPut(a, source.id);
        if (!result.found_existing or !result.value_ptr.source.eql(source)) result.value_ptr.* = .{ .source = source };
        const entry = result.value_ptr;
        if (entry.round == null and entry.skipped == null) {
            if (seed) |candidate| if (candidate == .construction and
                constructors.soleStockSite(source, candidate.object()) and !haulers.hasStockRequesters(source)) return .empty;
        }
        if (entry.round == null) entry.round = .{};
        const round = &entry.round.?;
        if (seed) |candidate| round.consider(entry.last, entry.skipped, candidate);
        // End-of-iterator checks are constant time. Fold them together so an
        // isolated ordinary offer does not take extra scheduling turns.
        for (0..3) |_| switch (round.phase) {
            .construction => {
                var query = constructors.stockClaimants(source);
                query.cursor = round.construction_cursor;
                switch (constructors.stepStockClaimant(storage, &query)) {
                    .candidate => |candidate| round.consider(entry.last, entry.skipped, .{ .construction = candidate }),
                    .skipped => {},
                    .done => {
                        if (!round.has_construction) {
                            const exhausted = entry.skipped != null;
                            entry.round = null;
                            entry.skipped = null;
                            return if (exhausted) .exhausted else .empty;
                        }
                        round.phase = .requester;
                        continue;
                    },
                }
                round.construction_cursor = query.cursor;
                return .pending;
            },
            .requester => {
                var query = haulers.stockClaimants(source);
                query.cursor = round.haul_cursor;
                query.pending = round.haul_pending;
                switch (haulers.stepStockClaimant(storage, now_ms, &query)) {
                    .candidate => |candidate| round.consider(entry.last, entry.skipped, .{ .requester = candidate }),
                    .skipped => {},
                    .done => {
                        round.phase = .done;
                        continue;
                    },
                }
                round.haul_cursor = query.cursor;
                round.haul_pending = query.pending;
                return .pending;
            },
            .done => {
                // Requesters alone keep ordinary distance/role selection. The
                // extra object rotation applies when construction contends
                // for this same source, rather than reordering all hauling.
                const chosen = if (round.has_construction) round.best else null;
                entry.round = null;
                const exhausted = chosen == null and entry.skipped != null;
                if (chosen == null) entry.skipped = null;
                return if (chosen) |choice| .{ .candidate = choice.candidate(source, storage.delivery_state.next_id) } else if (exhausted) .exhausted else .empty;
            },
        };
        unreachable;
    }

    /// Called only after the paid admission commits. Failed preflights clear
    /// their candidate's ordinary wait state, without consuming anyone's turn.
    pub fn accepted(self: *State, source: Identity, object: Identity) void {
        const entry = self.sources.getPtr(source.id) orelse unreachable;
        std.debug.assert(entry.source.eql(source));
        entry.last = object;
        entry.skipped = null;
        entry.round = null;
    }
    /// A rejected supplier preference is local to this source's current pass.
    /// It neither parks another supplier's consumer nor advances its turn.
    pub fn rejected(self: *State, source: Identity, object: Identity) void {
        const entry = self.sources.getPtr(source.id) orelse unreachable;
        std.debug.assert(entry.source.eql(source));
        entry.skipped = object;
        entry.round = null;
    }
};
