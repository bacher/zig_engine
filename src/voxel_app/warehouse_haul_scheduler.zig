//! Retained warehouse redistribution. Geometry is discovered once per topology
//! generation, in resumable candidate/witness steps. Stock wakes only retained
//! reverse links. Compact forward/reverse bit rows cost at most 4 MiB at 4096
//! registrations; no per-edge allocation or full-world heartbeat exists.
const std = @import("std");
const warehouses = @import("warehouse_state.zig");
const balance = @import("warehouse_balance.zig");
const geometry = @import("supply_geometry.zig");
const jobs = @import("warehouse_haul_jobs.zig");
const Identity = warehouses.Identity;
const nil = std.math.maxInt(u32);
const Queue = struct { head: u32 = nil, tail: u32 = nil, count: usize = 0 };
const Wait = enum { idle, current, next, retry, capacity, failed, food };
const Phase = enum { begin, clear, discover, scan };

pub const Budget = struct { examinations: usize = 256, starts: usize = 16 };
pub const Stats = struct {
    idle: bool = true,
    examinations: u64 = 0,
    candidate_examinations: u64 = 0,
    witness_examinations: u64 = 0,
    wake_visits: u64 = 0,
    notification_words: u64 = 0,
    max_turn_notification_words: u64 = 0,
    competitor_examinations: u64 = 0,
    attempts: u64 = 0,
    starts: u64 = 0,
    capacity_blocks: u64 = 0,
    failures: u64 = 0,
    max_turn_examinations: usize = 0,
    max_turn_starts: usize = 0,
    stock_claimant_examinations: u64 = 0,
    stock_preference_examinations: u64 = 0,
    arrival_offer_examinations: u64 = 0,
    arrival_lookup_examinations: u64 = 0,
    max_turn_arrival_lookup_examinations: usize = 0,
};
pub const Attempt = union(enum) { accepted, changed, capacity, paused, stock_pending, stock_dispatched, no_food, food_pending, retry: anyerror, failed: anyerror };
pub const StockCandidate = struct { start: jobs.Start, proof: balance.NeighborProof };
pub const StockPreference = struct { preferred: bool, examinations: usize };
pub const StockPreferenceStep = union(enum) { pending, preferred: StockCandidate, rejected: StockCandidate };
pub const StockQuery = struct { source: Identity, cursor: usize = 0, pending: u64 = 0, minimum: usize = 0 };
pub const EarlierWarehouse = struct {
    destination: Identity,
    material: warehouses.BlockType,
    source: Identity,
};
pub const FinishedOfferStep = enum { pending, earlier, ready };
pub const EarlierPayment = struct {
    context: *anyopaque,
    can_pay: *const fn (*anyopaque, Identity, u64) bool,
    revision: u64 = 0,
};

/// The executor advances one earlier-warehouse comparison at a time. Stock
/// events can invalidate its actual search sphere without retaining a history
/// of edits or visiting other benches' plans.
const FinishedOfferScan = struct {
    owner: u64,
    destination: Identity,
    material: warehouses.BlockType,
    duration_ms: u64,
    food_revision: u64,
    centres: balance.Query,
    next_ready_ms: ?u64 = null,
};
pub const StockStep = union(enum) { candidate: StockCandidate, skipped, discovering, done };
pub const ProviderQuery = struct { destination: Identity, cursor: usize = 0, pending: u64 = 0, offer_revision: ?u64 = null, best: ?Identity = null };
pub const ProviderStep = union(enum) { candidate: StockCandidate, skipped, done };
const Node = struct {
    record: ?warehouses.Record = null,
    queue: Wait = .idle,
    previous: u32 = nil,
    next: u32 = nil,
    phase: Phase = .begin,
    again: bool = false,
    generation: ?u64 = null,
    query: ?balance.Query = null,
    witness: ?balance.WitnessQuery = null,
    candidate: ?balance.Node = null,
    cursor: usize = 0,
    pending: u64 = 0,
    best: u32 = nil,
    offer: u32 = nil,
    offer_previous: u32 = nil,
    offer_next: u32 = nil,
    offer_linked: bool = false,
    offer_certificate: u32 = nil,
    arrival_provider: u32 = nil,
    arrival_provider_revision: u64 = 0,
    offer_blocked_by: u32 = nil,
    wake_linked: bool = false,
    wake_next: u32 = nil,
    wake_cursor: usize = 0,
    wake_pending: u64 = 0,
    wake_again: bool = false,
    deadline_index: u32 = nil,
    failure: ?anyerror = null,
    stamp: u64 = 0,
    serial: u64 = 0,
};

/// One shared verifier streams ready supplier rows. Only known stronger peers
/// and their ready alternative receivers can invalidate its passed prefix.
const StockVerifier = struct {
    candidate: StockCandidate,
    topology_generation: u64,
    storage: *const warehouses.State,
    checked_ms: u64,
    cursor: usize = 0,
    pending: u64 = 0,
    next_ready_ms: ?u64 = null,
    invalidated: bool = false,
    alternatives: [(warehouses.balance_pairs.max_warehouses + 63) / 64]u64 = @splat(0),
};

/// One admission owns this bounded final destination check. Notifications
/// compare only their changed alternative with its retained winner; changes
/// that cannot beat that winner never rewind this pass.
const DestinationQuery = struct {
    owner: u32,
    storage: *const warehouses.State,
    generation: u64,
    cursor: usize = 0,
    pending: u64 = 0,
    best: u32,
    snapshot: ?warehouses.Record,
    verified: bool = false,
    source_projected: u16,
    source_certified: bool = false,
    source_varied: bool = false,
    activation_map: bool,
    activation_dirty: bool = false,
    activation_change_floor: u16 = warehouses.layout.max_stock + 1,
    activations: [warehouses.layout.max_stock + 1]u32 = @splat(nil),
    fold_cursor: u16 = 1,
};

const SourceQuery = struct {
    const Step = union(enum) { found: balance.Node, skipped, invalidated, done };
    material: usize,
    roles: u2,
    owner: u32,
    storage: *const warehouses.State,
    topology_generation: u64,
    world_width: u32,
    checked_ms: u64,
    next_ready_ms: ?u64 = null,
    normal_peer_ceiling: ?u16 = null,
    /// The bitset initializes this bounded, query-local table lazily. A peer's
    /// exclusion depends on its preferred alternative remaining ready and
    /// better; notifications validate that certificate without walking peers.
    alternative_dependencies: [(warehouses.balance_pairs.max_warehouses + 63) / 64]u64 = @splat(0),
    alternative_ceilings: [warehouses.balance_pairs.max_warehouses]u16 = undefined,
    /// Joint ratio dependencies for draining peers. Heap/index entries are
    /// initialized only when their membership bit is set, without array clears.
    ratio_dependencies: [(warehouses.balance_pairs.max_warehouses + 63) / 64]u64 = @splat(0),
    ratio_tie_loses: [(warehouses.balance_pairs.max_warehouses + 63) / 64]u64 = @splat(0),
    ratio_heap: [warehouses.balance_pairs.max_warehouses]u16 = undefined,
    ratio_positions: [warehouses.balance_pairs.max_warehouses]u16 = undefined,
    ratio_count: u16 = 0,
    remaining: usize,
    spatial: ?balance.Query = null,
    cursor: usize = 0,
    pending: u64 = 0,
    invalidated: bool = false,

    fn step(self: *SourceQuery, scheduler: *const Scheduler, storage: *const warehouses.State, now_ms: u64) Step {
        if (self.invalidated or (self.next_ready_ms != null and self.next_ready_ms.? <= now_ms) or self.topology_generation != storage.balance_topology.generation) return .invalidated;
        self.checked_ms = now_ms;
        if (self.spatial) |*query| return switch (query.step()) {
            .found => |candidate| .{ .found = candidate },
            .skipped => .skipped,
            .invalidated => .invalidated,
            .done => .done,
        };
        if (self.remaining == 0 and self.cursor == 0) return .done;
        if (self.pending != 0) {
            const slot: u32 = @intCast((self.cursor - 1) * 64 + @ctz(self.pending));
            self.pending &= self.pending - 1;
            // Membership can change while a bounded query is paused. A new
            // weaker source must not consume the original count and hide an
            // older stronger source later in the row.
            self.remaining -|= 1;
            return if (scheduler.nodes[slot].record) |record| .{ .found = balance.Node.fromRecord(record) } else .skipped;
        }
        if (self.cursor == scheduler.words) return .done;
        for (0..2) |role| if (self.roles & (@as(u2, 1) << @as(u1, @intCast(role))) != 0) {
            self.pending |= scheduler.source_roles[(self.material * 2 + role) * scheduler.words + self.cursor];
        };
        if (self.owner / 64 == self.cursor) self.pending &= ~Scheduler.mask(self.owner);
        self.cursor += 1;
        return .skipped;
    }
};

pub const Scheduler = struct {
    nodes: []Node = &.{},
    words: usize = 0,
    forward: []u64 = &.{},
    reverse: []u64 = &.{},
    ranking_dirty: []u64 = &.{},
    source_roles: []u64 = &.{},
    source_counts: [256][2]u16 = @splat(@splat(0)),
    ready_requesters: [256]u16 = @splat(0),
    finished_offer_scan: ?FinishedOfferScan = null,
    by_id: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    free: std.ArrayList(u32) = .empty,
    queues: [std.enums.values(Wait).len]Queue = @splat(.{}),
    offers: Queue = .{},
    wakes: Queue = .{},
    deadlines: std.ArrayList(u32) = .empty,
    topology_cursor: ?usize = null,
    topology_again: bool = false,
    selecting: bool = false,
    selection_cursor: u32 = nil,
    selection_best: u32 = nil,
    selection_query: ?SourceQuery = null,
    selection_owner: u32 = nil,
    destination_query: ?DestinationQuery = null,
    admission_turn: bool = false,
    stage: bool = false,
    maintenance_stage: u3 = 0,
    serial: u64 = 0,
    retry_through: ?u64 = null,
    capacity_through: ?u64 = null,
    promote_through: ?u64 = null,
    ready_stamp_ms: u64 = 0,
    stats: Stats = .{},
    stock_verifier: ?StockVerifier = null,
    arrival_lookup_examinations: usize = 0,
    world_width: u32 = 0,
    topology_generation: u64 = 0,
    checked_ms: u64 = 0,

    pub fn init(a: std.mem.Allocator, limit: usize) !Scheduler {
        if (limit > warehouses.balance_pairs.max_warehouses) return error.OutOfMemory;
        var self: Scheduler = .{ .words = (limit + 63) / 64 };
        errdefer self.deinit(a);
        self.nodes = try a.alloc(Node, limit);
        @memset(self.nodes, .{});
        self.forward = try a.alloc(u64, limit * self.words);
        @memset(self.forward, 0);
        self.reverse = try a.alloc(u64, limit * self.words);
        @memset(self.reverse, 0);
        self.ranking_dirty = try a.alloc(u64, self.words);
        @memset(self.ranking_dirty, 0);
        self.source_roles = try a.alloc(u64, 256 * 2 * self.words);
        @memset(self.source_roles, 0);
        try self.by_id.ensureTotalCapacity(a, @intCast(limit));
        try self.free.ensureTotalCapacity(a, limit);
        try self.deadlines.ensureTotalCapacity(a, limit);
        var remaining = limit;
        while (remaining != 0) {
            remaining -= 1;
            self.free.appendAssumeCapacity(@intCast(remaining));
        }
        return self;
    }
    pub fn deinit(self: *Scheduler, a: std.mem.Allocator) void {
        a.free(self.nodes);
        a.free(self.forward);
        a.free(self.reverse);
        a.free(self.ranking_dirty);
        a.free(self.source_roles);
        self.by_id.deinit(a);
        self.free.deinit(a);
        self.deadlines.deinit(a);
        self.* = .{};
    }
    pub fn estimatedOwnedBytes(self: *const Scheduler) usize {
        return self.nodes.len * @sizeOf(Node) + (self.forward.len + self.reverse.len + self.ranking_dirty.len + self.source_roles.len) * @sizeOf(u64) + self.free.capacity * @sizeOf(u32) + self.deadlines.capacity * @sizeOf(u32) + self.by_id.capacity() * (@sizeOf(u64) + @sizeOf(u32) + 1);
    }
    fn queue(self: *Scheduler, wait: Wait) *Queue {
        return &self.queues[@backingInt(wait)];
    }
    fn move(self: *Scheduler, slot: u32, wait: Wait) void {
        const node = &self.nodes[slot];
        if (node.queue == wait) return;
        if (node.queue != .idle) {
            const q = self.queue(node.queue);
            q.count -= 1;
            if (node.previous != nil) self.nodes[node.previous].next = node.next else q.head = node.next;
            if (node.next != nil) self.nodes[node.next].previous = node.previous else q.tail = node.previous;
        }
        node.queue = wait;
        node.previous = nil;
        node.next = nil;
        if (wait == .idle) return;
        const q = self.queue(wait);
        q.count += 1;
        node.previous = q.tail;
        if (q.tail != nil) self.nodes[q.tail].next = slot else q.head = slot;
        q.tail = slot;
        if (wait == .next or wait == .retry or wait == .capacity) {
            self.serial +|= 1;
            node.serial = self.serial;
        }
        if (wait == .next) node.stamp = self.ready_stamp_ms;
    }
    fn removeOffer(self: *Scheduler, slot: u32) void {
        const node = &self.nodes[slot];
        if (!node.offer_linked) return;
        self.forgetArrivalProvider(node.offer, slot);
        if (self.selection_cursor == slot) self.selection_cursor = node.offer_next;
        if (self.selection_best == slot) self.selection_best = nil;
        if (self.destination_query != null and self.destination_query.?.owner == slot) self.destination_query = null;
        if (node.offer_previous != nil) self.nodes[node.offer_previous].offer_next = node.offer_next else self.offers.head = node.offer_next;
        if (node.offer_next != nil) self.nodes[node.offer_next].offer_previous = node.offer_previous else self.offers.tail = node.offer_previous;
        node.offer_linked = false;
        node.offer_certificate = nil;
        node.offer = nil;
        node.offer_previous = nil;
        node.offer_next = nil;
    }
    fn installOffer(self: *Scheduler, slot: u32, destination: u32) void {
        self.removeOffer(slot);
        const node = &self.nodes[slot];
        node.offer = destination;
        node.offer_blocked_by = nil;
        node.offer_linked = true;
        node.offer_certificate = if (node.best == destination and node.cursor == self.words and node.pending == 0 and !self.rankingDirty(slot)) destination else nil;
        node.offer_previous = self.offers.tail;
        if (self.offers.tail != nil) self.nodes[self.offers.tail].offer_next = slot else self.offers.head = slot;
        self.offers.tail = slot;
        self.stockVerifierPeerChanged(slot, false);
        self.rememberArrivalProvider(slot);
    }

    fn forgetArrivalProvider(self: *Scheduler, receiver: u32, source: u32) void {
        if (receiver == nil or self.nodes[receiver].arrival_provider != source) return;
        self.nodes[receiver].arrival_provider = nil;
        self.nodes[receiver].arrival_provider_revision +%= 1;
    }

    fn setOfferDestination(self: *Scheduler, slot: u32, receiver: u32) void {
        const node = &self.nodes[slot];
        if (node.offer == receiver) return;
        self.forgetArrivalProvider(node.offer, slot);
        node.offer = receiver;
        node.offer_certificate = nil;
        if (node.record) |record| self.finishedOfferChanged(record);
    }

    fn arrivalProviderHeld(self: *const Scheduler, receiver: u32, slot: u32) bool {
        const node = &self.nodes[slot];
        const source = node.record orelse return false;
        const destination = self.nodes[receiver].record orelse return false;
        return source.role == .providing and source.enabled and source.stock > 0 and destination.role == .normal and
            source.next_warehouse_dispatch_ms <= self.checked_ms and node.generation != null and node.generation.? == self.topology_generation and
            node.offer_linked and node.offer == receiver and node.offer_certificate == receiver and !self.rankingDirty(slot) and
            node.queue != .capacity and node.queue != .retry and node.queue != .failed and node.queue != .food;
    }

    /// Receiver-local evidence of new concrete offers. A query polls this
    /// strongest live addition before advancing its old bitmap cursor, so a
    /// provider discovered behind that cursor can still win before payment.
    /// Other receivers and weaker additions never invalidate this evidence.
    fn rememberArrivalProvider(self: *Scheduler, slot: u32) void {
        if (self.world_width == 0) return;
        const receiver = self.nodes[slot].offer;
        if (receiver == nil or !self.arrivalProviderHeld(receiver, slot)) return;
        const previous = self.nodes[receiver].arrival_provider;
        if (previous == slot) return;
        if (previous != nil and self.arrivalProviderHeld(receiver, previous) and
            !balance.sourceLess(self.world_width, balance.Node.fromRecord(self.nodes[receiver].record.?), balance.Node.fromRecord(self.nodes[slot].record.?), balance.Node.fromRecord(self.nodes[previous].record.?))) return;
        self.nodes[receiver].arrival_provider = slot;
        self.nodes[receiver].arrival_provider_revision +%= 1;
    }
    fn wake(self: *Scheduler, slot: u32) void {
        const node = &self.nodes[slot];
        if (node.record == null) return;
        // A changed receiver cannot make this source depart before its own
        // clock. Expiry removes the heap entry before waking the latest inputs.
        if (node.deadline_index != nil) return;
        if (node.queue == .current) {
            node.again = true;
            return;
        }
        if (node.queue == .next or node.queue == .retry or node.queue == .capacity or node.queue == .failed) return;
        if (sourceRole(node.record.?) != null) self.finishedOfferChanged(node.record.?);
        node.phase = .begin;
        node.failure = null;
        self.sourceReady(slot);
        self.move(slot, .next);
    }
    fn requestFanout(self: *Scheduler, slot: u32) void {
        const node = &self.nodes[slot];
        if (node.wake_linked) {
            node.wake_again = true;
            return;
        }
        node.wake_linked = true;
        node.wake_cursor = 0;
        node.wake_pending = 0;
        node.wake_next = nil;
        if (self.wakes.tail != nil) self.nodes[self.wakes.tail].wake_next = slot else self.wakes.head = slot;
        self.wakes.tail = slot;
    }
    fn requestTopology(self: *Scheduler) void {
        if (self.topology_cursor != null) self.topology_again = true else self.topology_cursor = 0;
    }
    fn directedReceiverReady(record: warehouses.Record) bool {
        return record.enabled and record.demand() > 0 and record.admissionRoom() > 0 and
            record.revision != std.math.maxInt(u64) and record.obligations != std.math.maxInt(u32);
    }
    pub fn warehouseChanged(self: *Scheduler, record: warehouses.Record) void {
        if (self.nodes.len == 0) return;
        const slot = self.by_id.get(record.identity.id) orelse blk: {
            const free = self.free.pop() orelse unreachable;
            self.by_id.putAssumeCapacityNoClobber(record.identity.id, free);
            break :blk free;
        };
        const node = &self.nodes[slot];
        const before = node.record;
        if (before != null and std.meta.eql(before.?, record)) return;
        if (before) |old| if (old.role == .requesting and directedReceiverReady(old)) {
            self.ready_requesters[@backingInt(old.material)] -= 1;
        };
        if (record.role == .requesting and directedReceiverReady(record)) self.ready_requesters[@backingInt(record.material)] += 1;
        node.record = record;
        self.stockVerifierReceiverChanged(slot);
        self.sourceChanged(slot, before, record);
        const topology_changed = before == null or !std.meta.eql(balance.Node.fromRecord(before.?), balance.Node.fromRecord(record));
        if (topology_changed) self.requestTopology();
        // Admission tests care about exhaustion, rather than ordinary ledger
        // revision/obligation churn when already accepted cargo hands over.
        const exhaustion_changed = before == null or
            (before.?.revision == std.math.maxInt(u64)) != (record.revision == std.math.maxInt(u64)) or
            (before.?.obligations == std.math.maxInt(u32)) != (record.obligations == std.math.maxInt(u32));
        const projected_changed = before == null or @as(u32, before.?.stock) + before.?.incoming != @as(u32, record.stock) + record.incoming;
        // Directed receivers rank by role and distance, not amount missing.
        // A requester that remains ready (or remains satisfied) cannot change
        // any supplier's destination choice merely by changing its fill.
        const receiving_changed = topology_changed or switch (record.role) {
            .providing => false,
            .requesting => (before != null and directedReceiverReady(before.?)) != directedReceiverReady(record),
            else => exhaustion_changed or projected_changed or (before.?.admissionRoom() == 0) != (record.admissionRoom() == 0),
        };
        if (receiving_changed) {
            self.rankingChanged(slot);
            self.requestFanout(slot);
        }
        // I -> C only creates a new local offer when it makes physical stock
        // available. Its unchanged projected fill/room does not wake suppliers.
        const source_changed = topology_changed or exhaustion_changed or
            (record.role != .requesting and
                ((before.?.stock == 0) != (record.stock == 0) or
                    (node.queue == .failed and before.?.stock != record.stock) or
                    (record.role == .normal and projected_changed) or
                    before.?.next_warehouse_dispatch_ms != record.next_warehouse_dispatch_ms));
        if (source_changed or receiving_changed) {
            self.finishedOfferChanged(record);
            if (before != null and before.?.material != record.material) self.finishedOfferChanged(before.?);
        }
        if (node.deadline_index != nil and before.?.next_warehouse_dispatch_ms != record.next_warehouse_dispatch_ms) self.fixDeadline(node.deadline_index);
        if (source_changed) {
            // Relevant direct source edits can recover terminal admission
            // failures; reverse wakes retain their explicit recovery policy.
            if (node.queue == .failed) self.move(slot, .idle);
            self.wake(slot);
        }
    }
    pub fn warehouseRemoved(self: *Scheduler, identity: Identity) void {
        const slot = self.by_id.get(identity.id) orelse return;
        if (self.nodes[slot].record == null or !self.nodes[slot].record.?.identity.eql(identity)) return;
        const before = self.nodes[slot].record.?;
        self.finishedOfferChanged(before);
        if (before.role == .requesting and directedReceiverReady(before)) self.ready_requesters[@backingInt(before.material)] -= 1;
        self.sourceChanged(slot, self.nodes[slot].record, null);
        self.removeOffer(slot);
        self.removeDeadline(slot);
        self.move(slot, .idle);
        self.nodes[slot].record = null;
        _ = self.by_id.remove(identity.id);
        // Topology generation invalidates every borrowed row before it can be
        // used. A replacement clears this slot's old forward bits before
        // rediscovery; stale reverse notifications are harmless extra wakes.
        self.nodes[slot].generation = null;
        self.nodes[slot].again = false;
        self.nodes[slot].best = nil;
        self.free.appendAssumeCapacity(slot);
        self.requestFanout(slot);
        self.requestTopology();
    }

    pub fn knownWarehouse(self: *const Scheduler, identity: Identity) ?warehouses.Record {
        const slot = self.by_id.get(identity.id) orelse return null;
        const record = self.nodes[slot].record orelse return null;
        return if (record.identity.eql(identity)) record else null;
    }

    fn finishedOfferChanged(self: *Scheduler, record: warehouses.Record) void {
        const scan = if (self.finished_offer_scan) |*active| active else return;
        if (record.material != scan.material) return;
        const world_width = scan.centres.index.world_width;
        const center = geometry.warehouseCenter(world_width, record.geometry);
        if (geometry.distanceSquared(world_width, center, scan.centres.center) <= scan.centres.radius_squared) self.finished_offer_scan = null;
    }

    pub fn finishedOfferOwner(self: *const Scheduler) ?u64 {
        return if (self.finished_offer_scan) |scan| scan.owner else null;
    }

    pub fn releaseFinishedOffer(self: *Scheduler, owner: u64) void {
        if (self.finishedOfferOwner() == owner) self.finished_offer_scan = null;
    }

    pub fn stockClaimants(_: *const Scheduler, source: Identity) StockQuery {
        return .{ .source = source };
    }

    /// A quarry borrows only concrete retained provider offers for this exact
    /// receiver. Discovery, another preferred receiver and a dispatch deadline
    /// cannot turn hypothetical supply into a reason to hold ready extraction.
    pub fn stepReadyProvider(self: *Scheduler, storage: *const warehouses.State, now_ms: u64, query: *ProviderQuery) ProviderStep {
        self.checked_ms = now_ms;
        const receiver = self.by_id.get(query.destination.id) orelse return .done;
        const destination = self.nodes[receiver].record orelse return .done;
        if (!destination.identity.eql(query.destination) or destination.role != .normal or !directedReceiverReady(destination)) return .done;
        if (self.source_counts[@backingInt(destination.material)][1] == 0) return .done;
        if (query.offer_revision == null or query.offer_revision.? != self.nodes[receiver].arrival_provider_revision) {
            query.offer_revision = self.nodes[receiver].arrival_provider_revision;
            self.stats.arrival_offer_examinations +|= 1;
            const added = self.nodes[receiver].arrival_provider;
            if (added != nil) {
                const source = self.nodes[added].record;
                if (source != null and self.readyProvider(storage, now_ms, source.?.identity, query.destination)) {
                    self.rememberQueryProvider(storage, now_ms, query, source.?.identity);
                    return .{ .candidate = self.providerCandidate(storage, added, receiver) };
                }
                self.forgetArrivalProvider(receiver, added);
                query.offer_revision = self.nodes[receiver].arrival_provider_revision;
            }
            // Losing the current selected provider requires a fresh fallback
            // prefix. A weaker offer changing never rewinds a stronger live
            // selection, and unrelated receivers cannot change this revision.
            const best_ready = if (query.best) |best| self.readyProvider(storage, now_ms, best, query.destination) else false;
            if (!best_ready) {
                query.best = null;
                query.cursor = 0;
                query.pending = 0;
            }
            return .skipped;
        }
        if (query.pending != 0) {
            self.stats.arrival_offer_examinations +|= 1;
            const slot: u32 = @intCast((query.cursor - 1) * 64 + @ctz(query.pending));
            query.pending &= query.pending - 1;
            const node = &self.nodes[slot];
            const source = node.record orelse return .skipped;
            if (!self.readyProvider(storage, now_ms, source.identity, query.destination)) return .skipped;
            self.rememberQueryProvider(storage, now_ms, query, source.identity);
            return .{ .candidate = self.providerCandidate(storage, slot, receiver) };
        }
        if (query.cursor == self.words) return .done;
        self.stats.arrival_offer_examinations +|= 1;
        query.pending = self.reverse[@as(usize, receiver) * self.words + query.cursor] & self.source_roles[(@as(usize, @backingInt(destination.material)) * 2 + 1) * self.words + query.cursor];
        query.cursor += 1;
        return .skipped;
    }

    fn providerCandidate(self: *const Scheduler, storage: *const warehouses.State, slot: u32, receiver: u32) StockCandidate {
        const source = self.nodes[slot].record.?;
        const destination = self.nodes[receiver].record.?;
        return .{ .start = .{ .id = storage.delivery_state.next_id, .source = source.identity, .destination = destination.identity }, .proof = .{ .source = source.identity, .destination = destination.identity, .generation = self.nodes[slot].generation.? } };
    }

    fn rememberQueryProvider(self: *const Scheduler, storage: *const warehouses.State, now_ms: u64, query: *ProviderQuery, source: Identity) void {
        const previous = if (query.best) |best| (if (self.readyProvider(storage, now_ms, best, query.destination)) storage.get(best) else null) else null;
        if (previous == null or balance.sourceLess(storage.world_size[0], balance.Node.fromRecord(storage.get(query.destination).?), balance.Node.fromRecord(storage.get(source).?), balance.Node.fromRecord(previous.?))) query.best = source;
    }

    pub fn readyProvider(self: *const Scheduler, storage: *const warehouses.State, now_ms: u64, source_id: Identity, destination_id: Identity) bool {
        const slot = self.by_id.get(source_id.id) orelse return false;
        const receiver = self.by_id.get(destination_id.id) orelse return false;
        const node = &self.nodes[slot];
        const source = node.record orelse return false;
        const destination = self.nodes[receiver].record orelse return false;
        return source.identity.eql(source_id) and destination.identity.eql(destination_id) and source.role == .providing and destination.role == .normal and
            node.offer == receiver and node.queue != .capacity and node.queue != .retry and node.queue != .failed and node.queue != .food and self.validOffer(storage, slot, now_ms);
    }

    /// Bench deliveries compete only for a receiver's last unit. The
    /// approach radius bounds the supplier centers that could have a shorter
    /// haul, including the offset from each center to its side access cell.
    pub fn stepEarlierFinishedOffer(self: *Scheduler, storage: *const warehouses.State, owner: u64, destination: warehouses.Record, now_ms: u64, before_ms: u64, retained: *?EarlierWarehouse, examinations: *u64, payment: ?EarlierPayment) FinishedOfferStep {
        if (before_ms <= now_ms or self.by_id.count() == 0) {
            self.releaseFinishedOffer(owner);
            return .ready;
        }
        const duration_ms = before_ms - now_ms;
        if (retained.*) |offer| {
            retained.* = null;
            if (offer.destination.eql(destination.identity) and offer.material == destination.material) {
                examinations.* +|= 1;
                var next_ready_ms: ?u64 = null;
                if (self.finishedOfferEarlier(storage, destination, offer.source, now_ms, duration_ms, &next_ready_ms, payment)) {
                    retained.* = offer;
                    return .earlier;
                }
                return .pending;
            }
        }
        const food_revision = if (payment) |check| check.revision else 0;
        if (self.finished_offer_scan) |*scan| {
            if (scan.owner != owner) return .pending;
            if (!scan.destination.eql(destination.identity) or scan.material != destination.material or scan.duration_ms != duration_ms or scan.food_revision != food_revision or
                (scan.next_ready_ms != null and scan.next_ready_ms.? <= now_ms))
            {
                self.finished_offer_scan = null;
                return .pending;
            }
        } else {
            const center = geometry.warehouseCenter(storage.world_size[0], destination.geometry);
            const radius: u128 = 2 * @as(u128, duration_ms / 500 + 16);
            self.finished_offer_scan = .{
                .owner = owner,
                .destination = destination.identity,
                .material = destination.material,
                .duration_ms = duration_ms,
                .food_revision = food_revision,
                .centres = storage.balance_topology.queryCenters(center, radius * radius),
            };
        }
        const pending = &self.finished_offer_scan.?;
        examinations.* +|= 1;
        switch (pending.centres.step()) {
            .done => {
                self.finished_offer_scan = null;
                return .ready;
            },
            .invalidated => self.finished_offer_scan = null,
            .skipped => {},
            .found => |node| if (self.finishedOfferEarlier(storage, destination, node.identity, now_ms, duration_ms, &pending.next_ready_ms, payment)) {
                retained.* = .{ .destination = destination.identity, .material = destination.material, .source = node.identity };
                self.finished_offer_scan = null;
                return .earlier;
            },
        }
        return .pending;
    }

    fn finishedOfferEarlier(self: *const Scheduler, storage: *const warehouses.State, destination: warehouses.Record, identity: Identity, now_ms: u64, duration_ms: u64, next_ready_ms: *?u64, payment: ?EarlierPayment) bool {
        const slot = self.by_id.get(identity.id) orelse return false;
        const source = storage.get(identity) orelse return false;
        const row = &self.nodes[slot];
        if (row.queue == .capacity or row.queue == .retry or row.queue == .failed or row.queue == .food or
            !maySend(storage, source, destination) or self.prefersOfferToRecord(storage, slot, destination, now_ms)) return false;
        const offered = self.validOffer(storage, slot, now_ms) and
            self.nodes[row.offer].record.?.identity.eql(destination.identity);
        // A supplier with new stock can still be choosing its receiver.
        if (!offered and row.queue != .current and row.queue != .next and row.deadline_index == nil) return false;
        const trip = geometry.bestWarehousePair(storage.world_size, source.geometry, destination.geometry) catch return false;
        if (trip.haul.milliseconds >= duration_ms) return false;
        if (payment) |check| if (!check.can_pay(check.context, identity, trip.haul.food)) return false;
        if (source.next_warehouse_dispatch_ms > now_ms) {
            next_ready_ms.* = if (next_ready_ms.*) |known| @min(known, source.next_warehouse_dispatch_ms) else source.next_warehouse_dispatch_ms;
            return false;
        }
        return true;
    }

    /// Borrow an ordinary final destination certificate. A stale held offer
    /// may advance its existing bounded check, but is not ready for an external
    /// admission until that check has actually completed for this receiver.
    pub fn verifyReadyProvider(self: *Scheduler, storage: *warehouses.State, now_ms: u64, source_id: Identity, destination_id: Identity) bool {
        self.checked_ms = now_ms;
        self.topology_generation = storage.balance_topology.generation;
        if (!self.readyProvider(storage, now_ms, source_id, destination_id)) return false;
        const slot = self.by_id.get(source_id.id).?;
        if (self.nodes[slot].offer_certificate == self.nodes[slot].offer and !self.rankingDirty(slot)) return true;
        return self.stepDestination(storage, slot) == .ready and self.readyProvider(storage, now_ms, source_id, destination_id);
    }

    /// Nearest-destination selection is one indivisible warm-cache lookup, as
    /// in construction. Debit its candidates separately and yield before
    /// another callback once it consumed this turn's examination allowance.
    pub fn chargeArrivalLookup(self: *Scheduler, work: usize) void {
        self.arrival_lookup_examinations +|= work;
    }

    pub fn hasStockRequesters(self: *const Scheduler, identity: Identity) bool {
        const slot = self.by_id.get(identity.id) orelse return false;
        const source = self.nodes[slot].record orelse return false;
        return source.identity.eql(identity) and self.ready_requesters[@backingInt(source.material)] != 0;
    }

    pub fn multipleStockRequesters(self: *const Scheduler, identity: Identity) bool {
        const slot = self.by_id.get(identity.id) orelse return false;
        const source = self.nodes[slot].record orelse return false;
        return source.identity.eql(identity) and self.ready_requesters[@backingInt(source.material)] > 1;
    }

    pub fn stockSpan(self: *const Scheduler) usize {
        return self.nodes.len;
    }

    pub fn stockPosition(self: *const Scheduler, identity: Identity, object: Identity) ?usize {
        const source = self.by_id.get(identity.id) orelse return null;
        const destination = self.by_id.get(object.id) orelse return null;
        if (self.nodes[source].record == null or !self.nodes[source].record.?.identity.eql(identity) or
            self.nodes[destination].record == null or !self.nodes[destination].record.?.identity.eql(object)) return null;
        return if (self.forward[self.bit(source, destination)] & mask(destination) != 0) destination else null;
    }

    /// Only borrow known directed requester edges. One step consumes one bit
    /// or row word; empty stock never discards these geometry opportunities.
    pub fn stepStockClaimant(self: *Scheduler, storage: *const warehouses.State, now_ms: u64, query: *StockQuery) StockStep {
        const slot = self.by_id.get(query.source.id) orelse return .done;
        const node = &self.nodes[slot];
        const source = node.record orelse return .done;
        if (self.ready_requesters[@backingInt(source.material)] == 0) return .done;
        if (!source.identity.eql(query.source) or !source.enabled or source.role == .requesting or source.next_warehouse_dispatch_ms > now_ms or
            node.queue == .capacity or node.queue == .retry or node.queue == .failed or node.queue == .food or
            source.revision == std.math.maxInt(u64) or source.obligations == std.math.maxInt(u32)) return .done;
        if (node.generation == null or node.generation.? != storage.balance_topology.generation) {
            // The ordinary scheduler discovers this source's row with its own
            // budget. Fast local consumers must give that queued work a turn
            // or every isolated restock can empty before requesters are known.
            return if (source.stock != 0 and (node.queue == .next or node.queue == .current)) .discovering else .done;
        }
        if (query.pending != 0) {
            self.stats.stock_claimant_examinations +|= 1;
            const other: u32 = @intCast((query.cursor - 1) * 64 + @ctz(query.pending));
            query.pending &= query.pending - 1;
            const destination = self.nodes[other].record orelse return .skipped;
            if (destination.role != .requesting or !directedReceiverReady(destination) or
                !balance.eligiblePair(storage.world_size[0], balance.Node.fromRecord(source), balance.Node.fromRecord(destination))) return .skipped;
            return .{ .candidate = .{ .start = .{ .id = storage.delivery_state.next_id, .source = source.identity, .destination = destination.identity }, .proof = .{ .source = source.identity, .destination = destination.identity, .generation = node.generation.? } } };
        }
        if (query.cursor == self.words) return .done;
        self.stats.stock_claimant_examinations +|= 1;
        query.pending = self.forward[@as(usize, slot) * self.words + query.cursor];
        if (query.cursor == query.minimum / 64) query.pending &= @as(u64, std.math.maxInt(u64)) << @as(u6, @truncate(query.minimum));
        query.cursor += 1;
        return .skipped;
    }

    /// Apply an arbitration-selected requester through the same retained
    /// scheduler outcomes as a directly selected offer.
    pub fn applyStockAttempt(self: *Scheduler, candidate: StockCandidate, result: Attempt) void {
        const slot = self.by_id.get(candidate.start.source.id) orelse return;
        if (self.nodes[slot].record == null or !self.nodes[slot].record.?.identity.eql(candidate.start.source)) return;
        self.stats.attempts +|= 1;
        switch (result) {
            .accepted => {
                self.stats.starts +|= 1;
                self.removeOffer(slot);
                self.wake(slot);
            },
            .changed => {
                self.removeOffer(slot);
                self.wake(slot);
            },
            .capacity => {
                self.stats.capacity_blocks +|= 1;
                self.removeOffer(slot);
                self.move(slot, .capacity);
            },
            .no_food, .food_pending => {
                self.removeOffer(slot);
                self.move(slot, .food);
            },
            .retry => |err| {
                self.nodes[slot].failure = err;
                self.removeOffer(slot);
                self.move(slot, .retry);
            },
            .failed => |err| {
                self.nodes[slot].failure = err;
                self.stats.failures +|= 1;
                self.removeOffer(slot);
                self.move(slot, .failed);
            },
            .paused, .stock_pending, .stock_dispatched => {},
        }
    }

    fn stockCandidateReady(self: *const Scheduler, storage: *const warehouses.State, now_ms: u64, candidate: StockCandidate) bool {
        const slot = self.by_id.get(candidate.start.source.id) orelse return false;
        const destination_slot = self.by_id.get(candidate.start.destination.id) orelse return false;
        const source = self.nodes[slot].record orelse return false;
        const destination = self.nodes[destination_slot].record orelse return false;
        const node = &self.nodes[slot];
        if (!source.identity.eql(candidate.start.source) or !destination.identity.eql(candidate.start.destination) or destination.role != .requesting or
            node.queue == .capacity or node.queue == .retry or node.queue == .failed or node.queue == .food or
            source.next_warehouse_dispatch_ms > now_ms or !directedReceiverReady(destination) or !maySend(storage, source, destination)) return false;
        return true;
    }

    fn stockVerifierReceiverChanged(self: *Scheduler, slot: u32) void {
        const verifier = if (self.stock_verifier) |*value| value else return;
        if (verifier.alternatives[slot / 64] & mask(slot) == 0) return;
        const record = self.nodes[slot].record orelse {
            verifier.invalidated = true;
            return;
        };
        if (!directedReceiverReady(record)) verifier.invalidated = true;
    }

    fn stockVerifierPeerChanged(self: *Scheduler, slot: u32, waking: bool) void {
        const verifier = if (self.stock_verifier) |*value| value else return;
        const source = verifier.candidate.start.source;
        const destination = verifier.candidate.start.destination;
        const owner = self.by_id.get(source.id) orelse return;
        const receiver = self.by_id.get(destination.id) orelse return;
        const original = self.nodes[owner].record orelse return;
        const target = self.nodes[receiver].record orelse return;
        const node = &self.nodes[slot];
        const peer = node.record orelse return;
        const storage = verifier.storage;
        if (peer.identity.eql(source) or node.queue == .capacity or node.queue == .retry or node.queue == .failed or node.queue == .food or
            !balance.sourceLess(storage.world_size[0], balance.Node.fromRecord(target), balance.Node.fromRecord(peer), balance.Node.fromRecord(original))) return;
        if (!maySend(storage, peer, target)) return;
        if (peer.next_warehouse_dispatch_ms > verifier.checked_ms) {
            verifier.next_ready_ms = if (verifier.next_ready_ms) |at| @min(at, peer.next_warehouse_dispatch_ms) else peer.next_warehouse_dispatch_ms;
            return;
        }
        if (self.prefersOtherOffer(storage, slot, receiver, verifier.checked_ms)) {
            verifier.alternatives[node.offer / 64] |= mask(node.offer);
            return;
        }
        if (waking or (node.offer_linked and self.validOffer(storage, slot, verifier.checked_ms)) or node.queue == .current or node.queue == .next or node.deadline_index != nil) verifier.invalidated = true;
    }

    /// One bit or word per call, using ready source membership and live held
    /// offers. A different caller may consume the completed actual candidate.
    pub fn stepStockSourcePreferred(self: *Scheduler, storage: *const warehouses.State, now_ms: u64, candidate: StockCandidate) StockPreferenceStep {
        if (self.stock_verifier == null) {
            if (!self.stockCandidateReady(storage, now_ms, candidate)) return .{ .rejected = candidate };
            const material: usize = @backingInt(self.nodes[self.by_id.get(candidate.start.source.id).?].record.?.material);
            if (@as(usize, self.source_counts[material][0]) + self.source_counts[material][1] <= 1) return .{ .preferred = candidate };
            self.stock_verifier = .{ .candidate = candidate, .topology_generation = storage.balance_topology.generation, .storage = storage, .checked_ms = now_ms };
        }
        const verifier = &self.stock_verifier.?;
        const chosen = verifier.candidate;
        if (verifier.invalidated or verifier.topology_generation != storage.balance_topology.generation or
            (verifier.next_ready_ms != null and verifier.next_ready_ms.? <= now_ms) or !self.stockCandidateReady(storage, now_ms, chosen))
        {
            self.stock_verifier = null;
            return .{ .rejected = chosen };
        }
        verifier.checked_ms = now_ms;
        const owner = self.by_id.get(chosen.start.source.id).?;
        const source = self.nodes[owner].record.?;
        if (verifier.pending != 0) {
            const other: u32 = @intCast((verifier.cursor - 1) * 64 + @ctz(verifier.pending));
            verifier.pending &= verifier.pending - 1;
            self.stats.stock_preference_examinations +|= 1;
            self.stockVerifierPeerChanged(other, false);
            return .pending;
        }
        if (verifier.cursor == self.words) {
            self.stock_verifier = null;
            return .{ .preferred = chosen };
        }
        const material: usize = @backingInt(source.material);
        verifier.pending = self.source_roles[material * 2 * self.words + verifier.cursor] | self.source_roles[(material * 2 + 1) * self.words + verifier.cursor];
        if (owner / 64 == verifier.cursor) verifier.pending &= ~mask(owner);
        verifier.cursor += 1;
        self.stats.stock_preference_examinations +|= 1;
        return .pending;
    }

    // Test convenience: production always consumes one resumable step.
    fn stockSourcePreferred(self: *Scheduler, storage: *const warehouses.State, now_ms: u64, candidate: StockCandidate) StockPreference {
        std.debug.assert(@import("builtin").is_test);
        const before = self.stats.stock_preference_examinations;
        while (true) switch (self.stepStockSourcePreferred(storage, now_ms, candidate)) {
            .pending => {},
            .preferred => return .{ .preferred = true, .examinations = @intCast(self.stats.stock_preference_examinations - before) },
            .rejected => return .{ .preferred = false, .examinations = @intCast(self.stats.stock_preference_examinations - before) },
        };
    }
    pub fn retryFailures(self: *Scheduler) void {
        const tail = self.queue(.retry).tail;
        if (tail != nil) self.retry_through = self.nodes[tail].serial;
    }
    pub fn wakeCapacity(self: *Scheduler) void {
        const tail = self.queue(.capacity).tail;
        if (tail != nil) self.capacity_through = self.nodes[tail].serial;
    }
    pub fn wakeFood(self: *Scheduler, identity: Identity) void {
        const slot = self.by_id.get(identity.id) orelse return;
        const record = self.nodes[slot].record orelse return;
        if (!record.identity.eql(identity) or self.nodes[slot].queue != .food) return;
        self.wake(slot);
    }

    pub fn foodStockChanged(self: *Scheduler, source: Identity) void {
        if (self.stock_verifier) |verifier| {
            if (verifier.candidate.start.source.eql(source)) self.stock_verifier = null;
        }
        // A restarted rotation may reach this sender before its ordinary
        // food wake is drained. Expose it now; the shared turn still checks
        // the route, cooldown and complete payment before committing.
        self.wakeFood(source);
    }
    pub fn currentError(self: *const Scheduler) ?anyerror {
        const head = self.queues[@backingInt(Wait.failed)].head;
        return if (head != nil) self.nodes[head].failure else null;
    }
    pub fn nextDeadline(self: *const Scheduler) ?u64 {
        if (self.deadlines.items.len == 0) return null;
        return self.nodes[self.deadlines.items[0]].record.?.next_warehouse_dispatch_ms;
    }
    pub fn ready(self: *const Scheduler, now_ms: u64) bool {
        return self.topology_cursor != null or self.wakes.head != nil or self.queues[@backingInt(Wait.current)].head != nil or self.queues[@backingInt(Wait.next)].head != nil or self.offers.head != nil or self.retry_through != null or self.capacity_through != null or self.promote_through != null or (self.nextDeadline() != null and self.nextDeadline().? <= now_ms);
    }
    pub fn oldestReadyStamp(self: *const Scheduler) ?u64 {
        var result: ?u64 = null;
        for ([_]u32{ self.queues[@backingInt(Wait.current)].head, self.queues[@backingInt(Wait.next)].head, self.offers.head, self.wakes.head }) |slot| {
            if (slot != nil) result = if (result) |old| @min(old, self.nodes[slot].stamp) else self.nodes[slot].stamp;
        }
        return result orelse if (self.topology_cursor != null) self.ready_stamp_ms else null;
    }
    fn deadlineLess(self: *const Scheduler, a: u32, b: u32) bool {
        const ar = self.nodes[a].record.?;
        const br = self.nodes[b].record.?;
        return ar.next_warehouse_dispatch_ms < br.next_warehouse_dispatch_ms or (ar.next_warehouse_dispatch_ms == br.next_warehouse_dispatch_ms and balance.identityLess(ar.identity, br.identity));
    }
    fn swapDeadline(self: *Scheduler, a: usize, b: usize) void {
        std.mem.swap(u32, &self.deadlines.items[a], &self.deadlines.items[b]);
        self.nodes[self.deadlines.items[a]].deadline_index = @intCast(a);
        self.nodes[self.deadlines.items[b]].deadline_index = @intCast(b);
    }
    fn fixDeadline(self: *Scheduler, start: usize) void {
        var at = start;
        while (at != 0) {
            const parent = (at - 1) / 2;
            if (!self.deadlineLess(self.deadlines.items[at], self.deadlines.items[parent])) break;
            self.swapDeadline(at, parent);
            at = parent;
        }
        while (2 * at + 1 < self.deadlines.items.len) {
            var child = 2 * at + 1;
            if (child + 1 < self.deadlines.items.len and self.deadlineLess(self.deadlines.items[child + 1], self.deadlines.items[child])) child += 1;
            if (!self.deadlineLess(self.deadlines.items[child], self.deadlines.items[at])) break;
            self.swapDeadline(at, child);
            at = child;
        }
    }
    fn removeDeadline(self: *Scheduler, slot: u32) void {
        const index = self.nodes[slot].deadline_index;
        if (index == nil) return;
        self.nodes[slot].deadline_index = nil;
        const tail = self.deadlines.pop().?;
        if (index == self.deadlines.items.len) return;
        self.deadlines.items[index] = tail;
        self.nodes[tail].deadline_index = index;
        self.fixDeadline(index);
    }
    fn installDeadline(self: *Scheduler, slot: u32) void {
        self.removeDeadline(slot);
        self.nodes[slot].deadline_index = @intCast(self.deadlines.items.len);
        self.deadlines.appendAssumeCapacity(slot);
        self.fixDeadline(self.deadlines.items.len - 1);
    }
    fn bit(self: *const Scheduler, slot: u32, other: u32) usize {
        return @as(usize, slot) * self.words + other / 64;
    }
    fn mask(slot: u32) u64 {
        return @as(u64, 1) << @as(u6, @intCast(slot % 64));
    }
    fn addEdge(self: *Scheduler, source: u32, destination: u32) void {
        self.forward[self.bit(source, destination)] |= mask(destination);
        self.reverse[self.bit(destination, source)] |= mask(source);
    }
    /// Bulk bit operations invalidate only known geometric dependents. This is
    /// at most 64 machine words at the worldwide registration cap, with no
    /// per-source callback, allocation, geometry query or deadline mutation.
    fn rankingChanged(self: *Scheduler, destination: u32) void {
        self.peerAlternativeChanged(destination);
        const start = @as(usize, destination) * self.words;
        for (self.ranking_dirty, self.reverse[start..][0..self.words]) |*dirty, sources| dirty.* |= sources;
        self.stats.notification_words +|= self.words;
        self.destinationChanged(destination);
    }
    fn rankingDirty(self: *const Scheduler, slot: u32) bool {
        return self.ranking_dirty[slot / 64] & mask(slot) != 0;
    }
    fn resetRanking(self: *Scheduler, slot: u32) void {
        self.ranking_dirty[slot / 64] &= ~mask(slot);
    }
    fn destinationLess(self: *const Scheduler, source: warehouses.Record, a: warehouses.Record, b: warehouses.Record) bool {
        return balance.destinationLess(self.destination_query.?.storage.world_size[0], balance.Node.fromRecord(source), .{ .node = balance.Node.fromRecord(a), .fill = balance.Fill.fromRecord(a) }, .{ .node = balance.Node.fromRecord(b), .fill = balance.Fill.fromRecord(b) });
    }
    fn destinationChanged(self: *Scheduler, slot: u32) void {
        const query = if (self.destination_query) |*query| query else return;
        const node = &self.nodes[query.owner];
        if (!node.offer_linked or query.generation != query.storage.balance_topology.generation or
            self.forward[self.bit(query.owner, slot)] & mask(slot) == 0) return;
        const source = node.record orelse return;
        const candidate = self.nodes[slot].record orelse return;
        if (query.activation_map) if (normalActivation(query.storage, source, candidate)) |at| {
            query.activation_dirty = true;
            const could_win = query.best == nil or (query.best != slot and blk: {
                const current = self.nodes[query.best].record orelse break :blk true;
                break :blk self.destinationLess(source, candidate, current);
            });
            if (could_win) query.activation_change_floor = @min(query.activation_change_floor, at);
        };
        const can_send = maySend(query.storage, source, candidate);
        if (query.best == slot) {
            const worsened = if (query.snapshot) |old| can_send and self.destinationLess(source, old, candidate) else false;
            if (!can_send or worsened) {
                // Only the actual winner can invalidate prior comparisons.
                query.cursor = 0;
                query.pending = 0;
                query.verified = false;
                query.activations = @splat(nil);
                query.fold_cursor = 1;
                query.activation_dirty = false;
                query.activation_change_floor = warehouses.layout.max_stock + 1;
                query.source_projected = source.stock + source.incoming;
                query.source_certified = false;
                query.source_varied = false;
                query.best = if (can_send) slot else nil;
                query.snapshot = if (can_send) candidate else null;
                self.selection_query = null;
            } else {
                query.snapshot = candidate;
                // Rejected normal peers certify the projected counts at which
                // one could become ready. Ordinary fill changes above that
                // ceiling cannot change the winning supplier.
                if (candidate.role == .normal) if (self.selection_query) |*peers| if (peers.normal_peer_ceiling) |ceiling| {
                    if (@as(u32, candidate.stock) + candidate.incoming <= ceiling) peers.invalidated = true;
                };
            }
            return;
        }
        if (!can_send) return;
        const better = if (query.best == nil) true else blk: {
            const current = self.nodes[query.best].record orelse break :blk true;
            break :blk !maySend(query.storage, source, current) or self.destinationLess(source, candidate, current);
        };
        if (better) {
            query.best = slot;
            query.snapshot = candidate;
            self.setOfferDestination(query.owner, slot);
            node.offer_blocked_by = nil;
            self.selection_query = null;
        }
    }
    fn activeDestinationQuery(self: *const Scheduler, storage: *const warehouses.State, slot: u32, now_ms: u64) bool {
        const query = self.destination_query orelse return false;
        const node = &self.nodes[slot];
        const source = node.record orelse return false;
        return query.owner == slot and node.offer_linked and query.generation == storage.balance_topology.generation and
            node.generation != null and node.generation.? == query.generation and source.enabled and source.stock > 0 and
            source.role != .requesting and source.next_warehouse_dispatch_ms <= now_ms;
    }
    const DestinationStep = enum { pending, ready, empty, invalidated };
    fn normalActivation(storage: *const warehouses.State, source: warehouses.Record, destination: warehouses.Record) ?u16 {
        if (!balance.eligiblePair(storage.world_size[0], balance.Node.fromRecord(source), balance.Node.fromRecord(destination)) or destination.admissionRoom() == 0) return null;
        if (destination.role == .requesting) return if (destination.demand() > 0) 1 else null;
        const pair = warehouses.balance_pairs.Pair.init(source.identity, destination.identity);
        const desired: warehouses.balance_pairs.Direction = if (pair.first.eql(source.identity)) .first_to_second else .second_to_first;
        const retained = storage.activeBalanceDirection(pair);
        const activity: balance.Activity = if (retained != null and retained.? == desired) .active else .idle;
        const fill = balance.Fill.fromRecord(destination);
        var first: u16 = 1;
        var end: u16 = source.physicalCapacity() + 1;
        // At most eight fixed-size fill checks; no world or retained-edge scan.
        while (first < end) {
            const middle = first + (end - first) / 2;
            const hypothetical: balance.Fill = .{ .stock = 1, .incoming = middle - 1, .active = source.active, .room = 0 };
            if (balance.check(hypothetical, fill, activity).may_dispatch) end = middle else first = middle + 1;
        }
        return if (first <= source.physicalCapacity()) first else null;
    }
    fn resetDestinationPass(self: *Scheduler, source: warehouses.Record) void {
        const query = &self.destination_query.?;
        query.cursor = 0;
        query.pending = 0;
        query.verified = false;
        query.activations = @splat(nil);
        query.fold_cursor = 1;
        query.activation_dirty = false;
        query.activation_change_floor = warehouses.layout.max_stock + 1;
        query.source_projected = source.stock + source.incoming;
        query.source_certified = false;
        query.source_varied = false;
        self.selection_query = null;
    }
    fn stepDestination(self: *Scheduler, storage: *const warehouses.State, slot: u32) DestinationStep {
        const source = self.nodes[slot].record orelse return .invalidated;
        if (self.destination_query == null or self.destination_query.?.owner != slot) {
            self.destination_query = .{ .owner = slot, .storage = storage, .generation = storage.balance_topology.generation, .best = self.nodes[slot].offer, .snapshot = self.nodes[self.nodes[slot].offer].record, .source_projected = source.stock + source.incoming, .activation_map = source.role == .normal and source.active > 0 };
            self.selection_query = null;
            return .pending;
        }
        const query = &self.destination_query.?;
        if (query.generation != storage.balance_topology.generation) return .invalidated;
        if (!query.source_certified and source.stock + source.incoming != query.source_projected) query.source_varied = true;
        if (!query.verified) {
            if (query.pending != 0) {
                const other: u32 = @intCast((query.cursor - 1) * 64 + @ctz(query.pending));
                query.pending &= query.pending - 1;
                const candidate = self.nodes[other].record orelse return .pending;
                if (query.activation_map) if (normalActivation(storage, source, candidate)) |at| {
                    const current = query.activations[at];
                    if (current == nil or self.nodes[current].record == null or self.destinationLess(source, candidate, self.nodes[current].record.?)) query.activations[at] = other;
                };
                if (!maySend(storage, source, candidate)) return .pending;
                const better = if (query.best == nil) true else blk: {
                    const current = self.nodes[query.best].record orelse break :blk true;
                    break :blk !maySend(storage, source, current) or self.destinationLess(source, candidate, current);
                };
                if (better) {
                    query.best = other;
                    query.snapshot = candidate;
                    self.setOfferDestination(slot, other);
                    self.nodes[slot].offer_blocked_by = nil;
                    self.selection_query = null;
                }
                return .pending;
            }
            if (query.cursor < self.words) {
                query.pending = self.forward[@as(usize, slot) * self.words + query.cursor];
                query.cursor += 1;
                return .pending;
            }
            if (query.activation_map and query.fold_cursor <= warehouses.layout.max_stock) {
                const at = query.fold_cursor;
                const previous = query.activations[at - 1];
                const current = query.activations[at];
                if (previous != nil and self.nodes[previous].record != null and (current == nil or self.nodes[current].record == null or self.destinationLess(source, self.nodes[previous].record.?, self.nodes[current].record.?))) query.activations[at] = previous;
                query.fold_cursor += 1;
                return .pending;
            }
            query.verified = true;
            self.resetRanking(slot);
        }
        const projected = source.stock + source.incoming;
        if (query.activation_map and !query.source_certified and !query.source_varied and projected == query.source_projected) query.source_certified = true;
        if (query.activation_map and (!query.source_certified or projected != query.source_projected)) {
            if (query.activation_dirty) {
                const old_winner_ready = if (query.best != nil and self.nodes[query.best].record != null)
                    maySend(storage, source, self.nodes[query.best].record.?)
                else
                    false;
                // Losing the winner needs a fresh fallback check. Otherwise
                // changed alternatives below its fixed priority can be ignored
                // until source fill reaches an improving activation boundary.
                if (!old_winner_ready or projected >= query.activation_change_floor) {
                    if (!old_winner_ready) query.best = nil;
                    self.resetDestinationPass(source);
                    return .pending;
                }
            }
            var next = query.activations[projected];
            // A receiver may have improved its activation since this table was
            // built. Its live retained winner is still a valid lower bound.
            if (query.best != nil and self.nodes[query.best].record != null and maySend(storage, source, self.nodes[query.best].record.?)) {
                if (next == nil or self.nodes[next].record == null or self.destinationLess(source, self.nodes[query.best].record.?, self.nodes[next].record.?)) next = query.best;
            }
            if (next != query.best) {
                query.best = next;
                query.snapshot = if (next != nil) self.nodes[next].record else null;
                self.selection_query = null;
                if (next != nil) self.setOfferDestination(slot, next);
            }
            query.source_projected = projected;
            query.source_certified = true;
        }
        if (query.best == nil) return .empty;
        const destination = self.nodes[query.best].record orelse return .empty;
        if (!maySend(storage, source, destination)) {
            // A retained direction can clear while source fill changes. Refresh
            // that finite check once; an unchanged invalid winner then parks.
            query.best = nil;
            query.snapshot = null;
            self.resetDestinationPass(source);
            return .pending;
        }
        self.setOfferDestination(slot, query.best);
        self.nodes[slot].offer_certificate = query.best;
        self.rememberArrivalProvider(slot);
        return .ready;
    }
    fn maySend(storage: *const warehouses.State, source: warehouses.Record, destination: warehouses.Record) bool {
        if (!balance.eligiblePair(storage.world_size[0], balance.Node.fromRecord(source), balance.Node.fromRecord(destination))) return false;
        if (source.role != .normal or destination.role != .normal) return balance.canDirectedSend(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination));
        const pair = warehouses.balance_pairs.Pair.init(source.identity, destination.identity);
        const retained = storage.activeBalanceDirection(pair);
        const desired: warehouses.balance_pairs.Direction = if (pair.first.eql(source.identity)) .first_to_second else .second_to_first;
        if (retained != null and retained.? != desired) return false;
        return balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(destination), if (retained != null) .active else .idle).may_dispatch;
    }
    fn finishWork(self: *Scheduler, slot: u32, storage: *const warehouses.State, now_ms: u64) void {
        const node = &self.nodes[slot];
        self.move(slot, .idle);
        if (node.best != nil and node.record != null and self.nodes[node.best].record != null and maySend(storage, node.record.?, self.nodes[node.best].record.?)) {
            if (node.record.?.next_warehouse_dispatch_ms > now_ms) self.installDeadline(slot) else self.installOffer(slot, node.best);
        }
        // A hot source gets another pass only after the finite snapshot round
        // has had its opportunity to dispatch. Its current scan never restarts.
        if (node.again) {
            node.again = false;
            if (node.deadline_index != nil) return;
            node.phase = .begin;
            self.move(slot, .next);
        }
    }
    fn stepSource(self: *Scheduler, slot: u32, storage: *const warehouses.State, now_ms: u64) void {
        const node = &self.nodes[slot];
        const source = node.record orelse {
            self.finishWork(slot, storage, now_ms);
            return;
        };
        if (!source.enabled or source.stock == 0 or source.role == .requesting) {
            node.best = nil;
            self.finishWork(slot, storage, now_ms);
            return;
        }
        if (source.next_warehouse_dispatch_ms > now_ms) {
            // Cooling sources cannot compete now. Their single retained
            // deadline defers cold geometry and destination ranking together.
            node.again = false;
            self.move(slot, .idle);
            self.installDeadline(slot);
            return;
        }
        if (node.phase != .clear and node.generation != null and node.generation.? != storage.balance_topology.generation) node.phase = .begin;
        switch (node.phase) {
            .begin => {
                node.offer_certificate = nil;
                node.best = nil;
                node.cursor = 0;
                node.pending = 0;
                node.query = null;
                node.witness = null;
                node.phase = if (node.generation == null or node.generation.? != storage.balance_topology.generation) .clear else .scan;
                if (node.phase == .scan) self.resetRanking(slot);
            },
            .clear => {
                if (node.pending != 0) {
                    const other: u32 = @intCast((node.cursor - 1) * 64 + @ctz(node.pending));
                    node.pending &= node.pending - 1;
                    self.reverse[self.bit(other, slot)] &= ~mask(slot);
                    self.forward[self.bit(slot, other)] &= ~mask(other);
                } else if (node.cursor < self.words) {
                    const at = @as(usize, slot) * self.words + node.cursor;
                    node.pending = self.forward[at];
                    node.cursor += 1;
                } else {
                    node.generation = null;
                    node.query = storage.balance_topology.query(geometry.warehouseCenter(storage.world_size[0], source.geometry), balance.range_squared);
                    node.phase = .discover;
                }
            },
            .discover => {
                if (node.witness) |*query| {
                    self.stats.witness_examinations +|= 1;
                    switch (query.step()) {
                        .pending => {},
                        .done => {
                            if (self.by_id.get(node.candidate.?.identity.id)) |other| if (self.nodes[other].record != null and self.nodes[other].record.?.identity.eql(node.candidate.?.identity)) self.addEdge(slot, other);
                            node.witness = null;
                        },
                        .suppressed => node.witness = null,
                        .invalidated => {
                            node.phase = .begin;
                            node.witness = null;
                        },
                    }
                } else {
                    self.stats.candidate_examinations +|= 1;
                    switch (node.query.?.step()) {
                        .found => |candidate| {
                            const src = balance.Node.fromRecord(source);
                            if (!balance.eligiblePair(storage.world_size[0], src, candidate)) return;
                            if (src.role == .normal and candidate.role == .normal) {
                                node.candidate = candidate;
                                node.witness = storage.balance_topology.witnesses(src, candidate);
                            } else if (self.by_id.get(candidate.identity.id)) |other| {
                                if (self.nodes[other].record != null and self.nodes[other].record.?.identity.eql(candidate.identity)) self.addEdge(slot, other);
                            }
                        },
                        .skipped => {},
                        .invalidated => node.phase = .begin,
                        .done => {
                            node.generation = storage.balance_topology.generation;
                            node.cursor = 0;
                            node.pending = 0;
                            node.phase = .scan;
                            self.resetRanking(slot);
                        },
                    }
                }
            },
            .scan => {
                if (node.pending != 0) {
                    const other: u32 = @intCast((node.cursor - 1) * 64 + @ctz(node.pending));
                    node.pending &= node.pending - 1;
                    const destination = self.nodes[other].record orelse return;
                    if (!maySend(storage, source, destination)) return;
                    if (node.best == nil or self.nodes[node.best].record == null or balance.destinationLess(storage.world_size[0], balance.Node.fromRecord(source), .{ .node = balance.Node.fromRecord(destination), .fill = balance.Fill.fromRecord(destination) }, .{ .node = balance.Node.fromRecord(self.nodes[node.best].record.?), .fill = balance.Fill.fromRecord(self.nodes[node.best].record.?) })) node.best = other;
                } else if (node.cursor < self.words) {
                    node.pending = self.forward[@as(usize, slot) * self.words + node.cursor];
                    node.cursor += 1;
                } else self.finishWork(slot, storage, now_ms);
            },
        }
    }
    fn stepFanout(self: *Scheduler) void {
        const slot = self.wakes.head;
        const node = &self.nodes[slot];
        self.stats.wake_visits +|= 1;
        if (node.wake_pending != 0) {
            const source: u32 = @intCast((node.wake_cursor - 1) * 64 + @ctz(node.wake_pending));
            node.wake_pending &= node.wake_pending - 1;
            self.wake(source);
        } else if (node.wake_cursor < self.words) {
            node.wake_pending = self.reverse[@as(usize, slot) * self.words + node.wake_cursor];
            node.wake_cursor += 1;
        } else {
            self.wakes.head = node.wake_next;
            if (self.wakes.head == nil) self.wakes.tail = nil;
            node.wake_linked = false;
            node.wake_next = nil;
            if (node.wake_again) {
                node.wake_again = false;
                self.requestFanout(slot);
            }
        }
    }
    fn offerLess(self: *const Scheduler, storage: *const warehouses.State, a: u32, b: u32) bool {
        const asrc = self.nodes[a].record.?;
        const bsrc = self.nodes[b].record.?;
        const adst = self.nodes[self.nodes[a].offer].record.?;
        const bdst = self.nodes[self.nodes[b].offer].record.?;
        const ap = balance.destinationPriority(asrc.role, adst.role).?;
        const bp = balance.destinationPriority(bsrc.role, bdst.role).?;
        if (ap != bp) return ap < bp;
        if (adst.identity.eql(bdst.identity)) return balance.sourceLess(storage.world_size[0], balance.Node.fromRecord(adst), balance.Node.fromRecord(asrc), balance.Node.fromRecord(bsrc));
        const asp = balance.sourcePriority(adst.role, asrc.role).?;
        const bsp = balance.sourcePriority(bdst.role, bsrc.role).?;
        if (asp != bsp) return asp < bsp;
        const ad = balance.distanceSquared(storage.world_size[0], asrc.geometry, adst.geometry);
        const bd = balance.distanceSquared(storage.world_size[0], bsrc.geometry, bdst.geometry);
        return ad < bd or (ad == bd and balance.identityLess(asrc.identity, bsrc.identity));
    }
    fn validOffer(self: *const Scheduler, storage: *const warehouses.State, slot: u32, now_ms: u64) bool {
        const node = &self.nodes[slot];
        if (!node.offer_linked or node.generation == null or node.generation.? != storage.balance_topology.generation) return false;
        const source = node.record orelse return false;
        const destination = self.nodes[node.offer].record orelse return false;
        return source.next_warehouse_dispatch_ms <= now_ms and maySend(storage, source, destination);
    }
    fn offerReady(self: *Scheduler, storage: *const warehouses.State, slot: u32, now_ms: u64) bool {
        const blocker = self.nodes[slot].offer_blocked_by;
        if (blocker == nil) return true;
        const contender = &self.nodes[blocker];
        const record = contender.record orelse return true;
        if (!record.enabled or record.stock == 0 or record.next_warehouse_dispatch_ms > now_ms) return true;
        const destination = self.nodes[self.nodes[slot].offer].record orelse return true;
        if (!maySend(storage, record, destination)) return true;
        if (contender.offer_linked and self.validOffer(storage, blocker, now_ms)) return true;
        // A contender can finish a snapshot with a coalesced follow-up pass.
        // Held offers must not prevent that known blocker from being promoted.
        if (contender.queue == .next) self.move(blocker, .current);
        return contender.queue != .current;
    }
    /// Ready suppliers outside the receiver's range/material cannot delay this
    /// offer. Only a stronger, physically ready contender needs to finish its
    /// retained destination choice. Unknown normal-neighbor edges are not offers.
    fn sourceRole(record: warehouses.Record) ?usize {
        if (!record.enabled or record.stock == 0) return null;
        return switch (record.role) {
            .normal => 0,
            .providing => 1,
            else => null,
        };
    }
    // Material/role membership includes enabled warehouses with physical
    // stock. Cooldown changes keep their place and never rebuild geometry.
    // Candidate records stay live; only a genuinely stronger ready peer can
    // invalidate the one active query after its cursor has passed that peer.
    fn sourceChanged(self: *Scheduler, slot: u32, before: ?warehouses.Record, after: ?warehouses.Record) void {
        const old_role = if (before) |record| sourceRole(record) else null;
        const new_role = if (after) |record| sourceRole(record) else null;
        if (old_role != new_role or (before != null and after != null and before.?.material != after.?.material)) {
            if (old_role) |role| {
                const material: usize = @backingInt(before.?.material);
                self.source_roles[(material * 2 + role) * self.words + slot / 64] &= ~mask(slot);
                self.source_counts[material][role] -= 1;
            }
            if (new_role) |role| {
                const material: usize = @backingInt(after.?.material);
                self.source_roles[(material * 2 + role) * self.words + slot / 64] |= mask(slot);
                self.source_counts[material][role] += 1;
            }
        }
        if (after == null or new_role == null) return;
        const record = after.?;
        const relevant = before == null or !std.meta.eql(balance.Node.fromRecord(before.?), balance.Node.fromRecord(record)) or
            (before.?.stock == 0) != (record.stock == 0) or
            (record.role == .normal and @as(u32, before.?.stock) + before.?.incoming != @as(u32, record.stock) + record.incoming) or
            before.?.next_warehouse_dispatch_ms != record.next_warehouse_dispatch_ms;
        if (relevant) self.sourceReady(slot);
    }
    fn sourceReady(self: *Scheduler, slot: u32) void {
        self.stockVerifierPeerChanged(slot, true);
        const query = if (self.selection_query) |*query| query else return;
        if (slot == query.owner) return;
        const source = self.nodes[query.owner].record orelse return;
        const destination_slot = self.nodes[query.owner].offer;
        if (destination_slot == nil) return;
        const destination = self.nodes[destination_slot].record orelse return;
        const node = &self.nodes[slot];
        if (node.queue == .failed or node.queue == .retry or node.queue == .capacity or node.queue == .food) return;
        const candidate = node.record orelse return;
        if (candidate.stock == 0 or !balance.eligiblePair(query.world_width, balance.Node.fromRecord(candidate), balance.Node.fromRecord(destination)) or
            !balance.sourceLess(query.world_width, balance.Node.fromRecord(destination), balance.Node.fromRecord(candidate), balance.Node.fromRecord(source))) return;
        if (candidate.role == .normal and destination.role == .normal) {
            if (self.nodes[slot].generation == null or self.nodes[slot].generation.? != query.topology_generation or self.forward[self.bit(slot, destination_slot)] & mask(destination_slot) == 0) return;
        }
        if (!maySend(query.storage, candidate, destination)) {
            self.rememberNormalPeer(query.storage, slot, destination, query.checked_ms);
            return;
        }
        if (self.prefersOtherOffer(query.storage, slot, destination_slot, query.checked_ms)) {
            self.rememberAlternativePeer(query.storage, slot, destination);
            self.rememberNormalPeer(query.storage, slot, destination, query.checked_ms);
            return;
        }
        if (candidate.next_warehouse_dispatch_ms > query.checked_ms) {
            query.next_ready_ms = if (query.next_ready_ms) |at| @min(at, candidate.next_warehouse_dispatch_ms) else candidate.next_warehouse_dispatch_ms;
        } else query.invalidated = true;
    }
    fn sourceQuery(self: *const Scheduler, storage: *const warehouses.State, owner: u32, now_ms: u64) SourceQuery {
        const source = self.nodes[owner].record.?;
        const destination = self.nodes[self.nodes[owner].offer].record.?;
        const material: usize = @backingInt(destination.material);
        const roles: u2 = if (destination.role == .normal and source.role == .providing) 2 else 3;
        var count: usize = 0;
        for (0..2) |role| if (roles & (@as(u2, 1) << @as(u1, @intCast(role))) != 0) {
            count += self.source_counts[material][role];
        };
        var result: SourceQuery = .{ .material = material, .roles = roles, .owner = owner, .storage = storage, .topology_generation = storage.balance_topology.generation, .world_width = storage.world_size[0], .checked_ms = now_ms, .remaining = count - 1 };
        // The existing geometry index is cheaper when many stocked suppliers
        // live far away. Its narrowest slab gives an exact step-count bound;
        // otherwise the role/material row avoids inspecting nearby receivers.
        const spatial = storage.balance_topology.query(geometry.warehouseCenter(storage.world_size[0], destination.geometry), balance.range_squared);
        var spatial_count: usize = 0;
        for (spatial.spans.values) |span| spatial_count += span.end - span.first;
        const source_bound = if (count <= 1) 0 else count - 1 + self.words;
        if (spatial_count < source_bound) result.spatial = spatial;
        return result;
    }
    /// A held offer proves eligibility, not that its receiver still wins.
    /// Only a currently preferred alternative removes a ready supplier from
    /// contention for this receiver.
    fn prefersOtherOffer(self: *const Scheduler, storage: *const warehouses.State, slot: u32, destination_slot: u32, now_ms: u64) bool {
        const destination = self.nodes[destination_slot].record orelse return false;
        return self.prefersOfferToRecord(storage, slot, destination, now_ms);
    }
    fn prefersOfferToRecord(self: *const Scheduler, storage: *const warehouses.State, slot: u32, destination: warehouses.Record, now_ms: u64) bool {
        const node = &self.nodes[slot];
        if (!self.validOffer(storage, slot, now_ms)) return false;
        const source = node.record.?;
        const held = self.nodes[node.offer].record.?;
        if (held.identity.eql(destination.identity)) return false;
        return balance.destinationLess(storage.world_size[0], balance.Node.fromRecord(source), .{ .node = balance.Node.fromRecord(held), .fill = balance.Fill.fromRecord(held) }, .{ .node = balance.Node.fromRecord(destination), .fill = balance.Fill.fromRecord(destination) });
    }
    fn normalPeerCouldPrefer(self: *const Scheduler, storage: *const warehouses.State, slot: u32, destination: warehouses.Record, projected: u16, now_ms: u64) bool {
        const source = self.nodes[slot].record.?;
        var candidate = destination;
        candidate.stock = projected;
        candidate.incoming = 0;
        const pair = warehouses.balance_pairs.Pair.init(source.identity, destination.identity);
        const desired: warehouses.balance_pairs.Direction = if (pair.first.eql(source.identity)) .first_to_second else .second_to_first;
        // An opposing direction must clear before a lower receiver can import.
        // A current sending direction can only lose its lower stop threshold.
        const retained = storage.activeBalanceDirection(pair);
        const activity: balance.Activity = if (retained != null and retained.? == desired) .active else .idle;
        return balance.check(balance.Fill.fromRecord(source), balance.Fill.fromRecord(candidate), activity).may_dispatch and
            !self.prefersOfferToRecord(storage, slot, candidate, now_ms);
    }
    fn rememberNormalPeer(self: *Scheduler, storage: *const warehouses.State, slot: u32, destination: warehouses.Record, now_ms: u64) void {
        const query = if (self.selection_query) |*value| value else return;
        const source = self.nodes[slot].record.?;
        if (source.role != .normal or source.active == 0 or destination.role != .normal or source.next_warehouse_dispatch_ms > now_ms) return;
        // Physical warehouse capacity is at most 150 blocks, so a rejected
        // peer adds at most eight constant-time policy comparisons.
        var low: u16 = 0;
        var high = destination.physicalCapacity() + 1;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.normalPeerCouldPrefer(storage, slot, destination, middle, now_ms)) low = middle + 1 else high = middle;
        }
        if (low == 0) return;
        const ceiling = low - 1;
        query.normal_peer_ceiling = if (query.normal_peer_ceiling) |previous| @max(previous, ceiling) else ceiling;
    }
    fn alternativePreferredAt(self: *const Scheduler, storage: *const warehouses.State, slot: u32, alternative: warehouses.Record, destination: warehouses.Record, projected: u16) bool {
        const source = self.nodes[slot].record.?;
        var candidate = alternative;
        candidate.stock = projected;
        candidate.incoming = 0;
        var fill = balance.Fill.fromRecord(candidate);
        // Physical room is checked directly when this receiver changes. Keep
        // its independent policy threshold valid when refund room changes.
        fill.room = 1;
        const can_send = if (source.role == .normal and alternative.role == .normal) blk: {
            const pair = warehouses.balance_pairs.Pair.init(source.identity, alternative.identity);
            const desired: warehouses.balance_pairs.Direction = if (pair.first.eql(source.identity)) .first_to_second else .second_to_first;
            const retained = storage.activeBalanceDirection(pair);
            break :blk balance.check(balance.Fill.fromRecord(source), fill, if (retained != null and retained.? == desired) .active else .idle).may_dispatch;
        } else balance.canDirectedSend(balance.Fill.fromRecord(source), fill);
        return can_send and balance.destinationLess(storage.world_size[0], balance.Node.fromRecord(source), .{ .node = balance.Node.fromRecord(candidate), .fill = fill }, .{ .node = balance.Node.fromRecord(destination), .fill = balance.Fill.fromRecord(destination) });
    }
    fn rememberAlternativePeer(self: *Scheduler, storage: *const warehouses.State, slot: u32, destination: warehouses.Record) void {
        const query = if (self.selection_query) |*value| value else return;
        const alternative_slot = self.nodes[slot].offer;
        if (alternative_slot == nil) return;
        const alternative = self.nodes[alternative_slot].record orelse return;
        const source = self.nodes[slot].record.?;
        const relative = source.role == .normal and source.active == 0 and alternative.role == .normal and destination.role == .normal;
        var low: u16 = 0;
        var high = alternative.physicalCapacity() + 1;
        // A draining peer needs physical room and a live ratio comparison,
        // rather than a preference ceiling against an old receiver fill.
        if (relative) low = high;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.alternativePreferredAt(storage, slot, alternative, destination, middle)) low = middle + 1 else high = middle;
        }
        if (low == 0) return;
        const word = alternative_slot / 64;
        const dependency = mask(alternative_slot);
        const ceiling = low - 1;
        query.alternative_ceilings[alternative_slot] = if (query.alternative_dependencies[word] & dependency != 0) @min(query.alternative_ceilings[alternative_slot], ceiling) else ceiling;
        query.alternative_dependencies[word] |= dependency;
        if (relative) self.rememberRatioAlternative(query, alternative_slot, source, destination);
    }
    fn ratioDependencyHigher(self: *const Scheduler, query: *const SourceQuery, first: u16, second: u16) bool {
        const a = self.nodes[first].record.?;
        const b = self.nodes[second].record.?;
        const order = balance.compareFill(balance.Fill.fromRecord(a), balance.Fill.fromRecord(b));
        if (order != .eq) return order == .gt;
        const first_loses = query.ratio_tie_loses[first / 64] & mask(first) != 0;
        const second_loses = query.ratio_tie_loses[second / 64] & mask(second) != 0;
        if (first_loses != second_loses) return first_loses;
        return balance.identityLess(a.identity, b.identity);
    }
    fn swapRatioDependencies(query: *SourceQuery, first: usize, second: usize) void {
        std.mem.swap(u16, &query.ratio_heap[first], &query.ratio_heap[second]);
        query.ratio_positions[query.ratio_heap[first]] = @intCast(first);
        query.ratio_positions[query.ratio_heap[second]] = @intCast(second);
    }
    fn fixRatioDependency(self: *const Scheduler, query: *SourceQuery, slot: u32) void {
        var at: usize = query.ratio_positions[slot];
        while (at != 0) {
            const parent = (at - 1) / 2;
            if (!self.ratioDependencyHigher(query, query.ratio_heap[at], query.ratio_heap[parent])) break;
            swapRatioDependencies(query, at, parent);
            at = parent;
        }
        while (2 * at + 1 < query.ratio_count) {
            var child = 2 * at + 1;
            if (child + 1 < query.ratio_count and self.ratioDependencyHigher(query, query.ratio_heap[child + 1], query.ratio_heap[child])) child += 1;
            if (!self.ratioDependencyHigher(query, query.ratio_heap[child], query.ratio_heap[at])) break;
            swapRatioDependencies(query, child, at);
            at = child;
        }
    }
    fn rememberRatioAlternative(self: *const Scheduler, query: *SourceQuery, slot: u32, source: warehouses.Record, destination: warehouses.Record) void {
        const alternative = self.nodes[slot].record.?;
        var alternative_fill = balance.Fill.fromRecord(alternative);
        var destination_fill = balance.Fill.fromRecord(destination);
        alternative_fill.stock = 0;
        alternative_fill.incoming = 0;
        destination_fill.stock = 0;
        destination_fill.incoming = 0;
        // Several peers can depend on one alternative. A single peer choosing
        // the contested receiver at equal fill makes equality significant.
        if (!balance.destinationLess(query.world_width, balance.Node.fromRecord(source), .{ .node = balance.Node.fromRecord(alternative), .fill = alternative_fill }, .{ .node = balance.Node.fromRecord(destination), .fill = destination_fill })) query.ratio_tie_loses[slot / 64] |= mask(slot);
        if (query.ratio_dependencies[slot / 64] & mask(slot) == 0) {
            query.ratio_dependencies[slot / 64] |= mask(slot);
            query.ratio_positions[slot] = query.ratio_count;
            query.ratio_heap[query.ratio_count] = @intCast(slot);
            query.ratio_count += 1;
        }
        self.fixRatioDependency(query, slot);
    }
    fn peerAlternativeChanged(self: *Scheduler, slot: u32) void {
        const query = if (self.selection_query) |*value| value else return;
        if (query.invalidated) return;
        if (query.topology_generation != query.storage.balance_topology.generation) {
            query.invalidated = true;
            return;
        }
        if (query.alternative_dependencies[slot / 64] & mask(slot) != 0) {
            const alternative = self.nodes[slot].record orelse {
                query.invalidated = true;
                return;
            };
            if (alternative.admissionRoom() == 0 or @as(u32, alternative.stock) + alternative.incoming > query.alternative_ceilings[slot]) {
                query.invalidated = true;
                return;
            }
        }
        const relative = query.ratio_dependencies[slot / 64] & mask(slot) != 0;
        if (relative) self.fixRatioDependency(query, slot);
        const destination_slot = self.nodes[query.owner].offer;
        if (destination_slot == nil) {
            query.invalidated = true;
            return;
        }
        if (query.ratio_count == 0 or (slot != destination_slot and !relative)) return;
        const destination = self.nodes[destination_slot].record orelse return;
        const alternative_slot = query.ratio_heap[0];
        const alternative = self.nodes[alternative_slot].record.?;
        const order = balance.compareFill(balance.Fill.fromRecord(alternative), balance.Fill.fromRecord(destination));
        if (order == .gt or (order == .eq and query.ratio_tie_loses[alternative_slot / 64] & mask(alternative_slot) != 0)) query.invalidated = true;
    }
    fn checkCompetitor(self: *Scheduler, storage: *const warehouses.State, owner: u32, candidate: balance.Node, now_ms: u64) bool {
        const source = self.nodes[owner].record.?;
        const destination_slot = self.nodes[owner].offer;
        const destination = self.nodes[destination_slot].record.?;
        if (candidate.identity.eql(source.identity) or !balance.eligiblePair(storage.world_size[0], candidate, balance.Node.fromRecord(destination))) return false;
        const other = self.by_id.get(candidate.identity.id) orelse return false;
        const node = &self.nodes[other];
        if (node.queue == .failed or node.queue == .retry or node.queue == .capacity or node.queue == .food) return false;
        const record = node.record orelse return false;
        if (!record.identity.eql(candidate.identity) or record.stock == 0) return false;
        if (!balance.sourceLess(storage.world_size[0], balance.Node.fromRecord(destination), candidate, balance.Node.fromRecord(source))) return false;
        if (record.role == .normal and destination.role == .normal and (node.generation == null or node.generation.? != storage.balance_topology.generation or self.forward[self.bit(other, destination_slot)] & mask(destination_slot) == 0)) return false;
        if (record.next_warehouse_dispatch_ms > now_ms) {
            if (!maySend(storage, record, destination)) return false;
            const query = &self.selection_query.?;
            query.next_ready_ms = if (query.next_ready_ms) |at| @min(at, record.next_warehouse_dispatch_ms) else record.next_warehouse_dispatch_ms;
            return false;
        }
        if (!maySend(storage, record, destination)) {
            self.rememberNormalPeer(storage, other, destination, now_ms);
            return false;
        }
        if (node.offer_linked and self.validOffer(storage, other, now_ms)) {
            if (self.prefersOtherOffer(storage, other, destination_slot, now_ms)) {
                self.rememberAlternativePeer(storage, other, destination);
                self.rememberNormalPeer(storage, other, destination, now_ms);
                return false;
            }
            // Reuse this ready peer immediately. Waiting for its old offer to
            // refresh can make two held offers wait on one another after a
            // receiver changes rank. The final query verifies its full choice.
            self.setOfferDestination(other, destination_slot);
            node.offer_blocked_by = nil;
            self.selection_best = other;
            self.selection_query = null;
            return true;
        }
        // This known contender's clock can expire before the rotating heap
        // maintenance turn. Its due entry must not make it appear idle here.
        if (node.deadline_index != nil) {
            self.removeDeadline(other);
            self.wake(other);
        }
        if (node.queue != .current and node.queue != .next) return false;
        self.nodes[owner].offer_blocked_by = other;
        if (node.queue == .next) self.move(other, .current);
        self.selecting = false;
        self.selection_query = null;
        self.selection_best = nil;
        return true;
    }
    fn stepMaintenance(self: *Scheduler, now_ms: u64) bool {
        for (0..5) |_| {
            const stage = self.maintenance_stage;
            self.maintenance_stage = (stage + 1) % 5;
            switch (stage) {
                0 => if (self.wakes.head != nil) {
                    self.stepFanout();
                    return true;
                },
                1 => if (self.topology_cursor) |cursor| {
                    if (cursor < self.nodes.len) {
                        self.wake(@intCast(cursor));
                        self.topology_cursor = cursor + 1;
                    } else if (self.topology_again) {
                        self.topology_again = false;
                        self.topology_cursor = 0;
                    } else self.topology_cursor = null;
                    return true;
                },
                2 => if (self.nextDeadline()) |at| {
                    if (at <= now_ms) {
                        const slot = self.deadlines.items[0];
                        self.removeDeadline(slot);
                        self.wake(slot);
                        return true;
                    }
                },
                3 => if (self.retry_through) |through| {
                    const slot = self.queue(.retry).head;
                    if (slot != nil and self.nodes[slot].serial <= through) {
                        self.move(slot, .idle);
                        self.wake(slot);
                    } else self.retry_through = null;
                    return true;
                },
                4 => if (self.capacity_through) |through| {
                    const slot = self.queue(.capacity).head;
                    if (slot != nil and self.nodes[slot].serial <= through) {
                        self.move(slot, .idle);
                        self.wake(slot);
                    } else self.capacity_through = null;
                    return true;
                },
                else => unreachable,
            }
        }
        return false;
    }

    pub fn run(self: *Scheduler, a: std.mem.Allocator, storage: *warehouses.State, now_ms: u64, budget: Budget, context: anytype, comptime start: anytype) bool {
        _ = a;
        self.world_width = storage.world_size[0];
        self.topology_generation = storage.balance_topology.generation;
        self.checked_ms = now_ms;
        self.arrival_lookup_examinations = 0;
        defer {
            self.stats.arrival_lookup_examinations +|= self.arrival_lookup_examinations;
            self.stats.max_turn_arrival_lookup_examinations = @max(self.stats.max_turn_arrival_lookup_examinations, self.arrival_lookup_examinations);
        }
        if (!self.ready(now_ms)) return false;
        var count: usize = 0;
        var starts: usize = 0;
        var retry = false;
        const notification_words_before = self.stats.notification_words;
        while (count < budget.examinations and self.arrival_lookup_examinations < budget.examinations) {
            const maintenance_first = self.stage;
            self.stage = !self.stage;
            if (maintenance_first and self.stepMaintenance(now_ms)) {
                count += 1;
                continue;
            }
            var worked = false;
            // Admission snapshots are finite: new stock changes accumulate in
            // .next while the current discovery/selection round finishes.
            if (self.promote_through) |through| {
                const slot = self.queue(.next).head;
                if (slot != nil and self.nodes[slot].serial <= through) self.move(slot, .current) else self.promote_through = null;
                worked = true;
            } else if (self.queue(.current).head != nil and (!self.admission_turn or self.offers.head == nil)) {
                self.admission_turn = true;
                const slot = self.queue(.current).head;
                self.move(slot, .idle);
                self.move(slot, .current);
                self.stepSource(slot, storage, now_ms);
                worked = true;
            } else if (self.offers.head != nil) {
                self.admission_turn = false;
                if (starts >= budget.starts) break;
                if (!self.selecting) {
                    self.selecting = true;
                    self.selection_cursor = self.offers.head;
                    self.selection_best = nil;
                    self.selection_query = null;
                }
                if (self.selection_cursor != nil) {
                    const slot = self.selection_cursor;
                    self.selection_cursor = self.nodes[slot].offer_next;
                    if (!self.validOffer(storage, slot, now_ms)) {
                        self.removeOffer(slot);
                        self.wake(slot);
                    } else if (self.offerReady(storage, slot, now_ms)) {
                        if (self.selection_best != nil and !self.validOffer(storage, self.selection_best, now_ms)) {
                            const stale = self.selection_best;
                            self.removeOffer(stale);
                            self.wake(stale);
                        }
                        if (self.selection_best == nil or self.offerLess(storage, slot, self.selection_best)) self.selection_best = slot;
                    }
                } else {
                    const slot = self.selection_best;
                    if (slot != nil and (self.validOffer(storage, slot, now_ms) or self.activeDestinationQuery(storage, slot, now_ms))) {
                        switch (self.stepDestination(storage, slot)) {
                            .pending => {
                                count += 1;
                                continue;
                            },
                            .empty, .invalidated => {
                                self.destination_query = null;
                                self.selection_query = null;
                                self.selecting = false;
                                self.removeOffer(slot);
                                self.wake(slot);
                                count += 1;
                                continue;
                            },
                            .ready => {},
                        }
                        const source = self.nodes[slot].record.?;
                        const destination = self.nodes[self.nodes[slot].offer].record.?;
                        const generation = self.nodes[slot].generation.?;
                        if (self.selection_query == null or self.selection_owner != slot) {
                            self.selection_owner = slot;
                            self.selection_query = self.sourceQuery(storage, slot, now_ms);
                            count += 1;
                            continue;
                        }
                        self.stats.competitor_examinations +|= 1;
                        switch (self.selection_query.?.step(self, storage, now_ms)) {
                            .found => |candidate| {
                                _ = self.checkCompetitor(storage, slot, candidate, now_ms);
                                count += 1;
                                continue;
                            },
                            .skipped => {
                                count += 1;
                                continue;
                            },
                            .invalidated => {
                                self.selecting = false;
                                self.selection_query = null;
                                count += 1;
                                continue;
                            },
                            .done => {},
                        }
                        // A stock-arbitration pause retains this completed
                        // ordinary certificate. Notifications continue to
                        // validate it while another consumer is considered.
                        self.selecting = false;
                        const result: Attempt = start(context, jobs.Start{ .id = storage.delivery_state.next_id, .source = source.identity, .destination = destination.identity }, balance.NeighborProof{ .source = source.identity, .destination = destination.identity, .generation = generation });
                        if (result != .stock_pending and result != .stock_dispatched) self.stats.attempts +|= 1;
                        if (result != .paused and result != .stock_pending) {
                            self.selection_query = null;
                            self.removeOffer(slot);
                        }
                        switch (result) {
                            .accepted => {
                                self.stats.starts +|= 1;
                                starts += 1;
                                self.wake(slot);
                            },
                            .changed => self.wake(slot),
                            .paused, .stock_pending => {
                                const wait = self.nodes[slot].queue;
                                if (wait != .capacity and wait != .retry and wait != .failed and wait != .food) {
                                    if (!self.nodes[slot].offer_linked) self.installOffer(slot, self.by_id.get(destination.identity.id).?);
                                    self.selecting = true;
                                    self.selection_best = slot;
                                    self.selection_cursor = nil;
                                    self.selection_owner = slot;
                                } else {
                                    self.selection_query = null;
                                    self.removeOffer(slot);
                                }
                                count += 1;
                                if (result == .paused) break;
                                continue;
                            },
                            .stock_dispatched => {
                                starts += 1;
                                self.wake(slot);
                            },
                            .capacity => {
                                self.stats.capacity_blocks +|= 1;
                                self.move(slot, .capacity);
                            },
                            .no_food, .food_pending => self.move(slot, .food),
                            .retry => |err| {
                                self.nodes[slot].failure = err;
                                self.move(slot, .retry);
                                retry = true;
                            },
                            .failed => |err| {
                                self.nodes[slot].failure = err;
                                self.move(slot, .failed);
                                self.stats.failures +|= 1;
                            },
                        }
                    } else {
                        self.selecting = false;
                        self.selection_query = null;
                        if (slot != nil) {
                            self.removeOffer(slot);
                            self.wake(slot);
                        }
                    }
                }
                worked = true;
            } else if (self.queue(.next).head != nil) {
                self.promote_through = self.nodes[self.queue(.next).tail].serial;
                worked = true;
            }
            if (!worked) worked = self.stepMaintenance(now_ms);
            if (!worked) break;
            count += 1;
        }
        self.stats.examinations +|= count;
        self.stats.max_turn_examinations = @max(self.stats.max_turn_examinations, count);
        self.stats.max_turn_starts = @max(self.stats.max_turn_starts, starts);
        self.stats.max_turn_notification_words = @max(self.stats.max_turn_notification_words, self.stats.notification_words - notification_words_before);
        self.stats.idle = !self.ready(now_ms);
        return retry;
    }
};

const TestWorld = struct {
    const a = std.testing.allocator;
    const world_size: geometry.Cell = .{ 65536, 65536, 1024 };
    storage: warehouses.State = .init(19, world_size),
    scheduler: Scheduler,
    now_ms: u64 = 0,
    seen: std.ArrayList(jobs.Start) = .empty,
    fault: ?Attempt = null,
    fault_source: ?Identity = null,

    fn init(limit: usize) !TestWorld {
        return .{ .scheduler = try .init(a, limit) };
    }
    fn deinit(self: *TestWorld) void {
        self.scheduler.deinit(a);
        self.storage.deinit(a);
        self.seen.deinit(a);
    }
    fn add(self: *TestWorld, x: u32, y: u32, size: [2]u8, role: warehouses.Role, stock: u16) !Identity {
        const record = try self.storage.registerWithRole(a, try warehouses.Geometry.fromMinimum(world_size, .{ x, y, 20 }, size), .planks, role);
        if (stock != 0) try self.storage.getPtr(record.identity).?.put(.planks, stock);
        self.scheduler.warehouseChanged(self.storage.get(record.identity).?);
        return record.identity;
    }
    fn notify(self: *TestWorld, before: warehouses.Record) void {
        self.storage.warehouseChanged(before);
        self.scheduler.warehouseChanged(self.storage.get(before.identity).?);
    }
    fn setStock(self: *TestWorld, id: Identity, stock: u16) void {
        const before = self.storage.get(id).?;
        self.storage.getPtr(id).?.stock = stock;
        self.storage.getPtr(id).?.revision += 1;
        self.notify(before);
    }
    fn remove(self: *TestWorld, id: Identity) !void {
        const before = self.storage.get(id).?;
        _ = try self.storage.getPtr(id).?.setEnabled(false);
        self.notify(before);
        _ = try self.storage.unregister(a, id);
        self.scheduler.warehouseRemoved(id);
    }
    fn accept(self: *TestWorld, start: jobs.Start, proof: balance.NeighborProof) Attempt {
        if (self.fault) |fault| if (self.fault_source == null or self.fault_source.?.eql(start.source)) return fault;
        const material = self.storage.get(start.source).?.material;
        self.seen.ensureUnusedCapacity(a, 1) catch |err| return .{ .retry = err };
        const delivery = self.storage.prepareWitnessedBalancedWarehouseHaulDelivery(a, start.id, start.source, start.destination, material, self.now_ms, proof) catch |err| return switch (err) {
            error.Busy => .capacity,
            error.OutOfMemory => .{ .retry = err },
            error.BalanceNotReady, error.DispatchCooldown, error.CapacityExceeded, error.EmptyStock, error.Stopped => .changed,
            else => .{ .failed = err },
        };
        self.storage.commitBalancedWarehouseHaulDelivery(delivery);
        self.scheduler.warehouseChanged(self.storage.get(start.source).?);
        self.scheduler.warehouseChanged(self.storage.get(start.destination).?);
        self.seen.appendAssumeCapacity(start);
        return .accepted;
    }
    fn turn(self: *TestWorld, budget: Budget) void {
        _ = self.scheduler.run(a, &self.storage, self.now_ms, budget, self, accept);
    }
    fn idle(self: *TestWorld, budget: Budget) !void {
        for (0..1_000_000) |_| {
            if (!self.scheduler.ready(self.now_ms)) return;
            self.turn(budget);
        }
        return error.SchedulerDidNotIdle;
    }
};

test "warehouse haul scheduler one-block fill hysteresis and no indivisible swap" {
    var world = try TestWorld.init(2);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 6);
    const destination = try world.add(120, 100, .{ 1, 1 }, .normal, 4);
    try world.idle(.{ .examinations = 3, .starts = 1 });
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expectEqual(@as(u16, 5), world.storage.get(source).?.stock);
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(destination).?.incoming);
    world.now_ms = 1000;
    try world.idle(.{});
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);

    var indivisible = try TestWorld.init(2);
    defer indivisible.deinit();
    _ = try indivisible.add(100, 100, .{ 1, 1 }, .normal, 4);
    _ = try indivisible.add(120, 100, .{ 1, 1 }, .normal, 3);
    try indivisible.idle(.{});
    try std.testing.expectEqual(@as(usize, 0), indivisible.seen.items.len);

    var hysteresis = try TestWorld.init(2);
    defer hysteresis.deinit();
    const high = try hysteresis.add(100, 100, .{ 5, 5 }, .normal, 51);
    const low = try hysteresis.add(120, 100, .{ 5, 5 }, .normal, 40);
    for (0..3) |second| {
        hysteresis.now_ms = second * 1000;
        try hysteresis.idle(.{});
        try std.testing.expectEqual(second + 1, hysteresis.seen.items.len);
    }
    const pair = warehouses.balance_pairs.Pair.init(high, low);
    try std.testing.expectEqual(@as(?warehouses.balance_pairs.Direction, null), hysteresis.storage.activeBalanceDirection(pair));
    hysteresis.now_ms = 3000;
    try hysteresis.idle(.{});
    try std.testing.expectEqual(@as(usize, 3), hysteresis.seen.items.len);
}

test "warehouse haul scheduler requester source preference and zero-active pacing" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const far = try world.add(300, 100, .{ 1, 1 }, .providing, 4);
    const near = try world.add(120, 100, .{ 1, 1 }, .normal, 4);
    const requester = try world.add(100, 100, .{ 1, 1 }, .requesting, 3);
    _ = try world.add(320, 100, .{ 1, 1 }, .normal, 0);
    try world.idle(.{ .examinations = 1, .starts = 1 });
    try std.testing.expect(world.seen.items[0].source.eql(near));
    try std.testing.expect(world.seen.items[0].destination.eql(requester));
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(requester).?.incoming);
    try std.testing.expectEqual(@as(u16, 3), world.storage.get(far).?.stock);

    var drain = try TestWorld.init(3);
    defer drain.deinit();
    const source = try drain.add(100, 100, .{ 5, 5 }, .normal, 6);
    const higher = try drain.add(80, 100, .{ 1, 1 }, .normal, 3);
    const lower = try drain.add(150, 100, .{ 2, 1 }, .normal, 4);
    const before = drain.storage.get(source).?;
    _ = try drain.storage.getPtr(source).?.setActive(0);
    drain.notify(before);
    try drain.idle(.{});
    try std.testing.expect(drain.seen.items[0].destination.eql(lower));
    try std.testing.expectEqual(@as(u16, 3), drain.storage.get(higher).?.stock);
    try std.testing.expectEqual(@as(?u64, 1000), drain.scheduler.nextDeadline());
    drain.now_ms = 400;
    try drain.idle(.{});
    try std.testing.expectEqual(@as(usize, 1), drain.seen.items.len);
    drain.now_ms = 1000;
    try drain.idle(.{});
    try std.testing.expectEqual(@as(usize, 2), drain.seen.items.len);
    drain.now_ms = 1_000_000;
    try drain.idle(.{});
    var source_dispatches: usize = 0;
    for (drain.seen.items) |start| if (start.source.eql(source)) {
        source_dispatches += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), source_dispatches);
    try std.testing.expectEqual(@as(u64, 1_001_000), drain.storage.get(source).?.next_warehouse_dispatch_ms);
}

test "warehouse haul scheduler empty relay suppresses long link and topology resets retained rows" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 6);
    const middle = try world.add(2600, 100, .{ 1, 1 }, .normal, 5);
    const destination = try world.add(5100, 100, .{ 1, 1 }, .normal, 4);
    try world.idle(.{ .examinations = 2 });
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);
    const source_slot = world.scheduler.by_id.get(source.id).?;
    const destination_slot = world.scheduler.by_id.get(destination.id).?;
    try std.testing.expectEqual(@as(u64, 0), world.scheduler.forward[world.scheduler.bit(source_slot, destination_slot)] & Scheduler.mask(destination_slot));
    const before = world.storage.get(middle).?;
    _ = try world.storage.getPtr(middle).?.setEnabled(false);
    world.notify(before);
    try world.idle(.{ .examinations = 2 });
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(destination));
    try std.testing.expect(world.scheduler.stats.witness_examinations > 0);
}

test "warehouse haul scheduler finite retries capacity waits and terminal reverse wakes" {
    inline for (.{ Attempt.capacity, Attempt{ .retry = error.OutOfMemory }, Attempt{ .failed = error.RevisionExhausted } }) |fault| {
        var world = try TestWorld.init(2);
        defer world.deinit();
        const source = try world.add(100, 100, .{ 1, 1 }, .providing, 4);
        const destination = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
        world.fault = fault;
        try world.idle(.{ .examinations = 1 });
        try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.attempts);
        for (0..20) |index| {
            world.setStock(destination, @intCast(index % 2));
            world.scheduler.warehouseChanged(world.storage.get(source).?);
            try world.idle(.{ .examinations = 2 });
        }
        try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.attempts);
        switch (fault) {
            .capacity => world.scheduler.wakeCapacity(),
            .retry => world.scheduler.retryFailures(),
            .failed => world.setStock(source, 3),
            else => unreachable,
        }
        try world.idle(.{ .examinations = 1 });
        try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.attempts);
        for (0..20) |_| world.turn(.{});
        try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.attempts);
        world.fault = null;
        switch (fault) {
            .capacity => world.scheduler.wakeCapacity(),
            .retry => world.scheduler.retryFailures(),
            .failed => world.setStock(source, 4),
            else => unreachable,
        }
        try world.idle(.{});
        try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    }
}

test "warehouse haul scheduler registration slots survive removal during promotion and offer selection" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    var destination = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
    _ = try world.add(200, 100, .{ 1, 1 }, .providing, 0);
    for (0..30) |_| {
        world.turn(.{ .examinations = 1, .starts = 0 });
        try world.remove(destination);
        destination = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
    }
    world.fault = .paused;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.scheduler.selecting and world.scheduler.selection_best != nil) break;
    } else return error.OfferWasNotSelected;
    try world.remove(destination);
    destination = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
    world.fault = null;
    try world.idle(.{ .examinations = 1 });
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(destination));
    try std.testing.expectEqual(@as(usize, 0), world.scheduler.free.items.len);
}

test "warehouse haul scheduler stock churn never restarts witness discovery and healthy peers progress" {
    var world = try TestWorld.init(66);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 6);
    const destination = try world.add(120, 100, .{ 1, 1 }, .normal, 4);
    for (0..64) |index| _ = try world.add(100 + @as(u32, @intCast(index)) * 4, 150, .{ 1, 1 }, .requesting, 4);
    const slot = world.scheduler.by_id.get(source.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.scheduler.nodes[slot].witness != null) break;
    } else return error.WitnessDidNotStart;
    const generation = world.storage.balance_topology.generation;
    for (0..2000) |index| {
        world.setStock(source, @intCast(5 + index % 2));
        world.turn(.{ .examinations = 1 });
        try std.testing.expectEqual(generation, world.storage.balance_topology.generation);
        if (world.seen.items.len != 0) break;
    } else return error.StockChurnStarvedMatching;
    try std.testing.expect(world.seen.items[0].destination.eql(destination));
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler dense 4096 candidate work is retained bounded and empty idle is free" {
    var world = try TestWorld.init(4096);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    for (1..4096) |index| _ = try world.add(100 + @as(u32, @intCast(index % 64)) * 4, 100 + @as(u32, @intCast(index / 64)) * 4, .{ 1, 1 }, .requesting, 0);
    const budget: Budget = .{ .examinations = 17, .starts = 1 };
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.scheduler.stats.candidate_examinations >= 4096);
    try std.testing.expect(world.scheduler.stats.competitor_examinations <= 2);
    try std.testing.expect(world.scheduler.stats.examinations < 700_000);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 17);
    try std.testing.expect(world.scheduler.stats.max_turn_starts <= 1);
    try std.testing.expect(world.scheduler.estimatedOwnedBytes() < 8 * 1024 * 1024);
    std.debug.print("\nwarehouse haul dense warehouses=4096 candidates={d} witnesses={d} competitors={d} examinations={d} max_turn={d} owned_bytes={d}\n", .{ world.scheduler.stats.candidate_examinations, world.scheduler.stats.witness_examinations, world.scheduler.stats.competitor_examinations, world.scheduler.stats.examinations, world.scheduler.stats.max_turn_examinations, world.scheduler.estimatedOwnedBytes() });
    const idle_stats = world.scheduler.stats;
    for (0..100) |_| world.turn(budget);
    try std.testing.expectEqualDeep(idle_stats, world.scheduler.stats);
    const candidates = world.scheduler.stats.candidate_examinations;
    const competitors = world.scheduler.stats.competitor_examinations;
    world.now_ms = 1000;
    const owned_before_claimants = world.scheduler.estimatedOwnedBytes();
    const claimant_before = world.scheduler.stats.stock_claimant_examinations;
    var claimant_query = world.scheduler.stockClaimants(source);
    var claimant_count: usize = 0;
    while (true) switch (world.scheduler.stepStockClaimant(&world.storage, world.now_ms, &claimant_query)) {
        .candidate => claimant_count += 1,
        .skipped => {},
        .discovering => return error.StockRowUnexpectedlyCold,
        .done => break,
    };
    try std.testing.expectEqual(@as(usize, 4095), claimant_count);
    try std.testing.expectEqual(@as(u64, 4095 + 64), world.scheduler.stats.stock_claimant_examinations - claimant_before);
    try std.testing.expectEqual(candidates, world.scheduler.stats.candidate_examinations);
    try std.testing.expectEqual(owned_before_claimants, world.scheduler.estimatedOwnedBytes());
    std.debug.print("warehouse stock claimants requesters={d} examinations={d} query_bytes={d} added_edge_bytes=0\n", .{ claimant_count, world.scheduler.stats.stock_claimant_examinations - claimant_before, @sizeOf(StockQuery) });
    world.setStock(source, 1);
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expectEqual(candidates, world.scheduler.stats.candidate_examinations);
    try std.testing.expect(world.scheduler.stats.competitor_examinations - competitors <= 2);
    std.debug.print("warehouse haul dense steady_departure_competitors={d}\n", .{world.scheduler.stats.competitor_examinations - competitors});
}

test "warehouse stock claimants retain requester objects while empty and skip satisfied or stale offers" {
    var world = try TestWorld.init(5);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    var destinations: [4]Identity = undefined;
    for (&destinations, 0..) |*destination, index| destination.* = try world.add(120 + @as(u32, @intCast(index)) * 8, 100, .{ 1, 1 }, .requesting, 0);
    try world.idle(.{});
    try std.testing.expectEqual(@as(u16, 0), world.storage.get(source).?.stock);
    var query = world.scheduler.stockClaimants(source);
    try std.testing.expectEqual(StockStep.done, world.scheduler.stepStockClaimant(&world.storage, world.now_ms, &query));
    world.now_ms = 1000;
    world.setStock(destinations[3], 4);
    query = world.scheduler.stockClaimants(source);
    var count: usize = 0;
    while (true) switch (world.scheduler.stepStockClaimant(&world.storage, world.now_ms, &query)) {
        .candidate => |candidate| {
            try std.testing.expect(!candidate.start.destination.eql(destinations[3]));
            try std.testing.expect(candidate.proof.source.eql(source));
            count += 1;
        },
        .skipped => {},
        .discovering => return error.StockRowUnexpectedlyCold,
        .done => break,
    };
    try std.testing.expectEqual(@as(usize, 3), count);
    // A changed registration invalidates the borrowed geometry row. A cold
    // source does not run new geometry discovery merely for claimant queries.
    const before = world.storage.get(destinations[2]).?;
    _ = try world.storage.getPtr(destinations[2]).?.setEnabled(false);
    world.notify(before);
    query = world.scheduler.stockClaimants(source);
    try std.testing.expectEqual(StockStep.done, world.scheduler.stepStockClaimant(&world.storage, world.now_ms, &query));
}

test "warehouse stock claimant waits for a queued source row and skips an out-of-range requester" {
    var world = try TestWorld.init(2);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    _ = try world.add(100, 6000, .{ 1, 1 }, .requesting, 0);
    var query = world.scheduler.stockClaimants(source);
    try std.testing.expectEqual(StockStep.discovering, world.scheduler.stepStockClaimant(&world.storage, 0, &query));
    try std.testing.expectEqual(@as(usize, 0), query.cursor);
    for (0..100) |_| {
        world.turn(.{ .examinations = 1, .starts = 0 });
        switch (world.scheduler.stepStockClaimant(&world.storage, 0, &query)) {
            .discovering, .skipped => {},
            .candidate => return error.OutOfRangeStockClaimant,
            .done => break,
        }
    } else return error.StockDiscoveryDidNotFinish;
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(source).?.stock);
}

test "warehouse stock claimant external winner keeps ready supplier preference and yields a differing offer" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const far = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    const near = try world.add(140, 100, .{ 1, 1 }, .providing, 1);
    const destination = try world.add(160, 100, .{ 1, 1 }, .requesting, 0);
    const far_slot = world.scheduler.by_id.get(far.id).?;
    const near_slot = world.scheduler.by_id.get(near.id).?;
    for (0..1000) |_| {
        world.turn(.{ .examinations = 17, .starts = 0 });
        if (world.scheduler.nodes[far_slot].offer_linked and world.scheduler.nodes[near_slot].offer_linked) break;
    }
    const candidate: StockCandidate = .{ .start = .{ .id = 1, .source = far, .destination = destination }, .proof = .{ .source = far, .destination = destination, .generation = world.storage.balance_topology.generation } };
    const rejected = world.scheduler.stockSourcePreferred(&world.storage, 0, candidate);
    try std.testing.expect(!rejected.preferred);
    try std.testing.expect(rejected.examinations <= 2);
    const alternative = try world.add(136, 100, .{ 1, 1 }, .requesting, 0);
    world.scheduler.nodes[near_slot].generation = world.storage.balance_topology.generation;
    world.scheduler.installOffer(near_slot, world.scheduler.by_id.get(alternative.id).?);
    const accepted = world.scheduler.stockSourcePreferred(&world.storage, 0, candidate);
    try std.testing.expect(accepted.preferred);
    try std.testing.expect(accepted.examinations <= 2);
    const candidates_before = world.scheduler.stats.candidate_examinations;
    world.setStock(near, 0);
    const sole = world.scheduler.stockSourcePreferred(&world.storage, 0, candidate);
    try std.testing.expect(sole.preferred);
    try std.testing.expectEqual(@as(usize, 0), sole.examinations);
    try std.testing.expectEqual(candidates_before, world.scheduler.stats.candidate_examinations);
}

test "warehouse stock claimant final supplier check is bounded at 4096 registrations without discovery" {
    var world = try TestWorld.init(4096);
    defer world.deinit();
    var source: Identity = undefined;
    for (0..4095) |index| {
        const identity = try world.add(100 + @as(u32, @intCast(index % 64)) * 4, 100 + @as(u32, @intCast(index / 64)) * 4, .{ 1, 1 }, .providing, 1);
        if (index == 0) source = identity;
    }
    const destination = try world.add(60, 60, .{ 1, 1 }, .requesting, 0);
    const before = world.scheduler.stats;
    const candidate: StockCandidate = .{ .start = .{ .id = 1, .source = source, .destination = destination }, .proof = .{ .source = source, .destination = destination, .generation = world.storage.balance_topology.generation } };
    const preference = world.scheduler.stockSourcePreferred(&world.storage, 0, candidate);
    try std.testing.expect(preference.preferred);
    try std.testing.expectEqual(@as(usize, 4094 + 64), preference.examinations);
    try std.testing.expectEqual(before.candidate_examinations, world.scheduler.stats.candidate_examinations);
    try std.testing.expectEqual(before.witness_examinations, world.scheduler.stats.witness_examinations);
    try std.testing.expectEqual(before.competitor_examinations, world.scheduler.stats.competitor_examinations);
    std.debug.print("\nwarehouse stock final_winner_supplier_examinations={d} max_registered=4096 cold_discovery_examinations=0\n", .{preference.examinations});
}

test "warehouse stock claimant pending continuation retains its ordinary supplier certificate" {
    var world = try TestWorld.init(130);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    _ = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
    for (0..128) |index| _ = try world.add(500 + @as(u32, @intCast(index)) * 4, 100, .{ 1, 1 }, .providing, 1);
    const Context = struct {
        world: *TestWorld,
        calls: usize = 0,
        first_examinations: u64 = 0,
        last_examinations: u64 = 0,
        fn accept(self: *@This(), request: jobs.Start, proof: balance.NeighborProof) Attempt {
            if (self.calls == 0) self.first_examinations = self.world.scheduler.stats.competitor_examinations;
            self.calls += 1;
            self.last_examinations = self.world.scheduler.stats.competitor_examinations;
            if (self.calls <= 3) return .stock_pending;
            return self.world.accept(request, proof);
        }
    };
    var context: Context = .{ .world = &world };
    for (0..20_000) |_| {
        _ = world.scheduler.run(TestWorld.a, &world.storage, 0, .{ .examinations = 17, .starts = 1 }, &context, Context.accept);
        if (world.seen.items.len != 0) break;
    }
    try std.testing.expectEqual(@as(usize, 4), context.calls);
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(context.last_examinations - context.first_examinations <= 3);
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.attempts);
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.starts);
}

test "warehouse stock claimant shared verifier releases a quiet invalid owner and watches passed ready suppliers" {
    var world = try TestWorld.init(5);
    defer world.deinit();
    const a = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    const near = try world.add(140, 100, .{ 1, 1 }, .providing, 0);
    const b = try world.add(1000, 100, .{ 1, 1 }, .providing, 1);
    const da = try world.add(160, 100, .{ 1, 1 }, .requesting, 0);
    const db = try world.add(1020, 100, .{ 1, 1 }, .requesting, 0);
    const ca: StockCandidate = .{ .start = .{ .id = 1, .source = a, .destination = da }, .proof = .{ .source = a, .destination = da, .generation = world.storage.balance_topology.generation } };
    const cb: StockCandidate = .{ .start = .{ .id = 1, .source = b, .destination = db }, .proof = .{ .source = b, .destination = db, .generation = world.storage.balance_topology.generation } };
    _ = world.scheduler.stepStockSourcePreferred(&world.storage, 0, ca);
    while (world.scheduler.stock_verifier.?.pending != 0) _ = world.scheduler.stepStockSourcePreferred(&world.storage, 0, ca);
    world.setStock(near, 1);
    const rejected = world.scheduler.stepStockSourcePreferred(&world.storage, 0, cb).rejected;
    try std.testing.expect(rejected.start.source.eql(a));
    // B can consume A's verdict even though A never calls again, then finish
    // its own still-ready choice without a queue owned by the quiet source.
    var calls: usize = 0;
    while (true) {
        calls += 1;
        switch (world.scheduler.stepStockSourcePreferred(&world.storage, 0, cb)) {
            .pending => {},
            .preferred => |winner| {
                try std.testing.expect(winner.start.source.eql(b));
                break;
            },
            .rejected => return error.HealthySourceRejected,
        }
    }
    try std.testing.expect(calls <= 7);
    _ = world.scheduler.stepStockSourcePreferred(&world.storage, 0, ca);
    world.setStock(a, 0);
    try std.testing.expect(world.scheduler.stepStockSourcePreferred(&world.storage, 0, cb).rejected.start.source.eql(a));
    try std.testing.expect(world.scheduler.stock_verifier == null);
}

test "warehouse stock claimant 4096 supplier final verification respects actual 1 17 and 256 examination turns" {
    for ([_]usize{ 1, 17, 256 }) |examinations| {
        var world = try TestWorld.init(4096);
        defer world.deinit();
        var source: Identity = undefined;
        for (0..4095) |index| {
            const identity = try world.add(100 + @as(u32, @intCast(index % 64)) * 4, 100 + @as(u32, @intCast(index / 64)) * 4, .{ 1, 1 }, .providing, 1);
            if (index == 0) source = identity;
        }
        const destination = try world.add(60, 60, .{ 1, 1 }, .requesting, 0);
        world.scheduler.topology_cursor = null;
        world.scheduler.topology_again = false;
        for (0..world.scheduler.nodes.len) |slot| world.scheduler.move(@intCast(slot), .idle);
        const owner = world.scheduler.by_id.get(source.id).?;
        const receiver = world.scheduler.by_id.get(destination.id).?;
        world.scheduler.addEdge(owner, receiver);
        world.scheduler.nodes[owner].generation = world.storage.balance_topology.generation;
        world.scheduler.installOffer(owner, receiver);
        const Context = struct {
            world: *TestWorld,
            fn accept(self: *@This(), request: jobs.Start, proof: balance.NeighborProof) Attempt {
                switch (self.world.scheduler.stepStockSourcePreferred(&self.world.storage, 0, .{ .start = request, .proof = proof })) {
                    .pending => return .stock_pending,
                    .rejected => return .{ .failed = error.UnexpectedSupplierRejection },
                    .preferred => |winner| {
                        const result = self.world.accept(winner.start, winner.proof);
                        self.world.scheduler.applyStockAttempt(winner, result);
                        return if (result == .accepted) .stock_dispatched else .stock_pending;
                    },
                }
            }
        };
        var context: Context = .{ .world = &world };
        var turns: usize = 0;
        var max_verifier_visits: u64 = 0;
        while (world.seen.items.len == 0 and turns < 100_000) : (turns += 1) {
            const before = world.scheduler.stats;
            _ = world.scheduler.run(TestWorld.a, &world.storage, 0, .{ .examinations = examinations, .starts = 1 }, &context, Context.accept);
            const visits = world.scheduler.stats.stock_preference_examinations - before.stock_preference_examinations;
            max_verifier_visits = @max(max_verifier_visits, visits);
            try std.testing.expect(visits <= examinations);
            try std.testing.expect(world.scheduler.stats.examinations - before.examinations <= examinations);
        }
        try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
        try std.testing.expect(world.scheduler.stats.max_turn_examinations <= examinations);
        try std.testing.expectEqual(@as(u64, 4158), world.scheduler.stats.stock_preference_examinations);
        std.debug.print("\nwarehouse resumable stock verification suppliers=4095 budget={d} turns={d} max_verifier_visits={d} max_turn_examinations={d} verifier_bytes={d}\n", .{ examinations, turns, max_verifier_visits, world.scheduler.stats.max_turn_examinations, @sizeOf(?StockVerifier) });
    }
}

test "warehouse haul scheduler dense in flight handovers preserve sleeping suppliers without rescanning demand" {
    const source_count = 64;
    const receiver_count = 128;
    const budget: Budget = .{ .examinations = 31, .starts = 3 };
    var world = try TestWorld.init(source_count + receiver_count);
    defer world.deinit();
    var sources: [source_count]Identity = undefined;
    for (&sources, 0..) |*source, index| source.* = try world.add(100 + @as(u32, @intCast(index % 8)) * 8, 100 + @as(u32, @intCast(index / 8)) * 8, .{ 5, 5 }, .providing, 100);
    for (0..receiver_count) |index| _ = try world.add(1000 + @as(u32, @intCast(index % 16)) * 8, 100 + @as(u32, @intCast(index / 16)) * 8, .{ 5, 5 }, .requesting, 0);
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, source_count), world.seen.items.len);
    var latest_arrival: u64 = 0;
    var flights = world.storage.delivery_state.records.valueIterator();
    while (flights.next()) |delivery| latest_arrival = @max(latest_arrival, delivery.work.warehouse_haul.arrival_ms);
    // Dispatch the next wave before handing over the first. Every supplier
    // retains stock, has demand, and is asleep on its new one-second clock.
    world.now_ms = latest_arrival;
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 2 * source_count), world.seen.items.len);
    const deadline = world.now_ms + jobs.dispatch_interval_ms;
    for (sources) |source| {
        const slot = world.scheduler.by_id.get(source.id).?;
        try std.testing.expect(world.scheduler.nodes[slot].deadline_index != nil);
        try std.testing.expectEqual(deadline, world.storage.get(source).?.next_warehouse_dispatch_ms);
    }
    const before = world.scheduler.stats;
    world.now_ms += 1;
    var handovers: usize = 0;
    while (world.storage.haul_work.peek()) |event| {
        if (event.at > world.now_ms) break;
        const delivery = world.storage.delivery_state.records.get(event.id).?;
        try std.testing.expectEqual(warehouses.Transition.applied, try world.storage.advanceWarehouseHaulEvent(event, world.now_ms));
        world.storage.haul_work.pop();
        world.scheduler.warehouseChanged(world.storage.get(delivery.intent.source).?);
        world.scheduler.warehouseChanged(world.storage.get(delivery.intent.destination).?);
        handovers += 1;
    }
    try std.testing.expectEqual(@as(usize, source_count), handovers);
    try world.idle(budget);
    const after = world.scheduler.stats;
    try std.testing.expectEqual(before.examinations, after.examinations);
    try std.testing.expectEqual(before.wake_visits, after.wake_visits);
    try std.testing.expectEqual(before.notification_words, after.notification_words);
    try std.testing.expectEqual(before.candidate_examinations, after.candidate_examinations);
    try std.testing.expectEqual(before.witness_examinations, after.witness_examinations);
    try std.testing.expectEqual(before.attempts, after.attempts);
    try std.testing.expectEqual(before.starts, after.starts);
    try std.testing.expectEqual(@as(?u64, deadline), world.scheduler.nextDeadline());
    for (sources) |source| try std.testing.expect(world.scheduler.nodes[world.scheduler.by_id.get(source.id).?].deadline_index != nil);
    // A real receiver debit changes demand, but none of these suppliers can
    // depart yet. Its bounded reverse notification keeps every source asleep.
    const receiver = world.seen.items[0].destination;
    const receiver_before = world.storage.get(receiver).?;
    _ = try world.storage.getPtr(receiver).?.take(1);
    world.notify(receiver_before);
    try world.idle(budget);
    const debit_examinations = world.scheduler.stats.examinations - after.examinations;
    try std.testing.expect(debit_examinations <= 4 * source_count);
    try std.testing.expectEqual(after.starts, world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(?u64, deadline), world.scheduler.nextDeadline());
    for (sources) |source| try std.testing.expect(world.scheduler.nodes[world.scheduler.by_id.get(source.id).?].deadline_index != nil);
    // The same retained sources still run when their actual departure clock
    // expires. Skipping ledger-only notifications does not lose ready supply.
    world.now_ms = deadline;
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 3 * source_count), world.seen.items.len);
    try std.testing.expectEqual(before.candidate_examinations, world.scheduler.stats.candidate_examinations);
    try std.testing.expectEqual(before.witness_examinations, world.scheduler.stats.witness_examinations);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
    try std.testing.expect(world.scheduler.stats.max_turn_starts <= budget.starts);
    std.debug.print("\nwarehouse haul steady sources={d} receivers={d} live_before={d} handovers={d} handover_examinations={d} handover_wake_visits={d} handover_notification_words={d} debit_examinations={d} next_wave_starts={d}\n", .{ source_count, receiver_count, 2 * source_count, handovers, after.examinations - before.examinations, after.wake_visits - before.wake_visits, after.notification_words - before.notification_words, debit_examinations, world.scheduler.stats.starts - after.starts });
}

test "warehouse haul scheduler re-ranks zero-active offers after a competing acceptance" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const first = try world.add(100, 100, .{ 1, 1 }, .normal, 1);
    const second = try world.add(100, 110, .{ 1, 1 }, .normal, 1);
    const x = try world.add(80, 100, .{ 1, 1 }, .normal, 0);
    const y = try world.add(120, 100, .{ 1, 1 }, .normal, 0);
    for ([_]Identity{ first, second }) |source| {
        const before = world.storage.get(source).?;
        _ = try world.storage.getPtr(source).?.setActive(0);
        world.notify(before);
    }
    try world.idle(.{ .examinations = 1 });
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].destination.eql(x));
    try std.testing.expect(world.seen.items[1].destination.eql(y));
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(x).?.incoming);
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(y).?.incoming);
}

test "warehouse haul scheduler re-ranks a queued offer when another known receiver improves" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 1);
    const x = try world.add(80, 100, .{ 1, 1 }, .normal, 1);
    const y = try world.add(120, 100, .{ 1, 1 }, .normal, 2);
    const before = world.storage.get(source).?;
    _ = try world.storage.getPtr(source).?.setActive(0);
    world.notify(before);
    const slot = world.scheduler.by_id.get(source.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.scheduler.selecting and world.scheduler.selection_best == slot) break;
    } else return error.OfferWasNotSelected;
    try std.testing.expect(world.scheduler.nodes[slot].offer == world.scheduler.by_id.get(x.id).?);
    const x_revision = world.storage.get(x).?.revision;
    world.setStock(y, 0);
    try std.testing.expectEqual(x_revision, world.storage.get(x).?.revision);
    try world.idle(.{ .examinations = 1 });
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(y));
}

test "warehouse haul scheduler quiet region dispatches during unrelated cold geometry discovery" {
    var world = try TestWorld.init(130);
    defer world.deinit();
    for (0..64) |index| _ = try world.add(100 + @as(u32, @intCast(index % 16)) * 4, 100 + @as(u32, @intCast(index / 16)) * 4, .{ 1, 1 }, .normal, 6);
    var hot_receiver: Identity = undefined;
    for (0..64) |index| {
        const id = try world.add(200 + @as(u32, @intCast(index % 16)) * 4, 200 + @as(u32, @intCast(index / 16)) * 4, .{ 1, 1 }, .normal, 0);
        if (index == 0) hot_receiver = id;
    }
    const quiet = try world.add(20000, 100, .{ 1, 1 }, .providing, 1);
    const receiver = try world.add(20020, 100, .{ 1, 1 }, .requesting, 0);
    for (0..50_000) |index| {
        world.setStock(hot_receiver, @intCast(index % 2));
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.seen.items.len != 0) break;
    } else return error.QuietRegionStarved;
    try std.testing.expect(world.seen.items[0].source.eql(quiet));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    var incomplete: usize = 0;
    for (world.scheduler.nodes) |node| if (node.record != null and node.record.?.stock == 6 and node.generation == null) {
        incomplete += 1;
    };
    try std.testing.expect(incomplete > 0);
    std.debug.print("\nwarehouse haul cold independent_first_examinations={d} unfinished_cold_sources={d}\n", .{ world.scheduler.stats.examinations, incomplete });
}

test "warehouse haul scheduler interrupted forward cleanup preserves reverse link symmetry" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    _ = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
    _ = try world.add(140, 100, .{ 1, 1 }, .requesting, 0);
    world.fault = .paused;
    const slot = world.scheduler.by_id.get(source.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.scheduler.nodes[slot].offer_linked) break;
    } else return error.OfferWasNotSelected;
    _ = try world.add(160, 100, .{ 1, 1 }, .requesting, 0);
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.scheduler.nodes[slot].phase == .clear and world.scheduler.nodes[slot].pending != 0) break;
    } else return error.ClearDidNotStart;
    world.setStock(source, 0);
    try world.idle(.{ .examinations = 1 });
    try world.remove(source);
    const replacement = try world.add(100, 100, .{ 1, 1 }, .providing, 0);
    try world.idle(.{ .examinations = 1 });
    for (0..world.scheduler.nodes.len) |a| for (0..world.scheduler.nodes.len) |b| {
        const forward = world.scheduler.forward[world.scheduler.bit(@intCast(a), @intCast(b))] & Scheduler.mask(@intCast(b)) != 0;
        const reverse = world.scheduler.reverse[world.scheduler.bit(@intCast(b), @intCast(a))] & Scheduler.mask(@intCast(a)) != 0;
        try std.testing.expectEqual(forward, reverse);
    };
    world.fault = null;
    world.setStock(replacement, 1);
    try world.idle(.{ .examinations = 1 });
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
}

test "warehouse haul scheduler noncompeting requester churn never restarts a ready source" {
    inline for (.{ @as(u16, 0), @as(u16, 4) }) |churn_stock| {
        var world = try TestWorld.init(3);
        defer world.deinit();
        const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
        const near = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
        const far = try world.add(200, 100, .{ 1, 1 }, .requesting, churn_stock);
        for (0..10_000) |index| {
            world.setStock(far, churn_stock + @as(u16, @intCast(index % 2)));
            world.turn(.{ .examinations = 1 });
            if (world.seen.items.len != 0) break;
        } else return error.RequesterChurnStarvedSupply;
        try std.testing.expect(world.seen.items[0].source.eql(source));
        try std.testing.expect(world.seen.items[0].destination.eql(near));
    }
}

test "warehouse haul scheduler changed contender cannot leave a held offer permanently blocked" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const far = try world.add(100, 100, .{ 1, 1 }, .normal, 4);
    const receiver = try world.add(120, 100, .{ 1, 1 }, .normal, 4);
    const near = try world.add(131, 100, .{ 1, 1 }, .normal, 4);
    try world.idle(.{ .examinations = 1 });
    world.setStock(near, 0);
    world.setStock(receiver, 0);
    const far_slot = world.scheduler.by_id.get(far.id).?;
    const near_slot = world.scheduler.by_id.get(near.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 0 });
        if (world.scheduler.nodes[far_slot].offer_linked) break;
    } else return error.FarOfferDidNotStart;
    world.setStock(near, 4);
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.scheduler.nodes[far_slot].offer_blocked_by == near_slot and world.scheduler.nodes[near_slot].queue == .current) break;
    } else return error.ContenderDidNotBlock;
    world.setStock(near, 1);
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1 });
        if (world.seen.items.len != 0) break;
    } else return error.StaleContenderLeftPermanentBlock;
    try std.testing.expect(world.seen.items[0].source.eql(far));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    try world.idle(.{ .examinations = 1 });
}

test "warehouse haul scheduler nearer restock invalidates an exhausted competitor query" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const requester = try world.add(100, 100, .{ 1, 1 }, .requesting, 4);
    const near = try world.add(120, 100, .{ 1, 1 }, .providing, 0);
    const far = try world.add(150, 100, .{ 1, 1 }, .providing, 1);
    const budget: Budget = .{ .examinations = 1, .starts = 1 };
    try world.idle(budget);
    world.setStock(requester, 3);
    const far_slot = world.scheduler.by_id.get(far.id).?;
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.scheduler.selection_query) |query| {
            if (query.owner == far_slot and query.remaining == 0) break;
        }
    } else return error.CompetitorQueryDidNotExhaust;
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);
    world.setStock(near, 1);
    try std.testing.expect(world.scheduler.selection_query.?.invalidated);
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(near));
    try std.testing.expect(world.seen.items[0].destination.eql(requester));
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(far).?.stock);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler competitor query survives ordinary clock progress and honors a nearer cooldown boundary" {
    inline for (.{ false, true }) |near_cooling| {
        var world = try TestWorld.init(3);
        defer world.deinit();
        const requester = try world.add(100, 100, .{ 1, 1 }, .requesting, 4);
        const near = try world.add(120, 100, .{ 1, 1 }, .providing, if (near_cooling) 1 else 0);
        const far = try world.add(150, 100, .{ 1, 1 }, .providing, 1);
        const budget: Budget = .{ .examinations = 1, .starts = 1 };
        if (near_cooling) {
            const before = world.storage.get(near).?;
            world.storage.getPtr(near).?.next_warehouse_dispatch_ms = 1000;
            world.notify(before);
        }
        try world.idle(budget);
        world.setStock(requester, 3);
        const far_slot = world.scheduler.by_id.get(far.id).?;
        for (0..10_000) |_| {
            world.now_ms += 1;
            world.turn(budget);
            if (near_cooling) {
                if (world.scheduler.selection_query) |query| {
                    if (query.owner == far_slot and query.remaining == 0) {
                        try std.testing.expectEqual(@as(?u64, 1000), query.next_ready_ms);
                        world.now_ms = 1000;
                        break;
                    }
                }
            } else if (world.seen.items.len != 0) break;
        } else return error.ClockProgressStarvedCompetitorQuery;
        try world.idle(budget);
        try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
        try std.testing.expect(world.seen.items[0].source.eql(if (near_cooling) near else far));
        try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
    }
}

test "warehouse haul scheduler sparse competitor search skips dormant providers and uses local geometry for distant stock" {
    const distant_count = 4094;
    const budget: Budget = .{ .examinations = 31, .starts = 1 };
    var world = try TestWorld.init(distant_count + 2);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    const requester = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
    var distant: [distant_count]Identity = undefined;
    for (&distant, 0..) |*identity, index| {
        identity.* = try world.add(20000 + @as(u32, @intCast(index % 64)) * 4, 20000 + @as(u32, @intCast(index / 64)) * 4, .{ 1, 1 }, .providing, @intCast(index % 2));
        if (index % 2 != 0) {
            const before = world.storage.get(identity.*).?;
            _ = try world.storage.getPtr(identity.*).?.setEnabled(false);
            world.notify(before);
        }
    }
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].destination.eql(requester));
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.competitor_examinations);
    const first_competitors = world.scheduler.stats.competitor_examinations;
    world.now_ms = 1000;
    world.setStock(source, 1);
    try world.idle(budget);
    const dormant_competitors = world.scheduler.stats.competitor_examinations - first_competitors;
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expectEqual(@as(u64, 1), dormant_competitors);
    // Stocking distant enabled peers makes them legitimate source-index
    // members. The existing narrow spatial slab still contains only the two
    // local warehouses, so the departure need not inspect those 2,047 peers.
    const before_stocked = world.scheduler.stats.competitor_examinations;
    for (distant, 0..) |identity, index| if (index % 2 == 0) world.setStock(identity, 1);
    world.now_ms = 2000;
    world.setStock(source, 1);
    for (0..100_000) |_| {
        world.turn(budget);
        if (world.seen.items.len == 3) break;
    } else return error.SparseLocalSupplierStarved;
    const stocked_competitors = world.scheduler.stats.competitor_examinations - before_stocked;
    try std.testing.expect(world.seen.items[2].source.eql(source));
    try std.testing.expect(world.seen.items[2].destination.eql(requester));
    try std.testing.expect(stocked_competitors <= 4);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
    std.debug.print("\nwarehouse haul sparse warehouses=4096 dormant_providers={d} dormant_departure_competitors={d} stocked_distant_providers={d} stocked_departure_competitors={d}\n", .{ distant_count, dormant_competitors, distant_count / 2, stocked_competitors });
}

test "warehouse haul scheduler stable best progresses through hot normal and farther requester readiness churn" {
    inline for (.{ false, true }) |requester_churn| {
        var world = try TestWorld.init(514);
        defer world.deinit();
        const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
        const near = try world.add(120, 100, .{ 1, 1 }, .requesting, 0);
        var hot: Identity = undefined;
        for (0..511) |index| {
            const id = try world.add(200 + @as(u32, @intCast(index % 32)) * 4, 100 + @as(u32, @intCast(index / 32)) * 4, .{ 1, 1 }, if (requester_churn) .requesting else .normal, 4);
            if (index == 0) hot = id;
            if (!requester_churn) {
                const before = world.storage.get(id).?;
                world.storage.getPtr(id).?.next_warehouse_dispatch_ms = 1_000_000;
                world.notify(before);
            }
        }
        for (0..2000) |turn| {
            world.setStock(hot, @as(u16, if (requester_churn) 3 else 4) + @as(u16, @intCast(turn % 2)));
            world.turn(.{ .examinations = 256, .starts = 1 });
            if (world.seen.items.len != 0) break;
        } else return error.UncompetitiveChurnStarvedStableBest;
        try std.testing.expect(world.seen.items[0].source.eql(source));
        try std.testing.expect(world.seen.items[0].destination.eql(near));
        try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 256);
        std.debug.print("\nwarehouse haul stable best requester_churn={} examinations={d}\n", .{ requester_churn, world.scheduler.stats.examinations });
    }
}

test "warehouse haul scheduler fixed seed edits conserve cargo and drain after inputs stop" {
    const Driver = struct {
        world: *TestWorld,
        expected: i64,

        fn random(state: *u64) u64 {
            state.* ^= state.* << 13;
            state.* ^= state.* >> 7;
            state.* ^= state.* << 17;
            return state.*;
        }
        fn mass(self: *@This()) i64 {
            var result: i64 = 0;
            var records = self.world.storage.records.valueIterator();
            while (records.next()) |record| result += record.stock;
            var deliveries = self.world.storage.delivery_state.records.valueIterator();
            while (deliveries.next()) |delivery| result += delivery.cargo;
            return result;
        }
        fn accept(self: *@This(), request: jobs.Start, proof: balance.NeighborProof) Attempt {
            _ = proof;
            const world = self.world;
            world.seen.ensureUnusedCapacity(TestWorld.a, 1) catch |err| return .{ .retry = err };
            // Use ordinary authority, including its full neighbor examination,
            // independently of the scheduler's retained proof fast path.
            _ = world.storage.startBalancedWarehouseHaulDelivery(TestWorld.a, request.id, request.source, request.destination, world.storage.get(request.source).?.material, world.now_ms) catch |err| return switch (err) {
                error.BalanceNotReady, error.DispatchCooldown, error.CapacityExceeded, error.EmptyStock, error.Stopped, error.InvalidRole => .changed,
                else => .{ .failed = err },
            };
            world.scheduler.warehouseChanged(world.storage.get(request.source).?);
            world.scheduler.warehouseChanged(world.storage.get(request.destination).?);
            world.seen.appendAssumeCapacity(request);
            return .accepted;
        }
        fn turn(self: *@This(), examinations: usize) void {
            _ = self.world.scheduler.run(TestWorld.a, &self.world.storage, self.world.now_ms, .{ .examinations = examinations, .starts = 1 }, self, accept);
        }
        fn arrivals(self: *@This()) !void {
            while (self.world.storage.haul_work.peek()) |event| {
                if (event.at > self.world.now_ms) break;
                const delivery = self.world.storage.delivery_state.records.get(event.id).?;
                _ = try self.world.storage.advanceWarehouseHaulEvent(event, self.world.now_ms);
                self.world.storage.haul_work.pop();
                self.world.scheduler.warehouseChanged(self.world.storage.get(delivery.intent.source).?);
                self.world.scheduler.warehouseChanged(self.world.storage.get(delivery.intent.destination).?);
            }
        }
        fn trace(self: *@This(), seed: u64, step: usize) void {
            const scheduler = &self.world.scheduler;
            std.debug.print("\nhaul finite-progress seed={x} step={d} time={d} expected={d} mass={d} starts={d} queues={any} offers={any} selecting={} owner={d}\n", .{ seed, step, self.world.now_ms, self.expected, self.mass(), scheduler.stats.starts, scheduler.queues, scheduler.offers, scheduler.selecting, scheduler.selection_owner });
            for (scheduler.nodes, 0..) |node, slot| if (node.record) |record| std.debug.print("slot={d} role={any} enabled={} active={d} stock={d} incoming={d} cooldown={d} queue={any} phase={any} best={d} offer={d} blocker={d}\n", .{ slot, record.role, record.enabled, record.active, record.stock, record.incoming, record.next_warehouse_dispatch_ms, node.queue, node.phase, node.best, node.offer, node.offer_blocked_by });
        }
    };
    const seeds = [_]u64{ 1, 7, 42, 0x5eed, 0x12345678, 0x987654321, 0x9e3779b97f4a7c15, 0xd1b54a32d192ed03 };
    var owner_edits: usize = 0;
    var peer_edits: usize = 0;
    var starts: u64 = 0;
    for (seeds) |seed| {
        var world = try TestWorld.init(5);
        defer world.deinit();
        var ids: [5]Identity = undefined;
        for (&ids, [_]warehouses.Role{ .providing, .normal, .requesting, .normal, .providing }, [_]u16{ 6, 4, 0, 1, 3 }, 0..) |*id, role, stock, index| id.* = try world.add(100 + @as(u32, @intCast(index)) * 20, 100, .{ 1, 1 }, role, stock);
        var driver: Driver = .{ .world = &world, .expected = 14 };
        var step: usize = 0;
        errdefer driver.trace(seed, step);
        var random = seed;
        // Start with real paid flights and sleeping cooldowns, then interrupt
        // later scans/selections with ordinary actor and simulation changes.
        for (0..10_000) |_| {
            if (!world.scheduler.ready(world.now_ms)) break;
            driver.turn(2);
        }
        try std.testing.expect(!world.scheduler.ready(world.now_ms));
        for (0..96) |index| {
            step = index;
            const owner = world.scheduler.selection_best;
            const peer_owner = if (world.scheduler.selection_query) |query| query.owner else nil;
            var slot: usize = @intCast(Driver.random(&random) % ids.len);
            if (index % 4 == 0 and world.scheduler.selection_best != nil) slot = world.scheduler.selection_best;
            if (index % 4 == 1) if (world.scheduler.selection_query) |query| {
                slot = (query.owner + 1 + @as(usize, @intCast(Driver.random(&random) % (ids.len - 1)))) % ids.len;
            };
            const before = world.storage.get(ids[slot]).?;
            const record = world.storage.getPtr(ids[slot]).?;
            var changed = false;
            switch (Driver.random(&random) % 6) {
                0 => if (record.canAdd(1)) {
                    try record.put(.planks, 1);
                    driver.expected += 1;
                    changed = true;
                },
                1 => if (record.stock != 0) {
                    _ = try record.take(1);
                    driver.expected -= 1;
                    changed = true;
                },
                2 => changed = try record.setActive(if (record.active == 0) 1 else 0),
                3 => changed = try record.setEnabled(!record.enabled),
                4 => changed = try record.setRole(@fromBackingInt(@intCast(Driver.random(&random) % 3))),
                5 => world.now_ms += Driver.random(&random) % 401,
                else => unreachable,
            }
            if (changed) {
                if (owner != nil and slot == owner) owner_edits += 1;
                if (peer_owner != nil and slot != peer_owner) peer_edits += 1;
                world.notify(before);
            }
            try driver.arrivals();
            const turns = 1 + Driver.random(&random) % 31;
            var edited_peer = false;
            for (0..@as(usize, @intCast(turns))) |_| {
                if (!edited_peer) if (world.scheduler.selection_query) |query| {
                    const peer = (query.owner + 1 + @as(usize, @intCast(Driver.random(&random) % (ids.len - 1)))) % ids.len;
                    const peer_before = world.storage.get(ids[peer]).?;
                    const peer_record = world.storage.getPtr(ids[peer]).?;
                    if (peer_record.stock != 0) {
                        _ = try peer_record.take(1);
                        driver.expected -= 1;
                    } else if (peer_record.canAdd(1)) {
                        try peer_record.put(.planks, 1);
                        driver.expected += 1;
                    } else _ = try peer_record.setEnabled(!peer_record.enabled);
                    world.notify(peer_before);
                    peer_edits += 1;
                    edited_peer = true;
                };
                driver.turn(1 + @as(usize, @intCast(Driver.random(&random) % 3)));
            }
            try std.testing.expectEqual(driver.expected, driver.mass());
        }
        var quiescent = false;
        for (0..50_000) |index| {
            step = 96 + index;
            try driver.arrivals();
            try std.testing.expectEqual(driver.expected, driver.mass());
            if (world.scheduler.ready(world.now_ms)) {
                driver.turn(1 + @as(usize, @intCast(seed % 3)));
                continue;
            }
            var next = world.scheduler.nextDeadline();
            if (world.storage.haul_work.peek()) |event| next = if (next) |at| @min(at, event.at) else event.at;
            // Also let clocks whose source no longer retained an offer elapse;
            // the final authority check must not hide missed work behind time.
            var records = world.storage.records.valueIterator();
            while (records.next()) |record| if (record.next_warehouse_dispatch_ms > world.now_ms) {
                next = if (next) |at| @min(at, record.next_warehouse_dispatch_ms) else record.next_warehouse_dispatch_ms;
            };
            if (next) |at| {
                world.now_ms = @max(world.now_ms, at);
                continue;
            }
            quiescent = true;
            break;
        }
        try std.testing.expect(quiescent);
        try std.testing.expectEqual(@as(u32, 0), world.storage.delivery_state.records.count());
        try std.testing.expectEqual(@as(?anyerror, null), world.scheduler.currentError());
        try world.storage.validate(TestWorld.a);
        for (ids) |source| for (ids) |destination| {
            _ = world.storage.prepareBalancedWarehouseHaulDelivery(TestWorld.a, world.storage.delivery_state.next_id, source, destination, .planks, world.now_ms) catch |err| switch (err) {
                error.SameWarehouse, error.InvalidRole, error.Stopped, error.EmptyStock, error.CapacityExceeded, error.BalanceNotReady => continue,
                else => return err,
            };
            return error.QuiescentSchedulerMissedAdmissiblePair;
        };
        try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 3);
        try std.testing.expect(world.scheduler.stats.max_turn_starts <= 1);
        starts += world.scheduler.stats.starts;
    }
    try std.testing.expect(owner_edits != 0);
    try std.testing.expect(peer_edits != 0);
    std.debug.print("\nwarehouse haul fixed seeds={d} edits={d} selected_owner_edits={d} active_query_peer_edits={d} departures={d}\n", .{ seeds.len, seeds.len * 96, owner_edits, peer_edits, starts });
}

test "warehouse haul scheduler changed requester rank reuses the nearest peer held offer without reciprocal waits" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const original = try world.add(100, 100, .{ 1, 1 }, .requesting, 0);
    const improved = try world.add(150, 100, .{ 1, 1 }, .requesting, 4);
    const far = try world.add(130, 100, .{ 1, 1 }, .providing, 1);
    const near = try world.add(145, 100, .{ 1, 1 }, .providing, 1);
    const original_slot = world.scheduler.by_id.get(original.id).?;
    const far_slot = world.scheduler.by_id.get(far.id).?;
    const near_slot = world.scheduler.by_id.get(near.id).?;
    const budget: Budget = .{ .examinations = 1, .starts = 1 };
    world.fault = .paused;
    for (0..10_000) |_| {
        world.turn(budget);
        const far_node = &world.scheduler.nodes[far_slot];
        const near_node = &world.scheduler.nodes[near_slot];
        if (far_node.offer_linked and near_node.offer_linked and far_node.offer == original_slot and near_node.offer == original_slot and
            world.scheduler.selecting and world.scheduler.selection_best == far_slot and world.scheduler.selection_cursor == nil) break;
    } else return error.PeerOffersDidNotReachHeldSelection;
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);

    world.setStock(improved, 3);
    world.fault = null;
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(near));
    try std.testing.expect(world.seen.items[0].destination.eql(improved));
    try std.testing.expect(world.seen.items[1].source.eql(far));
    try std.testing.expect(world.seen.items[1].destination.eql(original));
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
    try std.testing.expect(world.scheduler.stats.max_turn_starts <= budget.starts);
    try world.storage.validate(TestWorld.a);
}

test "warehouse haul scheduler selected normal owner losing fill reaches idle without a pending loop" {
    var world = try TestWorld.init(2);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 4);
    _ = try world.add(120, 100, .{ 1, 1 }, .normal, 2);
    const slot = world.scheduler.by_id.get(source.id).?;
    const budget: Budget = .{ .examinations = 1, .starts = 1 };
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.scheduler.destination_query) |query| {
            if (query.owner == slot and query.verified and world.scheduler.selection_query != null) break;
        }
    } else return error.FinalOwnerWasNotVerified;
    world.setStock(source, 3);
    try world.idle(budget);
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);
    try std.testing.expect(!world.scheduler.ready(world.now_ms));
    const idle_stats = world.scheduler.stats;
    for (0..100) |_| world.turn(budget);
    try std.testing.expectEqualDeep(idle_stats, world.scheduler.stats);
}

test "warehouse haul scheduler selected normal source fill can activate a previously passed preferred receiver" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 5);
    const preferred = try world.add(90, 100, .{ 1, 1 }, .normal, 4);
    const fallback = try world.add(130, 100, .{ 1, 1 }, .normal, 2);
    const slot = world.scheduler.by_id.get(source.id).?;
    const budget: Budget = .{ .examinations = 1, .starts = 1 };
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.scheduler.destination_query) |query| {
            if (query.owner == slot and query.verified and world.scheduler.selection_query != null) break;
        }
    } else return error.FinalOwnerWasNotVerified;
    try std.testing.expect(world.scheduler.nodes[slot].offer == world.scheduler.by_id.get(fallback.id).?);
    world.setStock(source, 6);
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.seen.items.len != 0) break;
    } else return error.ActivatedPreferredReceiverWasMissed;
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(preferred));
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler peer verification progresses through normal receiver fill churn" {
    inline for (.{ false, true }) |normal_source| {
        var world = try TestWorld.init(515);
        defer world.deinit();
        const source = try world.add(100, 100, .{ 1, 1 }, if (normal_source) .normal else .providing, if (normal_source) 4 else 1);
        const receiver = try world.add(120, 100, .{ 1, 1 }, .normal, 1);
        _ = try world.add(131, 100, .{ 1, 1 }, .normal, 2);
        for (0..512) |index| {
            const cooling = try world.add(200 + @as(u32, @intCast(index % 32)) * 4, 100 + @as(u32, @intCast(index / 32)) * 4, .{ 1, 1 }, .providing, 1);
            const before = world.storage.get(cooling).?;
            world.storage.getPtr(cooling).?.next_warehouse_dispatch_ms = 1_000_000;
            world.notify(before);
        }
        const slot = world.scheduler.by_id.get(source.id).?;
        world.fault = .paused;
        for (0..10_000) |_| {
            world.turn(.{ .examinations = 256, .starts = 1 });
            if (world.scheduler.selection_query) |query| if (query.owner == slot) break;
        } else return error.PeerQueryDidNotStart;
        world.fault = null;
        const before = world.scheduler.stats.competitor_examinations;
        for (0..10_000) |turn| {
            world.setStock(receiver, 1 + @as(u16, @intCast(turn % 2)));
            const examined = world.scheduler.stats.examinations;
            world.turn(.{ .examinations = 1, .starts = 1 });
            try std.testing.expect(world.scheduler.stats.examinations - examined <= 1);
            if (world.seen.items.len != 0) break;
        } else return error.NormalReceiverChurnStarvedPeerVerification;
        try std.testing.expect(world.seen.items[0].source.eql(source));
        try std.testing.expect(world.seen.items[0].destination.eql(receiver));
        try std.testing.expect(world.scheduler.stats.competitor_examinations - before < 2048);
    }
}

test "warehouse haul scheduler receiver fill change rechecks a newly admissible closer normal peer" {
    var world = try TestWorld.init(515);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 4);
    const receiver = try world.add(120, 100, .{ 1, 1 }, .normal, 2);
    const closer = try world.add(131, 100, .{ 1, 1 }, .normal, 2);
    for (0..512) |index| {
        const cooling = try world.add(200 + @as(u32, @intCast(index % 32)) * 4, 100 + @as(u32, @intCast(index / 32)) * 4, .{ 1, 1 }, .providing, 1);
        const before = world.storage.get(cooling).?;
        world.storage.getPtr(cooling).?.next_warehouse_dispatch_ms = 1_000_000;
        world.notify(before);
    }
    const slot = world.scheduler.by_id.get(source.id).?;
    const budget: Budget = .{ .examinations = 1, .starts = 1 };
    for (0..100_000) |_| {
        world.turn(budget);
        if (world.scheduler.selection_query) |query| {
            if (query.owner == slot and query.normal_peer_ceiling == 0) break;
        }
    } else return error.RejectedCloserPeerWasNotVerified;
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);
    world.setStock(receiver, 0);
    try std.testing.expect(world.scheduler.selection_query.?.invalidated);
    for (0..100_000) |_| {
        world.turn(budget);
        if (world.seen.items.len != 0) break;
    } else return error.NewlyAdmissibleCloserPeerWasMissed;
    try std.testing.expect(world.seen.items[0].source.eql(closer));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler owner fill round trip cannot hide a previously passed preferred target" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .normal, 5);
    const preferred = try world.add(90, 100, .{ 1, 1 }, .normal, 4);
    const fallback = try world.add(130, 100, .{ 1, 1 }, .normal, 2);
    const slot = world.scheduler.by_id.get(source.id).?;
    const preferred_slot = world.scheduler.by_id.get(preferred.id).?;
    const budget: Budget = .{ .examinations = 1, .starts = 1 };
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 0 });
        if (world.scheduler.nodes[slot].offer_linked) break;
    } else return error.FallbackOfferDidNotStart;
    try std.testing.expectEqual(world.scheduler.by_id.get(fallback.id).?, world.scheduler.nodes[slot].offer);
    world.setStock(source, 6);
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.scheduler.destination_query) |query| if (query.owner == slot) {
            try std.testing.expectEqual(@as(u16, 6), query.source_projected);
            break;
        };
    } else return error.FinalOwnerWasNotSelected;
    world.setStock(source, 5);
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.scheduler.destination_query) |query| if (query.owner == slot and query.cursor > preferred_slot / 64 and query.pending & Scheduler.mask(preferred_slot) == 0) break;
    } else return error.PreferredTargetWasNotExamined;
    try std.testing.expectEqual(world.scheduler.by_id.get(fallback.id).?, world.scheduler.nodes[slot].offer);
    world.setStock(source, 6);
    for (0..10_000) |_| {
        world.turn(budget);
        if (world.seen.items.len != 0) break;
    } else return error.SourceRoundTripLostPreferredTarget;
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(preferred));
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

const PeerAlternativeTest = struct {
    fn holdAfterExclusion(world: *TestWorld, owner: Identity, peer: Identity, alternative: Identity, receiver: Identity) !void {
        const owner_slot = world.scheduler.by_id.get(owner.id).?;
        const peer_slot = world.scheduler.by_id.get(peer.id).?;
        const alternative_slot = world.scheduler.by_id.get(alternative.id).?;
        const receiver_slot = world.scheduler.by_id.get(receiver.id).?;
        const budget: Budget = .{ .examinations = 1, .starts = 1 };
        world.fault = .paused;
        for (0..100_000) |_| {
            world.turn(budget);
            if (world.scheduler.nodes[owner_slot].offer_linked and world.scheduler.nodes[owner_slot].offer == receiver_slot and
                world.scheduler.nodes[peer_slot].offer_linked and world.scheduler.nodes[peer_slot].offer == alternative_slot) break;
        } else return error.AlternativePeerOffersDidNotBecomeReady;
        // Resume the owner's already selected offer while the ready peer is
        // retained against its preferred receiver.
        world.scheduler.selecting = true;
        world.scheduler.selection_cursor = nil;
        world.scheduler.selection_best = owner_slot;
        world.scheduler.selection_query = null;
        world.scheduler.destination_query = null;
        for (0..100_000) |_| {
            world.turn(budget);
            if (world.scheduler.selection_query) |query| if (query.owner == owner_slot) break;
        } else return error.AlternativePeerQueryDidNotStart;
        world.scheduler.selection_query = world.scheduler.sourceQuery(&world.storage, owner_slot, world.now_ms);
        for (0..100_000) |_| switch (world.scheduler.selection_query.?.step(&world.scheduler, &world.storage, world.now_ms)) {
            .found => |candidate| {
                const excluded = !world.scheduler.checkCompetitor(&world.storage, owner_slot, candidate, world.now_ms);
                if (candidate.identity.eql(peer)) {
                    try std.testing.expect(excluded);
                    const query = &world.scheduler.selection_query.?;
                    try std.testing.expect(query.alternative_dependencies[alternative_slot / 64] & Scheduler.mask(alternative_slot) != 0);
                    return;
                }
            },
            .skipped => {},
            else => return error.AlternativePeerWasNotExcluded,
        };
        return error.AlternativePeerQueryDidNotAdvance;
    }
};

test "warehouse haul scheduler changed normal alternative reconsiders an excluded zero-active peer" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const alternative = try world.add(65, 100, .{ 1, 1 }, .normal, 0);
    const receiver = try world.add(110, 100, .{ 1, 1 }, .normal, 2);
    const source = try world.add(125, 100, .{ 1, 1 }, .normal, 4);
    const peer = try world.add(105, 100, .{ 1, 1 }, .normal, 1);
    const before = world.storage.get(peer).?;
    _ = try world.storage.getPtr(peer).?.setActive(0);
    world.notify(before);
    try PeerAlternativeTest.holdAfterExclusion(&world, source, peer, alternative, receiver);
    world.setStock(alternative, 3);
    try std.testing.expect(world.scheduler.selection_query.?.invalidated);
    world.fault = null;
    for (0..100_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.seen.items.len != 0) break;
    } else return error.ChangedNormalAlternativeWasNotReconsidered;
    try std.testing.expect(world.seen.items[0].source.eql(peer));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    try std.testing.expectEqual(@as(u16, 4), world.storage.get(source).?.stock);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler satisfied preferred requester reconsiders an excluded provider" {
    var world = try TestWorld.init(4);
    defer world.deinit();
    const alternative = try world.add(100, 100, .{ 1, 1 }, .requesting, 4);
    const receiver = try world.add(5080, 100, .{ 1, 1 }, .normal, 4);
    const source = try world.add(5120, 100, .{ 1, 1 }, .normal, 4);
    const peer = try world.add(5070, 100, .{ 1, 1 }, .providing, 0);
    try world.idle(.{ .examinations = 1 });
    world.setStock(receiver, 0);
    world.setStock(source, 5);
    world.setStock(alternative, 3);
    world.setStock(peer, 1);
    try PeerAlternativeTest.holdAfterExclusion(&world, source, peer, alternative, receiver);
    world.setStock(alternative, 4);
    try std.testing.expect(world.scheduler.selection_query.?.invalidated);
    world.fault = null;
    for (0..100_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.seen.items.len != 0) break;
    } else return error.SatisfiedPreferredRequesterWasNotReconsidered;
    try std.testing.expect(world.seen.items[0].source.eql(peer));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    try std.testing.expectEqual(@as(u16, 5), world.storage.get(source).?.stock);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler unchanged alternative preference preserves a long peer verification" {
    var world = try TestWorld.init(516);
    defer world.deinit();
    const alternative = try world.add(65, 100, .{ 1, 1 }, .normal, 0);
    const receiver = try world.add(110, 100, .{ 1, 1 }, .normal, 2);
    const source = try world.add(125, 100, .{ 1, 1 }, .normal, 4);
    const peer = try world.add(105, 100, .{ 1, 1 }, .normal, 1);
    const before = world.storage.get(peer).?;
    _ = try world.storage.getPtr(peer).?.setActive(0);
    world.notify(before);
    for (0..512) |index| {
        const cooling = try world.add(200 + @as(u32, @intCast(index % 32)) * 4, 100 + @as(u32, @intCast(index / 32)) * 4, .{ 1, 1 }, .providing, 1);
        const old = world.storage.get(cooling).?;
        world.storage.getPtr(cooling).?.next_warehouse_dispatch_ms = 1_000_000;
        world.notify(old);
    }
    try PeerAlternativeTest.holdAfterExclusion(&world, source, peer, alternative, receiver);
    world.fault = null;
    const examined = world.scheduler.stats.competitor_examinations;
    for (0..10_000) |turn| {
        world.setStock(alternative, @intCast(turn % 2));
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.seen.items.len != 0) break;
    } else return error.UnchangedAlternativeChurnStarvedPeerVerification;
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    try std.testing.expect(world.scheduler.stats.competitor_examinations - examined < 2048);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler joint receiver ratio changes reconsider a draining peer in either order" {
    inline for (.{ false, true }) |alternative_first| {
        var world = try TestWorld.init(4);
        defer world.deinit();
        const alternative = try world.add(65, 100, .{ 2, 1 }, .normal, 0);
        const receiver = try world.add(110, 100, .{ 1, 1 }, .normal, 2);
        const source = try world.add(125, 100, .{ 1, 1 }, .normal, 4);
        const peer = try world.add(105, 100, .{ 1, 1 }, .normal, 1);
        const before = world.storage.get(peer).?;
        _ = try world.storage.getPtr(peer).?.setActive(0);
        world.notify(before);
        try PeerAlternativeTest.holdAfterExclusion(&world, source, peer, alternative, receiver);
        if (alternative_first) world.setStock(alternative, 3) else world.setStock(receiver, 1);
        try std.testing.expect(!world.scheduler.selection_query.?.invalidated);
        if (alternative_first) world.setStock(receiver, 1) else world.setStock(alternative, 3);
        try std.testing.expect(world.scheduler.selection_query.?.invalidated);
        world.fault = null;
        for (0..100_000) |_| {
            world.turn(.{ .examinations = 1, .starts = 1 });
            if (world.seen.items.len != 0) break;
        } else return error.JointReceiverRatioChangeMissedCloserPeer;
        try std.testing.expect(world.seen.items[0].source.eql(peer));
        try std.testing.expect(world.seen.items[0].destination.eql(receiver));
        try std.testing.expectEqual(@as(u16, 4), world.storage.get(source).?.stock);
        try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
    }
}

test "warehouse haul scheduler joint ratio heap preserves each excluded peers distance tie" {
    var world = try TestWorld.init(6);
    defer world.deinit();
    const kept_at_tie = try world.add(110, 75, .{ 1, 1 }, .normal, 0);
    const lost_at_tie = try world.add(105, 108, .{ 1, 1 }, .normal, 0);
    const receiver = try world.add(110, 100, .{ 1, 1 }, .normal, 2);
    const source = try world.add(160, 100, .{ 1, 1 }, .normal, 4);
    const near_peer = try world.add(105, 100, .{ 1, 1 }, .normal, 1);
    const far_peer = try world.add(110, 80, .{ 1, 1 }, .normal, 1);
    for ([_]Identity{ near_peer, far_peer }) |peer| {
        const before = world.storage.get(peer).?;
        _ = try world.storage.getPtr(peer).?.setActive(0);
        world.notify(before);
    }
    try PeerAlternativeTest.holdAfterExclusion(&world, source, far_peer, kept_at_tie, receiver);
    try std.testing.expectEqual(@as(u16, 2), world.scheduler.selection_query.?.ratio_count);
    world.setStock(kept_at_tie, 1);
    world.setStock(lost_at_tie, 1);
    try std.testing.expect(!world.scheduler.selection_query.?.invalidated);
    world.setStock(receiver, 1);
    try std.testing.expect(world.scheduler.selection_query.?.invalidated);
    world.fault = null;
    var received: ?jobs.Start = null;
    deliveries: for (0..100_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 1 });
        for (world.seen.items) |delivery| if (delivery.destination.eql(receiver)) {
            received = delivery;
            break :deliveries;
        };
    } else return error.JointReceiverRatioTieMissedCloserPeer;
    try std.testing.expect(received.?.source.eql(near_peer));
    try std.testing.expectEqual(@as(u16, 4), world.storage.get(source).?.stock);
}

test "warehouse haul scheduler stable joint receiver ratios preserve a long peer verification" {
    var world = try TestWorld.init(516);
    defer world.deinit();
    const alternative = try world.add(65, 100, .{ 2, 1 }, .normal, 3);
    const receiver = try world.add(110, 100, .{ 1, 1 }, .normal, 2);
    const source = try world.add(125, 100, .{ 1, 1 }, .normal, 4);
    const peer = try world.add(105, 100, .{ 1, 1 }, .normal, 1);
    const before = world.storage.get(peer).?;
    _ = try world.storage.getPtr(peer).?.setActive(0);
    world.notify(before);
    for (0..512) |index| {
        const cooling = try world.add(200 + @as(u32, @intCast(index % 32)) * 4, 100 + @as(u32, @intCast(index / 32)) * 4, .{ 1, 1 }, .providing, 1);
        const old = world.storage.get(cooling).?;
        world.storage.getPtr(cooling).?.next_warehouse_dispatch_ms = 1_000_000;
        world.notify(old);
    }
    try PeerAlternativeTest.holdAfterExclusion(&world, source, peer, alternative, receiver);
    world.fault = null;
    const examined = world.scheduler.stats.competitor_examinations;
    for (0..10_000) |turn| {
        if (turn % 2 == 0) {
            world.setStock(alternative, 1);
            world.setStock(receiver, 1);
        } else {
            world.setStock(receiver, 2);
            world.setStock(alternative, 3);
        }
        try std.testing.expect(!world.scheduler.selection_query.?.invalidated);
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.seen.items.len != 0) break;
    } else return error.StableJointReceiverRatiosStarvedPeerVerification;
    try std.testing.expect(world.seen.items[0].source.eql(source));
    try std.testing.expect(world.seen.items[0].destination.eql(receiver));
    try std.testing.expect(world.scheduler.stats.competitor_examinations - examined < 2048);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
    std.debug.print("\nwarehouse haul joint ratio query_bytes={d} added_bound_bytes={d} max_heap_entries={d}\n", .{ @sizeOf(SourceQuery), 2 * 4096 * @sizeOf(u16) + 2 * 64 * @sizeOf(u64) + @sizeOf(u16) + 6, warehouses.balance_pairs.max_warehouses });
}

test "warehouse haul scheduler quarry borrowing uses a concrete ready offer before its first callback" {
    var world = try TestWorld.init(2);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    const normal = try world.add(120, 100, .{ 1, 1 }, .normal, 3);
    const slot = world.scheduler.by_id.get(source.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.scheduler.nodes[slot].offer_linked) break;
    } else return error.ProviderDidNotRetainOffer;
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);
    try std.testing.expect(world.scheduler.destination_query == null);
    try std.testing.expect(world.scheduler.verifyReadyProvider(&world.storage, world.now_ms, source, normal));
    try std.testing.expect(world.scheduler.destination_query == null);
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(source).?.stock);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse haul scheduler provider cursor ignores weaker and unrelated ready offer churn" {
    var world = try TestWorld.init(4096);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    const receiver = try world.add(120, 100, .{ 1, 1 }, .normal, 3);
    const weaker = try world.add(200, 100, .{ 1, 1 }, .providing, 1);
    const unrelated = try world.add(1000, 100, .{ 1, 1 }, .providing, 1);
    const other_receiver = try world.add(1020, 100, .{ 1, 1 }, .normal, 3);
    world.fault = .paused;
    const weaker_slot = world.scheduler.by_id.get(weaker.id).?;
    const unrelated_slot = world.scheduler.by_id.get(unrelated.id).?;
    const receiver_slot = world.scheduler.by_id.get(receiver.id).?;
    const other_slot = world.scheduler.by_id.get(other_receiver.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 17, .starts = 1 });
        if (world.scheduler.readyProvider(&world.storage, 0, source, receiver) and
            world.scheduler.readyProvider(&world.storage, 0, weaker, receiver) and
            world.scheduler.readyProvider(&world.storage, 0, unrelated, other_receiver)) break;
    } else return error.ReadyProvidersDidNotFinishDiscovery;
    var query: ProviderQuery = .{ .destination = receiver };
    var found = false;
    for (0..256) |_| {
        // Renew actual held offers at their ordinary install boundary. Their
        // stock, destination, full geometry scans and final deficits stay live.
        world.scheduler.installOffer(weaker_slot, receiver_slot);
        world.scheduler.installOffer(unrelated_slot, other_slot);
        const cursor = query.cursor;
        const visits = world.scheduler.stats.arrival_offer_examinations;
        const result = world.scheduler.stepReadyProvider(&world.storage, 0, &query);
        try std.testing.expect(world.scheduler.stats.arrival_offer_examinations - visits <= 1);
        try std.testing.expect(query.cursor >= cursor);
        switch (result) {
            .candidate => |candidate| if (candidate.start.source.eql(source)) {
                found = true;
            },
            .skipped => {},
            .done => break,
        }
    } else return error.IrrelevantOffersRestartedProviderCursor;
    try std.testing.expect(found);
    try std.testing.expectEqual(world.scheduler.words, query.cursor);
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);
}

test "warehouse haul scheduler quarry borrowing rejects a stale normal offer when a requester opens" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(100, 100, .{ 1, 1 }, .providing, 1);
    const normal = try world.add(120, 100, .{ 1, 1 }, .normal, 3);
    const requester = try world.add(140, 100, .{ 1, 1 }, .requesting, 4);
    const before = world.storage.get(normal).?;
    world.storage.getPtr(normal).?.next_warehouse_dispatch_ms = 100_000;
    world.notify(before);
    world.fault = .paused;
    const slot = world.scheduler.by_id.get(source.id).?;
    for (0..10_000) |_| {
        world.turn(.{ .examinations = 1, .starts = 1 });
        if (world.scheduler.destination_query) |query| if (query.owner == slot and query.verified) break;
    } else return error.ProviderDidNotReachFinalDestination;
    try std.testing.expect(world.scheduler.verifyReadyProvider(&world.storage, world.now_ms, source, normal));
    // Another supplier's final check can replace this shared certificate while
    // this source's concrete held offer remains linked.
    world.scheduler.destination_query = null;
    world.setStock(requester, 3);
    // The old pair remains admissible and its held offer has not been serviced
    // by the ordinary runner yet. It is not an up-to-date promise to normal.
    try std.testing.expect(world.scheduler.readyProvider(&world.storage, world.now_ms, source, normal));
    try std.testing.expect(!world.scheduler.verifyReadyProvider(&world.storage, world.now_ms, source, normal));
    try std.testing.expectEqual(@as(u16, 1), world.storage.get(source).?.stock);
    try std.testing.expectEqual(@as(u16, 0), world.storage.get(normal).?.incoming);
    world.fault = null;
    try world.idle(.{ .examinations = 1, .starts = 1 });
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].destination.eql(requester));
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= 1);
}

test "warehouse earlier freight offer sees a nearby supplier restocked behind its cursor" {
    var world = try TestWorld.init(3);
    defer world.deinit();
    const source = try world.add(80, 100, .{ 1, 1 }, .providing, 0);
    const target = try world.add(100, 100, .{ 1, 1 }, .requesting, 3);
    var earlier: ?EarlierWarehouse = null;
    var examined: u64 = 0;
    const destination = world.storage.get(target).?;
    try std.testing.expectEqual(.pending, world.scheduler.stepEarlierFinishedOffer(&world.storage, 1, destination, 0, 15_000, &earlier, &examined, null));
    const scan = world.scheduler.finished_offer_scan.?;
    try std.testing.expect(scan.centres.nodes[scan.centres.cursor - 1].identity.eql(source));
    world.setStock(source, 1);
    try std.testing.expectEqual(.earlier, world.scheduler.stepEarlierFinishedOffer(&world.storage, 1, destination, 0, 15_000, &earlier, &examined, null));
    try std.testing.expectEqual(source, earlier.?.source);
    try std.testing.expectEqual(@as(u64, 2), examined);

    const Stock = struct {
        available: u64 = 0,
        cost: ?u64 = null,

        fn canPay(raw: *anyopaque, _: Identity, cost: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.cost = cost;
            return cost <= self.available;
        }
    };
    var stock: Stock = .{};
    const payment: EarlierPayment = .{ .context = &stock, .can_pay = Stock.canPay };
    try std.testing.expectEqual(.pending, world.scheduler.stepEarlierFinishedOffer(&world.storage, 1, destination, 0, 15_000, &earlier, &examined, payment));
    try std.testing.expectEqual(@as(?u64, 36), stock.cost);
    try std.testing.expectEqual(null, earlier);
    for (0..world.scheduler.nodes.len + 1) |_| {
        switch (world.scheduler.stepEarlierFinishedOffer(&world.storage, 1, destination, 0, 15_000, &earlier, &examined, payment)) {
            .pending => {},
            .earlier => return error.UnfundedWarehouseOffer,
            .ready => return,
        }
    }
    return error.TestDidNotReachIdle;
}
