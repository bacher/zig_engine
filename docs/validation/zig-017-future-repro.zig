//! Zig 0.17.1 aarch64-macos: Threaded.Future underallocates an aligned result.
//! Upstream: https://codeberg.org/ziglang/zig/issues/37586
//! Run independently of this project: zig test docs/validation/zig-017-future-repro.zig
const std = @import("std");
const Position = @Vector(3, f64);
const Result = (std.Io.Cancelable || error{ InvalidSearch, MissingData, NoSurface, NoSpace, ServiceStopped })!Position;
const Context = struct { mutex: std.Io.Mutex = .init };

fn wait(context: *Context, _: u64) Result {
    const io = std.testing.io;
    try context.mutex.lock(io);
    defer context.mutex.unlock(io);
    return .{ 1, 2, 3 };
}

test "cancel future with pointer and integer context and SIMD error union result" {
    const io = std.testing.io;
    std.debug.print("Position size={d} alignment={d}; Result size={d} alignment={d}\n", .{ @sizeOf(Position), @alignOf(Position), @sizeOf(Result), @alignOf(Result) });
    for (0..100) |_| {
        var context: Context = .{};
        context.mutex.lockUncancelable(io);
        var task = try io.concurrent(wait, .{ &context, @as(u64, 1) });
        const result = task.cancel(io);
        context.mutex.unlock(io);
        try std.testing.expectError(error.Canceled, result);
    }
}
