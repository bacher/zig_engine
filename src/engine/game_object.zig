const std = @import("std");
const zmath = @import("zmath");
const zgpu = @import("zgpu");

const GeometryBounds = @import("./types.zig").GeometryBounds;
const world_math = @import("world_math.zig");
const Scene = @import("./scene.zig").Scene;
const model_module = @import("./model.zig");
const Model = model_module.Model;
const WindowBoxModel = model_module.WindowBoxModel;
const SkyBoxModel = model_module.SkyBoxModel;
const SkyBoxCubemapModel = model_module.SkyBoxCubemapModel;
const PrimitiveModel = model_module.PrimitiveModel;
const TerrainHeightMapModel = model_module.TerrainHeightMapModel;
const GameObjectGroup = @import("./game_object_group.zig").GameObjectGroup;
const BindGroup = @import("./bind_group.zig").BindGroup;
const bind_group_layouts = @import("./bind_group_layouts.zig");
const SkeletalAnimation = @import("./skeletal_animation.zig");
const visibility = @import("object_bounds.zig");
const render_transform = @import("object_render_transform.zig");

pub const xRotate = render_transform.xRotate;

const ModelUnion = union(enum) {
    regular_model: *const Model,
    window_box_model: *const WindowBoxModel,
    primitive_colorized: *const PrimitiveModel,
    skybox_model: *const SkyBoxModel,
    skybox_cubemap_model: *const SkyBoxCubemapModel,
    terrain_height_map_model: *const TerrainHeightMapModel,

    pub fn getBounds(model_union: *const ModelUnion) *const GeometryBounds {
        switch (model_union.*) {
            .regular_model => |model| {
                return &model.model_descriptor.geometry_bounds;
            },
            .window_box_model => |model| {
                return &model.model_descriptor.geometry_bounds;
            },
            .skybox_model => |model| {
                return &model.model_descriptor.geometry_bounds;
            },
            .skybox_cubemap_model => |model| {
                return &model.model_descriptor.geometry_bounds;
            },
            .primitive_colorized => |model| {
                return &model.model_descriptor.geometry_bounds;
            },
            .terrain_height_map_model => {
                return &.unit_geometry_bounds;
            },
        }
    }
};

pub const GameObjectInitParams = struct {
    scene: *Scene,
    position: world_math.Position,
    rotation: zmath.Quat = zmath.quatFromRollPitchYaw(0, 0, 0),
    scale: f32 = 1.0,
    model: ModelUnion,
    parent: ?*GameObjectGroup,
    instance_index: ?u32,
    skip_space_tree: bool = false,
};

pub const GameObject = struct {
    scene: *Scene,
    allocator: std.mem.Allocator,
    position: world_math.Position,
    rotation: zmath.Quat,
    scale: f32,
    aggregated_matrix: world_math.Mat = world_math.identity(),
    model: ModelUnion,
    animation: ?SkeletalAnimation = null,
    joints_bind_group: ?BindGroup = null,
    debug: struct {
        color: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    } = .{},
    parent: ?*GameObjectGroup,
    instance_index: ?u32,
    skip_space_tree: bool,
    /// Stable registry handle; transforms relocate its occupied-cell leaf.
    visibility_index: ?usize = null,
    /// Null for backgrounds, which bypass finite bounds and never cast shadows.
    visibility_bounds: ?visibility.Bounds = null,
    /// Scratch for one synchronous collection; reset over its candidates before return.
    render_transform_collected: bool = false,
    _gc: ?*GameObject,

    pub const AnimationContext = struct {
        gctx: *zgpu.GraphicsContext,
        bind_group_layout: bind_group_layouts.JointsBindGroupLayout,
        current_time: f32,
    };

    pub fn init(allocator: std.mem.Allocator, params: GameObjectInitParams) !*GameObject {
        if (params.parent) |parent| {
            if (parent.scene != params.scene) return error.GroupBelongsToAnotherScene;
        }
        const game_object = try allocator.create(GameObject);
        errdefer allocator.destroy(game_object);

        game_object.* = GameObject{
            .scene = params.scene,
            .allocator = allocator,
            .position = params.position,
            .rotation = params.rotation,
            .scale = params.scale,
            .aggregated_matrix = undefined,
            .model = params.model,
            .parent = params.parent,
            .instance_index = params.instance_index,
            .skip_space_tree = params.skip_space_tree,
            ._gc = game_object,
        };

        if (params.parent) |parent| try parent.attachChild(.{ .game_object = game_object });
        errdefer if (params.parent) |parent| parent.detachChild(.{ .game_object = game_object });
        // Fully initialize transforms and bounds before publishing the pointer.
        game_object.updateAggregatedMatrix();
        // Registration failure rolls back the object and its parent attachment.
        if (!params.skip_space_tree) try params.scene.space_tree.addObject(game_object);

        return game_object;
    }

    /// Low-level teardown for construction rollback and scene cleanup.
    /// Applications remove ordinary objects through Scene.removeObject.
    pub fn deinit(game_object: *GameObject, gctx: *zgpu.GraphicsContext) void {
        if (game_object.parent) |parent| parent.detachChild(.{ .game_object = game_object });
        if (!game_object.skip_space_tree) game_object.scene.space_tree.removeObject(game_object);
        game_object.stopAnimation(gctx);

        if (game_object._gc) |pointer| {
            game_object.allocator.destroy(pointer);
        }
    }

    pub fn getModelMatrix(game_object: *const GameObject) world_math.Mat {
        const flip_yz = switch (game_object.model) {
            .regular_model => |model| model.model_descriptor.options.mesh_y_up,
            else => false,
        };
        if (flip_yz) {
            // NOTE: converting from Y-up to Z-up coordinate system,
            // should be done only for models which is made with Y-up logic.
            return world_math.matMul(game_object.aggregated_matrix, world_math.fromFloat32(xRotate));
        }
        return game_object.aggregated_matrix;
    }

    pub fn isBillboard(game_object: *const GameObject) bool {
        return game_object.renderOptions().billboard_mode != .none;
    }

    fn renderOptions(game_object: *const GameObject) render_transform.Options {
        return switch (game_object.model) {
            .regular_model => |model| .{
                .billboard_mode = model.model_descriptor.options.billboard_mode,
                .mesh_y_up = model.model_descriptor.options.mesh_y_up,
            },
            else => .{},
        };
    }

    pub fn getRenderTransform(game_object: *const GameObject, camera: *const @import("camera.zig").Camera) @import("chunk_transform.zig").GPU_ChunkTransform {
        return render_transform.init(game_object.scene.layout, game_object.aggregated_matrix, game_object.renderOptions(), camera);
    }

    pub fn visibleInView(game_object: *const GameObject, view: *const @import("chunk_visibility.zig").View, pass: visibility.Pass) bool {
        const bounds = game_object.visibility_bounds orelse return pass == .camera;
        return bounds.visible(view);
    }

    fn updateVisibilityBounds(game_object: *GameObject) void {
        switch (game_object.model) {
            .skybox_model, .skybox_cubemap_model => {
                game_object.visibility_bounds = null;
                return;
            },
            else => {},
        }
        const local: visibility.Local = switch (game_object.model) {
            .terrain_height_map_model => |terrain| .{ .min = .{ -1, -1, 0 }, .max = .{ 1, 1, terrain.max_height } },
            else => .{ .min = game_object.model.getBounds().min, .max = game_object.model.getBounds().max },
        };
        const options = game_object.renderOptions();
        game_object.visibility_bounds = visibility.Bounds.init(
            render_transform.boundsBasis(game_object.scene.layout, game_object.aggregated_matrix, options),
            local,
            .{
                // Apply the authoring contract even while playback is stopped
                // or has not yet been started. No animation sampling is needed.
                .animated = switch (game_object.model) {
                    .regular_model => |model| model.model_descriptor.has_skin or model.skeletal_animation_data != null,
                    else => false,
                },
                .billboard = options.billboard_mode != .none,
            },
        );
    }

    pub fn playAnimation(
        game_object: *GameObject,
        context: AnimationContext,
        animation_name: []const u8,
    ) !void {
        const model = switch (game_object.model) {
            .regular_model => |model| model,
            else => return error.AnimationNotSupportedForObject,
        };
        const animation_data = model.getSkeletalAnimationData() orelse return error.AnimationNotLoaded;

        if (game_object.animation) |*player| {
            try player.playAnimation(animation_name, context.current_time);
            return;
        }

        const animation = try SkeletalAnimation.init(
            game_object.allocator,
            context.gctx,
            animation_data,
            animation_name,
            context.current_time,
        );
        errdefer animation.deinit(context.gctx);

        const joints_bind_group = context.bind_group_layout.createBindGroup(
            context.gctx,
            animation.joint_matrix_buffer.handle,
        );
        errdefer joints_bind_group.deinit(context.gctx);

        game_object.animation = animation;
        game_object.joints_bind_group = joints_bind_group;
    }

    pub fn stopAnimation(game_object: *GameObject, gctx: *zgpu.GraphicsContext) void {
        if (game_object.joints_bind_group) |bind_group| {
            bind_group.deinit(gctx);
            game_object.joints_bind_group = null;
        }

        if (game_object.animation) |animation| {
            animation.deinit(gctx);
            game_object.animation = null;
        }
    }

    pub fn updateAnimation(game_object: *GameObject, gctx: *zgpu.GraphicsContext, time: f32) void {
        if (game_object.animation) |*animation| {
            animation.update(gctx, time);
        }
    }

    pub fn setScale(game_object: *GameObject, scale: f32) void {
        game_object.scale = scale;
        game_object.updateAggregatedMatrix();
    }

    pub fn setRotation(game_object: *GameObject, rotation: zmath.Quat) void {
        game_object.rotation = rotation;
        game_object.updateAggregatedMatrix();
    }

    pub fn setPosition(game_object: *GameObject, position: world_math.Position) void {
        game_object.position = position;
        game_object.updateAggregatedMatrix();
    }

    pub fn setParent(game_object: *GameObject, parent: ?*GameObjectGroup) void {
        game_object.scene.checkMutationAllowed() catch @panic("Cannot reparent while drawing");
        if (parent) |new_parent| {
            std.debug.assert(new_parent.scene == game_object.scene);
            std.debug.assert(!game_object.skip_space_tree);
        }
        if (game_object.parent != parent) {
            if (parent) |new_parent| new_parent.attachChild(.{ .game_object = game_object }) catch @panic("Failed to attach object");
            if (game_object.parent) |old_parent| old_parent.detachChild(.{ .game_object = game_object });
            game_object.parent = parent;
        }
        game_object.updateAggregatedMatrix();
    }

    pub fn onParentUpdated(game_object: *GameObject) void {
        game_object.updateAggregatedMatrix();
    }

    fn updateAggregatedMatrix(game_object: *GameObject) void {
        game_object.aggregated_matrix = world_math.fromSRT(game_object.position, game_object.rotation, game_object.scale);

        // if game object has parent, multiply its aggregated matrix by parent's
        // aggregated matrix on each update
        if (game_object.parent) |parent| {
            game_object.aggregated_matrix = world_math.matMul(
                parent.aggregated_matrix,
                game_object.aggregated_matrix,
            );
        }

        game_object.updateVisibilityBounds();
        if (!game_object.skip_space_tree and game_object.visibility_index != null) {
            game_object.scene.space_tree.updateObject(game_object);
        }

        if (game_object.instance_index) |instance_index| {
            game_object.scene.updateInstanceBuffer(instance_index);
        }
    }
};
