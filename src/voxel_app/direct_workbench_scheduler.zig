//! Bounded matching of ready workbench departures with inputs and building sites.
//! Stock, payment, cargo and deadlines on accepted jobs belong to the service.
const std = @import("std");
const allocation = @import("direct_workbench_allocation.zig");
const discovery = @import("direct_workbench_discovery.zig");
const coverage = @import("food_coverage.zig");
const geometry = @import("supply_geometry.zig");
const workbenches = @import("workbench_registration.zig");
const production = @import("workbench_production.zig");
const freight = @import("workbench_freight_scheduler.zig");
const DeadlineQueue = @import("deadline_queue.zig");
const Time = @import("world_clock.zig").Time;
const FoodTick = @import("food.zig").Tick;
const Allocator = std.mem.Allocator;
const Identity = allocation.Identity;
const BlockType = allocation.BlockType;
const Offer = allocation.Offer;
const Cell = geometry.Cell;
const Side = discovery.Side;
const SiteCandidate = discovery.SiteCandidate;

pub const Shortfall = struct { offer: Offer, food_cost: u64, available: u64, next_increase: ?Time = null };
pub const Stats = struct { starts: u64 = 0, examinations: u64 = 0, candidates: u64 = 0, previews: u64 = 0, payer_references: u64 = 0 };

const Materials = struct {
    items: [production.buffer_capacity]BlockType = @splat(.none),
    len: u8 = 0,

    fn slice(self: *const Materials) []const BlockType {
        return self.items[0..self.len];
    }

    fn contains(self: *const Materials, material: BlockType) bool {
        return std.mem.indexOfScalar(BlockType, self.slice(), material) != null;
    }

    fn add(self: *Materials, material: BlockType) void {
        if (self.contains(material)) return;
        self.items[self.len] = material;
        self.len += 1;
    }

    fn remove(self: *Materials, material: BlockType) void {
        const at = std.mem.indexOfScalar(BlockType, self.slice(), material) orelse return;
        self.len -= 1;
        std.mem.copyForwards(BlockType, self.items[at..self.len], self.items[at + 1 .. self.len + 1]);
        self.items[self.len] = .none;
    }
};

const Role = struct {
    identity: Identity,
    side: Side,

    fn opposite(self: Role, identity: Identity) Role {
        return .{ .identity = identity, .side = if (self.side == .input) .output else .input };
    }
};

const PaymentPreview = struct {
    at: Time = .{},
    payer_revision: u64 = 0,
    fixture_revision: u64 = 0,
    affordable: u64 = 0,
    exact: bool = false,
    next_increase: ?Time = null,
};

// Only one retained record per live workbench. Rotation survives closed
// demand, Stop, an empty output buffer, and a missed departure.
const Bench = struct {
    info: discovery.Bench,
    input: Materials = .{},
    output: Materials = .{},
    available_at: Time = .{},
    rotation: discovery.Rotation = .{},
    payment: PaymentPreview = .{},
    in_payer_index: bool = false,
    dirty: bool = false,
};

const Site = struct {
    selected: ?SiteCandidate = null,
    waiting: std.ArrayList(SiteCandidate) = .empty,
};

const SiteWake = struct { source: Identity, scan: ?discovery.Sites.Scan = null, waiting: ?SiteCandidate = null };

const PayerRow = struct {
    producers: std.AutoArrayHashMapUnmanaged(Identity, void) = .empty,
    revision: u64 = 0,
    links: u64 = 0,
};

const PayerScan = struct {
    shape: coverage.Shape,
    range: geometry.BucketRange,
    bucket: usize = 0,
    producer: usize = 0,
    links: u64 = 0,
    again: bool = false,
};

const SpatialGrid = packed struct(u8) {
    axes: u3 = 0,
    level: u5 = 0,

    fn shift(self: SpatialGrid, axis: usize) u5 {
        return if ((self.axes & (@as(u3, 1) << @as(u2, @intCast(axis)))) != 0) self.level else 0;
    }

    fn covering(self: SpatialGrid, cell: Cell) SpatialRegion {
        var result: Cell = undefined;
        for (&result, cell, 0..) |*coordinate, value, axis| coordinate.* = value >> self.shift(axis);
        return .{ .cell = result, .grid = self };
    }
};
const SpatialRegion = struct {
    cell: Cell,
    grid: SpatialGrid,

    fn promoted(self: SpatialRegion, grid: SpatialGrid) SpatialRegion {
        var result: Cell = undefined;
        for (&result, self.cell, 0..) |*coordinate, value, axis| coordinate.* = value >> (grid.shift(axis) - self.grid.shift(axis));
        return .{ .cell = result, .grid = grid };
    }
};
const SpatialEpoch = struct { region: SpatialRegion, revision: u64, watches: usize = 0 };
// A connected chain can cross many buckets. Cover it with coarser local
// regions once a fine-grained watch set would exceed a fixed per-step cost.
// Exact membership and payment revisions still validate the retained proof.
const spatial_watch_limit = 24;

const BenchSearch = struct {
    nearby: discovery.Query,
    nearby_done: bool = false,
    sites: ?discovery.Sites.Scan = null,
};
const ReverseSearch = union(enum) { bench: BenchSearch, site: discovery.SiteProducers };
const MatchCandidate = union(enum) {
    bench: discovery.Candidate,
    site: SiteCandidate,

    fn identity(self: MatchCandidate) Identity {
        return switch (self) {
            .bench => |candidate| candidate.bench.identity,
            .site => |candidate| candidate.site,
        };
    }
};
const SearchStep = union(enum) { candidate: MatchCandidate, pending, invalidated, done };
const Forward = struct { query: BenchSearch, best: ?Offer = null };
const Allocation = allocation.Round(Forward, ReverseSearch);
const RetainedMatch = struct { check_payment: bool };
const CommitObservation = struct {
    source: Identity,
    consumer: Identity,
    endpoints_only: bool = true,
    warehouse: ?struct { scope: *Scope, previous_pay: u64, input: Materials } = null,
};
const Member = struct {
    role: Role,
    query: ?ReverseSearch = null,
    watched: usize = 0,
    payer_revision: u64 = 0,
    available_at: Time = .{},
};
const Scope = struct {
    age: u64,
    queue_node: std.DoublyLinkedList.Node = .{},
    queue: enum { none, ready, retry, capacity } = .none,
    members: std.ArrayList(Member) = .empty,
    round: Allocation = .{ .limit = workbenches.max_entries },
    shortfalls: std.AutoHashMapUnmanaged(Identity, Shortfall) = .empty,
    source_shortfalls: std.AutoArrayHashMapUnmanaged(Identity, Shortfall) = .empty,
    phase: enum { collect, match, validate, dispatch, publish, dormant, retire } = .collect,
    resume_phase: enum { match, dispatch, publish, dormant } = .match,
    position: usize = 0,
    resume_position: usize = 0,
    checked: u64 = 0,
    verifying: u64 = 0,
    fixture_revision: u64 = 0,
    started_at: Time,
    next_departure: ?Time = null,
    payment_tick: ?FoodTick = null,
    payment_valid_until: ?Time = null,
    selected: ?struct { index: usize, age: u64 } = null,
    release_position: usize = 0,
    source_shortfall_position: usize = 0,
    spatial: std.ArrayList(*SpatialEpoch) = .empty,
    spatial_grid: SpatialGrid = .{},
    food_wait: ?Identity = null,
    requeue: bool = true,
    has_site: bool = false,
    retained: ?RetainedMatch = null,
    blocked_fallbacks: std.AutoArrayHashMapUnmanaged(Role, void) = .empty,

    fn expiresAfterPayment(self: *Scope, due: Time) void {
        if (self.payment_valid_until == null or Time.order(due, self.payment_valid_until.?) == .lt) self.payment_valid_until = due;
    }

    fn paymentCurrent(self: *const Scope, now: Time) bool {
        if (self.payment_tick) |tick| if (tick != FoodTick.at(now)) return false;
        if (self.payment_valid_until) |due| if (Time.order(now, due) != .lt) return false;
        return true;
    }

    fn deinit(self: *Scope, a: Allocator) void {
        self.members.deinit(a);
        self.round.deinit(a);
        self.shortfalls.deinit(a);
        self.source_shortfalls.deinit(a);
        self.spatial.deinit(a);
        self.blocked_fallbacks.deinit(a);
        a.destroy(self);
    }
};

pub const Scheduler = struct {
    index: ?discovery.Index = null,
    world_session: u64 = 0,
    benches: std.AutoArrayHashMapUnmanaged(Identity, Bench) = .empty,
    sites: std.AutoHashMapUnmanaged(Identity, Site) = .empty,
    site_demand: discovery.Sites = .{},
    site_watches: discovery.Sites = .{},
    site_wakes: std.Deque(SiteWake) = .empty,
    site_pending: std.AutoHashMapUnmanaged(Identity, void) = .empty,
    broad_site_epoch: u64 = 0,
    deadlines: DeadlineQueue = .{},
    payer_rows: std.AutoHashMapUnmanaged(Cell, PayerRow) = .empty,
    payer_wakes: std.Deque(coverage.Shape) = .empty,
    payer_pending: std.AutoHashMapUnmanaged(coverage.Shape, void) = .empty,
    payer_scan: ?PayerScan = null,
    fixture_scan: ?usize = null,
    fixture_revision: u64 = 0,
    fixture_epoch: u64 = 0,
    payment_epoch: u64 = 0,
    committing: ?CommitObservation = null,
    revision: u64 = 0,
    spatial: std.AutoHashMapUnmanaged(SpatialRegion, *SpatialEpoch) = .empty,
    spatial_families: std.StaticBitSet(8) = .empty,
    spatial_levels: [8]std.StaticBitSet(32) = @splat(.empty),
    epochs_at_level: [8][32]usize = @splat(@splat(0)),

    seeds: std.Deque(Role) = .empty,
    pending: std.AutoHashMapUnmanaged(Role, void) = .empty,
    owner: std.AutoHashMapUnmanaged(Role, *Scope) = .empty,
    scopes: std.AutoHashMapUnmanaged(*Scope, void) = .empty,
    active: std.DoublyLinkedList = .{},
    capacity: std.DoublyLinkedList = .{},
    retries: std.DoublyLinkedList = .{},
    capacity_ready: bool = false,
    retry_ready: bool = false,
    waiting: std.AutoHashMapUnmanaged(Identity, *Scope) = .empty,
    allowed: ?Identity = null,
    age: u64 = 0,
    lane: u8 = 0,
    stats: Stats = .{},

    pub fn deinit(self: *Scheduler, a: Allocator) void {
        if (self.index) |*index| index.deinit(a);
        self.benches.deinit(a);
        var sites = self.sites.valueIterator();
        while (sites.next()) |site| site.waiting.deinit(a);
        self.sites.deinit(a);
        self.site_demand.deinit(a);
        self.site_watches.deinit(a);
        self.site_wakes.deinit(a);
        self.site_pending.deinit(a);
        self.deadlines.deinit(a);
        var rows = self.payer_rows.valueIterator();
        while (rows.next()) |row| row.producers.deinit(a);
        self.payer_rows.deinit(a);
        self.payer_wakes.deinit(a);
        self.payer_pending.deinit(a);
        self.seeds.deinit(a);
        self.pending.deinit(a);
        self.owner.deinit(a);
        var scopes = self.scopes.keyIterator();
        while (scopes.next()) |scope| scope.*.deinit(a);
        self.scopes.deinit(a);
        var cells = self.spatial.valueIterator();
        while (cells.next()) |cell| a.destroy(cell.*);
        self.spatial.deinit(a);
        self.waiting.deinit(a);
        self.* = .{};
    }

    pub fn changed(self: *Scheduler, a: Allocator, world: Cell, identity: Identity, entry: *const workbenches.Entry, now: Time) !void {
        if (self.committing) |*commit| {
            if (!identity.eql(commit.source) and !identity.eql(commit.consumer)) commit.endpoints_only = false;
        }
        self.ensureIndex(world, identity.world_session);
        const state = &entry.record.production;
        const result = try self.benches.getOrPut(a, identity);
        const bench = result.value_ptr;
        if (!result.found_existing) bench.* = .{ .info = .{ .identity = identity, .geometry = entry.record.geometry } };
        var input: Materials = .{};
        var output: Materials = .{};
        if (entry.record.phase == .enabled) {
            if (state.recipe) |recipe| for (recipe.recipe().inputs) |ingredient| {
                if (state.demand(true, ingredient.material) != 0) input.add(ingredient.material);
            };
            if (state.outbound_count < std.math.maxInt(u32)) for (state.output.items()) |material| output.add(material);
        }
        const available_at: Time = if (output.len == 0) .{} else state.next_outbound;
        if (output.len != 0 and Time.order(state.next_outbound, now) == .gt) {
            try self.deadlines.insert(a, .{ .id = identity.id, .deadline = state.next_outbound });
        } else self.deadlines.remove(identity.id);

        try self.syncSide(a, bench, .input, input);
        try self.syncSide(a, bench, .output, output);
        if (Time.order(bench.available_at, available_at) != .eq) {
            bench.available_at = available_at;
            for (bench.output.slice()) |material| self.index.?.touch(.output, material, bench.info);
            self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
            bench.dirty = true;
        }
        if (bench.dirty) {
            try self.notify(a, .{ .identity = identity, .side = .input });
            try self.queueSiteWake(a, bench);
            try self.notify(a, .{ .identity = identity, .side = .output });
            bench.dirty = false;
        }
    }

    fn ensureIndex(self: *Scheduler, world: Cell, world_session: u64) void {
        if (self.index == null) {
            self.index = discovery.Index.init(world);
            self.world_session = world_session;
        }
        std.debug.assert(std.meta.eql(self.index.?.world, world));
    }

    pub fn hasConstructionProducer(self: *const Scheduler, world: Cell, candidate: SiteCandidate) bool {
        const index = if (self.index) |*value| value else return false;
        std.debug.assert(std.meta.eql(index.world, world));
        return discovery.SiteProducers.hasCandidates(index, candidate);
    }

    fn getSite(self: *Scheduler, a: Allocator, identity: Identity) !*Site {
        const entry = try self.sites.getOrPut(a, identity);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    pub fn constructionFallback(self: *Scheduler, a: Allocator, world: Cell, candidate: SiteCandidate, now: Time) !bool {
        if (!self.hasConstructionProducer(world, candidate)) return true;
        const site = try self.getSite(a, candidate.site);
        if (site.selected == null or !std.meta.eql(site.selected.?, candidate)) {
            self.clearConstruction(a, candidate.site);
            try self.site_demand.set(a, world, candidate);
            site.selected = candidate;
            self.changedSite(candidate);
            if (self.owner.get(.{ .identity = candidate.site, .side = .input })) |scope| self.retire(scope, true);
        }
        return self.fallback(a, .{ .identity = candidate.site, .side = .input }, candidate.material, now);
    }

    pub fn noteConstructionDemand(self: *Scheduler, a: Allocator, world: Cell, candidate: SiteCandidate) !void {
        self.ensureIndex(world, candidate.site.world_session);
        const site = try self.getSite(a, candidate.site);
        for (site.waiting.items) |prior| if (prior.material == candidate.material) return;
        try site.waiting.ensureUnusedCapacity(a, 1);
        try self.site_watches.set(a, world, candidate);
        site.waiting.appendAssumeCapacity(candidate);
    }

    pub fn clearConstruction(self: *Scheduler, a: Allocator, identity: Identity) void {
        const site = self.sites.getPtr(identity) orelse return;
        const selected = site.selected orelse return;
        site.selected = null;
        self.site_demand.remove(a, self.index.?.world, selected);
        self.changedSite(selected);
        if (self.owner.get(.{ .identity = identity, .side = .input })) |scope| self.retire(scope, true);
    }

    pub fn removeConstruction(self: *Scheduler, a: Allocator, identity: Identity) void {
        self.clearConstruction(a, identity);
        const item = self.sites.fetchRemove(identity) orelse return;
        var site = item.value;
        for (site.waiting.items) |candidate| self.site_watches.remove(a, self.index.?.world, candidate);
        site.waiting.deinit(a);
    }

    fn removeSiteWatch(self: *Scheduler, a: Allocator, identity: Identity, material: BlockType) void {
        const site = self.sites.getPtr(identity) orelse return;
        for (site.waiting.items, 0..) |candidate, index| {
            if (candidate.material != material) continue;
            self.site_watches.remove(a, self.index.?.world, site.waiting.swapRemove(index));
            return;
        }
    }

    fn changedSite(self: *Scheduler, candidate: SiteCandidate) void {
        if (self.committing) |*commit| commit.endpoints_only = false;
        if (candidate.nearbyBuckets(self.index.?.world)) |range| {
            for (0..range.len()) |i| self.changedCell(range.at(i));
        } else {
            self.revision += 1;
            self.broad_site_epoch = self.revision;
        }
    }

    fn queueSiteWake(self: *Scheduler, a: Allocator, bench: *const Bench) !void {
        if (!self.site_watches.hasCandidates(bench.info, bench.output.slice())) return;
        if (self.site_pending.contains(bench.info.identity)) return;
        try self.site_pending.ensureUnusedCapacity(a, 1);
        try self.site_wakes.pushBack(a, .{ .source = bench.info.identity });
        self.site_pending.putAssumeCapacityNoClobber(bench.info.identity, {});
    }

    fn syncSide(self: *Scheduler, a: Allocator, bench: *Bench, side: Side, desired: Materials) !void {
        const announced = if (side == .input) &bench.input else &bench.output;
        if (side == .output) try self.setPayerMember(a, bench, desired.len != 0);
        const previous = announced.*;
        for (previous.slice()) |material| {
            if (desired.contains(material)) continue;
            self.index.?.remove(a, side, material, bench.info);
            announced.remove(material);
            bench.dirty = true;
            self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
        }
        for (desired.slice()) |material| {
            if (announced.contains(material)) continue;
            try self.index.?.set(a, side, material, bench.info);
            announced.add(material);
            bench.dirty = true;
            self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
        }
    }

    fn setPayerMember(self: *Scheduler, a: Allocator, bench: *Bench, member: bool) !void {
        if (bench.in_payer_index == member) return;
        const key = geometry.spatialBucket(bench.info.geometry.middle);
        if (member) {
            const item = try self.payer_rows.getOrPut(a, key);
            if (!item.found_existing) item.value_ptr.* = .{};
            try item.value_ptr.producers.put(a, bench.info.identity, {});
            item.value_ptr.links += 1;
        } else if (self.payer_rows.getPtr(key)) |row| {
            if (row.producers.swapRemove(bench.info.identity)) row.links += 1;
            if (row.producers.count() == 0) {
                row.producers.deinit(a);
                _ = self.payer_rows.remove(key);
            }
        }
        bench.in_payer_index = member;
        bench.payment = .{};
    }

    pub fn removed(self: *Scheduler, a: Allocator, identity: Identity) void {
        if (self.committing) |*commit| commit.endpoints_only = false;
        const item = self.benches.fetchSwapRemove(identity) orelse return;
        var bench = item.value;
        self.syncSide(a, &bench, .input, .{}) catch unreachable;
        self.syncSide(a, &bench, .output, .{}) catch unreachable;
        self.deadlines.remove(identity.id);
        for ([_]Side{ .input, .output }) |side| {
            if (self.owner.get(.{ .identity = identity, .side = side })) |scope| self.retire(scope, true);
        }
        if (self.fixture_scan != null) self.fixture_scan = 0;
    }

    fn putSeed(self: *Scheduler, a: Allocator, role: Role) !void {
        if (self.pending.contains(role)) return;
        try self.pending.ensureUnusedCapacity(a, 1);
        try self.seeds.pushBack(a, role);
        self.pending.putAssumeCapacityNoClobber(role, {});
    }

    fn notify(self: *Scheduler, a: Allocator, role: Role) !void {
        if (self.owner.get(role)) |scope| {
            if (scope.phase != .retire) {
                if ((scope.phase == .dormant or scope.food_wait != null) and scope.checked != self.stamp(scope)) self.schedule(scope);
                return;
            }
        }
        const query = self.makeQuery(role) orelse return;
        if (self.hasCandidates(&query)) try self.putSeed(a, role);
    }

    fn roleMaterials(bench: *const Bench, side: Side) []const BlockType {
        return switch (side) {
            .input => bench.input.slice(),
            .output => bench.output.slice(),
        };
    }

    fn benchQuery(self: *const Scheduler, bench: *const Bench, side: Side, materials: []const BlockType) BenchSearch {
        return .{
            .nearby = self.index.?.query(if (side == .input) .output else .input, bench.info, materials),
            .sites = if (side == .output) self.site_demand.query(bench.info, materials) else null,
        };
    }

    fn selectedSite(self: *const Scheduler, identity: Identity) ?SiteCandidate {
        return if (self.sites.getPtr(identity)) |site| site.selected else null;
    }

    fn makeQuery(self: *const Scheduler, role: Role) ?ReverseSearch {
        if (role.identity.kind == .construction) {
            const site = self.selectedSite(role.identity) orelse return null;
            return .{ .site = .init(&self.index.?, site) };
        }
        const bench = self.benches.getPtr(role.identity) orelse return null;
        return .{ .bench = self.benchQuery(bench, role.side, roleMaterials(bench, role.side)) };
    }

    fn hasCandidates(self: *const Scheduler, query: *const ReverseSearch) bool {
        return switch (query.*) {
            .bench => |*bench| self.index.?.hasCandidates(&bench.nearby) or
                (bench.sites != null and self.site_demand.hasCandidates(bench.nearby.origin, bench.nearby.materials[0..bench.nearby.material_count])),
            .site => |site| discovery.SiteProducers.hasCandidates(&self.index.?, site.site),
        };
    }

    fn nextBench(self: *const Scheduler, query: *BenchSearch) SearchStep {
        if (!query.nearby_done) {
            const next = nextCandidate(self.index.?.step(&query.nearby));
            if (next != .done) return next;
            query.nearby_done = true;
        }
        const sites = if (query.sites) |*scan| scan else return .done;
        return switch (self.site_demand.step(self.index.?.world, sites)) {
            .pending => .pending,
            .done => .done,
            .invalidated => .invalidated,
            .candidate => |candidate| .{ .candidate = .{ .site = candidate } },
        };
    }

    fn nextCandidate(step_result: discovery.Lookup) SearchStep {
        return switch (step_result) {
            .candidate => |candidate| .{ .candidate = .{ .bench = candidate } },
            .pending => .pending,
            .done => .done,
            .invalidated => .invalidated,
        };
    }

    pub fn inputFallback(self: *Scheduler, a: Allocator, identity: Identity, material: BlockType, now: Time) !bool {
        const bench = self.benches.getPtr(identity) orelse return true;
        if (!bench.input.contains(material)) return true;
        const query = self.index.?.query(.output, bench.info, &.{material});
        if (!self.index.?.hasCandidates(&query)) return true;
        return self.fallback(a, .{ .identity = identity, .side = .input }, material, now);
    }

    pub fn outputFallback(self: *Scheduler, a: Allocator, identity: Identity, now: Time) !bool {
        const bench = self.benches.getPtr(identity) orelse return true;
        if (bench.output.len == 0 or Time.order(bench.available_at, now) == .gt) return true;
        if (self.site_pending.contains(identity)) return false;
        return self.fallback(a, .{ .identity = identity, .side = .output }, .none, now);
    }

    fn departed(scope: *const Scope, now: Time) bool {
        return if (scope.next_departure) |due| Time.order(due, now) != .gt else false;
    }

    fn matchCurrent(self: *const Scheduler, scope: *const Scope, now: Time) bool {
        return scope.checked == self.stamp(scope) and !departed(scope, now) and scope.paymentCurrent(now);
    }

    fn checkingPayments(scope: *const Scope) bool {
        const retained = scope.retained orelse return false;
        return retained.check_payment and scope.position < scope.round.producerCount();
    }

    fn unassigned(self: *const Scheduler, scope: *const Scope, role: Role, material: BlockType) bool {
        return switch (role.side) {
            .input => request: {
                const request = if (role.identity.kind == .construction)
                    (self.selectedSite(role.identity) orelse return true).request()
                else
                    allocation.Request{ .object = role.identity, .target = .{ .input = material } };
                break :request scope.round.requestDecision(request) == .fallback;
            },
            .output => scope.round.producerDecision(role.identity) == .fallback,
        };
    }

    fn fallback(self: *Scheduler, a: Allocator, role: Role, material: BlockType, now: Time) !bool {
        if (self.owner.get(role)) |scope| {
            const current_match = self.matchCurrent(scope, now);
            if (current_match) {
                switch (scope.phase) {
                    .dormant, .publish => return true,
                    .dispatch => if (self.unassigned(scope, role, material)) {
                        if (!checkingPayments(scope)) return true;
                        try scope.blocked_fallbacks.put(a, role, {});
                        return false;
                    },
                    else => {},
                }
            }
            if (scope.phase != .retire) {
                if (scope.phase == .dormant or !scope.paymentCurrent(now) or (scope.retained != null and !current_match)) self.schedule(scope);
                return false;
            }
        }
        const query = self.makeQuery(role) orelse return true;
        if (!self.hasCandidates(&query)) return true;
        try self.putSeed(a, role);
        return false;
    }

    pub fn nextDeadline(self: *const Scheduler) ?Time {
        return if (self.deadlines.first()) |first| first.deadline else null;
    }

    pub fn ready(self: *const Scheduler, now: Time) bool {
        return self.active.first != null or self.seeds.len != 0 or self.payer_wakes.len != 0 or self.site_wakes.len != 0 or self.fixture_scan != null or
            (self.capacity_ready and self.capacity.first != null) or (self.retry_ready and self.retries.first != null) or
            (if (self.allowed) |allowed| self.waiting.contains(allowed) else false) or
            (if (self.nextDeadline()) |due| Time.order(now, due) != .lt else false);
    }

    pub fn wakeFood(self: *Scheduler, identity: Identity) void {
        self.allowed = identity;
    }

    pub fn foodTurnRunnable(self: *const Scheduler, identity: Identity) bool {
        return self.waiting.contains(identity);
    }

    pub fn wakeCapacity(self: *Scheduler) void {
        self.capacity_ready = self.capacity.first != null;
    }

    pub fn retryFailures(self: *Scheduler) void {
        self.retry_ready = self.retries.first != null;
    }

    pub fn fixtureFoodChanged(self: *Scheduler) void {
        if (self.committing) |*commit| commit.endpoints_only = false;
        self.revision += 1;
        self.fixture_revision += 1;
        self.fixture_epoch = self.revision;
        self.fixture_scan = 0;
    }

    fn payerRange(world: Cell, shape: coverage.Shape) geometry.BucketRange {
        var center: geometry.Center = undefined;
        var radius: i64 = 2 * coverage.radius;
        for (shape.min, shape.max, 0..) |lo, hi, i| {
            center[i] = @divFloor(lo + hi, 2);
            radius = @max(radius, hi - center[i] + 2 * coverage.radius);
        }
        return .init(world, center, radius);
    }

    pub fn payerChanged(self: *Scheduler, a: Allocator, shape: coverage.Shape) !void {
        const index = if (self.index) |*value| value else return;
        if (self.payer_rows.count() == 0) return;
        const range = payerRange(index.world, shape);
        var affected = false;
        for (0..range.len()) |ordinal| if (self.payer_rows.getPtr(range.at(ordinal))) |row| {
            row.revision += 1;
            self.changedCell(range.at(ordinal));
            affected = true;
        };
        if (!affected) return;
        self.payment_epoch += 1;
        if (self.payer_pending.contains(shape)) {
            if (self.payer_scan) |*scan| if (std.meta.eql(scan.shape, shape)) {
                scan.again = true;
            };
            return;
        }
        try self.payer_pending.ensureUnusedCapacity(a, 1);
        try self.payer_wakes.pushBack(a, shape);
        self.payer_pending.putAssumeCapacityNoClobber(shape, {});
    }

    fn stepPayer(self: *Scheduler, a: Allocator) !bool {
        if (self.payer_wakes.len == 0) {
            const cursor = self.fixture_scan orelse return false;
            if (cursor == self.benches.count()) {
                self.fixture_scan = null;
                return true;
            }
            const bench = &self.benches.values()[cursor];
            try self.queueSiteWake(a, bench);
            try self.notify(a, .{ .identity = bench.info.identity, .side = .output });
            self.fixture_scan = cursor + 1;
            return true;
        }
        if (self.payer_scan == null) {
            const shape = self.payer_wakes.buffer[self.payer_wakes.head];
            self.payer_scan = .{ .shape = shape, .range = payerRange(self.index.?.world, shape) };
        }
        const scan = &self.payer_scan.?;
        if (scan.bucket == scan.range.len()) {
            self.finishPayerScan(scan.again);
            return true;
        }
        const row = self.payer_rows.getPtr(scan.range.at(scan.bucket));
        if (row) |current| {
            if (scan.links != current.links) {
                if (scan.producer != 0) {
                    // Swap-removal can move a producer behind this cursor.
                    // Revisit the region after other pending payers.
                    self.finishPayerScan(true);
                    return true;
                }
                scan.links = current.links;
            }
            if (scan.producer < current.producers.count()) {
                const id = current.producers.keys()[scan.producer];
                const bench = self.benches.getPtr(id).?;
                self.stats.payer_references +|= 1;
                if (scan.shape.covers(self.index.?.world[0], .point(bench.info.geometry.middle))) {
                    try self.queueSiteWake(a, bench);
                    try self.notify(a, .{ .identity = id, .side = .output });
                }
                scan.producer += 1;
                return true;
            }
        }
        scan.bucket += 1;
        scan.producer = 0;
        scan.links = 0;
        return true;
    }

    fn finishPayerScan(self: *Scheduler, again: bool) void {
        const shape = self.payer_wakes.popFront().?;
        if (again) self.payer_wakes.pushBackAssumeCapacity(shape) else _ = self.payer_pending.remove(shape);
        self.payer_scan = null;
    }

    fn stepDeadline(self: *Scheduler, a: Allocator, now: Time) !bool {
        const event = self.deadlines.first() orelse return false;
        if (Time.order(event.deadline, now) == .gt) return false;
        // Registered workbench IDs are their own lifetimes.
        const identity: Identity = .{ .world_session = self.world_session, .id = event.id, .lifetime = event.id, .kind = .workbench };
        const bench = self.benches.getPtr(identity) orelse {
            self.deadlines.remove(event.id);
            return true;
        };
        for (bench.output.slice()) |material| self.index.?.touch(.output, material, bench.info);
        self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
        try self.queueSiteWake(a, bench);
        try self.notify(a, .{ .identity = identity, .side = .output });
        self.deadlines.remove(event.id);
        return true;
    }

    fn stepSiteWake(self: *Scheduler, a: Allocator, now: Time, context: anytype, comptime Adapter: type) !bool {
        if (!@hasDecl(Adapter, "wakeConstructionMaterial") or self.site_wakes.len == 0) return false;
        var wake = self.site_wakes.popFront().?;
        const bench = self.benches.getPtr(wake.source);
        if (bench == null or bench.?.output.len == 0 or Time.order(bench.?.available_at, now) == .gt) {
            _ = self.site_pending.remove(wake.source);
            return true;
        }
        if (@hasDecl(Adapter, "constructionWakePending")) if (wake.waiting) |candidate| {
            if (!Adapter.constructionWakePending(context, candidate.site, candidate.material)) wake.waiting = null;
            self.site_wakes.pushBackAssumeCapacity(wake);
            return true;
        };
        const output = bench.?.output.slice();
        if (wake.scan == null or !std.mem.eql(BlockType, wake.scan.?.materials[0..wake.scan.?.count], output)) {
            wake.scan = self.site_watches.query(bench.?.info, output);
        }
        switch (self.site_watches.step(self.index.?.world, &wake.scan.?)) {
            .pending => {},
            .invalidated => wake.scan = null,
            .candidate => |candidate| {
                if (!Adapter.wakeConstructionMaterial(context, candidate.site, candidate.material)) {
                    self.removeSiteWatch(a, candidate.site, candidate.material);
                    wake.scan = null;
                } else if (@hasDecl(Adapter, "constructionWakePending")) {
                    if (Adapter.constructionWakePending(context, candidate.site, candidate.material)) wake.waiting = candidate;
                }
            },
            .done => {
                _ = self.site_pending.remove(wake.source);
                try self.notify(a, .{ .identity = wake.source, .side = .output });
                Adapter.wakeFallback(context, wake.source, .output, .none);
                return true;
            },
        }
        self.site_wakes.pushBackAssumeCapacity(wake);
        return true;
    }

    fn move(self: *Scheduler, scope: *Scope, queue: @FieldType(Scope, "queue")) void {
        if (scope.queue == queue) return;
        switch (scope.queue) {
            .none => {},
            .ready => self.active.remove(&scope.queue_node),
            .retry => self.retries.remove(&scope.queue_node),
            .capacity => self.capacity.remove(&scope.queue_node),
        }
        scope.queue = queue;
        switch (queue) {
            .none => {},
            .ready => self.active.append(&scope.queue_node),
            .retry => self.retries.append(&scope.queue_node),
            .capacity => self.capacity.append(&scope.queue_node),
        }
    }

    fn schedule(self: *Scheduler, scope: *Scope) void {
        self.move(scope, .ready);
    }

    fn clearWait(self: *Scheduler, scope: *Scope) void {
        const waiting = scope.food_wait orelse return;
        if (self.waiting.get(waiting) == scope) _ = self.waiting.remove(waiting);
        scope.food_wait = null;
    }

    fn retire(self: *Scheduler, scope: *Scope, requeue: bool) void {
        if (scope.phase != .retire) {
            self.clearWait(scope);
            scope.phase = .retire;
            scope.position = 0;
            scope.requeue = requeue;
        } else scope.requeue = scope.requeue or requeue;
        self.schedule(scope);
    }

    fn own(self: *Scheduler, a: Allocator, scope: *Scope, role: Role) !void {
        if (self.owner.get(role)) |other| {
            if (other == scope) return;
            if (other.phase != .retire) {
                if (other.age < scope.age and other.phase != .dormant) {
                    self.retire(scope, false);
                    return;
                }
                self.retire(other, other.phase == .dormant);
            }
        }
        try self.owner.ensureUnusedCapacity(a, 1);
        try scope.members.ensureUnusedCapacity(a, 1);
        if (role.side == .output) try scope.round.addLiveProducer(a, role.identity);
        if (role.identity.kind == .construction) scope.has_site = true;
        scope.members.appendAssumeCapacity(.{ .role = role });
        self.owner.putAssumeCapacity(role, scope);
    }

    fn startSeed(self: *Scheduler, a: Allocator, now: Time) !bool {
        if (self.seeds.len == 0) return false;
        const role = self.seeds.buffer[self.seeds.head];
        if (role.identity.kind == .construction and self.selectedSite(role.identity) == null) {
            _ = self.pending.remove(role);
            _ = self.seeds.popFront();
            return true;
        }
        if (self.owner.get(role)) |scope| {
            if (scope.phase == .dormant and scope.checked != self.stamp(scope)) self.schedule(scope);
            if (scope.phase != .retire) {
                _ = self.pending.remove(role);
                _ = self.seeds.popFront();
                return true;
            }
        }
        // A root whose last opposite member vanished still needs a terminal
        // verdict so warehouse work and the old food indication can resume.
        const scope = try a.create(Scope);
        errdefer a.destroy(scope);
        self.age += 1;
        scope.* = .{ .age = self.age, .fixture_revision = self.fixture_revision, .started_at = now };
        try self.scopes.ensureUnusedCapacity(a, 1);
        self.own(a, scope, role) catch |err| {
            scope.members.deinit(a);
            scope.round.deinit(a);
            return err;
        };
        self.scopes.putAssumeCapacityNoClobber(scope, {});
        self.schedule(scope);
        _ = self.pending.remove(role);
        _ = self.seeds.popFront();
        return true;
    }

    fn payerRevision(self: *const Scheduler, role: Role) u64 {
        if (role.side != .output) return 0;
        const bench = self.benches.getPtr(role.identity) orelse return 0;
        const key = geometry.spatialBucket(bench.info.geometry.middle);
        return if (self.payer_rows.getPtr(key)) |row| row.revision else 0;
    }

    fn changedCell(self: *Scheduler, key: Cell) void {
        self.revision += 1;
        var families = self.spatial_families.iterator(.{});
        while (families.next()) |family| {
            var levels = self.spatial_levels[family].iterator(.{});
            while (levels.next()) |level| {
                const grid: SpatialGrid = .{ .axes = @intCast(family), .level = @intCast(level) };
                if (self.spatial.get(grid.covering(key))) |epoch| epoch.revision = self.revision;
            }
        }
    }

    fn stamp(self: *const Scheduler, scope: *const Scope) u64 {
        var revision = @max(self.fixture_epoch, self.broad_site_epoch);
        for (scope.spatial.items) |epoch| revision = @max(revision, epoch.revision);
        return revision;
    }

    fn watch(self: *Scheduler, a: Allocator, scope: *Scope, key: Cell) !void {
        while (true) {
            const region = scope.spatial_grid.covering(key);
            if (self.spatial.get(region)) |epoch| {
                if (std.mem.indexOfScalar(*SpatialEpoch, scope.spatial.items, epoch) != null) return;
            }
            if (scope.spatial.items.len < spatial_watch_limit) {
                try scope.spatial.ensureUnusedCapacity(a, 1);
                scope.spatial.appendAssumeCapacity(try self.retainEpoch(a, region));
                return;
            }
            try self.coarsenWatches(a, scope, key);
        }
    }

    fn retainEpoch(self: *Scheduler, a: Allocator, region: SpatialRegion) !*SpatialEpoch {
        const epoch = self.spatial.get(region) orelse new: {
            try self.spatial.ensureUnusedCapacity(a, 1);
            const value = try a.create(SpatialEpoch);
            value.* = .{ .region = region, .revision = self.revision };
            self.spatial.putAssumeCapacityNoClobber(region, value);
            self.epochs_at_level[region.grid.axes][region.grid.level] += 1;
            self.spatial_levels[region.grid.axes].set(region.grid.level);
            self.spatial_families.set(region.grid.axes);
            break :new value;
        };
        epoch.watches += 1;
        return epoch;
    }

    fn promotedCount(scope: *const Scope, incoming: Cell, grid: SpatialGrid) usize {
        var cells: [spatial_watch_limit + 1]Cell = undefined;
        cells[0] = grid.covering(incoming).cell;
        var len: usize = 1;
        for (scope.spatial.items) |epoch| {
            const cell = epoch.region.promoted(grid).cell;
            for (cells[0..len]) |seen| {
                if (std.meta.eql(seen, cell)) break;
            } else {
                cells[len] = cell;
                len += 1;
            }
        }
        return len;
    }

    fn choosePromotion(scope: *const Scope, incoming: Cell) SpatialGrid {
        var level: u5 = scope.spatial_grid.level;
        while (true) {
            level += 1;
            var best: ?SpatialGrid = null;
            var smallest: u128 = std.math.maxInt(u128);
            for (1..8) |value| {
                const axes: u3 = @intCast(value);
                if (axes & scope.spatial_grid.axes != scope.spatial_grid.axes) continue;
                const grid: SpatialGrid = .{ .axes = axes, .level = level };
                const count = promotedCount(scope, incoming, grid);
                if (count > spatial_watch_limit) continue;
                const shift: u7 = @as(u7, @popCount(axes)) * level;
                const covered = @as(u128, count) << shift;
                if (covered < smallest) {
                    smallest = covered;
                    best = grid;
                }
            }
            if (best) |grid| return grid;
        }
    }

    fn coarsenWatches(self: *Scheduler, a: Allocator, scope: *Scope, incoming: Cell) !void {
        try self.promoteWatches(a, scope, choosePromotion(scope, incoming));
    }

    fn promoteWatches(self: *Scheduler, a: Allocator, scope: *Scope, grid: SpatialGrid) !void {
        var promoted: [spatial_watch_limit]*SpatialEpoch = undefined;
        var len: usize = 0;
        errdefer for (promoted[0..len]) |epoch| self.releaseEpoch(a, epoch);
        for (scope.spatial.items) |epoch| {
            const parent = epoch.region.promoted(grid);
            if (self.spatial.get(parent)) |existing| {
                if (std.mem.indexOfScalar(*SpatialEpoch, promoted[0..len], existing) != null) continue;
            }
            promoted[len] = try self.retainEpoch(a, parent);
            len += 1;
        }
        for (scope.spatial.items) |epoch| self.releaseEpoch(a, epoch);
        @memcpy(scope.spatial.items[0..len], promoted[0..len]);
        scope.spatial.items.len = len;
        scope.spatial_grid = grid;
    }

    fn releaseEpoch(self: *Scheduler, a: Allocator, epoch: *SpatialEpoch) void {
        epoch.watches -= 1;
        if (epoch.watches != 0) return;
        const region = epoch.region;
        _ = self.spatial.remove(region);
        self.epochs_at_level[region.grid.axes][region.grid.level] -= 1;
        const levels = &self.spatial_levels[region.grid.axes];
        if (self.epochs_at_level[region.grid.axes][region.grid.level] == 0) levels.unset(region.grid.level);
        if (levels.count() == 0) self.spatial_families.unset(region.grid.axes);
        a.destroy(epoch);
    }

    fn releaseWatches(self: *Scheduler, a: Allocator, scope: *Scope) void {
        for (scope.spatial.items) |epoch| self.releaseEpoch(a, epoch);
    }

    fn collect(self: *Scheduler, a: Allocator, scope: *Scope) !void {
        if (scope.position == scope.members.items.len) {
            scope.round.seal();
            scope.phase = .match;
            scope.position = 0;
            return;
        }
        const member = &scope.members.items[scope.position];
        if (member.query == null) {
            if (self.makeQuery(member.role)) |query| {
                switch (query) {
                    .bench => |bench| for (0..bench.nearby.area.len()) |ordinal| try self.watch(a, scope, bench.nearby.area.at(ordinal)),
                    .site => |site| {
                        const level = site.root_shift - geometry.bucket_shift;
                        if (level != 0 and (scope.spatial_grid.level < level or scope.spatial_grid.axes != 7)) {
                            try self.promoteWatches(a, scope, .{ .level = @max(level, scope.spatial_grid.level), .axes = 7 });
                        }
                    },
                }
                member.query = query;
            }
            member.payer_revision = self.payerRevision(member.role);
            if (member.role.side == .output) if (self.benches.getPtr(member.role.identity)) |bench| {
                const due = bench.available_at;
                member.available_at = due;
                if (Time.order(due, scope.started_at) == .gt and
                    (scope.next_departure == null or Time.order(due, scope.next_departure.?) == .lt)) scope.next_departure = due;
            };
        }
        const query = if (member.query) |*value| value else {
            scope.position += 1;
            return;
        };
        if (query.* == .site and member.watched < query.site.area.len()) {
            var cell = query.site.area.at(member.watched);
            for (&cell) |*coordinate| coordinate.* <<= query.site.root_shift - geometry.bucket_shift;
            try self.watch(a, scope, cell);
            member.watched += 1;
            return;
        }
        const result = switch (query.*) {
            .bench => |*bench| self.nextBench(bench),
            .site => |*site| nextCandidate(site.step(&self.index.?)),
        };
        if (@import("builtin").is_test and result == .candidate) self.stats.candidates +|= 1;
        switch (result) {
            .pending => {},
            .candidate => |candidate| self.own(a, scope, member.role.opposite(candidate.identity())) catch |err| {
                // The index cursor already visited this edge. A partial
                // enrollment cannot become a warehouse fallback verdict.
                self.retire(scope, true);
                return err;
            },
            .done => scope.position += 1,
            .invalidated => self.retire(scope, true),
        }
    }

    fn validate(self: *Scheduler, scope: *Scope, resume_phase: @FieldType(Scope, "resume_phase")) void {
        scope.phase = .validate;
        scope.resume_phase = resume_phase;
        scope.resume_position = scope.position;
        scope.position = 0;
        scope.verifying = self.stamp(scope);
    }

    fn verify(self: *Scheduler, scope: *Scope, now: Time) void {
        if (scope.fixture_revision != self.fixture_revision or departed(scope, now)) return self.retire(scope, true);
        if (scope.position < scope.members.items.len) {
            const member = &scope.members.items[scope.position];
            const actual = self.makeQuery(member.role);
            if ((actual == null) != (member.query == null) or self.payerRevision(member.role) != member.payer_revision) return self.retire(scope, true);
            if (member.role.side == .output) if (self.benches.getPtr(member.role.identity)) |bench| {
                if (Time.order(bench.available_at, member.available_at) != .eq) return self.retire(scope, true);
            };
            if (member.query) |*query| {
                const current = actual.?;
                if (std.meta.activeTag(query.*) != std.meta.activeTag(current)) return self.retire(scope, true);
                switch (query.*) {
                    .bench => |*bench| {
                        const old = &bench.nearby;
                        const new = &current.bench.nearby;
                        if (!std.mem.eql(BlockType, old.materials[0..old.material_count], new.materials[0..new.material_count]) or
                            !self.index.?.current(old)) return self.retire(scope, true);
                        if (bench.sites) |*sites| if (!self.site_demand.current(sites)) return self.retire(scope, true);
                    },
                    .site => |*site| if (!std.meta.eql(site.site, current.site.site) or !site.current(&self.index.?)) return self.retire(scope, true),
                }
            }
            scope.position += 1;
            return;
        }
        const current = self.stamp(scope);
        if (scope.verifying != current) {
            scope.position = 0;
            scope.verifying = current;
            return;
        }
        scope.checked = scope.verifying;
        scope.position = scope.resume_position;
        scope.phase = switch (scope.resume_phase) {
            .match => .match,
            .dispatch => .dispatch,
            .publish => .publish,
            .dormant => .dormant,
        };
    }

    fn MatchAdapter(comptime Context: type, comptime Adapter: type) type {
        return struct {
            scheduler: *Scheduler,
            scope: *Scope,
            allocator: Allocator,
            context: Context,
            now: Time,
            err: ?anyerror = null,

            pub fn precedes(self: *@This(), first: Offer, second: Offer) bool {
                return self.scheduler.benches.getPtr(first.source).?.rotation.precedes(first, second);
            }

            fn eligible(self: *@This(), route: discovery.RouteOffer) bool {
                if (route.food_cost == 0) return true;
                if (self.scope.payment_tick == null) self.scope.payment_tick = FoodTick.at(self.now);
                const source = self.scheduler.benches.getPtr(route.offer.source) orelse return false;
                const payer_revision = self.scheduler.payerRevision(.{ .identity = route.offer.source, .side = .output });
                const payment = &source.payment;
                if (Time.order(payment.at, self.now) != .eq or payment.payer_revision != payer_revision or payment.fixture_revision != self.scheduler.fixture_revision) {
                    payment.* = .{
                        .at = self.now,
                        .payer_revision = payer_revision,
                        .fixture_revision = self.scheduler.fixture_revision,
                    };
                }
                if (route.food_cost <= payment.affordable) return true;
                if (!payment.exact) {
                    self.scheduler.stats.previews +|= 1;
                    if (Adapter.preview(self.context, route.offer, route.food_cost)) |shortage| {
                        payment.affordable = shortage.available;
                        payment.exact = true;
                        payment.next_increase = shortage.next_increase;
                    } else {
                        payment.affordable = route.food_cost;
                        return true;
                    }
                }
                if (payment.next_increase) |due| self.scope.expiresAfterPayment(due);
                const shortage: Shortfall = .{ .offer = route.offer, .food_cost = route.food_cost, .available = payment.affordable };
                self.recordShortfall(shortage) catch |err| {
                    self.err = err;
                };
                return false;
            }

            fn recordShortfall(self: *@This(), shortage: Shortfall) !void {
                const input = try self.scope.shortfalls.getOrPut(self.allocator, shortage.offer.request.object);
                if (!input.found_existing or shortage.food_cost -| shortage.available < input.value_ptr.food_cost -| input.value_ptr.available) {
                    input.value_ptr.* = shortage;
                }
                // Candidates for one producer pay at the same place. A fee
                // large enough to remain unfunded is independent of the
                // cheaper route the recipient may report.
                const output = try self.scope.source_shortfalls.getOrPut(self.allocator, shortage.offer.source);
                if (!output.found_existing or shortage.food_cost > output.value_ptr.food_cost) output.value_ptr.* = shortage;
            }

            fn retainedAffordable(self: *@This(), offer: Offer) bool {
                const source = self.scheduler.benches.getPtr(offer.source) orelse return false;
                const consumer = self.scheduler.benches.getPtr(offer.request.object) orelse return false;
                if (!source.output.contains(offer.material) or Time.order(source.available_at, self.now) == .gt or
                    !consumer.input.contains(offer.material)) return false;
                const route = discovery.benchOffer(self.scheduler.index.?.world, source.info, consumer.info, offer.material) catch return false;
                return self.eligible(route);
            }

            pub fn propose(self: *@This(), source: Identity, progress: *?Forward, after: ?Offer) allocation.SearchStep {
                const index = &self.scheduler.index.?;
                const bench = self.scheduler.benches.getPtr(source) orelse return .invalidated;
                if (bench.output.len == 0 or Time.order(bench.available_at, self.now) == .gt) return .exhausted;
                if (self.scheduler.site_pending.contains(source)) return .pending;
                if (progress.* == null) progress.* = .{ .query = self.scheduler.benchQuery(bench, .output, bench.output.slice()) };
                const scan = &progress.*.?;
                switch (self.scheduler.nextBench(&scan.query)) {
                    .invalidated => return .invalidated,
                    .done => return if (scan.best) |best| .{ .offer = best } else .exhausted,
                    .pending => {},
                    .candidate => |candidate| {
                        if (@import("builtin").is_test) self.scheduler.stats.candidates +|= 1;
                        const route = switch (candidate) {
                            .bench => |input| discovery.benchOffer(index.world, bench.info, input.bench, input.material),
                            .site => |site| discovery.siteOffer(index.world, bench.info, site),
                        } catch return .pending;
                        if (after) |previous| if (!self.precedes(previous, route.offer)) return .pending;
                        if (scan.best) |best| if (!self.precedes(route.offer, best)) return .pending;
                        if (self.eligible(route)) scan.best = route.offer;
                    },
                }
                return .pending;
            }

            pub fn reconsider(self: *@This(), request: allocation.Request, progress: *?ReverseSearch) allocation.SearchStep {
                const index = &self.scheduler.index.?;
                if (progress.* == null) progress.* = switch (request.target) {
                    .input => |material| bench: {
                        const bench = self.scheduler.benches.getPtr(request.object) orelse return .exhausted;
                        if (!bench.input.contains(material)) return .exhausted;
                        break :bench .{ .bench = self.scheduler.benchQuery(bench, .input, &.{material}) };
                    },
                    .site_cell => site: {
                        const site = self.scheduler.selectedSite(request.object) orelse return .invalidated;
                        if (!site.request().eql(request)) return .invalidated;
                        break :site .{ .site = .init(index, site) };
                    },
                };
                const query = &progress.*.?;
                const step_result = switch (query.*) {
                    .bench => |*scan| self.scheduler.nextBench(scan),
                    .site => |*scan| nextCandidate(scan.step(index)),
                };
                switch (step_result) {
                    .invalidated => return .invalidated,
                    .done => return .exhausted,
                    .pending => return .pending,
                    .candidate => |match| {
                        if (@import("builtin").is_test) self.scheduler.stats.candidates +|= 1;
                        const candidate = match.bench;
                        const source = self.scheduler.benches.getPtr(candidate.bench.identity) orelse return .pending;
                        if (Time.order(source.available_at, self.now) == .gt) return .pending;
                        const route = switch (query.*) {
                            .bench => |bench| discovery.benchOffer(index.world, candidate.bench, bench.nearby.origin, candidate.material),
                            .site => |site| discovery.siteOffer(index.world, candidate.bench, site.site),
                        } catch return .pending;
                        return if (self.eligible(route)) .{ .offer = route.offer } else .pending;
                    },
                }
            }
        };
    }

    fn retainCommit(self: *Scheduler, scope: *Scope, offer: Offer, now: Time, payment_changed: bool) bool {
        if (scope.phase != .dispatch or scope.has_site or offer.request.target != .input) return false;
        const consumer = self.benches.getPtr(offer.request.object) orelse return false;
        const source = self.benches.getPtr(offer.source) orelse return false;
        if (consumer.input.contains(offer.material)) return false;
        if (!departedSource(source, now)) return false;
        if (!scope.round.accepted(offer)) return false;

        // If the paid pair leaves the market, the other matched pairs still
        // have the same preferences. A debit may remove affordable routes, so
        // confirm every surviving winner before starting any of them. Any
        // other local change rebuilds from the authority's current state.
        self.renewRetainedProof(scope, source, payment_changed);
        return true;
    }

    fn departedSource(source: *const Bench, now: Time) bool {
        return source.output.len == 0 or Time.order(now, source.available_at) == .lt;
    }

    fn renewRetainedProof(self: *Scheduler, scope: *Scope, source: *const Bench, payment_changed: bool) void {
        self.clearWait(scope);
        const due = source.available_at;
        if (source.output.len != 0 and
            (scope.next_departure == null or Time.order(due, scope.next_departure.?) == .lt)) scope.next_departure = due;
        scope.retained = .{ .check_payment = payment_changed };
        scope.checked = self.stamp(scope);
        scope.position = 0;
        scope.selected = null;
    }

    /// A paid warehouse withdrawal can remove an unassigned producer from a
    /// completed bench-only matching. Observe this particular commit, so an
    /// unrelated edit still invalidates the retained decision normally.
    pub fn beginWarehouseDeparture(self: *Scheduler, source: Identity, now: Time) void {
        std.debug.assert(self.committing == null);
        const scope = self.owner.get(.{ .identity = source, .side = .output }) orelse return;
        if (scope.phase != .dispatch or scope.has_site or checkingPayments(scope) or !self.matchCurrent(scope, now) or
            scope.round.producerDecision(source) != .fallback) return;
        const bench = self.benches.getPtr(source) orelse return;
        self.committing = .{
            .source = source,
            .consumer = source,
            .warehouse = .{ .scope = scope, .previous_pay = self.payment_epoch, .input = bench.input },
        };
    }

    pub fn finishWarehouseDeparture(self: *Scheduler, now: Time, supply_increased: bool) void {
        const commit = self.committing orelse return;
        self.committing = null;
        const warehouse = commit.warehouse.?;
        const scope = warehouse.scope;
        if (scope.phase != .dispatch or !commit.endpoints_only or supply_increased) return;
        const source = self.benches.getPtr(commit.source) orelse return;
        if (!departedSource(source, now) or !std.mem.eql(BlockType, source.input.slice(), warehouse.input.slice())) return;
        self.renewRetainedProof(scope, source, self.payment_epoch != warehouse.previous_pay);
        self.schedule(scope);
    }

    fn stepScope(self: *Scheduler, a: Allocator, scope: *Scope, now: Time, context: anytype, comptime Adapter: type) !void {
        if (!scope.paymentCurrent(now)) return self.retire(scope, true);
        switch (scope.phase) {
            .collect => try self.collect(a, scope),
            .match => {
                if (scope.round.complete()) return self.validate(scope, .dispatch);
                var match: MatchAdapter(@TypeOf(context), Adapter) = .{ .scheduler = self, .scope = scope, .allocator = a, .context = context, .now = now };
                scope.round.step(&match);
                if (scope.round.invalidated() or match.err != null) self.retire(scope, true);
                if (match.err) |err| return err;
            },
            .validate => self.verify(scope, now),
            .dispatch => {
                if (!self.matchCurrent(scope, now)) {
                    if (scope.retained != null) return self.retire(scope, true);
                    return self.validate(scope, .dispatch);
                }
                const checking = checkingPayments(scope);
                // A construction fallback can retire this comparison before
                // publication. Report the producers before waking fallbacks.
                if (!checking and scope.source_shortfall_position < scope.source_shortfalls.count()) {
                    const i = scope.source_shortfall_position;
                    const source = scope.source_shortfalls.keys()[i];
                    if (self.unassigned(scope, .{ .identity = source, .side = .output }, .none)) {
                        try Adapter.noteShortfall(context, source, .output, scope.source_shortfalls.values()[i]);
                    }
                    scope.source_shortfall_position += 1;
                    return;
                }
                if (!checking and scope.release_position < scope.members.items.len) {
                    const role = scope.members.items[scope.release_position].role;
                    scope.release_position += 1;
                    switch (role.side) {
                        .input => if (self.selectedSite(role.identity)) |site| {
                            if (self.unassigned(scope, role, site.material)) {
                                try Adapter.noteShortfall(context, role.identity, .input, scope.shortfalls.get(role.identity));
                                Adapter.wakeFallback(context, role.identity, role.side, site.material);
                            }
                        } else if (self.benches.getPtr(role.identity)) |bench| {
                            for (bench.input.slice()) |material| {
                                if (self.unassigned(scope, role, material)) Adapter.wakeFallback(context, role.identity, role.side, material);
                            }
                        },
                        .output => if (self.unassigned(scope, role, .none)) Adapter.wakeFallback(context, role.identity, role.side, .none),
                    }
                    return;
                }
                if (scope.position < scope.round.producerCount()) {
                    const candidate = scope.round.offerAt(scope.position);
                    if (candidate) |offer| {
                        if (checking) {
                            var match: MatchAdapter(@TypeOf(context), Adapter) = .{ .scheduler = self, .scope = scope, .allocator = a, .context = context, .now = now };
                            if (!match.retainedAffordable(offer)) {
                                self.retire(scope, true);
                                if (match.err) |err| return err;
                                return;
                            }
                        }
                        const age = Adapter.waitingAge(context, offer.request.object);
                        if (scope.selected == null or age < scope.selected.?.age) scope.selected = .{ .index = scope.position, .age = age };
                    }
                    scope.position += 1;
                    return;
                }
                if (scope.blocked_fallbacks.pop()) |blocked| {
                    Adapter.wakeFallback(context, blocked.key.identity, blocked.key.side, .none);
                    return;
                }
                const selected = scope.selected orelse {
                    if (scope.retained != null) return self.retire(scope, true);
                    scope.phase = .publish;
                    scope.position = 0;
                    return;
                };
                const offer = scope.round.offerAt(selected.index).?;
                if (self.site_pending.contains(offer.source)) return;
                if (scope.food_wait != null and (self.allowed == null or !self.allowed.?.eql(offer.request.object))) return;
                self.clearWait(scope);
                const previous_pay = self.payment_epoch;
                const supply_revision = Adapter.paymentSupplyRevision(context);
                self.committing = .{ .source = offer.source, .consumer = offer.request.object };
                const attempt: freight.Attempt = Adapter.dispatch(context, offer);
                const endpoints_only = self.committing.?.endpoints_only;
                self.committing = null;
                if (scope.phase == .retire and attempt != .accepted) return;
                switch (attempt) {
                    .accepted => {
                        self.stats.starts +|= 1;
                        if (self.benches.getPtr(offer.source)) |source| source.rotation.accept(offer);
                        if (!endpoints_only or supply_revision != Adapter.paymentSupplyRevision(context) or
                            !self.retainCommit(scope, offer, now, self.payment_epoch != previous_pay)) self.retire(scope, true);
                        try Adapter.noteShortfall(context, offer.request.object, .input, null);
                    },
                    .food_pending => {
                        try self.waiting.put(a, offer.request.object, scope);
                        scope.food_wait = offer.request.object;
                        if (self.allowed) |allowed| if (allowed.eql(offer.request.object)) {
                            self.allowed = null;
                        };
                    },
                    .no_food, .changed, .failed => {
                        if (scope.retained != null) return self.retire(scope, true);
                        _ = scope.round.rejected(offer);
                        scope.position = 0;
                        scope.selected = null;
                        scope.release_position = 0;
                        scope.source_shortfall_position = 0;
                        scope.phase = .match;
                    },
                    .capacity => self.move(scope, .capacity),
                    .retry => |err| {
                        self.move(scope, .retry);
                        return err;
                    },
                }
            },
            .publish => {
                if (scope.checked != self.stamp(scope) or departed(scope, now)) return self.validate(scope, .publish);
                if (scope.position == scope.members.items.len) {
                    scope.phase = .dormant;
                    scope.round.deinit(a);
                    scope.round = .{ .limit = workbenches.max_entries };
                    scope.shortfalls.deinit(a);
                    scope.shortfalls = .empty;
                    scope.source_shortfalls.deinit(a);
                    scope.source_shortfalls = .empty;
                    return;
                }
                const role = scope.members.items[scope.position].role;
                switch (role.side) {
                    .input => if (role.identity.kind != .construction or self.selectedSite(role.identity) != null) {
                        try Adapter.noteShortfall(context, role.identity, .input, scope.shortfalls.get(role.identity));
                    },
                    .output => if (!scope.source_shortfalls.contains(role.identity)) {
                        try Adapter.noteShortfall(context, role.identity, .output, null);
                    },
                }
                scope.position += 1;
                // The warehouse wakes are issued after the verdict is visible.
            },
            .dormant => if (scope.checked != self.stamp(scope) or departed(scope, now)) self.validate(scope, .dormant),
            .retire => {},
        }
    }

    fn continueScope(self: *Scheduler, a: Allocator, scope: *Scope, now: Time, context: anytype, comptime Adapter: type) !void {
        errdefer if (scope.queue == .none) self.schedule(scope);
        if (scope.phase == .retire) {
            if (scope.position == scope.members.items.len) {
                if (!scope.requeue) {
                    // A merged scope normally rediscovers the old root.
                    // Preserve its wake if the joining edge closed meanwhile.
                    const root = scope.members.items[0].role;
                    if (!self.owner.contains(root)) try self.notify(a, root);
                }
                _ = self.scopes.remove(scope);
                self.releaseWatches(a, scope);
                scope.deinit(a);
                return;
            }
            const role = scope.members.items[scope.position].role;
            if (self.owner.get(role) == scope) {
                if (scope.requeue) try self.putSeed(a, role);
                _ = self.owner.remove(role);
            }
            scope.position += 1;
            self.schedule(scope);
            return;
        }
        const phase = scope.phase;
        try self.stepScope(a, scope, now, context, Adapter);
        if (scope.phase == .dormant and (phase == .publish or phase == .validate)) {
            // Publish each settled fallback incrementally, after making it
            // visible to subsequent warehouse decisions.
            scope.position = 0;
        } else if (scope.phase == .dormant and phase == .dormant and scope.position < scope.members.items.len) {
            const role = scope.members.items[scope.position].role;
            Adapter.wakeFallback(context, role.identity, role.side, .none);
            scope.position += 1;
        }

        if (scope.queue != .none) return;
        if (scope.phase == .dormant and scope.position == scope.members.items.len) return;
        if (scope.phase == .dispatch and scope.food_wait != null) return;
        self.schedule(scope);
    }

    /// One bounded examination. Rotate among admission, discovery wakes and
    /// independent comparisons. Dense components cannot monopolize the pass.
    pub fn step(self: *Scheduler, a: Allocator, now: Time, context: anytype, comptime Adapter: type) !void {
        self.stats.examinations +|= 1;
        for (0..5) |_| {
            const lane = self.lane;
            self.lane = (lane + 1) % 5;
            switch (lane) {
                0 => {
                    if (self.active.first) |node| {
                        const scope: *Scope = @alignCast(@fieldParentPtr("queue_node", node));
                        self.move(scope, .none);
                        return self.continueScope(a, scope, now, context, Adapter);
                    }
                },
                1 => if (try self.startSeed(a, now)) return,
                2 => if (try self.stepPayer(a)) return,
                3 => {
                    if (self.allowed) |allowed| if (self.waiting.get(allowed)) |scope| {
                        self.schedule(scope);
                        return;
                    };
                    if (self.capacity_ready) {
                        if (self.capacity.first) |node| {
                            const scope: *Scope = @alignCast(@fieldParentPtr("queue_node", node));
                            self.schedule(scope);
                            return;
                        }
                        self.capacity_ready = false;
                    }
                    if (self.retry_ready) {
                        if (self.retries.first) |node| {
                            const scope: *Scope = @alignCast(@fieldParentPtr("queue_node", node));
                            self.schedule(scope);
                            return;
                        }
                        self.retry_ready = false;
                    }
                    if (try self.stepDeadline(a, now)) return;
                },
                4 => if (try self.stepSiteWake(a, now, context, Adapter)) return,
                else => unreachable,
            }
        }
    }
};

const SchedulerTest = struct {
    const world: Cell = .{ 4096, 512, 256 };
    const allocator = std.testing.allocator;
    const count = 24;
    const distant_id = 2 * count + 1;
    const capacity = 100;

    entries: [capacity]workbenches.Entry = undefined,
    scheduler: Scheduler = .{},
    dense_funded: bool = false,
    now: Time = .{},
    distant_starts: usize = 0,
    dense_starts: usize = 0,
    older_consumer: u64 = 0,
    delayed_consumer: u64 = 0,
    depleted_after_first: ?u64 = null,
    harvest: ?struct { source: u64, at: Time } = null,
    first_dense_consumer: ?u64 = null,
    shortages: [capacity]bool = @splat(false),
    site_selection_pending: bool = false,
    site_wake_seen: bool = false,
    site_starts: usize = 0,

    fn identity(id: u64) Identity {
        return .{ .world_session = 1, .kind = .workbench, .id = id, .lifetime = id };
    }

    fn place(self: *SchedulerTest, id: u64, middle: Cell, producing: bool) !void {
        const entry = &self.entries[id - 1];
        entry.* = .{ .record = .{
            .id = id,
            .geometry = .{ .middle = middle, .front = .north },
            .phase = .enabled,
            .production = if (producing) .{
                .recipe = .planks,
                .output = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 },
            } else .{ .recipe = .pallets },
        } };
        try self.scheduler.changed(allocator, world, identity(id), entry, self.now);
    }

    pub fn preview(self: *SchedulerTest, offer: Offer, cost: u64) ?Shortfall {
        if (self.harvest) |harvest| {
            if (cost != 0 and offer.source.id == harvest.source and Time.order(self.now, harvest.at) == .lt) {
                return .{ .offer = offer, .food_cost = cost, .available = 0, .next_increase = harvest.at };
            }
        }
        if (cost != 0 and self.dense_starts != 0 and self.depleted_after_first == offer.source.id) {
            return .{ .offer = offer, .food_cost = cost, .available = 0 };
        }
        if (cost == 0 or self.dense_funded or offer.source.id == distant_id) return null;
        return .{ .offer = offer, .food_cost = cost, .available = 0 };
    }

    pub fn waitingAge(self: *SchedulerTest, consumer: Identity) u64 {
        return if (consumer.id == self.older_consumer) 1 else std.math.maxInt(u64);
    }

    pub fn paymentSupplyRevision(_: *const SchedulerTest) u64 {
        return 0;
    }

    pub fn dispatch(self: *SchedulerTest, offer: Offer) freight.Attempt {
        if (offer.request.object.id == self.delayed_consumer) return .food_pending;
        const source = &self.entries[offer.source.id - 1];
        if (offer.request.target == .site_cell) {
            if (source.record.production.departOutput(source.record.phase == .enabled, 0, self.now) != offer.material) return .changed;
            self.scheduler.changed(allocator, world, offer.source, source, self.now) catch unreachable;
            self.scheduler.clearConstruction(allocator, offer.request.object);
            self.site_starts += 1;
            return .accepted;
        }
        const consumer = &self.entries[offer.request.object.id - 1];
        const route = discovery.benchOffer(world, .{ .identity = offer.source, .geometry = source.record.geometry }, .{
            .identity = offer.request.object,
            .geometry = consumer.record.geometry,
        }, offer.material) catch return .changed;
        if (self.preview(offer, route.food_cost) != null) return .no_food;
        var output = source.record.production;
        var input = consumer.record.production;
        if (output.departOutput(source.record.phase == .enabled, 0, self.now) != offer.material or
            !input.reserveInbound(consumer.record.phase == .enabled, offer.material)) return .changed;
        source.record.production = output;
        consumer.record.production = input;
        self.scheduler.changed(allocator, world, offer.source, source, self.now) catch unreachable;
        self.scheduler.changed(allocator, world, offer.request.object, consumer, self.now) catch unreachable;
        if (offer.source.id == distant_id) {
            self.distant_starts += 1;
        } else {
            self.dense_starts += 1;
            if (self.first_dense_consumer == null) self.first_dense_consumer = offer.request.object.id;
            if (self.dense_starts == 1) if (self.depleted_after_first) |depleted| {
                const payer: coverage.Shape = .point(self.entries[depleted - 1].record.geometry.middle);
                self.scheduler.payerChanged(allocator, payer) catch unreachable;
            };
        }
        return .accepted;
    }

    pub fn noteShortfall(self: *SchedulerTest, object: Identity, side: Side, missing: ?Shortfall) !void {
        if (side == .input) self.shortages[object.id - 1] = missing != null;
    }

    pub fn wakeFallback(_: *SchedulerTest, _: Identity, _: Side, _: BlockType) void {}

    pub fn wakeConstructionMaterial(self: *SchedulerTest, _: Identity, _: BlockType) bool {
        self.site_wake_seen = true;
        return true;
    }

    pub fn constructionWakePending(self: *const SchedulerTest, _: Identity, _: BlockType) bool {
        return self.site_selection_pending;
    }

    fn step(self: *SchedulerTest) !void {
        const before = self.scheduler.stats.examinations;
        try self.scheduler.step(allocator, self.now, self, SchedulerTest);
        try std.testing.expectEqual(before + 1, self.scheduler.stats.examinations);
    }
};

test "direct workbench scheduler commits the rest of a matching across clock cuts" {
    const T = SchedulerTest;
    const count = 8;
    var workshop: T = .{ .dense_funded = true };
    defer workshop.scheduler.deinit(T.allocator);
    for (0..count) |i| {
        const x: u32 = @intCast(32 + 4 * i);
        try workshop.place(i + 1, .{ x, 40, 20 }, true);
        try workshop.place(i + count + 1, .{ x, 45, 20 }, false);
    }
    for (0..2_000) |_| {
        if (workshop.dense_starts != 0) break;
        try workshop.step();
    }
    try std.testing.expectEqual(1, workshop.dense_starts);
    const before = workshop.scheduler.stats.candidates;
    for (0..256) |_| {
        if (workshop.dense_starts == count) break;
        workshop.now.milliseconds += 1;
        try workshop.step();
    }
    try std.testing.expectEqual(count, workshop.dense_starts);
    try std.testing.expectEqual(before, workshop.scheduler.stats.candidates);
}

test "direct workbench scheduler expires a retained winning match at a local harvest" {
    const T = SchedulerTest;
    const harvest: Time = .{ .milliseconds = 5 };
    var workshop: T = .{ .dense_funded = true, .older_consumer = 4, .harvest = .{ .source = 2, .at = harvest } };
    defer workshop.scheduler.deinit(T.allocator);
    try workshop.place(1, .{ 20, 40, 20 }, true);
    try workshop.place(2, .{ 38, 40, 20 }, true);
    try workshop.place(3, .{ 16, 82, 20 }, true);
    try workshop.place(4, .{ 14, 87, 20 }, false);
    try workshop.place(5, .{ 40, 40, 20 }, false);
    try workshop.place(6, .{ 70, 40, 20 }, false);
    for (0..1_000) |_| {
        if (workshop.dense_starts != 0) break;
        try workshop.step();
    }
    try std.testing.expectEqual(@as(?u64, 4), workshop.first_dense_consumer);
    const scope = workshop.scheduler.owner.get(.{ .identity = T.identity(5), .side = .input }).?;
    try std.testing.expect(scope.retained != null);
    try std.testing.expectEqualDeep(harvest, scope.payment_valid_until.?);
    try std.testing.expect(try workshop.scheduler.inputFallback(T.allocator, T.identity(6), .planks, workshop.now));
    workshop.now = harvest;
    try std.testing.expect(!try workshop.scheduler.inputFallback(T.allocator, T.identity(6), .planks, workshop.now));
    for (0..2_000) |_| {
        if (workshop.dense_starts == 3) break;
        try workshop.step();
    }
    try std.testing.expectEqual(3, workshop.dense_starts);
    const faster = workshop.scheduler.benches.getPtr(T.identity(2)).?;
    try std.testing.expect(faster.rotation.last.?.eql(T.identity(5)));
}

test "direct workbench scheduler retains winners through an unmatched warehouse withdrawal" {
    const T = SchedulerTest;
    var workshop: T = .{ .dense_funded = true, .older_consumer = 5, .delayed_consumer = 5 };
    defer workshop.scheduler.deinit(T.allocator);
    for (0..4) |i| try workshop.place(i + 1, .{ @intCast(22 + 8 * i), 40, 20 }, true);
    try workshop.place(5, .{ 40, 45, 20 }, false);
    try workshop.place(6, .{ 55, 45, 20 }, false);
    var matched: ?*Scope = null;
    for (0..1_000) |_| {
        try workshop.step();
        const scope = workshop.scheduler.owner.get(.{ .identity = T.identity(5), .side = .input }) orelse continue;
        if (workshop.scheduler.foodTurnRunnable(T.identity(5))) {
            matched = scope;
            break;
        }
    }
    const scope = matched orelse return error.ExpectedReadyMatching;
    var unused: [2]Identity = undefined;
    var len: usize = 0;
    for (0..4) |i| {
        const source = T.identity(i + 1);
        if (scope.round.producerDecision(source) != .fallback) continue;
        unused[len] = source;
        len += 1;
    }
    try std.testing.expectEqual(unused.len, len);

    const source = unused[0];
    try std.testing.expect(try workshop.scheduler.outputFallback(T.allocator, source, workshop.now));
    workshop.scheduler.beginWarehouseDeparture(source, workshop.now);
    const entry = &workshop.entries[source.id - 1];
    try std.testing.expectEqual(.planks, entry.record.production.departOutput(true, 0, workshop.now));
    try workshop.scheduler.changed(T.allocator, T.world, source, entry, workshop.now);
    try workshop.scheduler.payerChanged(T.allocator, .point(entry.record.geometry.middle));
    workshop.scheduler.finishWarehouseDeparture(workshop.now, false);
    try std.testing.expect(scope.retained != null);
    try std.testing.expect(!workshop.scheduler.foodTurnRunnable(T.identity(5)));
    try std.testing.expect(!try workshop.scheduler.outputFallback(T.allocator, unused[1], workshop.now));
    try std.testing.expect(!try workshop.scheduler.inputFallback(T.allocator, T.identity(5), .planks, workshop.now));

    workshop.delayed_consumer = 0;
    const before = workshop.scheduler.stats.candidates;
    for (0..256) |_| {
        if (workshop.dense_starts == 2) break;
        try workshop.step();
    }
    try std.testing.expectEqual(2, workshop.dense_starts);
    try std.testing.expectEqual(before, workshop.scheduler.stats.candidates);
}

test "direct workbench scheduler reopens residual choices after a debit or a local stop" {
    const T = SchedulerTest;
    for ([_]bool{ true, false }) |debit| {
        var workshop: T = .{ .dense_funded = true, .older_consumer = 4, .depleted_after_first = if (debit) 2 else null };
        defer workshop.scheduler.deinit(T.allocator);
        try workshop.place(1, .{ 20, 40, 20 }, true);
        try workshop.place(2, .{ 38, 40, 20 }, true);
        try workshop.place(3, .{ 16, 82, 20 }, true);
        try workshop.place(4, .{ 14, 87, 20 }, false);
        try workshop.place(5, .{ 40, 40, 20 }, false);
        try workshop.place(6, .{ 70, 40, 20 }, false);
        for (0..1_000) |_| {
            if (workshop.dense_starts != 0) break;
            try workshop.step();
        }
        try std.testing.expectEqual(@as(?u64, 4), workshop.first_dense_consumer);
        const actor = &workshop.entries[1];
        if (!debit) {
            actor.record.phase = .stopped;
            try workshop.scheduler.changed(T.allocator, T.world, T.identity(2), actor, workshop.now);
        }
        for (0..2_000) |_| {
            if (workshop.dense_starts == 2) break;
            workshop.now.milliseconds += 1;
            try workshop.step();
        }
        try std.testing.expectEqual(2, workshop.dense_starts);
        try std.testing.expectEqual(1, workshop.entries[4].record.production.inbound.len);
        try std.testing.expectEqual(0, workshop.entries[5].record.production.inbound.len);
        try std.testing.expectEqual(1, actor.record.production.output.len);
    }
}

test "direct workbench wake retains a departure until a parked site's next ready cell is selected" {
    const T = SchedulerTest;
    var workshop: T = .{ .dense_funded = true, .site_selection_pending = true };
    defer workshop.scheduler.deinit(T.allocator);
    const site: Identity = .{ .world_session = 1, .kind = .construction, .id = 90, .lifetime = 90 };
    const candidate: SiteCandidate = .{
        .site = site,
        .cell_index = 0,
        .cell = .{ 50, 51, 20 },
        .bounds = .{ .min = .{ 50, 51, 20 }, .size = .{ 1, 1, 1 } },
        .material = .planks,
    };
    try workshop.scheduler.noteConstructionDemand(T.allocator, T.world, candidate);
    try workshop.place(1, .{ 49, 50, 20 }, true);
    try workshop.place(2, .{ 70, 50, 20 }, false);

    for (0..200) |_| try workshop.step();
    try std.testing.expect(workshop.site_wake_seen);
    try std.testing.expectEqual(0, workshop.scheduler.stats.starts);
    try std.testing.expect(!try workshop.scheduler.outputFallback(T.allocator, T.identity(1), workshop.now));

    try std.testing.expect(!try workshop.scheduler.constructionFallback(T.allocator, T.world, candidate, workshop.now));
    workshop.site_selection_pending = false;
    for (0..512) |_| {
        if (!workshop.scheduler.ready(workshop.now)) break;
        try workshop.step();
    } else return error.SearchDidNotFinish;
    try std.testing.expectEqual(1, workshop.site_starts);
    try std.testing.expectEqual(0, workshop.dense_starts);
}

test "direct workbench scheduler moves a dirty payer behind independent wakes" {
    const T = SchedulerTest;
    var workshop: T = .{};
    defer workshop.scheduler.deinit(T.allocator);
    try workshop.place(1, .{ 45, 40, 20 }, true);
    try workshop.place(2, .{ 810, 40, 20 }, true);
    const frequent: coverage.Shape = .point(.{ 46, 40, 20 });
    const distant: coverage.Shape = .point(.{ 810, 41, 20 });
    try workshop.scheduler.payerChanged(T.allocator, frequent);
    try workshop.scheduler.payerChanged(T.allocator, distant);
    for (0..64) |_| {
        try workshop.scheduler.payerChanged(T.allocator, frequent);
        try std.testing.expect(try workshop.scheduler.stepPayer(T.allocator));
        if (!workshop.scheduler.payer_pending.contains(distant)) break;
    }
    try std.testing.expect(!workshop.scheduler.payer_pending.contains(distant));
    try std.testing.expect(workshop.scheduler.payer_pending.contains(frequent));
    try std.testing.expectEqual(1, workshop.scheduler.payer_wakes.len);
}

test "direct workbench scheduler verifies a long connected workshop under distant churn" {
    const T = SchedulerTest;
    const chain_length = 86;
    const unrelated = chain_length + 1;
    var workshop: T = .{ .dense_funded = true };
    defer workshop.scheduler.deinit(T.allocator);
    for (0..chain_length) |i| {
        try workshop.place(i + 1, .{ @intCast(24 + 40 * i), 40, 20 }, i % 2 == 0);
    }
    try workshop.place(unrelated, .{ 400, 240, 20 }, true);

    var promoted = false;
    for (0..30_000) |i| {
        const distant = &workshop.entries[unrelated - 1];
        distant.record.phase = if (i % 2 == 0) .stopped else .enabled;
        try workshop.scheduler.changed(T.allocator, T.world, T.identity(unrelated), distant, workshop.now);
        try workshop.step();
        if (!promoted) {
            var scopes = workshop.scheduler.scopes.keyIterator();
            while (scopes.next()) |scope| if (scope.*.spatial_grid.level > 0) {
                try std.testing.expectEqual(1, scope.*.spatial_grid.axes);
                promoted = true;
                break;
            };
        }
        if (workshop.scheduler.stats.starts != 0) break;
    }
    try std.testing.expect(promoted);
    try std.testing.expectEqual(1, workshop.scheduler.stats.starts);
}

test "direct workbench scheduler opens only unmatched warehouse fallbacks during a food turn" {
    const T = SchedulerTest;
    var workshop: T = .{ .dense_funded = true, .delayed_consumer = 2 };
    defer workshop.scheduler.deinit(T.allocator);
    try workshop.place(1, .{ 40, 40, 20 }, true);
    try workshop.place(2, .{ 48, 40, 20 }, false);
    try workshop.place(3, .{ 70, 40, 20 }, false);
    for (0..256) |_| {
        if (workshop.scheduler.foodTurnRunnable(T.identity(2))) break;
        try workshop.step();
    }
    try std.testing.expect(workshop.scheduler.foodTurnRunnable(T.identity(2)));
    try std.testing.expect(try workshop.scheduler.inputFallback(T.allocator, T.identity(3), .planks, workshop.now));
    try std.testing.expect(!try workshop.scheduler.inputFallback(T.allocator, T.identity(2), .planks, workshop.now));
    try std.testing.expect(!try workshop.scheduler.outputFallback(T.allocator, T.identity(1), workshop.now));
    try std.testing.expectEqual(0, workshop.dense_starts);
}

test "direct workbench scheduler bounds a dense payment wake and advances a distant comparison" {
    const T = SchedulerTest;
    var workshop: T = .{};
    defer workshop.scheduler.deinit(T.allocator);

    for (0..T.count) |i| {
        const x: u32 = @intCast(i % 8);
        const y: u32 = @intCast(i / 8);
        try workshop.place(i + 1, .{ 40 + x, 40 + y, 20 }, true);
        try workshop.place(i + 1 + T.count, .{ 60 + x, 45 + y, 20 }, false);
    }
    try workshop.place(T.distant_id, .{ 800, 80, 20 }, true);
    try workshop.place(T.distant_id + 1, .{ 812, 90, 20 }, false);

    // Keep changing a dense, in-range input as the distant route discovers
    // and compares. Its local proof never inherits this region's revision.
    const changing_id = 2 * T.count;
    for (0..2_048) |i| {
        const changing = &workshop.entries[changing_id - 1];
        changing.record.phase = if (i % 2 == 0) .stopped else .enabled;
        try workshop.scheduler.changed(T.allocator, T.world, T.identity(changing_id), changing, workshop.now);
        try workshop.step();
        if (workshop.distant_starts != 0 and changing.record.phase == .enabled) break;
    }
    try std.testing.expectEqual(@as(usize, 1), workshop.distant_starts);
    for (0..16_000) |_| {
        if (!workshop.scheduler.ready(workshop.now)) break;
        try workshop.step();
    }
    try std.testing.expect(!workshop.scheduler.ready(workshop.now));
    try std.testing.expectEqual(@as(usize, 0), workshop.dense_starts);
    for (T.count..2 * T.count) |i| try std.testing.expect(workshop.shortages[i]);
    workshop.now = .{ .milliseconds = 90_000 };
    try std.testing.expect(!workshop.scheduler.ready(workshop.now));

    // The same payer change coalesces. An incremental scan visits each local
    // producer once, even though every producer can reach every ingredient.
    workshop.dense_funded = true;
    workshop.older_consumer = changing_id;
    const payer: coverage.Shape = .point(.{ 50, 40, 20 });
    for (0..T.count) |_| try workshop.scheduler.payerChanged(T.allocator, payer);
    for (0..40_000) |_| {
        if (workshop.dense_starts >= 2) break;
        try workshop.step();
    }
    try std.testing.expectEqual(@as(usize, 2), workshop.dense_starts);
    try std.testing.expectEqual(changing_id, workshop.first_dense_consumer);
    try std.testing.expectEqual(@as(u64, T.count), workshop.scheduler.stats.payer_references);
}
