//! Disposable construction opportunities, owned by the world executor. Targets
//! are discovered once and then wait for stock, physical neighbors, dependencies
//! or released places. Acceptance always uses the real paid job transaction.
const std = @import("std");
const runtime = @import("blueprint_runtime.zig");
const blueprint = @import("blueprint.zig");
const warehouses = @import("warehouse_state.zig");
const geometry = @import("supply_geometry.zig");
const jobs = @import("construction_jobs.zig");
const supply = @import("quarry_supply.zig");
pub const DirectCandidate = @import("direct_workbench_discovery.zig").SiteCandidate;
const Material = warehouses.BlockType;
const materials = std.meta.tags(Material);
const material_count = materials.len;
const Materials = std.StaticBitSet(material_count);
const nil = std.math.maxInt(u32);
const none = std.math.maxInt(u64);

fn materialIndex(material: Material) usize {
    inline for (materials, 0..) |value, index| if (material == value) return index;
    unreachable;
}

pub const Budget = struct { examinations: usize = 256, starts: usize = 16 };
pub const Stats = struct {
    idle: bool = true,
    examinations: u64 = 0,
    selector_examinations: u64 = 0,
    target_cells: u64 = 0,
    graph_pairs: u64 = 0,
    wake_visits: u64 = 0,
    attempts: u64 = 0,
    starts: u64 = 0,
    read_blocks: u64 = 0,
    capacity_blocks: u64 = 0,
    max_turn_examinations: usize = 0,
    max_turn_selector_examinations: usize = 0,
    max_turn_starts: usize = 0,
    stock_claimant_examinations: u64 = 0,
    stock_preference_examinations: u64 = 0,
};

pub const Attempt = union(enum) {
    accepted,
    changed,
    unsupported,
    claimed,
    no_source,
    no_slot,
    capacity,
    paused,
    direct_pending,
    stock_pending,
    stock_dispatched,
    stock_reselect,
    no_food,
    food_pending,
    read,
    retry: anyerror,
    failed: struct { dependency: u32, failure: anyerror },
    terminal: anyerror,
};
const Queue = struct { head: u64 = none, tail: u64 = none };
const OpportunityQueue = struct { head: u32 = nil, tail: u32 = nil };
const SiteQueue = struct { head: u32 = nil, tail: u32 = nil };
const Wait = enum { idle, ready, stock, support, claimed, read, retry, failed, terminal, done, food };
const Target = struct {
    index: u32,
    material: Material,
    wait: Wait = .idle,
    direct_support_confirmed: bool = false,
    previous: u64 = none,
    next: u64 = none,
    serial: u64 = 0,
    dependency: u32 = 0,
    failure: ?anyerror = null,
    opportunity_previous: u32 = nil,
    opportunity_next: u32 = nil,
    food_source_id: u64 = 0,
    food_source_lifetime: u64 = 0,
};
const Site = struct {
    identity: jobs.Identity,
    bounds: @import("extraction_zone.zig").Bounds,
    size: geometry.Cell,
    rotation: u2,
    targets: []Target,
    discovered: u32 = 0,
    ready: Queue = .{},
    stock: [material_count]Queue = @splat(.{}),
    food: [material_count]Queue = @splat(.{}),
    food_through: [material_count]u64 = @splat(0),
    food_awake: Materials = .empty,
    // Ready and stock-waiting targets share this second intrusive membership.
    // One material head represents a site, regardless of its number of cells.
    opportunities: [material_count]OpportunityQueue = @splat(.{}),
    pending_stock: ?struct { target_ref: u64, source: jobs.Identity } = null,
    direct_ref: u64 = none,
    direct_wait: bool = false,
    direct_stock_through: [material_count]u64 = @splat(0),
    direct_stock_awake: Materials = .empty,
    awake: Materials = .empty,
    material_cursor: usize = 0,
    discover_next: bool = true,
    full: bool = false,
    complete: bool = false,
    cleanup: u32 = 0,
    supply_cache: supply.Cache = .{},
    sources: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty,
    retired: bool = false,
    graph_cursor: usize = 0,
    graph_epoch: u64 = 0,
    graph_ready_stamp_ms: u64 = 0,
    graph_linked: bool = false,
    graph_previous: u32 = nil,
    graph_next: u32 = nil,
    queue: enum { idle, ready, capacity } = .idle,
    previous: u32 = nil,
    next: u32 = nil,
    serial: u64 = 0,
    ready_stamp_ms: u64 = 0,

    fn runnable(self: *const Site) bool {
        if (self.retired) return false;
        return (self.complete and self.targets.len != 0) or (!self.complete and !self.full and !self.direct_wait and
            (self.discovered < self.targets.len or self.ready.head != none or self.awake.count() != 0 or
                self.direct_stock_awake.count() != 0 or self.food_awake.count() != 0));
    }

    fn refreshDirectStock(self: *Site, material: usize) void {
        const head = self.stock[material].head;
        self.direct_stock_awake.setValue(material, head != none and
            self.targets[@as(u32, @truncate(head))].serial <= self.direct_stock_through[material]);
    }

    fn foodReady(self: *const Site, material: usize) bool {
        const head = self.food[material].head;
        return head != none and self.targets[@as(u32, @truncate(head))].serial <= self.food_through[material];
    }

    fn wakeFoodMaterial(self: *Site, material: usize, through: u64) void {
        if (self.food[material].head == none) return;
        self.food_through[material] = through;
        self.food_awake.set(material);
    }
};
const Source = struct {
    record: ?warehouses.Record = null,
    active_slot: u32 = nil,
    sites: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty,
    stock_links_revision: u64 = 0,
    linked_through: usize = 0,
    wake_cursor: usize = 0,
    wake_until: usize = 0,
    wake_again: bool = false,
    graph_next: bool = true,
    food_through: u64 = 0,
    queue: enum { idle, ready, retry } = .idle,
    previous: u32 = nil,
    next: u32 = nil,
    serial: u64 = 0,
    ready_stamp_ms: u64 = 0,

    fn available(self: *const Source) bool {
        const record = self.record orelse return false;
        // Active columns restrict replenishment, not use of present stock.
        return record.enabled and record.stock != 0;
    }
};
const Failed = struct {
    queue: Queue = .{},
    failure: anyerror,
    through: u64 = 0,
    active: bool = false,
    previous: u32 = nil,
    next: u32 = nil,
    reported: bool = false,
    failure_previous: u32 = nil,
    failure_next: u32 = nil,
};

pub const PreparedSite = Site;
pub const StockCandidate = struct { start: jobs.Start, target_ref: u64 };
pub const StockPreference = struct { preferred: bool, examinations: usize };
pub const StockPreferenceStep = union(enum) { pending, preferred: StockCandidate, rejected: StockCandidate };
const StockVerifier = struct {
    candidate: StockCandidate,
    geometry_revision: u64,
    material: Material,
    from: geometry.Center,
    distance: u128,
    cursor: usize = 0,
    invalidated: bool = false,
};
pub const StockQuery = struct { source: jobs.Identity, cursor: usize = 0 };
pub const StockStep = union(enum) { candidate: StockCandidate, skipped, done };
pub const Scheduler = struct {
    sites: std.ArrayList(Site) = .empty,
    by_site: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    free_sites: std.ArrayList(u32) = .empty,
    graph_sites: SiteQueue = .{},
    ready_sites: SiteQueue = .{},
    capacity_sites: SiteQueue = .{},
    capacity_through: u64 = 0,
    sources: []Source = &.{},
    by_source: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    free_sources: std.ArrayList(u32) = .empty,
    active_sources: std.ArrayList(u32) = .empty,
    source_epoch: u64 = 0,
    ready_sources: SiteQueue = .{},
    retry_sources: SiteQueue = .{},
    source_retry_through: u64 = 0,
    waiting: [2]Queue = @splat(.{}), // base reads, transient preparation failures
    wake_through: [2]u64 = @splat(0),
    wake_stamp_ms: u64 = 0,
    failed: std.AutoHashMapUnmanaged(u32, Failed) = .empty,
    failed_dependencies: SiteQueue = .{},
    terminal: Queue = .{},
    recovery: SiteQueue = .{},
    permanent_error: ?anyerror = null,
    serial: u64 = 0,
    stage: u3 = 0,
    ready_stamp_ms: u64 = 0,
    stats: Stats = .{},
    active_stock_candidate: ?StockCandidate = null,
    active_stock_candidate_fresh: bool = false,
    stock_verifier: ?StockVerifier = null,

    pub fn init(a: std.mem.Allocator, source_limit: usize) !Scheduler {
        var self: Scheduler = .{};
        errdefer self.deinit(a);
        self.sources = try a.alloc(Source, source_limit);
        @memset(self.sources, .{});
        try self.by_source.ensureTotalCapacity(a, @intCast(source_limit));
        try self.free_sources.ensureTotalCapacity(a, source_limit);
        try self.active_sources.ensureTotalCapacity(a, source_limit);
        var index = source_limit;
        while (index != 0) {
            index -= 1;
            self.free_sources.appendAssumeCapacity(@intCast(index));
        }
        return self;
    }

    pub fn deinit(self: *Scheduler, a: std.mem.Allocator) void {
        for (self.sites.items) |*site| {
            a.free(site.targets);
            site.supply_cache.deinit(a);
            site.sources.deinit(a);
        }
        self.sites.deinit(a);
        self.by_site.deinit(a);
        self.free_sites.deinit(a);
        for (self.sources) |*source| source.sites.deinit(a);
        a.free(self.sources);
        self.by_source.deinit(a);
        self.free_sources.deinit(a);
        self.active_sources.deinit(a);
        self.failed.deinit(a);
        self.* = .{};
    }

    /// Reserve before publishing a blueprint. The array is initialized one
    /// target per scheduler examination, without a synchronous whole-site walk.
    pub fn prepareSite(self: *Scheduler, a: std.mem.Allocator, identity: jobs.Identity, instance: runtime.Instance, definition: blueprint.Definition) !PreparedSite {
        try self.sites.ensureUnusedCapacity(a, 1);
        try self.by_site.ensureUnusedCapacity(a, 1);
        try self.free_sites.ensureTotalCapacity(a, self.sites.items.len + 1);
        return .{
            .identity = identity,
            .bounds = .{ .min = instance.origin, .size = blueprint.rotatedSize(definition.size, instance.rotation) },
            .size = definition.size,
            .rotation = instance.rotation,
            .targets = try a.alloc(Target, instance.target_indices.len),
        };
    }

    pub fn discardPrepared(a: std.mem.Allocator, prepared: PreparedSite) void {
        a.free(prepared.targets);
    }

    pub fn addSite(self: *Scheduler, prepared: PreparedSite) void {
        const slot = self.free_sites.pop() orelse slot: {
            const index: u32 = @intCast(self.sites.items.len);
            self.sites.appendAssumeCapacity(prepared);
            break :slot index;
        };
        self.sites.items[slot] = prepared;
        self.sites.items[slot].graph_epoch = self.source_epoch;
        self.by_site.putAssumeCapacityNoClobber(prepared.identity.id, slot);
        self.moveSite(slot, .ready);
        if (self.by_source.count() != 0) self.linkGraphSite(slot, true);
    }

    pub fn warehouseChanged(self: *Scheduler, record: warehouses.Record) void {
        if (self.sources.len == 0) return; // Explicit authority fixtures.
        const slot = self.by_source.get(record.identity.id) orelse slot: {
            const free = self.free_sources.pop().?;
            self.by_source.putAssumeCapacityNoClobber(record.identity.id, free);
            self.sources[free].active_slot = @intCast(self.active_sources.items.len);
            self.active_sources.appendAssumeCapacity(free);
            self.source_epoch +|= 1;
            break :slot free;
        };
        const source = &self.sources[slot];
        const before = source.record;
        const was_available = source.available();
        source.record = record;
        self.stockSourceChanged(record);
        if (before == null or !before.?.identity.eql(record.identity) or !std.meta.eql(before.?.geometry, record.geometry)) {
            if (source.sites.count() != 0) source.stock_links_revision +%= 1;
            source.sites.clearRetainingCapacity();
            source.linked_through = 0;
            source.wake_cursor = 0;
            source.wake_until = 0;
            source.wake_again = false;
            source.food_through = 0;
        }
        if (source.available() and (!was_available or before.?.material != record.material or record.stock > before.?.stock)) {
            if (source.wake_cursor < source.wake_until) source.wake_again = true else {
                source.wake_cursor = 0;
                source.wake_until = source.sites.count();
            }
        }
        if (source.linked_through < self.sites.items.len or source.wake_cursor < source.wake_until) self.moveSource(slot, .ready);
    }

    pub fn warehouseRemoved(self: *Scheduler, identity: jobs.Identity) void {
        const slot = self.by_source.get(identity.id) orelse return;
        if (!self.sources[slot].record.?.identity.eql(identity)) return;
        if (self.stock_verifier) |*verifier| if (verifier.candidate.start.source.eql(identity)) {
            verifier.invalidated = true;
        };
        self.moveSource(slot, .idle);
        self.sources[slot].record = null;
        const active_slot = self.sources[slot].active_slot;
        _ = self.active_sources.swapRemove(active_slot);
        if (active_slot < self.active_sources.items.len) self.sources[self.active_sources.items[active_slot]].active_slot = active_slot;
        self.sources[slot].active_slot = nil;
        self.source_epoch +|= 1;
        _ = self.by_source.remove(identity.id);
        self.free_sources.appendAssumeCapacity(slot);
    }

    /// Borrow the already discovered source/site links. No geometry or target
    /// discovery is performed here, including while physical stock is zero.
    pub fn stockClaimants(_: *const Scheduler, source: jobs.Identity) StockQuery {
        return .{ .source = source };
    }

    pub fn hasStockSites(self: *const Scheduler, identity: jobs.Identity) bool {
        const slot = self.by_source.get(identity.id) orelse return false;
        const source = &self.sources[slot];
        return source.record != null and source.record.?.identity.eql(identity) and source.sites.count() != 0;
    }

    pub fn stockSpan(self: *const Scheduler, identity: jobs.Identity) usize {
        const slot = self.by_source.get(identity.id) orelse return 0;
        const source = &self.sources[slot];
        return if (source.record != null and source.record.?.identity.eql(identity)) source.sites.count() else 0;
    }

    /// Append-only discovery leaves paused positions valid. A surviving entry
    /// moved by compaction, or a clear, requires only this source's temporary
    /// construction walk to revisit its prefix.
    pub fn stockLinksRevision(self: *const Scheduler, identity: jobs.Identity) u64 {
        const slot = self.by_source.get(identity.id) orelse return 0;
        const source = &self.sources[slot];
        return if (source.record != null and source.record.?.identity.eql(identity)) source.stock_links_revision else 0;
    }

    pub fn stockPosition(self: *const Scheduler, identity: jobs.Identity, object: jobs.Identity) ?usize {
        const source_slot = self.by_source.get(identity.id) orelse return null;
        const source = &self.sources[source_slot];
        if (source.record == null or !source.record.?.identity.eql(identity)) return null;
        const site_slot = self.by_site.get(object.id) orelse return null;
        if (!self.sites.items[site_slot].identity.eql(object)) return null;
        const position = source.sites.getIndex(site_slot) orelse return null;
        return if (source.sites.values()[position] == object.id) position else null;
    }

    /// A fresh ordinary selection can dispatch directly when its own site is
    /// the only known geometric overlap and no requester competes for stock.
    pub fn soleStockSite(self: *const Scheduler, identity: jobs.Identity, site: jobs.Identity) bool {
        const slot = self.by_source.get(identity.id) orelse return false;
        const source = &self.sources[slot];
        if (source.record == null or !source.record.?.identity.eql(identity)) return false;
        if (source.sites.count() == 0) return true; // The active callback is its known opportunity.
        if (source.sites.count() != 1) return false;
        const linked = &self.sites.items[source.sites.keys()[0]];
        return linked.identity.eql(site) and source.sites.values()[0] == site.id;
    }

    /// The active callback is already a known opportunity even before its
    /// resumable reverse geometry link has been published.
    pub fn stockCandidate(self: *const Scheduler, start: jobs.Start) ?StockCandidate {
        const candidate = self.active_stock_candidate orelse return null;
        return if (std.meta.eql(candidate.start, start)) candidate else null;
    }

    pub fn stockCandidateFresh(self: *const Scheduler, start: jobs.Start) bool {
        return self.active_stock_candidate_fresh and self.stockCandidate(start) != null;
    }

    pub fn allowsStockTarget(self: *const Scheduler, identity: jobs.Identity, index: u32) bool {
        const slot = self.by_site.get(identity.id) orelse return true;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity) or site.direct_ref == none) return true;
        return !site.direct_wait and site.targets[@as(u32, @truncate(site.direct_ref))].index == index;
    }

    pub fn hasDirectFallback(self: *const Scheduler, identity: jobs.Identity, index: u32) bool {
        const slot = self.by_site.get(identity.id) orelse return false;
        const site = &self.sites.items[slot];
        return site.identity.eql(identity) and site.direct_ref != none and !site.direct_wait and
            site.targets[@as(u32, @truncate(site.direct_ref))].index == index;
    }

    pub fn selectedDirectTarget(self: *const Scheduler, identity: jobs.Identity, index: u32) bool {
        const slot = self.by_site.get(identity.id) orelse return false;
        const site = &self.sites.items[slot];
        const ref = site.direct_ref;
        if (!site.identity.eql(identity) or site.complete or ref == none or site.ready.head != ref) return false;
        const entry = site.targets[@as(u32, @truncate(ref))];
        return entry.index == index and entry.wait == .ready;
    }

    pub fn stockDirectCandidate(self: *const Scheduler, state: *const runtime.State, identity: jobs.Identity, index: u32) ?DirectCandidate {
        const slot = self.by_site.get(identity.id) orelse return null;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity) or site.complete or site.retired or site.full) return null;
        const instance = state.instances.get(identity.id) orelse return null;
        const definition = state.definitions.get(instance.definition_id) orelse return null;
        if (index >= definition.definition.cells.len) return null;
        const material = definition.definition.cells[index];
        if (material == .none) return null;
        const cell = runtime.worldCell(state.layout.?, site.bounds.min, site.size, site.rotation, blueprint.cellAtIndex(site.size, index)) orelse return null;
        return .{ .site = identity, .cell_index = index, .cell = cell, .bounds = site.bounds, .material = material };
    }

    pub fn readyDirectCandidate(self: *const Scheduler, state: *const runtime.State, identity: jobs.Identity) ?DirectCandidate {
        const slot = self.by_site.get(identity.id) orelse return null;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity) or site.ready.head == none) return null;
        const entry = site.targets[@as(u32, @truncate(site.ready.head))];
        return self.stockDirectCandidate(state, identity, entry.index);
    }

    pub fn wakeDirect(self: *Scheduler, identity: jobs.Identity) void {
        const slot = self.by_site.get(identity.id) orelse return;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity) or !site.direct_wait) return;
        site.direct_wait = false;
        self.refreshSite(slot);
    }

    pub fn wakeDirectMaterial(self: *Scheduler, identity: jobs.Identity, material: Material) bool {
        const slot = self.by_site.get(identity.id) orelse return false;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity) or site.complete or site.retired) return false;
        const index = materialIndex(material);
        if (site.stock[index].head == none and site.food[index].head == none) return false;
        // Each target in this stock queue can be tried once for this wake.
        // A per-cell food or route failure returns behind the original waiters.
        site.direct_stock_through[index] = self.serial;
        site.refreshDirectStock(index);
        site.wakeFoodMaterial(index, self.serial);
        self.refreshSite(slot);
        return true;
    }

    /// A producer's wake can intersect the interval between releasing a
    /// stock wait and selecting the ready head. Give that selection its turn
    /// before issuing a verdict for the producer. An already selected cell
    /// participates in matching, and an earlier ready cell keeps its place.
    pub fn directMaterialSelectionPending(self: *const Scheduler, identity: jobs.Identity, material: Material) bool {
        const slot = self.by_site.get(identity.id) orelse return false;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity) or site.complete or site.retired or site.full or site.queue == .capacity or site.direct_ref != none) return false;
        if (site.ready.head != none) return site.targets[@as(u32, @truncate(site.ready.head))].material == material;
        const index = materialIndex(material);
        return site.awake.isSet(index) or site.direct_stock_awake.isSet(index) or site.food_awake.isSet(index);
    }

    pub fn applyDirectAttempt(self: *Scheduler, a: std.mem.Allocator, identity: jobs.Identity, index: u32, source: jobs.Identity, result: Attempt) Attempt {
        const slot = self.by_site.get(identity.id) orelse return .changed;
        const site = &self.sites.items[slot];
        const ref = site.direct_ref;
        if (!site.identity.eql(identity) or ref == none or self.target(ref).index != index or self.target(ref).wait != .ready) return .changed;
        switch (result) {
            .no_food, .no_source, .food_pending, .capacity, .paused, .retry => return result,
            .accepted => self.moveTarget(ref, .claimed),
            else => {},
        }
        site.direct_wait = false;
        site.direct_ref = none;
        const applied = if (result == .accepted) result else self.applyAttempt(a, ref, source, result);
        self.refreshSite(slot);
        return applied;
    }

    /// Each step examines at most one retained overlap and one target head.
    /// Physical support/read checks remain the ordinary admission's job; their
    /// result parks that target through applyStockAttempt before trying another.
    pub fn stepStockClaimant(self: *Scheduler, storage: *const warehouses.State, query: *StockQuery) StockStep {
        const source_slot = self.by_source.get(query.source.id) orelse return .done;
        const source = &self.sources[source_slot];
        const record = source.record orelse return .done;
        if (!record.identity.eql(query.source) or !record.enabled) return .done;
        if (query.cursor >= source.sites.count()) return .done;
        self.stats.stock_claimant_examinations +|= 1;
        const slot = source.sites.keys()[query.cursor];
        const id = source.sites.values()[query.cursor];
        query.cursor += 1;
        const site = &self.sites.items[slot];
        if (site.identity.id != id or site.complete or site.retired or site.full or site.queue == .capacity or
            storage.construction_work.count(site.identity) >= jobs.slotLimit(site.size)) return .skipped;
        const material = materialIndex(record.material);
        const ordinal = site.opportunities[material].head;
        // A local food wake makes the retained queue head eligible for this
        // source's rotation before its own site turn moves it to ready.
        const food_head = site.food[material].head;
        const ref = if (ordinal != nil)
            (@as(u64, slot) << 32) | ordinal
        else if (food_head != none and self.target(food_head).serial <= @max(site.food_through[material], source.food_through))
            food_head
        else
            return .skipped;
        const index = self.target(ref).index;
        if (!self.allowsStockTarget(site.identity, index)) return .skipped;
        return .{ .candidate = .{ .start = .{ .id = storage.delivery_state.next_id, .source = record.identity, .site = site.identity, .cell_index = index }, .target_ref = ref } };
    }

    /// Arbitration can admit a different known object while an ordinary
    /// scheduler callback is active. Reuse the same target parking rules and
    /// validate its borrowed token in constant time before touching the queues.
    pub fn applyStockAttempt(self: *Scheduler, a: std.mem.Allocator, candidate: StockCandidate, result: Attempt) Attempt {
        const slot: u32 = @intCast(candidate.target_ref >> 32);
        const ordinal: u32 = @truncate(candidate.target_ref);
        if (slot >= self.sites.items.len) return result;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(candidate.start.site) or ordinal >= site.discovered or site.targets[ordinal].index != candidate.start.cell_index) return result;
        self.stats.attempts +|= 1;
        const applied = self.applyAttempt(a, candidate.target_ref, candidate.start.source, result);
        if (result != .capacity) self.refreshSite(slot);
        return applied;
    }

    fn stockCandidateReady(self: *Scheduler, storage: *const warehouses.State, candidate: StockCandidate) bool {
        const slot: u32 = @intCast(candidate.target_ref >> 32);
        const ordinal: u32 = @truncate(candidate.target_ref);
        if (slot >= self.sites.items.len) return false;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(candidate.start.site) or ordinal >= site.discovered or site.targets[ordinal].index != candidate.start.cell_index or
            site.complete or site.retired or site.full or site.queue == .capacity or
            storage.construction_work.count(site.identity) >= jobs.slotLimit(site.size)) return false;
        const entry = &site.targets[ordinal];
        if (entry.wait != .ready and entry.wait != .stock) {
            const source_slot = self.by_source.get(candidate.start.source.id) orelse return false;
            const through = @max(site.food_through[materialIndex(entry.material)], self.sources[source_slot].food_through);
            if (entry.wait != .food or entry.serial > through) return false;
        }
        const source = storage.get(candidate.start.source) orelse return false;
        if (!source.enabled or source.stock == 0 or source.material != entry.material or
            !geometry.inSupplyRange(storage.world_size, site.bounds, source.geometry)) return false;
        const cache = &site.supply_cache;
        return cache.warehouse_owner == storage and cache.world_session == storage.world_session and
            cache.geometry_revision == storage.geometry_revision and std.meta.eql(cache.world_size, storage.world_size);
    }

    fn stockSourceChanged(self: *Scheduler, record: warehouses.Record) void {
        const verifier = if (self.stock_verifier) |*value| value else return;
        if (record.identity.eql(verifier.candidate.start.source)) {
            if (!record.enabled or record.stock == 0 or record.material != verifier.material) verifier.invalidated = true;
            return;
        }
        const slot: u32 = @intCast(verifier.candidate.target_ref >> 32);
        if (slot >= self.sites.items.len) {
            verifier.invalidated = true;
            return;
        }
        const site = &self.sites.items[slot];
        if (!site.identity.eql(verifier.candidate.start.site) or site.retired or site.complete or site.supply_cache.world_size[0] == 0) {
            verifier.invalidated = true;
            return;
        }
        if (!record.enabled or record.stock == 0 or record.material != verifier.material or
            !geometry.inSupplyRange(site.supply_cache.world_size, site.bounds, record.geometry)) return;
        const distance = geometry.distanceSquared(site.supply_cache.world_size[0], verifier.from, geometry.warehouseCenter(site.supply_cache.world_size[0], record.geometry));
        if (distance < verifier.distance or (distance == verifier.distance and warehouses.balance.identityLess(record.identity, verifier.candidate.start.source))) verifier.invalidated = true;
    }

    /// A caller can finish another source's chosen candidate. The executor
    /// consumes that verdict immediately, so a quiet owner never holds this
    /// shared verifier. Each call visits at most one already known supplier.
    pub fn stepStockSourcePreferred(self: *Scheduler, _: std.mem.Allocator, storage: *const warehouses.State, candidate: StockCandidate) StockPreferenceStep {
        if (self.stock_verifier == null) {
            if (!self.stockCandidateReady(storage, candidate)) return .{ .rejected = candidate };
            const site = &self.sites.items[@intCast(candidate.target_ref >> 32)];
            const offset = blueprint.rotatedCell(site.size, blueprint.cellAtIndex(site.size, candidate.start.cell_index), site.rotation);
            const cell: geometry.Cell = .{ @intCast((@as(u64, site.bounds.min[0]) + offset[0]) % storage.world_size[0]), site.bounds.min[1] + offset[1], site.bounds.min[2] + offset[2] };
            const from = geometry.cellCenter(cell);
            const source = storage.get(candidate.start.source).?;
            self.stock_verifier = .{ .candidate = candidate, .geometry_revision = storage.geometry_revision, .material = source.material, .from = from, .distance = geometry.distanceSquared(storage.world_size[0], from, geometry.warehouseCenter(storage.world_size[0], source.geometry)) };
        }
        const verifier = &self.stock_verifier.?;
        const chosen = verifier.candidate;
        if (verifier.invalidated or verifier.geometry_revision != storage.geometry_revision or !self.stockCandidateReady(storage, chosen)) {
            self.stock_verifier = null;
            return .{ .rejected = chosen };
        }
        const site = &self.sites.items[@intCast(chosen.target_ref >> 32)];
        if (verifier.cursor == site.supply_cache.candidates.items.len) {
            self.stock_verifier = null;
            return .{ .preferred = chosen };
        }
        const peer = site.supply_cache.candidates.items[verifier.cursor];
        verifier.cursor += 1;
        self.stats.stock_preference_examinations +|= 1;
        if (storage.get(peer.identity)) |record| self.stockSourceChanged(record);
        return .pending;
    }

    // Test convenience: production always consumes one resumable step.
    fn stockSourcePreferred(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, candidate: StockCandidate) StockPreference {
        std.debug.assert(@import("builtin").is_test);
        const before = self.stats.stock_preference_examinations;
        while (true) switch (self.stepStockSourcePreferred(a, storage, candidate)) {
            .pending => {},
            .preferred => return .{ .preferred = true, .examinations = @intCast(self.stats.stock_preference_examinations - before) },
            .rejected => return .{ .preferred = false, .examinations = @intCast(self.stats.stock_preference_examinations - before) },
        };
    }

    fn target(self: *Scheduler, ref: u64) *Target {
        return &self.sites.items[@intCast(ref >> 32)].targets[@as(u32, @truncate(ref))];
    }

    fn queueFor(self: *Scheduler, ref: u64) ?*Queue {
        const entry = self.target(ref);
        const site = &self.sites.items[@intCast(ref >> 32)];
        return switch (entry.wait) {
            .ready => &site.ready,
            .stock => &site.stock[materialIndex(entry.material)],
            .food => &site.food[materialIndex(entry.material)],
            .read => &self.waiting[0],
            .retry => &self.waiting[1],
            .failed => &self.failed.getPtr(entry.dependency).?.queue,
            .terminal => &self.terminal,
            else => null,
        };
    }

    fn moveTarget(self: *Scheduler, ref: u64, wait: Wait) void {
        const entry = self.target(ref);
        const site = &self.sites.items[@intCast(ref >> 32)];
        const ordinal: u32 = @truncate(ref);
        const material = materialIndex(entry.material);
        if (site.direct_ref == ref and wait != .ready) site.direct_wait = false;
        const opportunity = &site.opportunities[material];
        if (entry.wait == .ready or entry.wait == .stock) {
            if (entry.opportunity_previous != nil) site.targets[entry.opportunity_previous].opportunity_next = entry.opportunity_next else opportunity.head = entry.opportunity_next;
            if (entry.opportunity_next != nil) site.targets[entry.opportunity_next].opportunity_previous = entry.opportunity_previous else opportunity.tail = entry.opportunity_previous;
        }
        entry.opportunity_previous = nil;
        entry.opportunity_next = nil;
        const was_failed = entry.wait == .failed;
        const was_food = entry.wait == .food;
        const was_stock = entry.wait == .stock;
        if (self.queueFor(ref)) |queue| {
            if (entry.previous != none) self.target(entry.previous).next = entry.next else queue.head = entry.next;
            if (entry.next != none) self.target(entry.next).previous = entry.previous else queue.tail = entry.previous;
        }
        if (was_failed and self.failed.getPtr(entry.dependency).?.queue.head == none) self.reportDependency(entry.dependency, false);
        entry.wait = wait;
        if (wait != .food) entry.food_source_id = 0;
        entry.previous = none;
        entry.next = none;
        if (self.queueFor(ref)) |queue| {
            entry.previous = queue.tail;
            if (queue.tail != none) self.target(queue.tail).next = ref else queue.head = ref;
            queue.tail = ref;
        }
        if (wait == .ready or wait == .stock) {
            entry.opportunity_previous = opportunity.tail;
            if (opportunity.tail != nil) site.targets[opportunity.tail].opportunity_next = ordinal else opportunity.head = ordinal;
            opportunity.tail = ordinal;
        }
        if (wait == .failed) self.reportDependency(entry.dependency, true);
        if (was_failed and wait == .done) {
            if (self.failed.getPtr(entry.dependency)) |dependency| if (!dependency.active and dependency.queue.head == none) {
                _ = self.failed.remove(entry.dependency);
            };
        }
        self.refreshPermanentError();
        if (wait == .read or wait == .retry or wait == .failed or wait == .food or wait == .stock) {
            self.serial +|= 1;
            entry.serial = self.serial;
        }
        if (was_food or wait == .food) site.food_awake.setValue(material, site.foodReady(material));
        if (was_stock or wait == .stock) site.refreshDirectStock(material);
    }

    /// The immutable per-chunk target indexes locate a discovered entry without
    /// a site scan. Undiscovered cells already have an initial processing turn.
    fn reference(self: *const Scheduler, instance: runtime.Instance, index: u32, chunk: u32) ?u64 {
        const slot = self.by_site.get(instance.id) orelse return null;
        const site = &self.sites.items[slot];
        if (site.complete) return null;
        const group = instance.target_groups[instance.groupIndex(chunk) orelse return null];
        const indices = instance.targetsOfGroup(group);
        const local = std.sort.binarySearch(u32, indices, index, struct {
            fn compare(key: u32, value: u32) std.math.Order {
                return std.math.order(key, value);
            }
        }.compare) orelse return null;
        const ordinal: u32 = group.first + @as(u32, @intCast(local));
        if (ordinal >= site.discovered) return null;
        return (@as(u64, slot) << 32) | ordinal;
    }

    pub fn neighborChanged(self: *Scheduler, instance: runtime.Instance, index: u32, chunk: u32) void {
        const ref = self.reference(instance, index, chunk) orelse return;
        const entry = self.target(ref);
        const parked_direct = entry.wait == .stock and entry.direct_support_confirmed;
        entry.direct_support_confirmed = false;
        if (entry.wait != .support and entry.wait != .food and !parked_direct) return;
        self.moveTarget(ref, .ready);
        self.refreshSite(@intCast(ref >> 32));
    }

    /// A direct comparison may park a supported target while later cells
    /// get their turns. The proof stays with that cell until its support changes.
    pub fn targetHasDirectSupport(self: *const Scheduler, instance: runtime.Instance, index: u32, chunk: u32) bool {
        const ref = self.reference(instance, index, chunk) orelse return false;
        const entry = &self.sites.items[@intCast(ref >> 32)].targets[@as(u32, @truncate(ref))];
        return entry.direct_support_confirmed and switch (entry.wait) {
            .ready, .stock, .food => true,
            else => false,
        };
    }

    pub fn targetWaitingForFood(self: *const Scheduler, instance: runtime.Instance, index: u32, chunk: u32) bool {
        const ref = self.reference(instance, index, chunk) orelse return false;
        return self.sites.items[@intCast(ref >> 32)].targets[@as(u32, @truncate(ref))].wait == .food;
    }

    pub const DirectFoodPayers = std.EnumMap(Material, u64);
    pub const FoodWaitCursor = struct {
        material: usize = 0,
        next: u64 = none,
        serial: u64 = 0,
        stock: bool = false,
    };
    pub const FoodWaitCandidate = struct {
        index: u32,
        material: Material,
        warehouse: ?jobs.Identity,
        workbench: ?jobs.Identity,
    };
    pub const FoodWaitStep = union(enum) { pending, done, candidate: FoodWaitCandidate };

    /// Find another real shortage when the selected target no longer waits.
    /// Each step reads at most one entry from a material's existing wait queues.
    pub fn stepFoodWait(self: *const Scheduler, object: jobs.Identity, cursor: *FoodWaitCursor, payers: ?*const DirectFoodPayers) FoodWaitStep {
        const slot = self.by_site.get(object.id) orelse return .done;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(object) or site.complete) return .done;
        if (cursor.material >= material_count) {
            if (cursor.stock or payers == null) return .done;
            cursor.stock = true;
            cursor.material = 0;
        }
        const payer = if (payers) |known| known.get(materials[cursor.material]) else null;
        if (cursor.stock and payer == null) {
            cursor.material += 1;
            cursor.next = none;
            return .pending;
        }
        const wait: Wait = if (cursor.stock) .stock else .food;
        const head = if (cursor.stock) site.stock[cursor.material].head else site.food[cursor.material].head;
        const ref = if (cursor.next != none) current: {
            const saved = site.targets[@as(u32, @truncate(cursor.next))];
            if (saved.wait == wait and saved.serial == cursor.serial) break :current cursor.next;
            break :current head;
        } else head;
        if (ref == none) {
            cursor.material += 1;
            cursor.next = none;
            return .pending;
        }
        const target_entry = site.targets[@as(u32, @truncate(ref))];
        cursor.next = target_entry.next;
        if (cursor.next != none) {
            cursor.serial = site.targets[@as(u32, @truncate(cursor.next))].serial;
        } else cursor.material += 1;
        const warehouse: ?jobs.Identity = if (wait == .food and target_entry.food_source_id != 0)
            .{ .world_session = object.world_session, .kind = .warehouse, .id = target_entry.food_source_id, .lifetime = target_entry.food_source_lifetime }
        else
            null;
        const workbench: ?jobs.Identity = if (target_entry.direct_support_confirmed and payer != null)
            .{ .world_session = object.world_session, .kind = .workbench, .id = payer.?, .lifetime = payer.? }
        else
            null;
        if (warehouse == null and workbench == null) return .pending;
        return .{ .candidate = .{
            .index = target_entry.index,
            .material = target_entry.material,
            .warehouse = warehouse,
            .workbench = workbench,
        } };
    }

    pub fn targetChanged(self: *Scheduler, instance: runtime.Instance, index: u32, chunk: u32, fulfilled: bool) void {
        const ref = self.reference(instance, index, chunk) orelse return;
        const entry = self.target(ref);
        entry.direct_support_confirmed = false;
        if (!fulfilled and (entry.wait == .failed or entry.wait == .terminal)) return;
        self.moveTarget(ref, if (fulfilled) .done else .ready);
        self.refreshSite(@intCast(ref >> 32));
    }

    pub fn releaseSite(self: *Scheduler, id: u64, complete: bool) void {
        const slot = self.by_site.get(id) orelse return;
        self.sites.items[slot].full = false;
        self.sites.items[slot].complete = complete;
        if (complete) self.moveSite(slot, .idle);
        self.refreshSite(slot);
    }

    pub fn wakeReads(self: *Scheduler) void {
        self.wake_through[0] = self.serial;
        self.wake_stamp_ms = self.ready_stamp_ms;
    }
    pub fn retryFailures(self: *Scheduler) void {
        self.wake_through[1] = self.serial;
        self.source_retry_through = self.serial;
        self.wake_stamp_ms = self.ready_stamp_ms;
    }
    pub fn wakeCapacity(self: *Scheduler) void {
        self.capacity_through = self.serial;
        self.wake_stamp_ms = self.ready_stamp_ms;
    }
    pub fn wakeFood(self: *Scheduler, identity: jobs.Identity) void {
        const slot = self.by_site.get(identity.id) orelse return;
        const site = &self.sites.items[slot];
        if (!site.identity.eql(identity)) return;
        for (0..material_count) |material| site.wakeFoodMaterial(material, self.serial);
        self.refreshSite(slot);
    }

    pub fn foodStockChanged(self: *Scheduler, source: jobs.Identity) void {
        if (self.by_source.get(source.id)) |slot| {
            const entry = &self.sources[slot];
            if (entry.record != null and entry.record.?.identity.eql(source)) entry.food_through = self.serial;
        }
        if (self.stock_verifier) |verifier| {
            if (verifier.candidate.start.source.eql(source)) self.stock_verifier = null;
        }
    }

    pub fn foodTurnRunnable(self: *const Scheduler, identity: jobs.Identity) bool {
        const slot = self.by_site.get(identity.id) orelse return false;
        const site = &self.sites.items[slot];
        return site.identity.eql(identity) and !site.complete and site.queue != .capacity and site.runnable();
    }
    pub fn recoverDependency(self: *Scheduler, id: u32) void {
        const entry = self.failed.getPtr(id) orelse return;
        entry.through = self.serial;
        if (entry.active or entry.queue.head == none) return;
        entry.active = true;
        entry.previous = self.recovery.tail;
        entry.next = nil;
        if (self.recovery.tail != nil) self.failed.getPtr(self.recovery.tail).?.next = id else self.recovery.head = id;
        self.recovery.tail = id;
        self.wake_stamp_ms = self.ready_stamp_ms;
    }
    pub fn currentError(self: *const Scheduler) ?anyerror {
        if (self.permanent_error) |failure| return failure;
        const ref = self.waiting[1].head;
        return if (ref != none) self.sites.items[@intCast(ref >> 32)].targets[@as(u32, @truncate(ref))].failure else null;
    }

    fn waitingReady(self: *const Scheduler, reason: usize) bool {
        const ref = self.waiting[reason].head;
        if (ref == none) return false;
        const entry = self.sites.items[@intCast(ref >> 32)].targets[@as(u32, @truncate(ref))];
        return entry.serial <= self.wake_through[reason];
    }
    fn capacityReady(self: *const Scheduler) bool {
        return self.capacity_sites.head != nil and self.sites.items[self.capacity_sites.head].serial <= self.capacity_through;
    }
    fn sourceRetryReady(self: *const Scheduler) bool {
        return self.retry_sources.head != nil and self.sources[self.retry_sources.head].serial <= self.source_retry_through;
    }
    pub fn ready(self: *const Scheduler) bool {
        return self.graph_sites.head != nil or self.ready_sources.head != nil or self.ready_sites.head != nil or
            self.waitingReady(0) or self.waitingReady(1) or self.capacityReady() or self.sourceRetryReady() or self.recovery.head != nil;
    }
    pub fn oldestReadyStamp(self: *const Scheduler) ?u64 {
        var stamp: ?u64 = null;
        if (self.graph_sites.head != nil) stamp = self.sites.items[self.graph_sites.head].graph_ready_stamp_ms;
        if (self.ready_sites.head != nil) {
            const site_stamp = self.sites.items[self.ready_sites.head].ready_stamp_ms;
            stamp = @min(stamp orelse site_stamp, site_stamp);
        }
        if (self.ready_sources.head != nil) {
            const source_stamp = self.sources[self.ready_sources.head].ready_stamp_ms;
            stamp = @min(stamp orelse source_stamp, source_stamp);
        }
        if (self.waitingReady(0) or self.waitingReady(1) or self.capacityReady() or self.sourceRetryReady() or self.recovery.head != nil)
            stamp = @min(stamp orelse self.wake_stamp_ms, self.wake_stamp_ms);
        return stamp;
    }

    pub fn run(self: *Scheduler, a: std.mem.Allocator, state: *const runtime.State, storage: *const warehouses.State, budget: Budget, context: anytype, comptime start: anytype) bool {
        return self.runWithDirect(a, state, storage, budget, context, start, void);
    }

    pub fn runWithDirect(self: *Scheduler, a: std.mem.Allocator, state: *const runtime.State, storage: *const warehouses.State, budget: Budget, context: anytype, comptime start: anytype, comptime Direct: type) bool {
        var examinations: usize = 0;
        var selector_examinations: usize = 0;
        var starts: usize = 0;
        var retry = false;
        var empty_stages: u8 = 0;
        // Exact nearest selection is atomic. Charge its actual visits and yield
        // after a large lookup; a turn can exceed its visit allowance by at most
        // that one lookup, rather than repeating it for every remaining start.
        while (examinations < budget.examinations -| selector_examinations and empty_stages < 5) {
            const stage = self.stage;
            self.stage = (self.stage + 1) % 5;
            var progressed = false;
            switch (stage) {
                0 => if (self.graph_sites.head != nil) {
                    const slot = self.graph_sites.head;
                    const site = &self.sites.items[slot];
                    self.linkGraphSite(slot, false);
                    if (!site.complete and site.graph_cursor < self.active_sources.items.len) {
                        const source_slot = self.active_sources.items[site.graph_cursor];
                        self.linkPair(a, storage.world_size, source_slot, slot) catch {
                            // The source's bounded retry pass repairs this edge.
                            self.sources[source_slot].linked_through = @min(self.sources[source_slot].linked_through, slot);
                            self.moveSource(source_slot, .retry);
                            retry = true;
                        };
                        site.graph_cursor += 1;
                    }
                    if (!site.complete) {
                        if (site.graph_cursor >= self.active_sources.items.len and site.graph_epoch != self.source_epoch) {
                            site.graph_cursor = 0;
                            site.graph_epoch = self.source_epoch;
                        }
                        if (site.graph_cursor < self.active_sources.items.len) self.linkGraphSite(slot, true);
                    }
                    progressed = true;
                },
                1 => if (self.ready_sources.head != nil) {
                    const slot = self.ready_sources.head;
                    self.moveSource(slot, .idle);
                    self.stepSource(a, storage.world_size, slot) catch {
                        self.moveSource(slot, .retry);
                        retry = true;
                    };
                    progressed = true;
                },
                2 => {
                    if (self.waitingReady(0)) {
                        const ref = self.waiting[0].head;
                        self.moveTarget(ref, .ready);
                        self.refreshSite(@intCast(ref >> 32));
                        progressed = true;
                    } else if (self.waitingReady(1)) {
                        const ref = self.waiting[1].head;
                        self.moveTarget(ref, .ready);
                        self.refreshSite(@intCast(ref >> 32));
                        progressed = true;
                    } else if (self.capacityReady()) {
                        const slot = self.capacity_sites.head;
                        self.moveSite(slot, .idle);
                        self.refreshSite(slot);
                        progressed = true;
                    } else if (self.sourceRetryReady()) {
                        self.moveSource(self.retry_sources.head, .ready);
                        progressed = true;
                    }
                },
                3 => if (self.ready_sites.head != nil and starts < budget.starts) {
                    const slot = self.ready_sites.head;
                    self.moveSite(slot, .idle);
                    const result = self.stepSite(a, state, storage, slot, &selector_examinations, context, start, Direct);
                    if (result) |attempt| {
                        if (attempt == .accepted or attempt == .stock_dispatched) starts += 1;
                        if (attempt == .retry) retry = true;
                        if (attempt != .capacity) self.refreshSite(slot);
                    } else self.refreshSite(slot);
                    progressed = true;
                },
                4 => if (self.recovery.head != nil) {
                    self.stepRecovery();
                    progressed = true;
                },
                else => unreachable,
            }
            if (progressed) {
                examinations += 1;
                empty_stages = 0;
            } else empty_stages += 1;
        }
        self.stats.examinations +|= examinations;
        self.stats.selector_examinations +|= selector_examinations;
        self.stats.max_turn_examinations = @max(self.stats.max_turn_examinations, examinations);
        self.stats.max_turn_selector_examinations = @max(self.stats.max_turn_selector_examinations, selector_examinations);
        self.stats.max_turn_starts = @max(self.stats.max_turn_starts, starts);
        return retry;
    }

    fn stepSource(self: *Scheduler, a: std.mem.Allocator, world_size: geometry.Cell, slot: u32) !void {
        const source = &self.sources[slot];
        const record = source.record orelse return;
        const link = source.linked_through < self.sites.items.len;
        const wake = source.wake_cursor < source.wake_until;
        if (link and (!wake or source.graph_next)) {
            const site_slot: u32 = @intCast(source.linked_through);
            try self.linkPair(a, world_size, slot, site_slot);
            source.linked_through += 1;
            source.graph_next = false;
        } else if (wake) {
            const site_slot = source.sites.keys()[source.wake_cursor];
            const site_id = source.sites.values()[source.wake_cursor];
            source.wake_cursor += 1;
            self.stats.wake_visits +|= 1;
            if (source.available() and self.sites.items[site_slot].identity.id == site_id) self.wakeMaterial(site_slot, record.material);
            source.graph_next = true;
            if (source.wake_cursor == source.wake_until and source.wake_again) {
                source.wake_again = false;
                source.wake_cursor = 0;
                source.wake_until = source.sites.count();
            }
        }
        if (source.linked_through < self.sites.items.len or source.wake_cursor < source.wake_until) self.moveSource(slot, .ready);
    }

    fn linkPair(self: *Scheduler, a: std.mem.Allocator, world_size: geometry.Cell, source_slot: u32, site_slot: u32) !void {
        const source = &self.sources[source_slot];
        const record = source.record orelse return;
        const site = &self.sites.items[site_slot];
        self.stats.graph_pairs +|= 1;
        if (site.complete or site.retired or !geometry.inSupplyRange(world_size, site.bounds, record.geometry)) {
            _ = site.sources.swapRemove(source_slot);
            self.unlinkPair(source_slot, site_slot);
            return;
        }
        try source.sites.ensureUnusedCapacity(a, 1);
        try site.sources.ensureUnusedCapacity(a, 1);
        const existing = source.sites.get(site_slot);
        source.sites.putAssumeCapacity(site_slot, site.identity.id);
        site.sources.putAssumeCapacity(source_slot, record.identity.id);
        if (existing != site.identity.id and source.available()) self.wakeMaterial(site_slot, record.material);
    }

    fn unlinkPair(self: *Scheduler, source_slot: u32, site_slot: u32) void {
        const source = &self.sources[source_slot];
        const position = source.sites.getIndex(site_slot) orelse return;
        const moved = position + 1 < source.sites.count();
        _ = source.sites.swapRemove(site_slot);
        if (moved) source.stock_links_revision +%= 1;
        if (source.wake_cursor < source.wake_until) source.wake_again = true;
        source.wake_cursor = @min(source.wake_cursor, source.sites.count());
        source.wake_until = @min(source.wake_until, source.sites.count());
        if (source.wake_cursor == source.wake_until and source.wake_again) {
            source.wake_again = false;
            source.wake_cursor = 0;
            source.wake_until = source.sites.count();
        }
    }

    fn wakeMaterial(self: *Scheduler, slot: u32, material: Material) void {
        const site = &self.sites.items[slot];
        if (site.complete or site.retired) return;
        const index = materialIndex(material);
        if (site.stock[index].head != none) site.awake.set(index);
        site.wakeFoodMaterial(index, self.serial);
        self.refreshSite(slot);
    }

    fn stepSite(self: *Scheduler, a: std.mem.Allocator, state: *const runtime.State, storage: *const warehouses.State, slot: u32, selector_examinations: *usize, context: anytype, comptime start: anytype, comptime Direct: type) ?Attempt {
        const site = &self.sites.items[slot];
        if (!site.complete) {
            const instance = state.instances.get(site.identity.id);
            if (instance == null or instance.?.phase != .building) site.complete = true;
        }
        if (site.complete) {
            if (Direct != void) Direct.remove(context, site.identity);
            self.linkGraphSite(slot, false);
            if (site.cleanup < site.discovered) {
                self.moveTarget((@as(u64, slot) << 32) | site.cleanup, .done);
                site.cleanup += 1;
            } else if (site.sources.count() != 0) {
                const source_slot = site.sources.keys()[site.sources.count() - 1];
                self.unlinkPair(source_slot, slot);
                _ = site.sources.swapRemove(source_slot);
            } else {
                a.free(site.targets);
                site.targets = &.{};
                site.supply_cache.deinit(a);
                site.sources.deinit(a);
                site.sources = .empty;
                site.retired = true;
                _ = self.by_site.remove(site.identity.id);
                self.free_sites.appendAssumeCapacity(slot);
            }
            return null;
        }
        if (storage.construction_work.count(site.identity) >= jobs.slotLimit(site.size)) {
            if (Direct != void and site.direct_ref != none) Direct.clear(context, site.identity);
            site.direct_ref = none;
            site.full = true;
            return .no_slot;
        }
        if (site.direct_ref != none and (site.ready.head != site.direct_ref or self.target(site.direct_ref).wait != .ready)) {
            if (Direct != void) Direct.clear(context, site.identity);
            site.direct_ref = none;
        }
        if (site.food_awake.findFirstSet()) |material| {
            self.moveTarget(site.food[material].head, .ready);
            return null;
        }
        if (site.ready.head == none and (site.awake.count() != 0 or site.direct_stock_awake.count() != 0)) {
            for (0..material_count) |_| {
                const material = site.material_cursor;
                site.material_cursor = (material + 1) % material_count;
                if (!site.awake.isSet(material) and !site.direct_stock_awake.isSet(material)) continue;
                const ref = site.stock[material].head;
                if (ref != none) self.moveTarget(ref, .ready);
                if (site.stock[material].head == none) site.awake.unset(material);
                site.discover_next = false;
                return null;
            }
        }
        if (site.discovered < site.targets.len and (site.discover_next or site.ready.head == none)) {
            const ordinal = site.discovered;
            const instance = state.instances.get(site.identity.id).?;
            const index = instance.target_indices[ordinal];
            const definition = state.definitions.get(instance.definition_id).?.definition;
            site.targets[ordinal] = .{ .index = index, .material = definition.cells[index] };
            site.discovered += 1;
            self.stats.target_cells +|= 1;
            self.moveTarget((@as(u64, slot) << 32) | ordinal, if (instance.isFulfilled(index)) .done else .ready);
            site.discover_next = false;
            return null;
        }
        if (site.ready.head == none) return null;
        site.discover_next = true;
        const ref = site.ready.head;
        const entry = self.target(ref);
        const cell = runtime.worldCell(state.layout.?, site.bounds.min, site.size, site.rotation, blueprint.cellAtIndex(site.size, entry.index)).?;
        const candidate: DirectCandidate = .{ .site = site.identity, .cell_index = entry.index, .cell = cell, .bounds = site.bounds, .material = entry.material };
        if (Direct != void and Direct.hasProducers(context, candidate)) {
            site.direct_ref = ref;
            const result = Direct.consider(context, candidate);
            // The adapter checks physical support before direct matching.
            entry.direct_support_confirmed = result == .direct_pending or result == .no_source;
            switch (result) {
                .direct_pending => {
                    site.direct_wait = true;
                    return result;
                },
                .no_source => {},
                else => {
                    Direct.clear(context, site.identity);
                    site.direct_ref = none;
                    return self.applyAttempt(a, ref, site.identity, result);
                },
            }
        } else if (Direct != void) {
            if (site.direct_ref != none) {
                Direct.clear(context, site.identity);
                site.direct_ref = none;
            }
            // Reach is shared by the entire site. Empty producer discovery
            // cannot improve at another cell with this same material.
            const material = materialIndex(entry.material);
            site.direct_stock_through[material] = 0;
            site.direct_stock_awake.unset(material);
        }
        const pending_source: ?jobs.Identity = if (site.pending_stock) |pending| cached: {
            if (pending.target_ref != ref) break :cached null;
            const record = storage.get(pending.source) orelse break :cached null;
            if (!record.enabled or record.stock == 0 or record.material != entry.material or
                !geometry.inSupplyRange(storage.world_size, site.bounds, record.geometry)) break :cached null;
            break :cached record.identity;
        } else null;
        site.supply_cache.last_lookup_work = .{};
        const best: ?jobs.Identity = if (pending_source) |source| source else selected: {
            defer selector_examinations.* +|= site.supply_cache.last_lookup_work.examinations();
            break :selected site.supply_cache.selectConstructionSource(a, storage, site.bounds, cell, entry.material) catch |err| {
                site.pending_stock = null;
                entry.failure = err;
                self.moveTarget(ref, .retry);
                return .{ .retry = err };
            };
        };
        const source = best orelse {
            site.pending_stock = null;
            if (Direct != void) {
                Direct.clear(context, site.identity);
                site.direct_ref = none;
                Direct.watch(context, candidate) catch |err| {
                    entry.failure = err;
                    self.moveTarget(ref, .retry);
                    return .{ .retry = err };
                };
            }
            self.moveTarget(ref, .stock);
            site.awake.unset(materialIndex(entry.material));
            return .no_source;
        };
        const request: jobs.Start = .{ .id = storage.delivery_state.next_id, .source = source, .site = site.identity, .cell_index = entry.index };
        self.active_stock_candidate = .{ .start = request, .target_ref = ref };
        self.active_stock_candidate_fresh = pending_source == null;
        defer {
            self.active_stock_candidate = null;
            self.active_stock_candidate_fresh = false;
        }
        const result: Attempt = start(context, request);
        if (Direct != void and result != .stock_pending and result != .stock_dispatched and result != .stock_reselect) {
            Direct.clear(context, site.identity);
            site.direct_ref = none;
            if (result == .no_source) Direct.watch(context, candidate) catch |err| {
                entry.failure = err;
                self.moveTarget(ref, .retry);
                return .{ .retry = err };
            };
        }
        site.pending_stock = if (result == .stock_pending) .{ .target_ref = ref, .source = source } else null;
        if (result != .stock_pending and result != .stock_dispatched and result != .stock_reselect) self.stats.attempts +|= 1;
        return self.applyAttempt(a, ref, source, result);
    }

    fn applyAttempt(self: *Scheduler, a: std.mem.Allocator, ref: u64, source: jobs.Identity, result: Attempt) Attempt {
        const slot: u32 = @intCast(ref >> 32);
        const site = &self.sites.items[slot];
        const entry = self.target(ref);
        switch (result) {
            .accepted => {
                self.stats.starts +|= 1;
                self.moveTarget(ref, .claimed);
            },
            .changed => self.moveTarget(ref, .done),
            .unsupported => self.moveTarget(ref, .support),
            .claimed => self.moveTarget(ref, .claimed),
            .no_source => {
                self.moveTarget(ref, .stock);
                site.awake.unset(materialIndex(entry.material));
            },
            .no_slot => site.full = true,
            .no_food, .food_pending => {
                entry.food_source_id = if (result == .no_food) source.id else 0;
                entry.food_source_lifetime = source.lifetime;
                self.moveTarget(ref, .food);
            },
            .capacity => {
                self.stats.capacity_blocks +|= 1;
                self.moveSite(slot, .capacity);
            },
            .paused, .direct_pending, .stock_pending, .stock_dispatched, .stock_reselect => {},
            .read => {
                self.stats.read_blocks +|= 1;
                self.moveTarget(ref, .read);
            },
            .retry => |err| {
                entry.failure = err;
                self.moveTarget(ref, .retry);
            },
            .terminal => |err| {
                entry.failure = err;
                self.moveTarget(ref, .terminal);
            },
            .failed => |failure| {
                const parked = self.failed.getOrPut(a, failure.dependency) catch {
                    entry.failure = error.OutOfMemory;
                    self.moveTarget(ref, .retry);
                    return .{ .retry = error.OutOfMemory };
                };
                if (!parked.found_existing) parked.value_ptr.* = .{ .failure = failure.failure };
                parked.value_ptr.failure = failure.failure;
                entry.dependency = failure.dependency;
                self.moveTarget(ref, .failed);
                self.permanent_error = failure.failure;
            },
        }
        return result;
    }

    fn stepRecovery(self: *Scheduler) void {
        const id = self.recovery.head;
        const dependency = self.failed.getPtr(id).?;
        if (dependency.queue.head != none and self.target(dependency.queue.head).serial <= dependency.through) {
            const ref = dependency.queue.head;
            self.moveTarget(ref, .ready);
            self.refreshSite(@intCast(ref >> 32));
        } else {
            self.recovery.head = dependency.next;
            if (dependency.next != nil) self.failed.getPtr(dependency.next).?.previous = nil else self.recovery.tail = nil;
            dependency.active = false;
            dependency.previous = nil;
            dependency.next = nil;
            if (dependency.queue.head == none) _ = self.failed.remove(id);
            self.refreshPermanentError();
        }
    }

    fn refreshPermanentError(self: *Scheduler) void {
        self.permanent_error = if (self.failed_dependencies.head != nil)
            self.failed.get(self.failed_dependencies.head).?.failure
        else if (self.terminal.head != none)
            self.target(self.terminal.head).failure
        else
            null;
    }

    fn reportDependency(self: *Scheduler, id: u32, reported: bool) void {
        const dependency = self.failed.getPtr(id).?;
        if (dependency.reported == reported) return;
        if (dependency.reported) {
            if (dependency.failure_previous != nil) self.failed.getPtr(dependency.failure_previous).?.failure_next = dependency.failure_next else self.failed_dependencies.head = dependency.failure_next;
            if (dependency.failure_next != nil) self.failed.getPtr(dependency.failure_next).?.failure_previous = dependency.failure_previous else self.failed_dependencies.tail = dependency.failure_previous;
        }
        dependency.reported = reported;
        dependency.failure_previous = nil;
        dependency.failure_next = nil;
        if (!reported) return;
        dependency.failure_previous = self.failed_dependencies.tail;
        if (self.failed_dependencies.tail != nil) self.failed.getPtr(self.failed_dependencies.tail).?.failure_next = id else self.failed_dependencies.head = id;
        self.failed_dependencies.tail = id;
    }

    fn refreshSite(self: *Scheduler, slot: u32) void {
        const site = &self.sites.items[slot];
        if (site.queue == .capacity) return;
        if (site.runnable()) self.moveSite(slot, .ready);
    }

    fn linkGraphSite(self: *Scheduler, slot: u32, linked: bool) void {
        const site = &self.sites.items[slot];
        if (site.graph_linked == linked) return;
        if (site.graph_linked) {
            if (site.graph_previous != nil) self.sites.items[site.graph_previous].graph_next = site.graph_next else self.graph_sites.head = site.graph_next;
            if (site.graph_next != nil) self.sites.items[site.graph_next].graph_previous = site.graph_previous else self.graph_sites.tail = site.graph_previous;
        }
        site.graph_linked = linked;
        site.graph_previous = nil;
        site.graph_next = nil;
        if (!linked) return;
        site.graph_ready_stamp_ms = self.ready_stamp_ms;
        site.graph_previous = self.graph_sites.tail;
        if (self.graph_sites.tail != nil) self.sites.items[self.graph_sites.tail].graph_next = slot else self.graph_sites.head = slot;
        self.graph_sites.tail = slot;
    }

    fn moveSite(self: *Scheduler, slot: u32, next: @FieldType(Site, "queue")) void {
        const site = &self.sites.items[slot];
        if (site.queue == next) return;
        if (site.queue != .idle) {
            const queue = if (site.queue == .ready) &self.ready_sites else &self.capacity_sites;
            if (site.previous != nil) self.sites.items[site.previous].next = site.next else queue.head = site.next;
            if (site.next != nil) self.sites.items[site.next].previous = site.previous else queue.tail = site.previous;
        }
        site.queue = next;
        site.previous = nil;
        site.next = nil;
        if (next == .idle) return;
        const queue = if (next == .ready) &self.ready_sites else &self.capacity_sites;
        site.previous = queue.tail;
        if (queue.tail != nil) self.sites.items[queue.tail].next = slot else queue.head = slot;
        queue.tail = slot;
        if (next == .ready) site.ready_stamp_ms = self.ready_stamp_ms else {
            self.serial +|= 1;
            site.serial = self.serial;
        }
    }

    fn moveSource(self: *Scheduler, slot: u32, next: @FieldType(Source, "queue")) void {
        const source = &self.sources[slot];
        if (source.queue == next) return;
        if (source.queue != .idle) {
            const queue = if (source.queue == .ready) &self.ready_sources else &self.retry_sources;
            if (source.previous != nil) self.sources[source.previous].next = source.next else queue.head = source.next;
            if (source.next != nil) self.sources[source.next].previous = source.previous else queue.tail = source.previous;
        }
        source.queue = next;
        source.previous = nil;
        source.next = nil;
        if (next == .idle) return;
        const queue = if (next == .ready) &self.ready_sources else &self.retry_sources;
        source.previous = queue.tail;
        if (queue.tail != nil) self.sources[queue.tail].next = slot else queue.head = slot;
        queue.tail = slot;
        if (next == .ready) source.ready_stamp_ms = self.ready_stamp_ms else {
            self.serial +|= 1;
            source.serial = self.serial;
        }
    }
};

const TestWorld = struct {
    const a = std.testing.allocator;
    const layout = &@import("test_world.zig").layout;
    sites: runtime.State = .{ .layout = layout },
    storage: warehouses.State = .init(7, layout.size_in_blocks),
    scheduler: Scheduler,
    seen: std.ArrayList(jobs.Start) = .empty,
    fault_index: ?u32 = null,
    fault: Attempt = .unsupported,
    unfunded_source: ?jobs.Identity = null,

    fn init() !TestWorld {
        return .{ .scheduler = try .init(a, 16) };
    }
    fn deinit(self: *TestWorld) void {
        self.scheduler.deinit(a);
        self.sites.deinit(a);
        self.storage.deinit(a);
        self.seen.deinit(a);
    }
    fn site(self: *TestWorld, origin: geometry.Cell, size: geometry.Cell) !runtime.Instance {
        const id = self.sites.max_instance_id + 1;
        const cells = try a.alloc(Material, @as(usize, size[0]) * size[1] * size[2]);
        @memset(cells, .planks);
        try self.sites.insertDefinition(a, .{ .id = id, .owner = 1, .name = try a.dupe(u8, "Scheduler"), .definition = .{ .size = size, .cells = cells, .target_count = @intCast(cells.len) } });
        const instance = try self.sites.prepareInstance(a, layout, id, id, 1, origin, 0);
        try self.sites.insertInstance(a, layout, instance);
        const identity: jobs.Identity = .{ .world_session = 7, .id = id, .lifetime = id };
        const prepared = try self.scheduler.prepareSite(a, identity, instance, self.sites.definitions.get(id).?.definition);
        self.scheduler.addSite(prepared);
        return instance;
    }
    fn warehouse(self: *TestWorld, cell: geometry.Cell, stock: u16) !warehouses.Record {
        const record = try self.storage.register(a, try warehouses.Geometry.fromMinimum(layout.size_in_blocks, cell, .{ 4, 4 }), .planks);
        if (stock != 0) try self.storage.getPtr(record.identity).?.put(.planks, stock);
        self.scheduler.warehouseChanged(self.storage.get(record.identity).?);
        return record;
    }
    fn accept(self: *TestWorld, start: jobs.Start) Attempt {
        if (self.fault_index == start.cell_index) return self.fault;
        if (self.unfunded_source) |id| if (start.source.eql(id)) return .no_food;
        const site_value = self.sites.instances.get(start.site.id).?;
        const definition = self.sites.definitions.get(site_value.definition_id).?.definition;
        const cell = runtime.worldCell(layout, site_value.origin, definition.size, site_value.rotation, blueprint.cellAtIndex(definition.size, start.cell_index)).?;
        const pickup = geometry.bestPickup(layout.size_in_blocks, cell, self.storage.get(start.source).?.geometry) catch unreachable;
        self.seen.ensureUnusedCapacity(a, 1) catch |err| return .{ .retry = err };
        const delivery = self.storage.prepareConstructionDelivery(a, start.id, start.source, start.site, .planks, .{
            .target_cell = cell,
            .cell_index = start.cell_index,
            .pickup = pickup.cell,
            .dispatch_ms = 0,
            .arrival_ms = pickup.haul.milliseconds,
            .finish_ms = pickup.haul.milliseconds + jobs.installation_ms,
            .food_cost = jobs.foodCost(pickup.haul.food),
        }) catch |err| return if (err == error.Busy) .capacity else .{ .retry = err };
        self.storage.commitConstructionDelivery(a, delivery);
        self.scheduler.warehouseChanged(self.storage.get(start.source).?);
        self.seen.appendAssumeCapacity(start);
        return .accepted;
    }
    fn turn(self: *TestWorld, budget: Budget) bool {
        return self.scheduler.run(a, &self.sites, &self.storage, budget, self, accept);
    }
    fn idle(self: *TestWorld, budget: Budget) !void {
        for (0..20_000) |_| {
            if (!self.scheduler.ready()) return;
            _ = self.turn(budget);
        }
        return error.SchedulerDidNotIdle;
    }
    fn finish(self: *TestWorld, id: u64) !void {
        const delivery = try self.storage.prepareConstructionFinish(id);
        const job = delivery.work.construction;
        try std.testing.expect(self.sites.fulfill(layout, .{ .instance_id = delivery.intent.destination.id, .cell_index = job.cell_index }));
        self.storage.commitConstructionFinish(delivery, false);
        const instance = self.sites.instances.get(delivery.intent.destination.id).?;
        const coords: [3]i32 = .{ @intCast(job.target_cell[0] / 32), @intCast(job.target_cell[1] / 32), @intCast(job.target_cell[2] / 32) };
        self.scheduler.targetChanged(instance, job.cell_index, layout.encodeChunkCoords(coords), true);
        self.scheduler.releaseSite(instance.id, instance.phase != .building);
        self.scheduler.wakeCapacity();
    }
};

test "automatic construction scheduler ranks complete stock before reverse linking and refreshes nearer registrations" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.site(.{ 300, 300, 20 }, .{ 2, 1, 1 });
    const far = try world.warehouse(.{ 380, 300, 20 }, 4);
    const near = try world.warehouse(.{ 310, 300, 20 }, 4);
    // Give the ready target a turn before source slot 1 links its notification.
    world.scheduler.stage = 3;
    _ = world.turn(.{ .examinations = 1, .starts = 1 });
    world.scheduler.stage = 3;
    _ = world.turn(.{ .examinations = 1, .starts = 1 });
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(near.identity));
    try std.testing.expectEqual(@as(usize, 0), world.scheduler.sources[world.scheduler.by_source.get(near.identity.id).?].linked_through);
    try std.testing.expectEqual(@as(u16, 4), world.storage.get(far.identity).?.stock);
    try world.finish(1);
    const closest = try world.warehouse(.{ 300, 310, 20 }, 4);
    // Cell 1 is closer to x=310 than y=310; make only the new source eligible.
    _ = try world.storage.getPtr(near.identity).?.setEnabled(false);
    world.scheduler.warehouseChanged(world.storage.get(near.identity).?);
    try world.idle(.{});
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expect(world.seen.items[1].source.eql(closest.identity));
}

test "construction food wait reconsiders each target when a nearer material supplier arrives" {
    var world = try TestWorld.init();
    defer world.deinit();
    const site = try world.site(.{ 300, 300, 20 }, .{ 2, 1, 1 });
    const slot = world.scheduler.by_site.get(site.id).?;
    const identity = world.scheduler.sites.items[slot].identity;
    const distant = try world.warehouse(.{ 380, 300, 20 }, 4);
    world.unfunded_source = distant.identity;
    try world.idle(.{});
    try std.testing.expectEqual(@as(u64, 2), world.scheduler.stats.attempts);
    try std.testing.expect(!world.scheduler.foodTurnRunnable(identity));
    try std.testing.expectEqual(@as(usize, 0), world.seen.items.len);

    const near = try world.warehouse(.{ 310, 300, 20 }, 4);
    try world.idle(.{});
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expect(world.seen.items[0].source.eql(near.identity));
    try world.finish(1);
    try world.idle(.{});
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expect(world.seen.items[1].source.eql(near.identity));
    try std.testing.expect(world.seen.items[0].cell_index != world.seen.items[1].cell_index);
}

test "automatic construction scheduler bounds rounds fairly and stays idle without relevant changes" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.warehouse(.{ 300, 300, 20 }, 64);
    _ = try world.site(.{ 300, 310, 20 }, .{ 100, 1, 1 });
    const quiet = try world.site(.{ 300, 320, 20 }, .{ 1, 1, 1 });
    const budget: Budget = .{ .examinations = 12, .starts = 2 };
    try world.idle(budget);
    var found_quiet = false;
    for (world.seen.items) |start| if (start.site.id == quiet.id) {
        found_quiet = true;
    };
    try std.testing.expect(found_quiet);
    try std.testing.expectEqual(@as(usize, 21), world.seen.items.len);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
    try std.testing.expect(world.scheduler.stats.max_turn_starts <= budget.starts);
    const before = world.scheduler.stats;
    for (0..100) |_| _ = world.turn(budget);
    try std.testing.expectEqualDeep(before, world.scheduler.stats);
}

test "automatic construction scheduler retains per-target read retries and parks permanent dependencies" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.warehouse(.{ 300, 300, 20 }, 64);
    const site_value = try world.site(.{ 300, 310, 20 }, .{ 10, 1, 1 });
    world.fault_index = 0;
    world.fault = .{ .failed = .{ .dependency = 17, .failure = error.ChecksumMismatch } };
    try world.idle(.{});
    try std.testing.expectEqual(@as(usize, 2), world.seen.items.len);
    try std.testing.expectEqual(error.ChecksumMismatch, world.scheduler.currentError().?);
    const before = world.scheduler.stats.attempts;
    for (0..20) |_| {
        world.scheduler.retryFailures();
        world.scheduler.wakeReads();
        try world.idle(.{});
    }
    try std.testing.expectEqual(before, world.scheduler.stats.attempts);
    // Release a site place, then recover only the failed dependency.
    try world.finish(world.seen.items[0].id);
    world.fault_index = null;
    world.scheduler.recoverDependency(17);
    try world.idle(.{});
    try std.testing.expect(world.scheduler.stats.attempts > before);
    try std.testing.expectEqual(@as(?anyerror, null), world.scheduler.currentError());
    try std.testing.expectEqual(@as(u64, site_value.id), world.seen.items[0].site.id);
}

test "automatic construction scheduler retires adjacency and reuses completed site slots" {
    var world = try TestWorld.init();
    defer world.deinit();
    const warehouse_record = try world.warehouse(.{ 300, 300, 20 }, 16);
    for (0..8) |offset| {
        const instance = try world.site(.{ 300 + @as(u32, @intCast(offset)), 310, 20 }, .{ 1, 1, 1 });
        try world.idle(.{});
        try world.finish(offset + 1);
        try world.idle(.{});
        try std.testing.expect(!world.scheduler.by_site.contains(instance.id));
        try std.testing.expectEqual(@as(usize, 1), world.scheduler.sites.items.len);
        try std.testing.expectEqual(@as(usize, 0), world.scheduler.sources[world.scheduler.by_source.get(warehouse_record.identity.id).?].sites.count());
    }
}

test "automatic construction scheduler preserves graph-only FIFO readiness age" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.site(.{ 300, 310, 20 }, .{ 1, 1, 1 });
    world.scheduler.moveSite(0, .idle);
    world.scheduler.ready_stamp_ms = 100;
    world.scheduler.linkGraphSite(0, true);
    try std.testing.expect(world.scheduler.ready());
    try std.testing.expectEqual(@as(?u64, 100), world.scheduler.oldestReadyStamp());
    world.scheduler.ready_stamp_ms = 400;
    world.scheduler.linkGraphSite(0, true);
    try std.testing.expectEqual(@as(?u64, 100), world.scheduler.oldestReadyStamp());
    world.scheduler.linkGraphSite(0, false);
    world.scheduler.linkGraphSite(0, true);
    try std.testing.expectEqual(@as(?u64, 400), world.scheduler.oldestReadyStamp());
    world.scheduler.linkGraphSite(0, false);
    try std.testing.expectEqual(@as(?u64, null), world.scheduler.oldestReadyStamp());
}

test "automatic construction scheduler charges a large exact source lookup and yields before a second attempt" {
    var world = try TestWorld.init();
    defer world.deinit();
    for (0..16) |index| _ = try world.warehouse(.{ 250 + @as(u32, @intCast(index)) * 8, 290, 20 }, 4);
    _ = try world.site(.{ 300, 310, 20 }, .{ 100, 1, 1 });
    const budget: Budget = .{ .examinations = 8, .starts = 16 };
    try world.idle(budget);
    try std.testing.expectEqual(@as(u64, 20), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(usize, 1), world.scheduler.stats.max_turn_starts);
    try std.testing.expect(world.scheduler.stats.max_turn_selector_examinations >= 16);
    try std.testing.expect(world.scheduler.stats.selector_examinations >= 16 * 20);
    try std.testing.expect(world.scheduler.stats.max_turn_examinations <= budget.examinations);
}

test "automatic construction scheduler selects remaining dependency errors without a retained-table scan" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.site(.{ 300, 310, 20 }, .{ 2, 1, 1 });
    try world.idle(.{});
    try world.scheduler.failed.ensureTotalCapacity(TestWorld.a, 32768);
    const retained_capacity = world.scheduler.failed.capacity();
    for ([_]u32{ 17, 29000 }, 0..) |dependency, index| {
        try world.scheduler.failed.put(TestWorld.a, dependency, .{ .failure = if (index == 0) error.ChecksumMismatch else error.InvalidWorldData });
        world.scheduler.target(index).dependency = dependency;
        world.scheduler.moveTarget(index, .failed);
    }
    try std.testing.expectEqual(error.ChecksumMismatch, world.scheduler.currentError().?);
    world.scheduler.moveTarget(0, .done);
    try std.testing.expectEqual(@as(u32, 29000), world.scheduler.failed_dependencies.head);
    try std.testing.expectEqual(error.InvalidWorldData, world.scheduler.currentError().?);
    try std.testing.expectEqual(retained_capacity, world.scheduler.failed.capacity());
    world.scheduler.moveTarget(1, .done);
    try std.testing.expectEqual(@as(u32, nil), world.scheduler.failed_dependencies.head);
    try std.testing.expectEqual(@as(?anyerror, null), world.scheduler.currentError());
}

test "construction stock claimants retain one object through empty stock and park blocked target heads" {
    var world = try TestWorld.init();
    defer world.deinit();
    const source = try world.warehouse(.{ 300, 300, 20 }, 0);
    const instance = try world.site(.{ 300, 310, 20 }, .{ 10, 1, 1 });
    try world.idle(.{});
    var query = world.scheduler.stockClaimants(source.identity);
    const candidate = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
    try std.testing.expect(candidate.start.site.eql(.{ .world_session = 7, .id = instance.id, .lifetime = instance.id }));
    try std.testing.expectEqual(StockStep.done, world.scheduler.stepStockClaimant(&world.storage, &query));

    // Unsupported, cold, claimed and failed cells release the object head
    // immediately; the other cells at that site never become extra objects.
    inline for (.{ Attempt.unsupported, Attempt.read, Attempt.claimed, Attempt{ .failed = .{ .dependency = 17, .failure = error.ChecksumMismatch } } }) |result| {
        query = world.scheduler.stockClaimants(source.identity);
        const before = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
        _ = world.scheduler.applyStockAttempt(TestWorld.a, before, result);
        query = world.scheduler.stockClaimants(source.identity);
        const after = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
        try std.testing.expect(after.start.site.eql(before.start.site));
        try std.testing.expect(after.start.cell_index != before.start.cell_index);
        try std.testing.expectEqual(StockStep.done, world.scheduler.stepStockClaimant(&world.storage, &query));
    }
    query = world.scheduler.stockClaimants(source.identity);
    const blocked = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
    _ = world.scheduler.applyStockAttempt(TestWorld.a, blocked, .no_slot);
    query = world.scheduler.stockClaimants(source.identity);
    try std.testing.expectEqual(StockStep.skipped, world.scheduler.stepStockClaimant(&world.storage, &query));
    world.scheduler.releaseSite(instance.id, false);
    query = world.scheduler.stockClaimants(source.identity);
    const resumed = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
    _ = world.scheduler.applyStockAttempt(TestWorld.a, resumed, .capacity);
    query = world.scheduler.stockClaimants(source.identity);
    try std.testing.expectEqual(StockStep.skipped, world.scheduler.stepStockClaimant(&world.storage, &query));
}

test "construction stock claimant pending continuation reuses its source and counts one actual admission" {
    var world = try TestWorld.init();
    defer world.deinit();
    _ = try world.warehouse(.{ 300, 300, 20 }, 1);
    _ = try world.site(.{ 300, 310, 20 }, .{ 10, 1, 1 });
    const Context = struct {
        world: *TestWorld,
        pending: usize = 3,
        fresh_calls: usize = 0,
        fn accept(self: *@This(), request: jobs.Start) Attempt {
            const candidate = self.world.scheduler.stockCandidate(request).?;
            if (self.world.scheduler.stockCandidateFresh(request)) self.fresh_calls += 1;
            if (self.pending != 0) {
                self.pending -= 1;
                return .stock_pending;
            }
            const result = self.world.accept(request);
            _ = self.world.scheduler.applyStockAttempt(TestWorld.a, candidate, result);
            return if (result == .accepted) .stock_dispatched else .stock_pending;
        }
        fn turn(self: *@This()) void {
            self.world.scheduler.stage = 3;
            _ = self.world.scheduler.run(TestWorld.a, &self.world.sites, &self.world.storage, .{ .examinations = 1, .starts = 1 }, self, accept);
        }
    };
    var context: Context = .{ .world = &world };
    context.turn(); // Discover its first cell.
    context.turn(); // Select its supplier once and begin arbitration.
    const selector_work = world.scheduler.stats.selector_examinations;
    try std.testing.expect(selector_work != 0);
    for (0..6) |_| context.turn();
    try std.testing.expectEqual(@as(usize, 1), world.seen.items.len);
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.starts);
    try std.testing.expectEqual(@as(u64, 1), world.scheduler.stats.attempts);
    try std.testing.expectEqual(@as(usize, 1), context.fresh_calls);
    try std.testing.expectEqual(selector_work, world.scheduler.stats.selector_examinations);
    try std.testing.expectEqual(@as(?StockCandidate, null), world.scheduler.active_stock_candidate);
}

test "construction stock claimant external winner keeps its exact cell supplier preference" {
    var world = try TestWorld.init();
    defer world.deinit();
    const far = try world.warehouse(.{ 380, 300, 20 }, 0);
    const near = try world.warehouse(.{ 310, 300, 20 }, 0);
    _ = try world.site(.{ 300, 310, 20 }, .{ 10, 1, 1 });
    try world.idle(.{});
    try world.storage.getPtr(far.identity).?.put(.planks, 1);
    try world.storage.getPtr(near.identity).?.put(.planks, 1);
    world.scheduler.warehouseChanged(world.storage.get(far.identity).?);
    world.scheduler.warehouseChanged(world.storage.get(near.identity).?);
    var query = world.scheduler.stockClaimants(far.identity);
    const far_candidate = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
    const discovery_before = world.scheduler.stats.graph_pairs;
    const preference = world.scheduler.stockSourcePreferred(TestWorld.a, &world.storage, far_candidate);
    try std.testing.expect(!preference.preferred);
    try std.testing.expect(preference.examinations <= 2);
    _ = try world.storage.getPtr(near.identity).?.setEnabled(false);
    world.scheduler.warehouseChanged(world.storage.get(near.identity).?);
    const no_contest = world.scheduler.stockSourcePreferred(TestWorld.a, &world.storage, far_candidate);
    try std.testing.expect(no_contest.preferred);
    try std.testing.expectEqual(@as(usize, 2), no_contest.examinations);
    try std.testing.expectEqual(discovery_before, world.scheduler.stats.graph_pairs);
    try std.testing.expectEqual(preference.examinations + no_contest.examinations, world.scheduler.stats.stock_preference_examinations);
}

test "construction stock claimant positions revisit surviving compaction without append-only discovery resets" {
    var world = try TestWorld.init();
    defer world.deinit();
    const source = try world.warehouse(.{ 300, 300, 20 }, 0);
    const b = try world.site(.{ 300, 310, 20 }, .{ 1, 1, 1 });
    const a = try world.site(.{ 300, 312, 20 }, .{ 1, 1, 1 });
    const before_append = world.scheduler.stockLinksRevision(source.identity);
    try world.idle(.{});
    try std.testing.expectEqual(before_append, world.scheduler.stockLinksRevision(source.identity));
    const source_slot = world.scheduler.by_source.get(source.identity.id).?;
    const b_slot = world.scheduler.by_site.get(b.id).?;
    const a_identity = world.scheduler.sites.items[world.scheduler.by_site.get(a.id).?].identity;
    const b_identity = world.scheduler.sites.items[b_slot].identity;
    try std.testing.expectEqual(@as(?usize, 0), world.scheduler.stockPosition(source.identity, b_identity));
    try std.testing.expectEqual(@as(?usize, 1), world.scheduler.stockPosition(source.identity, a_identity));
    var query = world.scheduler.stockClaimants(source.identity);
    const revision = world.scheduler.stockLinksRevision(source.identity);
    world.scheduler.releaseSite(b.id, true);
    try std.testing.expectEqual(StockStep.skipped, world.scheduler.stepStockClaimant(&world.storage, &query));
    world.scheduler.unlinkPair(source_slot, b_slot); // [B,A] becomes [A].
    _ = world.scheduler.sites.items[b_slot].sources.swapRemove(source_slot);
    try std.testing.expect(world.scheduler.stockLinksRevision(source.identity) != revision);
    try std.testing.expectEqual(@as(?usize, 0), world.scheduler.stockPosition(source.identity, a_identity));
    try std.testing.expectEqual(StockStep.done, world.scheduler.stepStockClaimant(&world.storage, &query));
    // The retained arbitration round observes the per-source revision and
    // revisits just the moved prefix, preserving its last successful object.
    query.cursor = 0;
    try std.testing.expect(world.scheduler.stepStockClaimant(&world.storage, &query).candidate.start.site.eql(a_identity));
    try std.testing.expectEqual(StockStep.done, world.scheduler.stepStockClaimant(&world.storage, &query));
    const compacted = world.scheduler.stockLinksRevision(source.identity);
    const c = try world.site(.{ 300, 314, 20 }, .{ 1, 1, 1 });
    try world.idle(.{});
    try std.testing.expectEqual(compacted, world.scheduler.stockLinksRevision(source.identity));
    const c_slot = world.scheduler.by_site.get(c.id).?;
    world.scheduler.unlinkPair(source_slot, c_slot); // Removing the tail moves no survivor.
    try std.testing.expectEqual(compacted, world.scheduler.stockLinksRevision(source.identity));
    var moved = world.storage.get(source.identity).?;
    moved.geometry = try warehouses.Geometry.fromMinimum(TestWorld.layout.size_in_blocks, .{ 380, 300, 20 }, .{ 4, 4 });
    world.scheduler.warehouseChanged(moved);
    try std.testing.expect(world.scheduler.stockLinksRevision(source.identity) != compacted);
    try std.testing.expectEqual(@as(usize, 0), world.scheduler.stockSpan(source.identity));
}

test "construction stock claimant overlap work depends on objects rather than cells" {
    var world: TestWorld = .{ .scheduler = try .init(TestWorld.a, 64) };
    defer world.deinit();
    var sources: [64]jobs.Identity = undefined;
    for (&sources, 0..) |*source, index| source.* = (try world.warehouse(.{ 280 + @as(u32, @intCast(index % 8)) * 6, 280 + @as(u32, @intCast(index / 8)) * 6, 20 }, 0)).identity;
    for (0..256) |index| _ = try world.site(.{ 290 + @as(u32, @intCast(index % 4)) * 10, 334 + @as(u32, @intCast(index / 4 % 8)), 20 + @as(u32, @intCast(index / 32)) }, .{ 10, 1, 1 });
    try world.idle(.{ .examinations = 17 });
    const before = world.scheduler.stats;
    var candidates: usize = 0;
    for (sources) |source| {
        var query = world.scheduler.stockClaimants(source);
        while (true) switch (world.scheduler.stepStockClaimant(&world.storage, &query)) {
            .candidate => candidates += 1,
            .skipped => {},
            .done => break,
        };
    }
    try std.testing.expectEqual(@as(usize, 64 * 256), candidates);
    try std.testing.expectEqual(@as(u64, 64 * 256), world.scheduler.stats.stock_claimant_examinations - before.stock_claimant_examinations);
    try std.testing.expectEqual(before.graph_pairs, world.scheduler.stats.graph_pairs);
    try std.testing.expectEqual(before.selector_examinations, world.scheduler.stats.selector_examinations);
    const bytes_per_site = material_count * @sizeOf(OpportunityQueue) + @sizeOf(@FieldType(Site, "pending_stock"));
    const shared_bytes = @sizeOf(?StockCandidate) + @sizeOf(?StockVerifier) + 2 * @sizeOf(u64) + @sizeOf(u64);
    const bytes_per_source = @sizeOf(@FieldType(Source, "stock_links_revision"));
    const added_bytes = 256 * 10 * 2 * @sizeOf(u32) + 256 * bytes_per_site + 64 * bytes_per_source + shared_bytes;
    std.debug.print("\nconstruction stock claimants sources=64 sites=256 cells=2560 overlaps={d} examinations={d} added_bytes={d} bytes_per_cell={d} bytes_per_site={d} bytes_per_source={d} shared_bytes={d}\n", .{ candidates, world.scheduler.stats.stock_claimant_examinations - before.stock_claimant_examinations, added_bytes, 2 * @sizeOf(u32), bytes_per_site, bytes_per_source, shared_bytes });
    for (sources) |source| {
        try world.storage.getPtr(source).?.put(.planks, 1);
        world.scheduler.warehouseChanged(world.storage.get(source).?);
    }
    var query = world.scheduler.stockClaimants(sources[57]);
    const candidate = world.scheduler.stepStockClaimant(&world.storage, &query).candidate;
    const preference = world.scheduler.stockSourcePreferred(TestWorld.a, &world.storage, candidate);
    try std.testing.expect(preference.preferred);
    try std.testing.expectEqual(@as(usize, 64), preference.examinations);
    std.debug.print("construction stock final_winner_supplier_examinations={d} cold_discovery_examinations=0\n", .{preference.examinations});
    for ([_]usize{ 1, 17, 256 }) |budget| {
        var preferred = false;
        var turns: usize = 0;
        while (!preferred and turns < 1000) : (turns += 1) {
            const work_before = world.scheduler.stats.stock_preference_examinations;
            for (0..budget) |_| switch (world.scheduler.stepStockSourcePreferred(TestWorld.a, &world.storage, candidate)) {
                .pending => {},
                .preferred => {
                    preferred = true;
                    break;
                },
                .rejected => return error.UnexpectedSupplierRejection,
            };
            try std.testing.expect(world.scheduler.stats.stock_preference_examinations - work_before <= budget);
        }
        try std.testing.expect(preferred);
    }
}
