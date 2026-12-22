const std = @import("std");
const geometry = @import("direct_workbench_geometry.zig");
const discovery = @import("direct_workbench_discovery.zig");
const allocation = @import("direct_workbench_allocation.zig");
const Offer = allocation.Offer;
const Identity = allocation.Identity;
const Request = allocation.Request;
const SearchStep = allocation.SearchStep;
const Bench = discovery.Bench;
const Round = allocation.Round(discovery.TurnSearch, discovery.Query);

test {
    _ = geometry;
    _ = discovery;
    _ = allocation;
}

const Workshop = struct {
    index: *const discovery.Index,
    producers: [2]Bench,
    consumers: [2]Bench,
    unfunded: ?Identity = null,

    fn benchAt(benches: [2]Bench, identity: Identity) Bench {
        for (benches) |bench| if (bench.identity.eql(identity)) return bench;
        unreachable;
    }

    fn canPay(self: *const Workshop, source: Identity) bool {
        return if (self.unfunded) |blocked| !source.eql(blocked) else true;
    }

    fn afterOffer(after: ?Offer, offer: Offer, _: u64) bool {
        return if (after) |prior| (discovery.Rotation{}).precedes(prior, offer) else true;
    }

    pub fn precedes(_: *const Workshop, a: Offer, b: Offer) bool {
        return (discovery.Rotation{}).precedes(a, b);
    }

    pub fn propose(self: *const Workshop, source: Identity, search: *?discovery.TurnSearch, after: ?Offer) SearchStep {
        if (!self.canPay(source)) return .exhausted;
        if (search.* == null) search.* = .init(self.index, benchAt(self.producers, source), &.{.planks}, .{});
        return switch (search.*.?.step(self.index, after, afterOffer)) {
            .pending => .pending,
            .invalidated => .invalidated,
            .complete => |offer| if (offer) |found| .{ .offer = found } else .exhausted,
        };
    }

    pub fn reconsider(self: *const Workshop, request: Request, search: *?discovery.Query) SearchStep {
        const consumer = benchAt(self.consumers, request.object);
        if (search.* == null) search.* = self.index.query(.output, consumer, &.{request.target.input});
        return switch (self.index.step(&search.*.?)) {
            .pending => .pending,
            .invalidated => .invalidated,
            .done => .exhausted,
            .candidate => |candidate| blk: {
                if (!self.canPay(candidate.bench.identity)) break :blk .pending;
                const proposal = discovery.benchOffer(self.index.world, candidate.bench, consumer, candidate.material) catch break :blk .pending;
                break :blk .{ .offer = proposal.offer };
            },
        };
    }
};

fn benchAtX(id: u64, x: u32) Bench {
    return .{
        .identity = .{ .world_session = 1, .id = id, .lifetime = id, .kind = .workbench },
        .geometry = .{ .middle = .{ x, 40, 40 }, .front = .north },
    };
}

fn finishRound(round: *Round, workshop: *const Workshop, budget: usize) !void {
    for (0..budget) |_| {
        if (round.complete()) return;
        round.step(workshop);
    }
    return error.RoundDidNotFinish;
}

test "direct allocation resolves bounded spatial searches and reopens a failed winner" {
    const allocator = std.testing.allocator;
    var index = discovery.Index.init(.{ 256, 256, 256 });
    defer index.deinit(allocator);
    var workshop: Workshop = .{
        .index = &index,
        .producers = .{ benchAtX(1, 20), benchAtX(2, 38) },
        .consumers = .{ benchAtX(3, 40), benchAtX(4, 70) },
    };
    var round = try Round.init(allocator, 2);
    defer round.deinit(allocator);
    for (workshop.producers) |producer| {
        try index.set(allocator, .output, .planks, producer);
        try round.addProducer(producer.identity);
    }
    for (workshop.consumers) |consumer| try index.set(allocator, .input, .planks, consumer);
    round.seal();

    const primary: Request = .{ .object = workshop.consumers[0].identity, .target = .{ .input = .planks } };
    const secondary: Request = .{ .object = workshop.consumers[1].identity, .target = .{ .input = .planks } };
    round.step(&workshop);
    try std.testing.expectEqual(.pending, round.requestDecision(primary));
    try finishRound(&round, &workshop, 64);
    const winner = round.requestDecision(primary).direct;
    try std.testing.expect(winner.source.eql(workshop.producers[1].identity));
    try std.testing.expect(round.requestDecision(secondary).direct.source.eql(workshop.producers[0].identity));

    workshop.unfunded = winner.source;
    index.touch(.output, .planks, workshop.producers[1]);
    try std.testing.expect(round.rejected(winner));
    round.step(&workshop);
    try std.testing.expectEqual(.pending, round.requestDecision(primary));
    try finishRound(&round, &workshop, 64);
    try std.testing.expect(round.requestDecision(primary).direct.source.eql(workshop.producers[0].identity));
    try std.testing.expectEqual(.fallback, round.requestDecision(secondary));
}
