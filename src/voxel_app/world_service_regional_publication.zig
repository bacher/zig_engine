//! Assemble bounded regional job packets for a single client's interests.
const std = @import("std");
const builtin = @import("builtin");
const ChunkId = @import("consts.zig").ChunkId;
const Client = @import("world_service_client.zig").Client;
const ResponsePackage = @import("world_service_protocol.zig").ResponsePackage;
const PublicationBudget = @import("construction_publication_budget.zig").Budget;
const regional_job_stream = @import("regional_job_stream.zig");

pub const Work = struct {
    dirty_probe_entries: usize = 0,
    change_entries: usize = 0,
    change_cursor_skips: usize = 0,
    change_iterator_starts: usize = 0,
    unfinished_interest_visits: usize = 0,
    check_entries: usize = 0,
    check_cursor_skips: usize = 0,

    pub fn entries(self: Work) usize {
        return self.dirty_probe_entries + self.change_entries + self.check_entries;
    }

    pub fn add(self: *Work, other: Work) void {
        inline for (@typeInfo(Work).@"struct".field_names) |field_name| @field(self, field_name) += @field(other, field_name);
    }
};

pub const Builder = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    world_session: u64,
    index: *const regional_job_stream.Index,
    next_time_sample: *u64,
    wake_context: *anyopaque,
    wake: *const fn (*anyopaque) void,
    instrumentation: if (builtin.is_test) struct { work: ?*Work, reference: bool } else void,

    pub fn prepare(self: *const Builder, client: *Client, at: i96, reference: regional_job_stream.TimeReference) !void {
        const refresh = if (client.regional_time_sent) |sent|
            reference.time.milliseconds -| sent.time.milliseconds >= regional_job_stream.refresh_ms or reference.paused != sent.paused or reference.rate_per_mille != sent.rate_per_mille
        else
            true;
        const check_due = (if (client.regional_check_time_ms) |sent| reference.time.milliseconds -| sent >= regional_job_stream.refresh_ms else true) or
            (if (client.regional_check_deadline) |deadline| at >= deadline else true);
        var dirty = false;
        client.regional_scan_passes += 1;
        var known = client.subscriptions.iterator();
        while (known.next()) |entry| {
            if (builtin.is_test) if (self.instrumentation.work) |work| {
                work.dirty_probe_entries += 1;
            };
            if (self.index.dirty(entry.key_ptr.*, entry.value_ptr.job_cursor)) {
                dirty = true;
                break;
            }
        }
        if (!dirty and !refresh and !check_due) return;
        if (client.regional_gate == null) client.regional_gate = try PublicationBudget.create(self.allocator, self.io, 1, self.wake_context, self.wake);
        const gate = client.regional_gate.?;
        gate.reserve(1) catch return; // One owned task package per client, including time-only refreshes.
        self.next_time_sample.* += 1;
        gate.retain();
        var package: ResponsePackage = .{ .world_session = self.world_session, .regional_gate = gate, .regional_time = reference };
        defer package.deinit(self.allocator);
        try package.regional_jobs.ensureTotalCapacityPrecise(self.allocator, regional_job_stream.regions_per_package);
        const change_limit: usize = if (check_due) regional_job_stream.regions_per_package / 2 else regional_job_stream.regions_per_package;
        var scan: RegionalPublicationScan = .{ .remaining = client.subscriptions.count() };
        try self.appendRegionalJobChanges(client, &package, change_limit, &scan);
        // A rotating bounded watermark set detects packet loss even if the last
        // change was completion and this region will never change again.
        if (check_due and package.regional_jobs.items.len < regional_job_stream.regions_per_package) {
            var subscriptions = client.subscriptions.iterator();
            var position: usize = 0;
            while (subscriptions.next()) |entry| : (position += 1) {
                if (builtin.is_test) if (self.instrumentation.work) |work| {
                    work.check_entries += 1;
                };
                if (position < client.regional_check_cursor) {
                    if (builtin.is_test) if (self.instrumentation.work) |work| {
                        work.check_cursor_skips += 1;
                    };
                    continue;
                }
                client.regional_check_cursor = position + 1;
                if (self.index.dirty(entry.key_ptr.*, entry.value_ptr.job_cursor)) continue;
                package.regional_jobs.appendAssumeCapacity(self.index.check(entry.key_ptr.*, entry.value_ptr.id, entry.value_ptr.job_cursor));
                if (package.regional_jobs.items.len == regional_job_stream.regions_per_package) break;
            }
            if (client.regional_check_cursor >= client.subscriptions.count()) client.regional_check_cursor = 0;
            client.regional_check_time_ms = reference.time.milliseconds;
            client.regional_check_deadline = at + regional_job_stream.refresh_ms * std.time.ns_per_ms;
        }
        // Checks keep their reserved opportunity. Any share they do not use
        // carries more pages, including successive pages of one dense interest.
        try self.appendRegionalJobChanges(client, &package, regional_job_stream.regions_per_package, &scan);
        client.pending.regional_jobs = package.regional_jobs;
        client.pending.regional_time = package.regional_time;
        client.pending.regional_gate = package.regional_gate;
        package.regional_jobs = .empty;
        package.regional_gate = null;
    }

    const RegionalPublicationScan = struct {
        const Interest = struct { key: ChunkId, token: u64, position: usize, cursor: regional_job_stream.Cursor, unfinished: bool = true };
        remaining: usize,
        interests: [regional_job_stream.regions_per_package]Interest = undefined,
        count: usize = 0,
        unfinished: usize = 0,
        next: usize = 0,
    };

    fn appendRegionalJobChanges(self: *const Builder, client: *Client, package: *ResponsePackage, limit: usize, scan: *RegionalPublicationScan) !void {
        if (builtin.is_test) if (self.instrumentation.reference)
            return self.appendReference(client, package, limit);
        if (package.regional_jobs.items.len >= limit) return;
        const empty_cursor = client.regional_publish_cursor;
        if (scan.remaining != 0) first_sweep: {
            const start = @min(client.regional_publish_cursor, client.subscriptions.count());
            // Both append phases share this first fair sweep. Once it finishes,
            // only interests that emitted an unfinished page can contribute
            // again at this executor cut; at most one lease's worth fit here.
            for (0..2) |pass| {
                if (builtin.is_test) if (self.instrumentation.work) |work| {
                    work.change_iterator_starts += 1;
                };
                var subscriptions = client.subscriptions.iterator();
                var position: usize = 0;
                while (subscriptions.next()) |entry| : (position += 1) {
                    if (builtin.is_test) if (self.instrumentation.work) |work| {
                        work.change_entries += 1;
                    };
                    if (if (pass == 0) position < start else position >= start) {
                        if (builtin.is_test) if (self.instrumentation.work) |work| {
                            work.change_cursor_skips += 1;
                        };
                        continue;
                    }
                    client.regional_publish_cursor = (position + 1) % client.subscriptions.count();
                    scan.remaining -= 1;
                    const sub = entry.value_ptr;
                    if (self.index.dirty(entry.key_ptr.*, sub.job_cursor)) {
                        const update = try self.index.publication(self.allocator, entry.key_ptr.*, sub.id, sub.job_cursor);
                        package.regional_jobs.appendAssumeCapacity(update);
                        if (self.index.dirty(entry.key_ptr.*, update.cursor)) {
                            scan.interests[scan.count] = .{ .key = entry.key_ptr.*, .token = sub.id, .position = position, .cursor = update.cursor };
                            scan.count += 1;
                            scan.unfinished += 1;
                        }
                        if (package.regional_jobs.items.len == limit) return;
                    }
                    if (scan.remaining == 0) break :first_sweep;
                }
            }
        }
        while (package.regional_jobs.items.len < limit and scan.unfinished != 0) {
            if (builtin.is_test) if (self.instrumentation.work) |work| {
                work.unfinished_interest_visits += 1;
            };
            const interest = &scan.interests[scan.next];
            scan.next = (scan.next + 1) % scan.count;
            if (!interest.unfinished) continue;
            client.regional_publish_cursor = (interest.position + 1) % client.subscriptions.count();
            const update = try self.index.publication(self.allocator, interest.key, interest.token, interest.cursor);
            package.regional_jobs.appendAssumeCapacity(update);
            interest.cursor = update.cursor;
            if (!self.index.dirty(interest.key, interest.cursor)) {
                interest.unfinished = false;
                scan.unfinished -= 1;
            }
        }
        if (package.regional_jobs.items.len < limit) {
            // An exhausted old-style scan returned to its entry rotation even
            // when its last emitted page lay earlier in that circular sweep.
            client.regional_publish_cursor = empty_cursor;
        }
    }

    // Previous selection loop only: the real constructor, watermark share,
    // envelope allocator and commit remain shared by both measured paths.
    fn appendReference(self: *const Builder, client: *Client, package: *ResponsePackage, limit: usize) !void {
        while (package.regional_jobs.items.len < limit) {
            const start = @min(client.regional_publish_cursor, client.subscriptions.count());
            var appended = false;
            for (0..2) |pass| {
                if (self.instrumentation.work) |work| work.change_iterator_starts += 1;
                var subscriptions = client.subscriptions.iterator();
                var position: usize = 0;
                while (subscriptions.next()) |entry| : (position += 1) {
                    if (self.instrumentation.work) |work| work.change_entries += 1;
                    if (if (pass == 0) position < start else position >= start) {
                        if (self.instrumentation.work) |work| work.change_cursor_skips += 1;
                        continue;
                    }
                    client.regional_publish_cursor = (position + 1) % client.subscriptions.count();
                    const sub = entry.value_ptr;
                    var cursor = sub.job_cursor;
                    var i = package.regional_jobs.items.len;
                    while (i != 0) {
                        i -= 1;
                        const previous = package.regional_jobs.items[i];
                        if (previous.region != entry.key_ptr.* or previous.subscription_id != sub.id) continue;
                        cursor = previous.cursor;
                        break;
                    }
                    if (!self.index.dirty(entry.key_ptr.*, cursor)) continue;
                    package.regional_jobs.appendAssumeCapacity(try self.index.publication(self.allocator, entry.key_ptr.*, sub.id, cursor));
                    appended = true;
                    if (package.regional_jobs.items.len == limit) return;
                }
            }
            if (!appended) return;
        }
    }
};
