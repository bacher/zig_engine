# World service test fixtures

Use [PersistenceFixture](../src/voxel_app/testing/world_fixture.zig) for
headless scenarios that exercise the authority and its disk store. The fixture
uses a controlled clock and defaults to a flat world. Set `.dimensions`,
`.players` and `.time` to seed the layout, player records and initial world
time. Set `.generator` to choose a seeded flat or natural world. Advance time
through `fixture.service.advanceTo` or `advanceBy`.

The defaults preserve the legacy logistics tests. Manual scheduling suppresses
automatic quarry, construction, warehouse haul and log pile admissions while
the worker continues accepted jobs. The logistics food fixture uses a test
balance that starts unlimited. Use `.scheduling = .automatic` with
`.food = .local_payment` to run normal automatic admissions and food payment.

```zig
const std = @import("std");
const Fixture = @import("testing/world_fixture.zig").PersistenceFixture;

test "placed terrain survives the save cut" {
    const fixture = try Fixture.init(.{
        .scheduling = .automatic,
        .food = .local_payment,
    });
    defer fixture.deinit();

    const builder = try fixture.service.createClient();
    try std.testing.expectEqual(.success, try Fixture.operation(builder, .{
        .block = .{ 10, 10, 48 },
        .action = .{ .put = .snow },
    }));
    try fixture.save();
    try fixture.reopen();

    const restored = try fixture.service.createClient();
    try std.testing.expectEqual(.success, try Fixture.operation(restored, .{
        .block = .{ 10, 10, 48 },
        .action = .remove,
    }));
}
```

`save` waits for a successful ordinary save. Use `waitSave` with the returned
intent ID to inspect failures or exercise final-save fencing. `reopen` shuts down
the authority, recovers the disk store and starts a fresh service with the
fixture's original generator, scheduling and food options and default service limits. Use
`reopenWithLimits` for other limits. Create new clients after reopen.

Use `stop` and `start` to install I/O faults on the open store between worker
lifetimes. `startUsing` selects a specific constructor for that start only. If
the fixture was initialized with defaults, the next `reopen` returns to manual
scheduling and the unlimited logistics food balance. The same deferred cleanup
covers each lifecycle state.

[Worker helpers](../src/voxel_app/testing/worker.zig) run setup or assertions at
the authority's normal turn boundary. Call `run(service, context, callback)`
from the test thread for a callback with the signature `fn (Context,
*WorldDataService) !Result`. Keep callbacks short and return owned results or
values. For a cold read, `waitForTerrain` retries `error.DependencyPending` with
a wall-clock deadline and preserves the controlled world time. Each retry
executes the callback again, so use it for probes or retry-safe actions.

```sh
zig build test-world-service -Dtest-filter='one save cut'
```
