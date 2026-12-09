const std = @import("std");
const View = @import("chunk_visibility.zig").View;
const Pass = @import("object_bounds.zig").Pass;

/// Flat reference implementation for scene-object visibility. Registration,
/// removal, and transform updates do not scan the registry. A future spatial
/// index must preserve these per-pass results and allocation/lifetime rules.
pub fn SpaceTree(comptime ElementType: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        objects: std.ArrayList(*ElementType) = .empty,
        hits: std.ArrayList(*ElementType) = .empty,

        pub fn init(allocator: std.mem.Allocator) !*Self {
            const self = try allocator.create(Self);
            self.* = .{ .allocator = allocator };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.objects.deinit(self.allocator);
            self.hits.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        /// Reserve both registry and query scratch before publishing an object.
        pub fn reserve(self: *Self, count: usize) !void {
            try self.objects.ensureTotalCapacity(self.allocator, count);
            try self.hits.ensureTotalCapacity(self.allocator, count);
        }

        pub fn addObject(self: *Self, object: *ElementType) !void {
            if (object.visibility_index) |index| {
                std.debug.assert(self.objects.items[index] == object);
                return;
            }
            try self.reserve(self.objects.items.len + 1);
            object.visibility_index = self.objects.items.len;
            self.objects.appendAssumeCapacity(object);
        }

        pub fn removeObject(self: *Self, object: *ElementType) void {
            if (object.visibility_index) |index| {
                std.debug.assert(self.objects.items[index] == object);
                _ = self.objects.swapRemove(index);
                if (index < self.objects.items.len) self.objects.items[index].visibility_index = index;
                object.visibility_index = null;
            }
        }

        /// Hits borrow scratch storage until the next query or mutation.
        /// Transform changes only refresh each object's cache, so queries and
        /// parent propagation never allocate or disturb registry membership.
        pub fn query(self: *Self, view: *const View, pass: Pass) []const *ElementType {
            self.hits.clearRetainingCapacity();
            for (self.objects.items) |object| {
                if (object.visibleInView(view, pass)) self.hits.appendAssumeCapacity(object);
            }
            return self.hits.items;
        }

        pub fn getLastGetObjectsInBoundBoxStats(_: *const Self) struct { invocations_count: u32, active_space_nodes_count: u32 } {
            return .{ .invocations_count = 1, .active_space_nodes_count = 0 };
        }
    };
}

test "flat visibility tracks deduplicated registration and swap-removal handles" {
    const Object = struct {
        visibility_index: ?usize = null,
        visible: bool = true,
        pub fn visibleInView(self: *const @This(), _: *const View, _: Pass) bool {
            return self.visible;
        }
    };
    const tree = try SpaceTree(Object).init(std.testing.allocator);
    defer tree.deinit();
    var first: Object = .{};
    var second: Object = .{ .visible = false };
    try tree.addObject(&first);
    try tree.addObject(&second);
    try tree.addObject(&first);
    try std.testing.expectEqual(2, tree.objects.items.len);
    // The fixture's predicate deliberately ignores this view.
    const view: View = undefined;
    try std.testing.expectEqualSlices(*Object, &.{&first}, tree.query(&view, .camera));
    tree.removeObject(&first);
    tree.removeObject(&first);
    try std.testing.expectEqual(@as(?usize, 0), second.visibility_index);
    second.visible = true;
    try std.testing.expectEqualSlices(*Object, &.{&second}, tree.query(&view, .shadow));
    tree.removeObject(&second);
    try std.testing.expectEqual(0, tree.query(&view, .camera).len);
}
