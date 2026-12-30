//! Client requests, reply consumption, and state scoped to a service endpoint.

const std = @import("std");
const Io = std.Io;
const WorldDataService = @import("world_data_service.zig").WorldDataService;
const Mailbox = @import("world_service_mailbox.zig").Mailbox;
const protocol = @import("world_service_protocol.zig");
const Request = protocol.Request;
const ChunkResponse = protocol.ChunkResponse;
const FoodWaitResponse = protocol.FoodWaitResponse;
const Representation = protocol.Representation;
const ResponsePackage = protocol.ResponsePackage;
const StandingSpaceError = protocol.StandingSpaceError;
const StandingSpaceRequest = protocol.StandingSpaceRequest;
const StandingSpaceResponse = protocol.StandingSpaceResponse;
const BlockOperation = @import("world.zig").BlockOperation;
const ChunkId = @import("consts.zig").ChunkId;
const blueprint = @import("blueprint.zig");
const BlueprintResult = @import("blueprint_result.zig").Result;
const blueprint_wire = @import("persistence/blueprints.zig");
const format = @import("persistence/format.zig");
const commands = @import("construction_commands.zig");
const construction_scheduler = @import("construction_scheduler.zig");
const construction_stream = @import("construction_stream.zig");
const direct_workbench_discovery = @import("direct_workbench_discovery.zig");
const extraction_zone_commands = @import("extraction_zone_commands.zig");
const gatherer_commands = @import("gatherer_commands.zig");
const hand_crafting = @import("hand_crafting.zig");
const PublicationBudget = @import("construction_publication_budget.zig").Budget;
const regional_job_stream = @import("regional_job_stream.zig");
const standing_space = @import("standing_space.zig");
const tree_commands = @import("tree_commands.zig");
const tree_cut_order_commands = @import("tree_cut_order_commands.zig");
const tree_cut_orders = @import("tree_cut_orders.zig");
const tree_edits = @import("tree_edits.zig");
const warehouse_commands = @import("warehouse_commands.zig");
const warehouse_state = @import("warehouse_state.zig");
const warehouse_stream = @import("warehouse_stream.zig");
const workbench_commands = @import("workbench_commands.zig");

/// One endpoint per producer/consumer thread. Endpoints and their queued replies are owned
/// by the service and remain alive until it is destroyed. Stop all clients' tasks first.
pub const Client = struct {
    service: *WorldDataService,
    // The request mailbox mutex protects the session and command ledger.
    client_session: u64 = 0,
    command_session_ready: bool = true,
    command_ledger: commands.Ledger = .{},
    command_save_keys: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    command_save_key_bytes: usize = 0,
    responses: Mailbox(ResponsePackage) = .{},
    /// Value-only query replies never consume chunk packages or create subscriptions.
    space_responses: Mailbox(StandingSpaceResponse) = .{},
    tree_inspection_mutex: Io.Mutex = .init,
    tree_inspection_pending: bool = false,
    tree_inspection: ?tree_edits.Inspection = null,
    tree_cut_preview_mutex: Io.Mutex = .init,
    tree_cut_preview_pending: bool = false,
    tree_cut_preview: ?tree_cut_order_commands.Review = null,
    food_wait_responses: Mailbox(FoodWaitResponse) = .{},
    // Owned by the worker and scoped to this client's selected object.
    food_wait_inspection: FoodWaitInspection = .{},
    blueprint_results: Mailbox(BlueprintResult) = .{},
    warehouse_results: Mailbox(warehouse_commands.Result) = .{},
    workbench_results: Mailbox(workbench_commands.Result) = .{},
    gatherer_results: Mailbox(gatherer_commands.Result) = .{},
    craft_results: Mailbox(hand_crafting.Result) = .{},
    player_state_mutex: Io.Mutex = .init,
    player_state: ?hand_crafting.State = null,
    extraction_zone_results: Mailbox(extraction_zone_commands.Result) = .{},
    /// Worker-owned successful Save identities, scoped to this endpoint's
    /// lifetime. Automatic transport identities and explicit retry keys differ.
    blueprint_save_keys: std.AutoHashMapUnmanaged(BlueprintSaveKey, u64) = .empty,
    /// Worker-owned package under construction.
    pending: ResponsePackage = .{},
    regional_gate: ?*PublicationBudget = null,
    regional_time_sent: ?regional_job_stream.TimeReference = null,
    regional_check_cursor: usize = 0,
    regional_publish_cursor: usize = 0,
    regional_check_time_ms: ?u64 = null,
    regional_check_deadline: ?i96 = null,
    regional_retry_deadline: ?i96 = null,
    regional_scan_passes: u64 = 0,
    // Request IDs are advanced by the endpoint producer.
    next_request_id: u64 = 1,
    simulation: bool = false,
    resolved_request: u64 = 0,
    last_operation_id: u64 = 0,
    checkpoint_mutex: Io.Mutex = .init,
    checkpoint_queued: bool = false,
    registered_player_id: ?u64 = null,
    registered_player_ready: bool = false,
    registered_player_queued: bool = false,
    /// Accepted authority registration. The producer can queue another ID
    /// before the worker has finished replacing the old body's presence.
    body_player: ?u64 = null,
    latest_checkpoint: ?PlayerCheckpoint = null,
    eligible_checkpoint: ?PlayerCheckpoint = null,

    /// Only accessed by the service worker. Values identify subscription generations.
    subscriptions: std.AutoHashMapUnmanaged(ChunkId, Subscription) = .empty,
    construction_subscriptions: std.AutoHashMapUnmanaged(u64, ConstructionSubscription) = .empty,
    warehouse_subscriptions: std.AutoHashMapUnmanaged(u64, WarehouseSubscription) = .empty,
    construction_definitions: std.AutoHashMapUnmanaged(u64, void) = .empty,
    blueprint_library_pending: bool = false,

    const PlayerCheckpoint = struct { player: format.Player, after_request: u64 };

    fn ensureCommandSession(self: *Client) void {
        if (self.client_session != 0) return;
        self.client_session = self.service.next_client_session;
        self.service.next_client_session = std.math.add(u64, self.client_session, 1) catch @panic("client sessions exhausted");
    }

    fn automaticTarget(self: *const Client, operation: BlockOperation) ?construction_stream.Identity {
        const target = operation.blueprint orelse return null;
        return .{ .world_session = self.service.world_session, .id = target.instance_id, .lifetime = target.instance_id };
    }

    /// Identity reservation does not enqueue or advance the sequence. Retain it
    /// across a retryable enqueue failure; a successful admission advances it.
    pub fn nextExternalCommand(self: *Client) commands.Identity {
        const service = self.service;
        service.requests.mutex.lockUncancelable(service.io);
        defer service.requests.mutex.unlock(service.io);
        self.ensureCommandSession();
        return .{ .world_session = service.world_session, .client_session = self.client_session, .sequence = self.command_ledger.next_sequence };
    }

    fn submitExternalLocked(self: *Client, requested: ?commands.Identity, intent: commands.Intent, request: Request) !commands.Submission {
        const service = self.service;
        if (service.requests.is_closed or service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        // Malformed floating-point payloads never consume an identity. NaNs
        // would otherwise make an identical retry compare unequal to itself.
        if (intent == .warehouse) {
            for (intent.warehouse.actor.viewpoint) |coordinate| {
                if (!std.math.isFinite(coordinate) or @abs(coordinate) >= 0x1p62) return error.InvalidCommandSession;
            }
            const aimed = switch (intent.warehouse.action) {
                .register => |value| value.aim_cell,
                .transfer => |value| value.aim_cell,
                else => null,
            };
            if (aimed) |cell| for (0..3) |axis| {
                if (cell[axis] >= service.layout.size_in_blocks[axis]) return error.InvalidCommandSession;
            };
        }
        if (intent == .quarry_mode) for (intent.quarry_mode.viewpoint) |coordinate| {
            if (!std.math.isFinite(coordinate) or @abs(coordinate) >= 0x1p62) return error.InvalidCommandSession;
        };
        if (intent == .tree_cut_order and intent.tree_cut_order == .manage) for (intent.tree_cut_order.manage.viewpoint) |coordinate| {
            if (!std.math.isFinite(coordinate) or @abs(coordinate) >= 0x1p62) return error.InvalidCommandSession;
        };
        if (intent == .workbench or intent == .gatherer) {
            const actor = if (intent == .workbench) intent.workbench.actor else intent.gatherer.actor;
            const aimed = if (intent == .workbench) intent.workbench.action.target().aim_cell else intent.gatherer.action.target().aim_cell;
            for (actor.viewpoint) |coordinate| {
                if (!std.math.isFinite(coordinate) or @abs(coordinate) >= 0x1p62) return error.InvalidCommandSession;
            }
            for (aimed, @as([3]u32, service.layout.size_in_blocks)) |coordinate, limit| {
                if (coordinate >= limit) return error.InvalidCommandSession;
            }
        }
        if (intent == .tree_action) {
            for (intent.tree_action.viewpoint) |coordinate| {
                if (!std.math.isFinite(coordinate) or @abs(coordinate) >= 0x1p62) return error.InvalidCommandSession;
            }
            if (intent.tree_action.body_position) |body| for (body.feet) |coordinate| {
                if (!std.math.isFinite(coordinate) or @abs(coordinate) >= 0x1p62) return error.InvalidCommandSession;
            };
            for (intent.tree_action.action.hit(), @as([3]u32, service.layout.size_in_blocks)) |coordinate, limit| {
                if (coordinate >= limit) return error.InvalidCommandSession;
            }
        }
        const counted_operation = request == .operation or request == .tree_action or request == .tree_cut_order or request == .register_extraction_zone or request == .quarry_mode or request == .hand_craft or request == .workbench or request == .gatherer;
        const external = requested != null or request == .tree_cut_order or (!self.simulation and service.world_session != 0);
        var owned = request;
        var submission: commands.Submission = undefined;
        if (external) {
            self.ensureCommandSession();
            if (!self.command_session_ready) return error.CommandResyncRequired;
            const identity = requested orelse commands.Identity{ .world_session = service.world_session, .client_session = self.client_session, .sequence = self.command_ledger.next_sequence };
            if (identity.world_session != service.world_session or identity.client_session != self.client_session or identity.sequence == 0) return error.InvalidCommandSession;
            if (intent == .operation) {
                if (intent.operation.operation.blueprint) |target| {
                    const typed = intent.operation.target orelse return error.InvalidCommandSession;
                    if (typed.kind != .construction or typed.world_session != service.world_session or typed.id != target.instance_id or typed.lifetime == 0) return error.InvalidCommandSession;
                } else if (intent.operation.target != null) return error.InvalidCommandSession;
            }
            if (try self.command_ledger.existing(identity, intent)) |existing| return existing;
            if (counted_operation and service.outstanding_operations.load(.monotonic) >= service.limits.pending_commands) return error.Busy;
            try service.requests.items.ensureUnusedCapacity(service.allocator, 1);
            service.command_budget.record_limit = service.limits.pending_commands;
            service.command_budget.byte_limit = service.limits.command_intent_bytes;
            submission = self.command_ledger.admit(service.allocator, &service.command_budget, identity, self.next_request_id, intent) catch |err| {
                self.command_ledger.trimEmpty(service.allocator, &service.command_budget);
                return err;
            };
            switch (owned) {
                .operation => |*edit| edit.command = identity,
                .tree_action => |*edit| edit.command = identity,
                .tree_cut_order => |*edit| edit.command = identity,
                .blueprint_save => |*save| save.command = identity,
                .blueprint_apply => |*apply| apply.command = identity,
                .warehouse => |*edit| edit.command = identity,
                .workbench => |*edit| edit.command = identity,
                .gatherer => |*edit| edit.command = identity,
                .register_extraction_zone => |*registration| registration.command = identity,
                .quarry_mode => |*mode| mode.command = identity,
                .hand_craft => |*craft| craft.command = identity,
                else => unreachable,
            }
        } else {
            if (counted_operation and service.outstanding_operations.load(.monotonic) >= service.limits.pending_commands) return error.Busy;
            try service.requests.items.ensureUnusedCapacity(service.allocator, 1);
            submission = .{ .request_id = self.next_request_id, .command = .{ .world_session = service.world_session, .client_session = self.client_session, .sequence = 0 }, .disposition = .queued };
        }
        switch (owned) {
            .operation => |*edit| edit.counted = true,
            .tree_action => |*edit| edit.counted = true,
            .tree_cut_order => |*edit| edit.counted = true,
            .register_extraction_zone => |*registration| registration.counted = true,
            .quarry_mode => |*mode| mode.counted = true,
            .hand_craft => |*craft| craft.counted = true,
            .workbench => |*edit| edit.counted = true,
            .gatherer => |*edit| edit.counted = true,
            else => {},
        }
        if (counted_operation) _ = service.outstanding_operations.fetchAdd(1, .acq_rel);
        service.requests.items.appendAssumeCapacity(owned);
        self.next_request_id = std.math.add(u64, self.next_request_id, 1) catch @panic("request IDs exhausted");
        self.last_operation_id = submission.request_id;
        service.requests.not_empty.signal(service.io);
        return submission;
    }

    pub fn trySubmitOperationCommand(self: *Client, command: commands.Identity, operation: BlockOperation, target: ?construction_stream.Identity) !commands.Submission {
        operation.validate(self.service.layout);
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .operation = .{ .operation = operation, .target = target } }, .{ .operation = .{ .client = self, .request_id = self.next_request_id, .operation = operation, .target = target } });
    }

    pub fn trySubmitTreeAction(self: *Client, payload: tree_commands.Payload) !commands.Submission {
        return self.submitTreeAction(null, payload);
    }

    pub fn tryTreeActionCommand(self: *Client, command: commands.Identity, payload: tree_commands.Payload) !commands.Submission {
        return self.submitTreeAction(command, payload);
    }

    fn submitTreeAction(self: *Client, command: ?commands.Identity, payload: tree_commands.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .tree_action = payload }, .{ .tree_action = .{
            .client = self,
            .request_id = self.next_request_id,
            .payload = payload,
        } });
    }

    /// One advisory read per endpoint, in a separate bounded queue budget.
    /// The caller can retry a busy endpoint on a later frame.
    pub fn tryInspectTree(self: *Client, target: tree_edits.InspectionTarget) SubmitError!void {
        const root = switch (target) {
            .planting => |root| root,
            .growth => |tree| tree.instance.root,
        };
        const service = self.service;
        for (root, @as([3]u32, service.layout.size_in_blocks)) |coordinate, limit| {
            if (coordinate >= limit) return error.InvalidCommandSession;
        }
        if (!self.tree_inspection_mutex.tryLock()) return error.Busy;
        defer self.tree_inspection_mutex.unlock(service.io);
        if (self.tree_inspection_pending) return error.Busy;
        const queue = &service.requests;
        if (!queue.mutex.tryLock()) return error.Busy;
        defer queue.mutex.unlock(service.io);
        if (queue.is_closed or service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        if (service.outstanding_tree_inspections.load(.monotonic) >= 8) return error.Busy;
        try queue.items.append(service.allocator, .{ .inspect_tree = .{ .client = self, .target = target } });
        _ = service.outstanding_tree_inspections.fetchAdd(1, .acq_rel);
        self.tree_inspection_pending = true;
        queue.not_empty.signal(service.io);
    }

    pub fn pollTreeInspection(self: *Client) ?tree_edits.Inspection {
        if (!self.tree_inspection_mutex.tryLock()) return null;
        defer self.tree_inspection_mutex.unlock(self.service.io);
        const reply = self.tree_inspection orelse return null;
        self.tree_inspection = null;
        self.tree_inspection_pending = false;
        return reply;
    }

    /// One advisory request per endpoint. A reply is matched by its full
    /// selection and can be discarded when the player changes the draft.
    pub fn tryPreviewTreeCutOrder(self: *Client, selection: tree_cut_orders.Selection) SubmitError!void {
        const service = self.service;
        if (!self.tree_cut_preview_mutex.tryLock()) return error.Busy;
        defer self.tree_cut_preview_mutex.unlock(service.io);
        if (self.tree_cut_preview_pending) return error.Busy;
        const queue = &service.requests;
        if (!queue.mutex.tryLock()) return error.Busy;
        defer queue.mutex.unlock(service.io);
        if (queue.is_closed or service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        if (service.outstanding_tree_cut_previews.load(.monotonic) >= tree_cut_preview_slots) return error.Busy;
        try queue.items.append(service.allocator, .{ .tree_cut_preview = .{ .client = self, .selection = selection } });
        _ = service.outstanding_tree_cut_previews.fetchAdd(1, .acq_rel);
        self.tree_cut_preview_pending = true;
        queue.not_empty.signal(service.io);
    }

    pub fn pollTreeCutOrderPreview(self: *Client) ?tree_cut_order_commands.Review {
        if (!self.tree_cut_preview_mutex.tryLock()) return null;
        defer self.tree_cut_preview_mutex.unlock(self.service.io);
        const reply = self.tree_cut_preview orelse return null;
        self.tree_cut_preview = null;
        self.tree_cut_preview_pending = false;
        return reply;
    }

    pub fn tryTreeCutOrder(self: *Client, payload: tree_cut_order_commands.Payload) !commands.Submission {
        return self.submitTreeCutOrder(null, payload);
    }

    pub fn tryTreeCutOrderCommand(self: *Client, command: commands.Identity, payload: tree_cut_order_commands.Payload) !commands.Submission {
        return self.submitTreeCutOrder(command, payload);
    }

    fn submitTreeCutOrder(self: *Client, command: ?commands.Identity, payload: tree_cut_order_commands.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .tree_cut_order = payload }, .{ .tree_cut_order = .{
            .client = self,
            .request_id = self.next_request_id,
            .payload = payload,
        } });
    }

    /// Collect and acknowledge completed commands in one step. The ledger
    /// also serves retries, so explicit acknowledgments retire the same copy.
    pub fn takeTreeCutOrderResults(self: *Client, out: *std.ArrayList(tree_cut_order_commands.Result)) !void {
        std.debug.assert(out.items.len == 0);
        const service = self.service;
        service.requests.mutex.lockUncancelable(service.io);
        defer service.requests.mutex.unlock(service.io);
        const ledger = &self.command_ledger;
        var count: usize = 0;
        for (ledger.records.items) |record| {
            if (!record.acknowledged and record.outcome != null and record.outcome.? == .tree_cut_order) count += 1;
        }
        try out.ensureUnusedCapacity(service.allocator, count);
        for (ledger.records.items) |record| if (!record.acknowledged) {
            if (record.outcome) |outcome| if (outcome == .tree_cut_order) out.appendAssumeCapacity(outcome.tree_cut_order);
        };
        for (out.items) |result| _ = ledger.acknowledge(service.allocator, &service.command_budget, result.command.?.sequence);
    }

    pub fn tryRegisterExtractionZone(self: *Client, registration: extraction_zone_commands.Registration) !commands.Submission {
        return self.submitExtractionZone(null, registration);
    }

    pub fn tryRegisterExtractionZoneCommand(self: *Client, command: commands.Identity, registration: extraction_zone_commands.Registration) !commands.Submission {
        return self.submitExtractionZone(command, registration);
    }

    fn submitExtractionZone(self: *Client, command: ?commands.Identity, registration: extraction_zone_commands.Registration) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .register_extraction_zone = registration }, .{ .register_extraction_zone = .{ .client = self, .request_id = self.next_request_id, .registration = registration } });
    }

    pub fn trySetQuarryEnabled(self: *Client, payload: extraction_zone_commands.SetEnabled) !commands.Submission {
        return self.submitQuarryMode(null, payload);
    }

    pub fn trySetQuarryEnabledCommand(self: *Client, command: commands.Identity, payload: extraction_zone_commands.SetEnabled) !commands.Submission {
        return self.submitQuarryMode(command, payload);
    }

    fn submitQuarryMode(self: *Client, command: ?commands.Identity, payload: extraction_zone_commands.SetEnabled) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .quarry_mode = payload }, .{ .quarry_mode = .{ .client = self, .request_id = self.next_request_id, .payload = payload } });
    }

    pub fn takeExtractionZoneResults(self: *Client, out: *std.ArrayList(extraction_zone_commands.Result)) void {
        self.extraction_zone_results.takeAll(self.service.io, out);
        for (out.items) |result| if (result.command) |identity| {
            _ = self.acknowledgeExternalCommand(identity);
        };
    }

    pub fn tryWarehouseCommand(self: *Client, command: commands.Identity, payload: warehouse_commands.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .warehouse = payload }, .{ .warehouse = .{ .client = self, .request_id = self.next_request_id, .payload = payload } });
    }

    pub fn trySubmitWarehouse(self: *Client, payload: warehouse_commands.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(null, .{ .warehouse = payload }, .{ .warehouse = .{ .client = self, .request_id = self.next_request_id, .payload = payload } });
    }

    pub fn trySubmitWorkbench(self: *Client, payload: workbench_commands.Payload) !commands.Submission {
        return self.tryWorkbenchCommand(null, payload);
    }

    pub fn tryWorkbenchCommand(self: *Client, command: ?commands.Identity, payload: workbench_commands.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .workbench = payload }, .{ .workbench = .{ .client = self, .request_id = self.next_request_id, .payload = payload } });
    }

    pub fn takeWorkbenchResults(self: *Client, out: *std.ArrayList(workbench_commands.Result)) void {
        self.workbench_results.takeAll(self.service.io, out);
        for (out.items) |result| if (result.command) |identity| {
            _ = self.acknowledgeExternalCommand(identity);
        };
    }

    pub fn trySubmitGatherer(self: *Client, payload: gatherer_commands.Payload) !commands.Submission {
        return self.tryGathererCommand(null, payload);
    }

    pub fn tryGathererCommand(self: *Client, command: ?commands.Identity, payload: gatherer_commands.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .gatherer = payload }, .{ .gatherer = .{ .client = self, .request_id = self.next_request_id, .payload = payload } });
    }

    pub fn takeGathererResults(self: *Client, out: *std.ArrayList(gatherer_commands.Result)) void {
        self.gatherer_results.takeAll(self.service.io, out);
        for (out.items) |result| if (result.command) |identity| {
            _ = self.acknowledgeExternalCommand(identity);
        };
    }

    /// The UI reads this coalesced replica, never the synchronous world owner.
    /// It includes the inventory, schedule and authority clock from one cut.
    pub fn playerState(self: *Client) ?hand_crafting.State {
        self.checkpoint_mutex.lockUncancelable(self.service.io);
        defer self.checkpoint_mutex.unlock(self.service.io);
        self.player_state_mutex.lockUncancelable(self.service.io);
        defer self.player_state_mutex.unlock(self.service.io);
        const value = self.player_state orelse return null;
        return if (self.registered_player_id == value.player_id) value else null;
    }

    pub fn tryHandCraft(self: *Client, payload: hand_crafting.Payload) !commands.Submission {
        return self.tryHandCraftCommand(null, payload);
    }

    pub fn tryHandCraftCommand(self: *Client, command: ?commands.Identity, payload: hand_crafting.Payload) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .hand_craft = payload }, .{ .hand_craft = .{ .client = self, .request_id = self.next_request_id, .payload = payload } });
    }

    pub fn takeHandCraftResults(self: *Client, out: *std.ArrayList(hand_crafting.Result)) void {
        self.craft_results.takeAll(self.service.io, out);
        for (out.items) |result| if (result.command) |identity| {
            _ = self.acknowledgeExternalCommand(identity);
        };
    }

    pub fn takeWarehouseResults(self: *Client, out: *std.ArrayList(warehouse_commands.Result)) void {
        self.warehouse_results.takeAll(self.service.io, out);
        for (out.items) |result| {
            if (result.command) |identity| _ = self.acknowledgeExternalCommand(identity);
        }
    }

    pub fn trySubscribeWarehouse(self: *Client, identity: warehouse_stream.Identity) SubmitError!u64 {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        const token = self.next_request_id;
        try self.enqueueWarehouseControlLocked(.{ .warehouse_subscribe = .{ .client = self, .identity = identity, .token = token } });
        self.next_request_id = std.math.add(u64, token, 1) catch @panic("subscription IDs exhausted");
        return token;
    }

    pub fn tryResyncWarehouse(self: *Client, identity: warehouse_stream.Identity, token: u64) SubmitError!void {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        try self.enqueueWarehouseControlLocked(.{ .warehouse_resync = .{ .client = self, .identity = identity, .token = token } });
    }

    pub fn tryUnsubscribeWarehouse(self: *Client, identity: warehouse_stream.Identity, token: u64) SubmitError!void {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        try self.enqueueWarehouseControlLocked(.{ .warehouse_unsubscribe = .{ .client = self, .identity = identity, .token = token } });
    }

    fn enqueueWarehouseControlLocked(self: *Client, request: Request) SubmitError!void {
        const service = self.service;
        if (service.requests.is_closed or service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        // Releases have their own bounded allowance: retained subscribes must
        // never consume the admission needed to free a live subscription slot.
        const outstanding = warehouseControlCounter(service, std.meta.activeTag(request));
        if (outstanding.load(.monotonic) >= service.limits.pending_commands) return error.Busy;
        var owned = request;
        switch (owned) {
            .warehouse_subscribe, .warehouse_resync, .warehouse_unsubscribe => |*control| control.counted = true,
            else => unreachable,
        }
        try service.requests.items.append(service.allocator, owned);
        _ = outstanding.fetchAdd(1, .acq_rel);
        service.requests.not_empty.signal(service.io);
    }

    pub fn tryApplyBlueprintCommand(self: *Client, command: commands.Identity, owner: u64, definition_id: u64, origin: [3]u32, rotation: u2) !commands.Submission {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return self.submitExternalLocked(command, .{ .apply = .{ .owner = owner, .definition_id = definition_id, .origin = origin, .rotation = rotation } }, .{ .blueprint_apply = .{ .client = self, .request_id = self.next_request_id, .owner = owner, .definition_id = definition_id, .origin = origin, .rotation = rotation } });
    }

    /// Every successful disposition consumes the candidate. Replay returns only
    /// scalar outcome and never republishes an old mutable world snapshot.
    pub fn trySaveBlueprintCommand(self: *Client, command: commands.Identity, owner: u64, name: []const u8, candidate: *blueprint.CertifiedDefinition) !commands.Submission {
        return self.submitBlueprintSaveCommand(command, owner, name, candidate, null);
    }

    fn submitBlueprintSaveCommand(self: *Client, requested: ?commands.Identity, owner: u64, name: []const u8, candidate: *blueprint.CertifiedDefinition, legacy_key: ?u64) !commands.Submission {
        const service = self.service;
        const canonical = try blueprint_wire.trimmedName(name);
        const owned_name = try service.allocator.dupe(u8, canonical);
        errdefer service.allocator.free(owned_name);
        service.requests.mutex.lockUncancelable(service.io);
        defer service.requests.mutex.unlock(service.io);
        var command = requested;
        if (legacy_key) |key| if (!self.simulation and service.world_session != 0) {
            self.ensureCommandSession();
            if (self.command_save_keys.get(key)) |sequence| {
                command = .{ .world_session = service.world_session, .client_session = self.client_session, .sequence = sequence };
            } else {
                const limit = if (service.store) |store| store.limits.blueprints.max_definitions else (blueprint_wire.Limits{}).max_definitions;
                if (self.command_save_keys.count() >= limit) return error.Busy;
                var window: @import("construction_allocation_window.zig").Window = .{ .backing = service.allocator, .limit = service.limits.command_intent_bytes, .used = service.command_budget.bytes, .peak = service.command_budget.bytes };
                defer {
                    self.command_save_key_bytes += window.used - service.command_budget.bytes;
                    service.command_budget.bytes = window.used;
                }
                self.command_save_keys.ensureUnusedCapacity(window.allocator(), 1) catch |err| {
                    if (window.rejected) return error.Busy;
                    return err;
                };
            }
        };
        const submission = try self.submitExternalLocked(command, .{ .save = .{ .owner = owner, .name = canonical, .definition = candidate.definition } }, .{ .blueprint_save = .{ .client = self, .request_id = self.next_request_id, .owner = owner, .name = owned_name, .candidate = candidate.*, .idempotency_key = legacy_key } });
        if (legacy_key) |key| if (submission.command.sequence != 0) self.command_save_keys.putAssumeCapacity(key, submission.command.sequence);
        if (submission.disposition != .queued) {
            service.allocator.free(owned_name);
            candidate.deinit(service.allocator);
        }
        candidate.* = undefined;
        return submission;
    }

    pub fn acknowledgeExternalCommand(self: *Client, identity: commands.Identity) bool {
        const service = self.service;
        service.requests.mutex.lockUncancelable(service.io);
        defer service.requests.mutex.unlock(service.io);
        if (identity.world_session != service.world_session or identity.client_session != self.client_session) return false;
        return self.command_ledger.acknowledge(service.allocator, &service.command_budget, identity.sequence);
    }

    /// Accepted old-session work must finish and be collected before rotation.
    /// The new session remains fenced until its caller resynchronizes state.
    pub fn rotateExternalSession(self: *Client) !u64 {
        const service = self.service;
        service.requests.mutex.lockUncancelable(service.io);
        defer service.requests.mutex.unlock(service.io);
        if (self.command_ledger.records.items.len != 0) return error.Busy;
        self.client_session = 0;
        self.ensureCommandSession();
        self.command_ledger.next_sequence = 1;
        self.command_ledger.retired_through = 0;
        deinitCommandSaveKeys(self);
        self.command_session_ready = false;
        return self.client_session;
    }

    pub fn acknowledgeExternalResync(self: *Client, client_session: u64) bool {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        if (client_session != self.client_session) return false;
        self.command_session_ready = true;
        return true;
    }

    /// The operation owns the checked contents only after successful enqueue.
    pub fn trySaveBlueprint(self: *Client, owner: u64, name: []const u8, candidate: *blueprint.CertifiedDefinition) !u64 {
        return self.submitBlueprintSave(owner, name, candidate, null);
    }

    /// Reusing a key on this endpoint returns the original definition only for
    /// the same owner, canonical name, and immutable contents.
    pub fn trySaveBlueprintWithKey(self: *Client, owner: u64, name: []const u8, candidate: *blueprint.CertifiedDefinition, idempotency_key: u64) !u64 {
        return self.submitBlueprintSave(owner, name, candidate, idempotency_key);
    }

    fn submitBlueprintSave(self: *Client, owner: u64, name: []const u8, candidate: *blueprint.CertifiedDefinition, idempotency_key: ?u64) !u64 {
        return (try self.submitBlueprintSaveCommand(null, owner, name, candidate, idempotency_key)).request_id;
    }

    pub fn tryApplyBlueprint(self: *Client, owner: u64, definition_id: u64, origin: [3]u32, rotation: u2) !u64 {
        self.service.requests.mutex.lockUncancelable(self.service.io);
        defer self.service.requests.mutex.unlock(self.service.io);
        return (try self.submitExternalLocked(null, .{ .apply = .{ .owner = owner, .definition_id = definition_id, .origin = origin, .rotation = rotation } }, .{ .blueprint_apply = .{ .client = self, .request_id = self.next_request_id, .owner = owner, .definition_id = definition_id, .origin = origin, .rotation = rotation } })).request_id;
    }

    pub fn takeBlueprintResults(self: *Client, out: *std.ArrayList(BlueprintResult)) void {
        self.blueprint_results.takeAll(self.service.io, out);
        for (out.items) |result| {
            if (result.command) |identity| _ = self.acknowledgeExternalCommand(identity);
        }
    }

    pub fn tryRequestBlueprintDefinition(self: *Client, id: u64) SubmitError!void {
        try self.enqueueConstructionControl(.{ .blueprint_definition = .{ .client = self, .id = id } });
    }

    pub fn trySubscribeConstruction(self: *Client, identity: construction_stream.Identity) SubmitError!void {
        try self.enqueueConstructionControl(.{ .construction_subscribe = .{ .client = self, .identity = identity } });
    }

    /// Refresh existing explicit or visible-chunk interest, or resolve a stale
    /// retired reference. Subscribe first to retain a live site outside visibility.
    pub fn tryResyncConstruction(self: *Client, identity: construction_stream.Identity) SubmitError!void {
        try self.enqueueConstructionControl(.{ .construction_resync = .{ .client = self, .identity = identity } });
    }

    pub fn tryUnsubscribeConstruction(self: *Client, identity: construction_stream.Identity) SubmitError!void {
        try self.enqueueConstructionControl(.{ .construction_unsubscribe = .{ .client = self, .identity = identity } });
    }

    /// Refresh task data for an existing terrain subscription only. Old tokens
    /// cannot resubscribe an evicted region or replace a newer generation.
    pub fn tryResyncRegionalJobs(self: *Client, region: ChunkId, token: u64) SubmitError!void {
        try self.enqueueConstructionControl(.{ .regional_jobs_resync = .{ .client = self, .region = region, .token = token } });
    }

    /// Bound queued control intents independently of terrain or mutation slots.
    fn enqueueConstructionControl(self: *Client, request: Request) SubmitError!void {
        const service = self.service;
        const queue = &service.requests;
        queue.mutex.lockUncancelable(service.io);
        defer queue.mutex.unlock(service.io);
        if (queue.is_closed or service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        if (service.outstanding_construction_controls.load(.monotonic) >= service.limits.pending_commands) return error.Busy;
        var owned = request;
        switch (owned) {
            .blueprint_definition => |*read| read.counted = true,
            .construction_subscribe, .construction_resync, .construction_unsubscribe => |*read| read.counted = true,
            .regional_jobs_resync => |*read| read.counted = true,
            else => unreachable,
        }
        try queue.items.append(service.allocator, owned);
        _ = service.outstanding_construction_controls.fetchAdd(1, .acq_rel);
        queue.not_empty.signal(service.io);
    }

    /// Ordered with edits from all clients; searches current authoritative blocks.
    /// Only a position/error crosses the endpoint. No chunks or subscriptions escape.
    pub fn requestStandingSpace(self: *Client, query: StandingSpaceRequest) u64 {
        const id = nextRequestId(self);
        self.service.requests.push(self.service.io, self.service.allocator, .{ .standing_space = .{
            .client = self,
            .request_id = id,
            .query = query,
        } });
        return id;
    }

    /// One outstanding search per endpoint. Cancellation stops waiting; an in-flight
    /// worker search can finish, and a later wait discards its small value-only reply.
    /// Existing terrain subscriptions and their queued packages remain untouched.
    pub fn waitStandingSpace(self: *Client, request_id: u64) (Io.Cancelable || StandingSpaceError)!standing_space.Position {
        var replies: std.ArrayList(StandingSpaceResponse) = .empty;
        defer replies.deinit(self.service.allocator);
        while (try self.space_responses.waitAndTakeAllCancelable(self.service.io, &replies)) {
            for (replies.items) |reply|
                if (reply.request_id == request_id) return reply.result;
            replies.clearRetainingCapacity();
        }
        return error.ServiceStopped;
    }

    /// Poll only the latest outstanding search. Discard older value-only replies
    /// without waiting for a result or consuming terrain packages/subscriptions.
    pub fn pollStandingSpace(self: *Client, request_id: u64) ?StandingSpaceResponse {
        self.space_responses.mutex.lockUncancelable(self.service.io);
        defer self.space_responses.mutex.unlock(self.service.io);
        defer self.space_responses.items.clearRetainingCapacity();
        for (self.space_responses.items.items) |reply|
            if (reply.request_id == request_id) return reply;
        return null;
    }

    pub fn findStandingSpace(self: *Client, query: StandingSpaceRequest) (Io.Cancelable || StandingSpaceError)!standing_space.Position {
        return self.waitStandingSpace(self.requestStandingSpace(query));
    }

    /// Value-only inspection scoped to a concrete object lifetime.
    pub fn tryInspectFoodWait(self: *Client, object: warehouse_state.Identity) !u64 {
        const request_id = nextRequestId(self);
        try self.service.requests.tryPush(self.service.io, self.service.allocator, .{ .inspect_food_wait = .{
            .client = self,
            .request_id = request_id,
            .object = object,
        } });
        return request_id;
    }

    /// The receiver owns the resulting array, allocated by the service allocator.
    pub fn takeFoodWaitResponses(self: *Client, out: *std.ArrayList(FoodWaitResponse)) void {
        self.food_wait_responses.takeAll(self.service.io, out);
    }

    /// Ordered after this endpoint's earlier edits, including capture-pending edits.
    pub fn publishCheckpoint(self: *Client, player: format.Player) void {
        self.checkpoint_mutex.lockUncancelable(self.service.io);
        defer self.checkpoint_mutex.unlock(self.service.io);
        if (self.registered_player_id != player.id) {
            self.registered_player_id = player.id;
            self.registered_player_ready = false;
            self.registered_player_queued = false;
            self.player_state_mutex.lockUncancelable(self.service.io);
            self.player_state = null;
            self.player_state_mutex.unlock(self.service.io);
        }
        if (!self.registered_player_ready and !self.registered_player_queued) {
            // Registration precedes the first transfer and remains one ordered
            // request through transient allocation retries. Movement may coalesce.
            self.service.requests.tryPush(self.service.io, self.service.allocator, .{ .register_player = .{ .player = player, .client = self } }) catch return;
            self.registered_player_queued = true;
        }
        self.latest_checkpoint = .{ .player = player, .after_request = self.last_operation_id };
        if (!self.checkpoint_queued) {
            self.service.requests.tryPush(self.service.io, self.service.allocator, .{ .checkpoint = self }) catch return;
            self.checkpoint_queued = true;
        }
    }

    pub fn resolveRestoredPosition(self: *Client, feet: [3]f64, body: @import("terrain_collision.zig").Body) (Io.Cancelable || StandingSpaceError)!standing_space.Position {
        const id = nextRequestId(self);
        self.service.requests.push(self.service.io, self.service.allocator, .{ .restore_position = .{ .client = self, .request_id = id, .feet = feet, .body = body } });
        return self.waitStandingSpace(id);
    }

    /// Loading subscribes to changes until eviction. A new load replaces the old token.
    pub fn requestChunks(self: *Client, column: @Vector(2, i32), z_start: i32, z_end: i32) u64 {
        return self.requestChunksInMode(column, z_start, z_end, .blocks);
    }

    pub fn requestChunksInMode(self: *Client, column: @Vector(2, i32), z_start: i32, z_end: i32, mode: Representation) u64 {
        return self.tryRequestChunksInMode(column, z_start, z_end, mode) catch @panic("terrain load admission exhausted");
    }

    pub fn tryRequestChunksInMode(self: *Client, column: @Vector(2, i32), z_start: i32, z_end: i32, mode: Representation) SubmitError!u64 {
        std.debug.assert(column[0] >= 0 and column[0] < self.service.layout.size_in_chunks[0] and column[1] >= 0 and column[1] < self.service.layout.size_in_chunks[1]);
        std.debug.assert(z_start >= 0 and z_start < z_end and z_end <= self.service.layout.size_in_chunks[2]);
        if (self.service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        const previous = self.service.outstanding_loads.fetchAdd(1, .acq_rel);
        if (previous >= self.service.limits.pending_commands) {
            _ = self.service.outstanding_loads.fetchSub(1, .release);
            return error.Busy;
        }
        errdefer _ = self.service.outstanding_loads.fetchSub(1, .release);
        const id = nextRequestId(self);
        try self.service.requests.tryPush(self.service.io, self.service.allocator, .{ .load_chunks = .{
            .client = self,
            .request_id = id,
            .column = column,
            .z_start = z_start,
            .z_end = z_end,
            .mode = mode,
            .counted = true,
        } });
        return id;
    }

    pub fn evictChunk(self: *Client, position: ChunkId, subscription_id: u64) void {
        self.service.requests.push(self.service.io, self.service.allocator, .{ .evict_chunk = .{
            .client = self,
            .position = position,
            .subscription_id = subscription_id,
        } });
    }

    /// Sends only intent. Terrain commands give block subscribers an authoritative
    /// snapshot. Extraction-zone commands acknowledge separately from layer updates.
    /// Commands from this endpoint are processed in submission order.
    pub const SubmitError = commands.Error || error{ServiceStopped};
    /// Transport bound only; every constituent still uses one admission slot and
    /// the existing authoritative validation, retry, result, and publication path.
    pub const max_operation_batch = 64;
    pub const BatchSubmitError = SubmitError || error{ EmptyBatch, BatchTooLarge, RequestIdExhausted };
    pub const SubmittedOperations = struct {
        first_request_id: u64,
        count: usize,

        pub fn requestId(self: SubmittedOperations, index: usize) u64 {
            std.debug.assert(index < self.count);
            return self.first_request_id + @as(u64, @intCast(index));
        }
    };

    pub fn trySubmitOperation(self: *Client, operation: BlockOperation) SubmitError!u64 {
        operation.validate(self.service.layout);
        const id = self.next_request_id;
        const next = std.math.add(u64, id, 1) catch @panic("endpoint request IDs exhausted");
        try self.enqueueOperations(&.{operation}, next);
        return id;
    }

    /// Copies 1..max_operation_batch intents before returning. Enqueue admission
    /// is all-or-nothing; execution is ordered, per-operation, and not atomic as a
    /// batch. A failed submission changes no IDs, slots, or queued requests.
    /// This endpoint still belongs to one producer/consumer thread.
    pub fn trySubmitOperations(self: *Client, operations: []const BlockOperation) BatchSubmitError!SubmittedOperations {
        if (operations.len == 0) return error.EmptyBatch;
        if (operations.len > max_operation_batch) return error.BatchTooLarge;
        for (operations) |operation| operation.validate(self.service.layout);
        const first = self.next_request_id;
        const next = std.math.add(u64, first, @intCast(operations.len)) catch return error.RequestIdExhausted;
        try self.enqueueOperations(operations, next);
        return .{ .first_request_id = first, .count = operations.len };
    }

    fn enqueueOperations(self: *Client, operations: []const BlockOperation, next: u64) SubmitError!void {
        const service = self.service;
        const queue = &service.requests;
        queue.mutex.lockUncancelable(service.io);
        defer queue.mutex.unlock(service.io);
        if (queue.is_closed or service.is_shutting_down.load(.acquire)) return error.ServiceStopped;
        // All operation reservations share this mailbox lock. Concurrent result
        // collection only subtracts, so neither the check nor addition can wrap.
        const used = service.outstanding_operations.load(.monotonic);
        if (operations.len > service.limits.pending_commands -| used) return error.Busy;
        // Complete all fallible work before reserving slots or exposing requests.
        try queue.items.ensureUnusedCapacity(service.allocator, operations.len);
        const external = !self.simulation and service.world_session != 0;
        if (external) {
            self.ensureCommandSession();
            if (!self.command_session_ready) return error.CommandResyncRequired;
            if (operations.len > std.math.maxInt(u64) - self.command_ledger.next_sequence) return error.CommandSequenceExhausted;
            service.command_budget.record_limit = service.limits.pending_commands;
            service.command_budget.byte_limit = service.limits.command_intent_bytes;
            try self.command_ledger.reserve(service.allocator, &service.command_budget, operations.len);
        }
        _ = service.outstanding_operations.fetchAdd(operations.len, .acq_rel);
        for (operations, 0..) |operation, index| {
            const request_id = self.next_request_id + @as(u64, @intCast(index));
            const target = self.automaticTarget(operation);
            const identity: ?commands.Identity = if (external) .{ .world_session = service.world_session, .client_session = self.client_session, .sequence = self.command_ledger.next_sequence } else null;
            if (identity) |command| _ = self.command_ledger.admit(service.allocator, &service.command_budget, command, request_id, .{ .operation = .{ .operation = operation, .target = target } }) catch unreachable;
            queue.items.appendAssumeCapacity(.{ .operation = .{ .client = self, .request_id = request_id, .operation = operation, .counted = true, .command = identity, .target = target } });
        }
        self.next_request_id = next;
        self.last_operation_id = next - 1;
        queue.not_empty.signal(service.io);
    }
    pub fn submitOperation(self: *Client, operation: BlockOperation) u64 {
        return self.trySubmitOperation(operation) catch @panic("operation submission requires available endpoint capacity");
    }

    fn consumeSlots(self: *Client, packages: []const ResponsePackage) void {
        for (packages) |package| for (package.responses.items) |response| if (response.operation) |operation| {
            if (operation.counted) _ = self.service.outstanding_operations.fetchSub(1, .release);
            if (operation.command) |identity| _ = self.acknowledgeExternalCommand(identity);
        };
    }
    pub fn takePackages(self: *Client, out: *std.ArrayList(ResponsePackage)) void {
        self.responses.takeAll(self.service.io, out);
        self.consumeSlots(out.items);
    }

    pub fn waitPackages(self: *Client, out: *std.ArrayList(ResponsePackage)) Io.Cancelable!bool {
        const available = try self.responses.waitAndTakeAllCancelable(self.service.io, out);
        self.consumeSlots(out.items);
        return available;
    }

    /// Block-only consumers can flatten packages; renderers must use takePackages.
    pub fn takeResponses(self: *Client, out: *std.ArrayList(ChunkResponse)) void {
        var packages: std.ArrayList(ResponsePackage) = .empty;
        self.takePackages(&packages);
        self.flattenPackages(&packages, out);
    }

    pub fn waitResponses(self: *Client, out: *std.ArrayList(ChunkResponse)) Io.Cancelable!bool {
        var packages: std.ArrayList(ResponsePackage) = .empty;
        const available = try self.waitPackages(&packages);
        self.flattenPackages(&packages, out);
        return available;
    }

    fn flattenPackages(self: *Client, packages: *std.ArrayList(ResponsePackage), out: *std.ArrayList(ChunkResponse)) void {
        for (packages.items) |*package| {
            out.appendSlice(self.service.allocator, package.responses.items) catch @panic("OOM");
            package.responses.clearRetainingCapacity();
            package.deinit(self.service.allocator);
        }
        packages.deinit(self.service.allocator);
    }
};

/// The service calls this after joining the worker and stopping producers.
pub fn deinit(client: *Client) void {
    const allocator = client.service.allocator;
    deinitRegionalObservation(client);
    for (client.responses.items.items) |*package| package.deinit(allocator);
    client.pending.deinit(allocator);
    client.responses.deinit(allocator);
    client.space_responses.deinit(allocator);
    client.food_wait_responses.deinit(allocator);
    client.blueprint_results.deinit(allocator);
    client.warehouse_results.deinit(allocator);
    client.workbench_results.deinit(allocator);
    client.gatherer_results.deinit(allocator);
    client.craft_results.deinit(allocator);
    client.extraction_zone_results.deinit(allocator);
    client.warehouse_subscriptions.deinit(allocator);
    client.blueprint_save_keys.deinit(allocator);
    client.subscriptions.deinit(allocator);
    client.construction_subscriptions.deinit(allocator);
    client.construction_definitions.deinit(allocator);
    client.command_ledger.deinit(allocator, &client.service.command_budget);
    deinitCommandSaveKeys(client);
}

pub fn deinitRegionalObservation(self: *Client) void {
    if (self.regional_gate) |gate| {
        gate.detach();
        gate.release();
    }
    self.regional_gate = null;
}

pub fn deinitCommandSaveKeys(self: *Client) void {
    self.command_save_keys.deinit(self.service.allocator);
    self.command_save_keys = .empty;
    self.service.command_budget.bytes -= self.command_save_key_bytes;
    self.command_save_key_bytes = 0;
}

pub fn nextRequestId(self: *Client) u64 {
    const id = self.next_request_id;
    self.next_request_id += 1;
    return id;
}

pub fn warehouseControlCounter(self: *WorldDataService, kind: std.meta.Tag(Request)) *std.atomic.Value(usize) {
    return switch (kind) {
        .warehouse_subscribe => &self.outstanding_warehouse_subscriptions,
        // Resync stays transient, independently of retained subscriptions.
        .warehouse_resync => &self.outstanding_construction_controls,
        .warehouse_unsubscribe => &self.outstanding_warehouse_unsubscribes,
        else => unreachable,
    };
}

pub const tree_cut_preview_slots = 8;
pub const BlueprintSaveKey = struct { explicit: bool, value: u64, client_session: u64 = 0 };

pub const Subscription = struct {
    id: u64,
    mode: Representation,
    surface_pending: bool = false,
    boundaries_pending: bool = false,
    blocks_pending: bool = false,
    composition_pending: bool = true,
    /// Cleared only once this token's workbench snapshot belongs to a package.
    workbench_pending: bool = true,
    /// Initial interest or a pile transition needs a projection. Keep this
    /// pending until the matching token's package is queued.
    log_piles_pending: bool = true,
    gatherer_pending: bool = true,
    gatherer_seen: bool = false,
    terrain_sent: ?u64 = null,
    zone_sent: u64 = 0,
    zone_modes_sent: u64 = 0,
    zone_pallets_sent: usize = 0,
    job_cursor: regional_job_stream.Cursor = .{},
};

const WarehouseSubscription = struct {
    identity: warehouse_stream.Identity,
    token: u64,
    revision: ?u64 = null,
    resync: bool = true,
    pending_index: ?usize = null,
};

pub const ConstructionSubscription = struct {
    identity: construction_stream.Identity,
    revision: u64 = 0,
    explicit: bool = false,
    resync: bool = true,
};

pub const FoodWaitInspection = struct {
    witness: ?struct {
        query: warehouse_state.balance.WitnessQuery,
        neighbors: ?bool = null,
    } = null,
    site: ?warehouse_state.Identity = null,
    construction: construction_scheduler.Scheduler.FoodWaitCursor = .{},
    construction_producers: ?struct {
        query: direct_workbench_discovery.SiteProducers,
        selected: ?warehouse_state.Identity = null,
    } = null,
};
