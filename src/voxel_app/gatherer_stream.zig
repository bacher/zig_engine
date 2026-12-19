//! Gatherer state shared with clients through the basket's terrain subscription.
const gatherer = @import("gatherer_state.zig");
const Time = @import("world_clock.zig").Time;

/// Gatherer IDs are never reused within a world session.
pub const Identity = struct { world_session: u64, id: gatherer.Id };

pub const Snapshot = struct {
    identity: Identity,
    record: gatherer.Record,
    time: Time,

    pub fn project(self: Snapshot, now: Time) gatherer.Projection {
        return self.record.project(Time.max(now, self.time));
    }
};
