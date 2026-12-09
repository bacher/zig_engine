//! Sparse, camera-independent cells for ordinary scene objects.
//!
//! The high key bits interleave the signed 32m origin-chunk coordinates. Three
//! more bits split each occupied cell into 2x2x2 groups; node IDs distinguish
//! objects in the same group. A compressed binary radix tree stores only live
//! branches (at most two nodes per object). Its depth is bounded by the 131 key
//! bits, including at signed coordinate limits and after arbitrary teleports.
const std = @import("std");
const zm = @import("zmath");
const WorldLayout = @import("world_layout.zig").WorldLayout;
const View = @import("chunk_visibility.zig").View;
const visibility = @import("object_bounds.zig");
const flat = @import("flat_object_visibility.zig");
const chunk_size = @import("chunk_utils.zig").CHUNK_SIZE;

const none = std.math.maxInt(u32);
const leaf_bit = std.math.maxInt(u8);
const key_bits = 131;

pub const Stats = struct {
    node_tests: usize = 0,
    candidates: usize = 0,
    exact_tests: usize = 0,
};

/// The same registry/bounds contract as the flat reference. Bounds are nullable
/// only for backgrounds, which are visible to the camera and never shadows.
pub fn Index(comptime ElementType: type) type {
    return struct {
        const Self = @This();

        // Arrays avoid the padding of three-lane SIMD vectors in every node.
        const Box = struct {
            min: [3]i32 = @splat(0),
            max: [3]i32 = @splat(0),
            lo: [3]f32 = @splat(0),
            hi: [3]f32 = @splat(0),
            finite: bool = false,
            background: bool = false,

            fn init(layout: *const WorldLayout, bounds: ?visibility.Bounds) Box {
                const b = bounds orelse return .{ .background = true };
                var chunk = b.chunk;
                if (WorldLayout.wrap_x) chunk[0] = @intCast(@as(u32, @bitCast(chunk[0])) & layout.id_masks[0]);
                return .{
                    .min = chunk,
                    .max = chunk,
                    .lo = .{ b.lo[0], b.lo[1], b.lo[2] },
                    .hi = .{ b.hi[0], b.hi[1], b.hi[2] },
                    .finite = true,
                };
            }

            fn merge(a: Box, b: Box) Box {
                var result = if (a.finite) a else b;
                if (a.finite and b.finite) {
                    inline for (0..3) |axis| {
                        result.min[axis] = @min(a.min[axis], b.min[axis]);
                        result.max[axis] = @max(a.max[axis], b.max[axis]);
                        result.lo[axis] = @min(a.lo[axis], b.lo[axis]);
                        result.hi[axis] = @max(a.hi[axis], b.hi[axis]);
                    }
                }
                result.background = a.background or b.background;
                return result;
            }

            fn classify(self: *const Box, view: *const View, pass: visibility.Pass) @import("frustum.zig").Relation {
                if (!self.finite) return if (self.background and pass == .camera) .inside else .outside;
                var low = view.layout.getChunkDelta(self.min, view.origin);
                var high = view.layout.getChunkDelta(self.max, view.origin);
                if (WorldLayout.wrap_x and low[0] > high[0]) {
                    // Origins on opposite sides of the camera's antipodal cut
                    // need both images. Local bounds must then be added to the
                    // full origin interval, even for a large off-center mesh.
                    high[0] = @divExact(view.layout.size_in_chunks[0], 2);
                    low[0] = -high[0];
                }
                var lo: zm.Vec = .{ 0, 0, 0, 1 };
                var hi = lo;
                inline for (0..3) |axis| {
                    lo[axis] = @as(f32, @floatFromInt(low[axis] * chunk_size)) + self.lo[axis];
                    hi[axis] = @as(f32, @floatFromInt(high[axis] * chunk_size)) + self.hi[axis];
                }
                const relation = view.classify(lo, hi);
                return if (relation == .outside and self.background and pass == .camera) .intersecting else relation;
            }
        };

        const Node = struct {
            box: Box,
            parent: u32 = none,
            // Branches: left/right child. Leaves: previous/next leaf in key
            // order. Threading lets an inside subtree emit just its objects.
            links: [2]u32 = .{ none, none },
            object_index: u32 = none,
            bit: u8 = leaf_bit,
        };

        const Key = struct {
            cell: u96,
            octant: u3,
            id: u32,

            fn branch(self: Key, bit: u8) u1 {
                if (bit >= 35) return @truncate(self.cell >> @as(u7, @intCast(bit - 35)));
                if (bit >= 32) return @truncate(self.octant >> @as(u2, @intCast(bit - 32)));
                return @truncate(self.id >> @as(u5, @intCast(bit)));
            }

            fn difference(a: Key, b: Key) u8 {
                if (a.cell != b.cell) return 35 + 95 - @as(u8, @intCast(@clz(a.cell ^ b.cell)));
                if (a.octant != b.octant) return 32 + 2 - @as(u8, @intCast(@clz(a.octant ^ b.octant)));
                std.debug.assert(a.id != b.id);
                return 31 - @as(u8, @intCast(@clz(a.id ^ b.id)));
            }
        };

        allocator: std.mem.Allocator,
        layout: *const WorldLayout,
        objects: std.ArrayList(*ElementType) = .empty,
        hits: std.ArrayList(*ElementType) = .empty,
        leaves: std.ArrayList(u32) = .empty,
        nodes: std.ArrayList(Node) = .empty,
        root: u32 = none,
        free_node: u32 = none,
        last_stats: Stats = .{},

        /// Chosen using bench-object-visibility; queries below this size use
        /// the exact flat predicate while mutation keeps the index current.
        pub const flat_threshold = 64;
        pub const node_size = @sizeOf(Node);

        pub fn allocatedBytes(self: *const Self) usize {
            return self.nodes.capacity * @sizeOf(Node) + self.leaves.capacity * @sizeOf(u32) +
                (self.objects.capacity + self.hits.capacity) * @sizeOf(*ElementType);
        }

        pub fn init(allocator: std.mem.Allocator, layout: *const WorldLayout) !*Self {
            const self = try allocator.create(Self);
            self.* = .{ .allocator = allocator, .layout = layout };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.objects.deinit(self.allocator);
            self.hits.deinit(self.allocator);
            self.leaves.deinit(self.allocator);
            self.nodes.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        /// Reserve the worst case before publishing an object. Transform and
        /// hierarchy setters, removals, and queries subsequently cannot fail.
        pub fn reserve(self: *Self, count: usize) !void {
            if (count > std.math.maxInt(u32) / 2) return error.OutOfMemory;
            try self.objects.ensureTotalCapacity(self.allocator, count);
            try self.hits.ensureTotalCapacity(self.allocator, count);
            try self.leaves.ensureTotalCapacity(self.allocator, count);
            try self.nodes.ensureTotalCapacity(self.allocator, 2 * count);
        }

        pub fn addObject(self: *Self, object: *ElementType) !void {
            if (object.visibility_index) |index| {
                std.debug.assert(self.objects.items[index] == object);
                return;
            }
            try self.reserve(self.objects.items.len + 1);
            const leaf = self.allocateNode(.{
                .box = Box.init(self.layout, object.visibility_bounds),
                .object_index = @intCast(self.objects.items.len),
            });
            self.insertLeaf(leaf);
            object.visibility_index = self.objects.items.len;
            self.objects.appendAssumeCapacity(object);
            self.leaves.appendAssumeCapacity(leaf);
        }

        pub fn removeObject(self: *Self, object: *ElementType) void {
            const index = object.visibility_index orelse return;
            std.debug.assert(self.objects.items[index] == object);
            const leaf = self.leaves.items[index];
            self.detachLeaf(leaf);
            self.releaseNode(leaf);
            _ = self.objects.swapRemove(index);
            _ = self.leaves.swapRemove(index);
            if (index < self.objects.items.len) {
                self.objects.items[index].visibility_index = index;
                self.nodes.items[self.leaves.items[index]].object_index = @intCast(index);
            }
            object.visibility_index = null;
        }

        /// Origin-cell relocation takes at most a fixed number of key-bit
        /// steps. Node IDs survive registry reallocations and swap removal.
        pub fn updateObject(self: *Self, object: *ElementType) void {
            const index = object.visibility_index orelse return;
            std.debug.assert(self.objects.items[index] == object);
            const leaf = self.leaves.items[index];
            const old_key = self.key(leaf);
            const box = Box.init(self.layout, object.visibility_bounds);
            const new_key = makeKey(box, leaf);
            if (old_key.cell != new_key.cell or old_key.octant != new_key.octant) {
                self.detachLeaf(leaf);
                self.nodes.items[leaf].box = box;
                self.insertLeaf(leaf);
            } else {
                self.nodes.items[leaf].box = box;
                self.refit(self.nodes.items[leaf].parent);
            }
        }

        /// Results borrow scratch storage until the next query or mutation.
        pub fn query(self: *Self, view: *const View, pass: visibility.Pass) []const *ElementType {
            if (self.objects.items.len <= flat_threshold) return self.queryFlat(view, pass);
            return self.queryIndexed(view, pass);
        }

        /// Exposed for the opt-in comparison and differential tests.
        pub fn queryFlat(self: *Self, view: *const View, pass: visibility.Pass) []const *ElementType {
            self.last_stats = .{ .candidates = self.objects.items.len, .exact_tests = self.objects.items.len };
            return flat.collect(ElementType, self.objects.items, &self.hits, view, pass);
        }

        pub fn queryIndexed(self: *Self, view: *const View, pass: visibility.Pass) []const *ElementType {
            return self.querySpatial(view, pass, true);
        }

        /// Benchmark ablation: use whole 32m cells without their eight groups.
        pub fn queryCells(self: *Self, view: *const View, pass: visibility.Pass) []const *ElementType {
            return self.querySpatial(view, pass, false);
        }

        fn querySpatial(self: *Self, view: *const View, pass: visibility.Pass, comptime subdivisions: bool) []const *ElementType {
            std.debug.assert(self.layout == view.layout);
            self.hits.clearRetainingCapacity();
            self.last_stats = .{};
            if (self.root == none) return self.hits.items;
            var stack: [key_bits + 1]u32 = undefined;
            var count: usize = 1;
            stack[0] = self.root;
            while (count != 0) {
                count -= 1;
                const node_id = stack[count];
                const node = &self.nodes.items[node_id];
                if (node.bit == leaf_bit) {
                    const object = self.objects.items[node.object_index];
                    self.last_stats.candidates += 1;
                    self.last_stats.exact_tests += 1;
                    if (object.visibleInView(view, pass)) self.hits.appendAssumeCapacity(object);
                    continue;
                }
                self.last_stats.node_tests += 1;
                switch (node.box.classify(view, pass)) {
                    .outside => continue,
                    .inside => self.appendSubtree(node_id, view, pass, false),
                    .intersecting => {
                        // Below the spatial bits, branches distinguish stable
                        // IDs rather than locations. Scan this cell octant
                        // directly instead of re-testing its identity tree.
                        if (node.bit < (if (subdivisions) @as(u8, 32) else 35)) {
                            self.appendSubtree(node_id, view, pass, true);
                            continue;
                        }
                        stack[count] = node.links[1];
                        stack[count + 1] = node.links[0];
                        count += 2;
                    },
                }
            }
            return self.hits.items;
        }

        fn appendSubtree(self: *Self, node: u32, view: *const View, pass: visibility.Pass, comptime exact: bool) void {
            const end = self.nodes.items[self.extremeLeaf(node, 1)].links[1];
            var leaf = self.extremeLeaf(node, 0);
            while (leaf != end) : (leaf = self.nodes.items[leaf].links[1]) {
                const object = self.objects.items[self.nodes.items[leaf].object_index];
                self.last_stats.candidates += 1;
                if (exact) self.last_stats.exact_tests += 1;
                if (if (exact) object.visibleInView(view, pass) else object.visibility_bounds != null or pass == .camera) self.hits.appendAssumeCapacity(object);
            }
        }

        fn allocateNode(self: *Self, node: Node) u32 {
            if (self.free_node != none) {
                const index = self.free_node;
                self.free_node = self.nodes.items[index].links[0];
                self.nodes.items[index] = node;
                return index;
            }
            const index: u32 = @intCast(self.nodes.items.len);
            self.nodes.appendAssumeCapacity(node);
            return index;
        }

        fn releaseNode(self: *Self, index: u32) void {
            self.nodes.items[index].links[0] = self.free_node;
            self.free_node = index;
        }

        fn refit(self: *Self, first: u32) void {
            var index = first;
            while (index != none) {
                const node = &self.nodes.items[index];
                const box = Box.merge(self.nodes.items[node.links[0]].box, self.nodes.items[node.links[1]].box);
                if (std.meta.eql(node.box, box)) return;
                node.box = box;
                index = node.parent;
            }
        }

        fn key(self: *const Self, leaf: u32) Key {
            return makeKey(self.nodes.items[leaf].box, leaf);
        }

        fn makeKey(box: Box, id: u32) Key {
            var cell: u96 = 0;
            var octant: u3 = 0;
            inline for (0..3) |axis| {
                cell |= spread(@as(u32, @bitCast(box.min[axis])) ^ 0x80000000) << axis;
                if (box.lo[axis] * 0.5 + box.hi[axis] * 0.5 >= chunk_size / 2) octant |= @as(u3, 1) << axis;
            }
            return .{ .cell = cell, .octant = octant, .id = id };
        }

        fn extremeLeaf(self: *const Self, start: u32, side: u1) u32 {
            var index = start;
            while (self.nodes.items[index].bit != leaf_bit) index = self.nodes.items[index].links[side];
            return index;
        }

        fn insertLeaf(self: *Self, leaf: u32) void {
            self.nodes.items[leaf].parent = none;
            self.nodes.items[leaf].links = .{ none, none };
            if (self.root == none) {
                self.root = leaf;
                return;
            }
            const new_key = self.key(leaf);
            var sibling = self.root;
            while (self.nodes.items[sibling].bit != leaf_bit) {
                const node = &self.nodes.items[sibling];
                sibling = node.links[new_key.branch(node.bit)];
            }
            const bit = Key.difference(new_key, self.key(sibling));
            var parent: u32 = none;
            sibling = self.root;
            while (self.nodes.items[sibling].bit != leaf_bit and self.nodes.items[sibling].bit > bit) {
                parent = sibling;
                sibling = self.nodes.items[sibling].links[new_key.branch(self.nodes.items[sibling].bit)];
            }
            const side = new_key.branch(bit);
            const adjacent = self.extremeLeaf(sibling, if (side == 0) 0 else 1);
            const before = if (side == 0) self.nodes.items[adjacent].links[0] else adjacent;
            const after = if (side == 0) adjacent else self.nodes.items[adjacent].links[1];
            self.nodes.items[leaf].links = .{ before, after };
            if (before != none) self.nodes.items[before].links[1] = leaf;
            if (after != none) self.nodes.items[after].links[0] = leaf;

            var links: [2]u32 = undefined;
            links[side] = leaf;
            links[1 - @as(usize, side)] = sibling;
            const branch = self.allocateNode(.{
                .box = Box.merge(self.nodes.items[leaf].box, self.nodes.items[sibling].box),
                .parent = parent,
                .links = links,
                .bit = bit,
            });
            self.nodes.items[leaf].parent = branch;
            self.nodes.items[sibling].parent = branch;
            if (parent == none) self.root = branch else self.nodes.items[parent].links[new_key.branch(self.nodes.items[parent].bit)] = branch;
            self.refit(parent);
        }

        fn detachLeaf(self: *Self, leaf: u32) void {
            const node = self.nodes.items[leaf];
            if (node.links[0] != none) self.nodes.items[node.links[0]].links[1] = node.links[1];
            if (node.links[1] != none) self.nodes.items[node.links[1]].links[0] = node.links[0];
            if (node.parent == none) {
                self.root = none;
                return;
            }
            const parent = self.nodes.items[node.parent];
            const sibling = parent.links[@intFromBool(parent.links[0] == leaf)];
            self.nodes.items[sibling].parent = parent.parent;
            if (parent.parent == none) {
                self.root = sibling;
            } else {
                const grand = &self.nodes.items[parent.parent];
                grand.links[@intFromBool(grand.links[1] == node.parent)] = sibling;
                self.refit(parent.parent);
            }
            self.releaseNode(node.parent);
        }
    };
}

/// Spread 32 bits into the 96-bit Morton key without a per-bit loop.
fn spread(value: u32) u96 {
    var result: u96 = value;
    inline for (.{ 16, 8, 4, 2, 1 }) |group| {
        const mask = comptime blk: {
            var mask: u96 = 0;
            for (0..32 / group) |part| mask |= ((@as(u96, 1) << group) - 1) << (part * group * 3);
            break :blk mask;
        };
        result = (result | (result << (group * 2))) & mask;
    }
    return result;
}
