const zone = @import("extraction_zone.zig");
const CommandIdentity = @import("construction_state.zig").CommandIdentity;

pub const Registration = struct {
    bounds: zone.Bounds,
};

pub const SetEnabled = struct {
    identity: @import("construction_state.zig").Identity,
    viewpoint: [3]f64,
    enabled: bool,
};

pub const Status = enum {
    success,
    invalid_bounds,
    cell_budget,
    chunk_budget,
    overlap,
    unsupported_material,
    would_remove_support,
    support_unproven,
    missing_data,
    resource_exhausted,
    invalid_quarry,
    out_of_reach,
};

pub const Result = struct {
    request_id: u64,
    command: ?CommandIdentity = null,
    status: Status,
    zone_id: ?u64 = null,
    zone: ?@import("extraction_zone_state.zig").Record = null,
    failure: ?@import("block_rules.zig").Failure = null,
};
