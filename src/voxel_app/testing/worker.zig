//! Execute fixture setup and probes on the live world authority.
const std = @import("std");
const service_module = @import("../world_data_service.zig");
const WorldDataService = service_module.WorldDataService;

pub const Call = struct {
    context: *anyopaque,
    run: *const fn (*WorldDataService, *anyopaque) void,
    done: std.Io.Event = .unset,
};

/// The caller owns the context and keeps the service alive until the callback
/// returns. Call from the test thread with at most one call outstanding.
pub fn run(service: *WorldDataService, context: anytype, comptime apply: anytype) @typeInfo(@TypeOf(apply)).@"fn".return_type.? {
    const Invocation = struct {
        context: @TypeOf(context),
        result: @typeInfo(@TypeOf(apply)).@"fn".return_type.? = undefined,

        fn invoke(worker: *WorldDataService, raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result = apply(self.context, worker);
        }
    };
    var invocation: Invocation = .{ .context = context };
    var call: Call = .{ .context = &invocation, .run = Invocation.invoke };
    service_module.Testing.invoke(service, &call);
    return invocation.result;
}

/// Retry a probe with pending cold terrain dependencies. Polling gives the I/O
/// worker time to deliver reads and leaves the controlled world clock alone.
pub fn waitForTerrain(service: *WorldDataService, context: anytype, comptime apply: anytype) !void {
    const io = service.io;
    const deadline = service_module.persistence.now(io) + 10 * std.time.ns_per_s;
    while (service_module.persistence.now(io) < deadline) {
        run(service, context, apply) catch |err| {
            if (err != error.DependencyPending) return err;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            continue;
        };
        return;
    }
    return error.TestTerrainTimeout;
}
