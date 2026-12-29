//! Client intents and replies for one-time cutting orders.
const orders = @import("tree_cut_orders.zig");

pub const Status = enum {
    success,
    invalid_bounds,
    cell_budget,
    chunk_budget,
    too_many_targets,
    no_eligible_trees,
    selection_changed,
    missing_data,
    resource_exhausted,
    invalid_order,
    out_of_reach,
    service_stopped,
};

/// The count is advisory. Only the authority supplies the target identities.
pub const Confirmation = struct {
    selection: orders.Selection,
    reviewed_count: u16,
};

pub const Management = struct {
    world_session: u64,
    id: orders.Id,
    viewpoint: [3]f64,
    action: enum { stop, enable, cancel },
};

pub const Payload = union(enum) {
    confirm: Confirmation,
    manage: Management,
};

pub const Review = struct {
    selection: orders.Selection,
    status: Status,
    eligible: ?u16 = null,
    worker_limit: ?u64 = null,
};

pub const Result = struct {
    request_id: u64,
    command: ?@import("construction_state.zig").CommandIdentity,
    status: Status,
    order_id: ?orders.Id = null,
    mode: ?orders.Mode = null,
    eligible: ?u16 = null,
    count_change: ?i32 = null,
    worker_limit: ?u64 = null,
};
