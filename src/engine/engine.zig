const std = @import("std");
const WorldSettings = @import("world_layout.zig").WorldSettings;
const WorldLayout = @import("world_layout.zig").WorldLayout;
const GPU_ChunkTransform = @import("chunk_transform.zig").GPU_ChunkTransform;
const math = std.math;
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const projection = @import("projection.zig");
const zglfw = @import("zglfw");
const zmath = @import("zmath");
const zstbi = @import("zstbi");
const zgui = @import("zgui");
const gltf_loader = @import("gltf_loader");

const debug = @import("debug");
const types = @import("./types.zig");
const load_texture = @import("./load_texture.zig");
const BufferDescriptor = types.BufferDescriptor;
const WindowContext = @import("./glue.zig").WindowContext;
const utils = @import("./utils.zig");
// -- pipelines --
const Pipelines = @import("./pipelines.zig").Pipelines;
const WorldPipelineCache = @import("world_pipeline_cache.zig").WorldPipelineCache;
const COLOR_OUTPUT_FORMAT = @import("./pipelines/_first_pass_color_targets.zig").COLOR_OUTPUT_FORMAT;
const NORMAL_OUTPUT_FORMAT = @import("./pipelines/_first_pass_color_targets.zig").NORMAL_OUTPUT_FORMAT;
const SSAO_OUTPUT_FORMAT = @import("./pipelines/_first_pass_color_targets.zig").SSAO_OUTPUT_FORMAT;
// -- bind groups --
const BindGroupLayouts = @import("./bind_group_layouts.zig").BindGroupLayouts;
const BindGroup = @import("./bind_group.zig").BindGroup;
// -- textures --
const DepthTexture = @import("./textures/depth_texture.zig").DepthTexture;
const ShadowMapTexture = @import("./textures/shadow_map_texture.zig").ShadowMapTexture;
const ScreenTexture = @import("./textures/screen_texture.zig").ScreenTexture;
// -- display object descriptors --
const ModelDescriptor = @import("./display_object_descriptors/model_descriptor.zig").ModelDescriptor;
const BillboardMode = @import("./display_object_descriptors/model_descriptor.zig").BillboardMode;
const WindowBoxDescriptor = @import("./display_object_descriptors/window_box_descriptor.zig").WindowBoxDescriptor;
const SkyBoxDescriptor = @import("./display_object_descriptors/skybox_descriptor.zig").SkyBoxDescriptor;
const SkyBoxCubemapDescriptor = @import("./display_object_descriptors/skybox_cubemap_descriptor.zig").SkyBoxCubemapDescriptor;
const CubeWireframeDescriptor = @import("./display_object_descriptors/cube_wireframe_descriptor.zig").CubeWireframeDescriptor;
// -- models types --
const Model = @import("./model.zig").Model;
const SkyBoxModel = @import("./model.zig").SkyBoxModel;
const SkyBoxCubemapModel = @import("./model.zig").SkyBoxCubemapModel;
const WindowBoxModel = @import("./model.zig").WindowBoxModel;
const PrimitiveModel = @import("./model.zig").PrimitiveModel;
const CubeWireframeModel = @import("./model.zig").CubeWireframeModel;
const TerrainHeightMapModel = @import("./model.zig").TerrainHeightMapModel;
const SkeletalAnimation = @import("./skeletal_animation.zig");
// -- other --
const PrimitiveDescriptor = @import("./display_object_descriptors/primitive_descriptor.zig").PrimitiveDescriptor;
const GeometryData = @import("./shape_generation/geometry_data.zig").GeometryData;
const Scene = @import("./scene.zig").Scene;
const GPU_InstanceBufferEntry = @import("./scene.zig").GPU_InstanceBufferEntry;
const Camera = @import("./camera.zig").Camera;
const InputController = @import("./input_controller.zig").InputController;
const KeyParams = @import("./input_controller.zig").KeyParams;
const MouseButtonParams = @import("./input_controller.zig").MouseButtonParams;
const GameObject = @import("./game_object.zig").GameObject;
const xRotate = @import("./game_object.zig").xRotate;
const DirectionalLight = @import("./light.zig").DirectionalLight;
const DirectionalLightCascade = @import("./light.zig").DirectionalLightCascade;
const default_directional_light = @import("./light.zig").default_directional_light;
const GPU_SceneShaderRuntimeSettings = @import("./bind_group_layouts/scene.zig").GPU_SceneShaderRuntimeSettings;
const post_effect = @import("./bind_group_layouts/_types.zig");
const GPU_PostEffectShaderRuntimeSettings = post_effect.GPU_PostEffectShaderRuntimeSettings;
const GPU_FinalPassUniform = @import("./bind_group_layouts/final_pass.zig").GPU_FinalPassUniform;
const GPU_DisplaySettings = @import("display_color.zig").GPU_DisplaySettings;
const ColorGrading = @import("color_grading.zig").ColorGrading;
const lighting_preset = @import("lighting_preset.zig");
const lighting_preset_ui = @import("lighting_preset_ui.zig");
const zgui_utils = @import("./zgui_utils.zig");

const debug_build = @import("builtin").mode == .debug;

const DEBUG_INTERNAL_TEXTURE = false;
const DEBUG_SHOW_WIREFRAME_OBJECTS = false;

const GraphicsContextState = @typeInfo(@TypeOf(zgpu.GraphicsContext.present)).@"fn".return_type.?;

const EngineState = struct {
    ssao_enabled: bool = lighting_preset.default_ssao_enabled,
    ssao_blur_enabled: bool = lighting_preset.default_ssao_blur_enabled,
    ssao_strength: f32 = lighting_preset.default_ssao_strength,
    lighting_view: post_effect.LightingView = .final,
    tone_mapper: post_effect.ToneMapper = lighting_preset.default_tone_mapper,
};

const EngineInitOptions = struct {
    window_context: WindowContext,
    content_dir: []const u8,
    zgui: bool,
    /// Borrowed launch directory for debug lighting presets.
    lighting_preset_dir: ?std.Io.Dir = null,
};

pub const Engine = struct {
    pub const LoadedModelId = enum(u32) { _ };

    const SpecialModel = union(enum) {
        skybox: *SkyBoxModel,
        cubemap: *SkyBoxCubemapModel,
        window_box: *WindowBoxModel,
        primitive: *PrimitiveModel,
        wireframe: *CubeWireframeModel,
        terrain: *TerrainHeightMapModel,
    };

    var is_instanced: bool = false;
    var next_loaded_model_id: u32 = 0;

    const Callbacks = struct {
        argument: *anyopaque,
        onUpdate: ?*const fn (engine: *Engine, argument: *anyopaque) void,
        onRender: ?*const fn (engine: *Engine, pass: wgpu.RenderPassEncoder, argument: *anyopaque) void,
        /// Camera-space geometry after compositing, with fresh depth for self-occlusion.
        /// World overlays retain scene depth; held geometry uses the separate cleared pass.
        onRenderWorldOverlay3D: ?*const fn (engine: *Engine, pass: wgpu.RenderPassEncoder, argument: *anyopaque) void = null,
        onRenderOverlay3D: ?*const fn (engine: *Engine, pass: wgpu.RenderPassEncoder, argument: *anyopaque) void = null,
        /// Runs before gameplay input filtering. Return true to consume a UI key.
        onUIKeyPress: ?*const fn (engine: *Engine, key_params: KeyParams, argument: *anyopaque) bool = null,
        /// Runs before gameplay input filtering. Return true to consume a UI button.
        onUIMouseButtonPress: ?*const fn (engine: *Engine, params: MouseButtonParams, argument: *anyopaque) bool = null,
        onKeyPress: ?*const fn (engine: *Engine, key_params: KeyParams, argument: *anyopaque) void = null,
        onKeyRelease: ?*const fn (engine: *Engine, key_params: KeyParams, argument: *anyopaque) void = null,
        onMouseButtonPress: ?*const fn (engine: *Engine, params: MouseButtonParams, argument: *anyopaque) void = null,
        onMouseButtonRelease: ?*const fn (engine: *Engine, params: MouseButtonParams, argument: *anyopaque) void = null,
        /// Return false to keep rendering while the application completes asynchronous shutdown.
        onCloseRequest: ?*const fn (engine: *Engine, argument: *anyopaque) bool = null,
        onPauseChanged: ?*const fn (engine: *Engine, argument: *anyopaque) void = null,
        /// Cancel application-owned holds and queued controls on input transitions.
        onGameplayInputChanged: ?*const fn (engine: *Engine, argument: *anyopaque) void = null,
    };

    gctx: *zgpu.GraphicsContext,
    io: std.Io,
    allocator: std.mem.Allocator,
    screen_size: @Vector(2, f32),
    aspect_ratio: f32,
    window_context: WindowContext,
    zgui: bool = false,
    /// Set by the application while its current UI permits diagnostic input.
    debug_panels_interactive: bool = false,
    lighting_window_y: ?f32 = null,
    color_grading_window_y: ?f32 = null,
    lighting_preset_dir: if (debug_build) ?std.Io.Dir else void = if (debug_build) null else {},
    lighting_presets: if (debug_build) lighting_preset_ui.State else void = if (debug_build) .{} else {},
    callbacks: Callbacks,
    content_dir: []const u8,
    clock_start: std.Io.Timestamp,
    previous_update: ?std.Io.Timestamp = null,
    time: f64, // gameplay seconds; frozen while paused
    real_time: f64 = 0, // monotonic seconds for storage and shutdown deadlines
    frame_delta: f64 = 0, // gameplay frame seconds, independent of GPU statistics
    paused: bool = false,
    gameplay_input_blocked: bool = false,
    previous_cursor_capture: @import("input_controller.zig").CursorCapture = .always,

    state: EngineState = .{},
    exposure_ev: f32 = lighting_preset.default_exposure_ev,
    color_grading: ColorGrading = .{},

    // ---
    pipelines: Pipelines,
    world_pipeline_cache: WorldPipelineCache,
    bind_group_layouts: BindGroupLayouts,

    // ---
    bind_group_debug_shadow_map_texture: BindGroup,
    bind_group_shadow_map: BindGroup,
    bind_group_lines: BindGroup,
    bind_group_block_outline: BindGroup,
    bind_group_ssao_pass: BindGroup,
    bind_group_final_pass: BindGroup,
    bind_group_debug_regular: BindGroup,
    bind_group_minecraft_texture: BindGroup,

    /// Shared assets owned until engine teardown; objects borrow their IDs/pointers.
    models_hash: std.AutoHashMap(LoadedModelId, *Model),
    special_models: std.ArrayList(SpecialModel) = .empty,
    live_scene_count: usize = 0,

    // -- textures --
    depth_texture: DepthTexture,
    shadow_map_texture: ShadowMapTexture,
    first_pass_color_output_texture: ScreenTexture,
    first_pass_normal_output_texture: ScreenTexture,
    ssao_output_texture: ScreenTexture,
    minecraft_texture: types.TextureDescriptor,

    // -- special textures (mostly for debug purposes) --
    uv_test_texture: types.TextureDescriptor,

    // -- samplers --
    texture_sampler: zgpu.SamplerHandle,
    texture_repeat_sampler: zgpu.SamplerHandle,
    texture_mirror_sampler: zgpu.SamplerHandle,

    identity_joint_matrix_buffer: SkeletalAnimation.JointMatrixBuffer,

    active_scene: ?*Scene,
    input_controller: *InputController(Engine),

    frame_stats: struct {
        game_objects_drawn_count: u32 = 0,
        shadow_map_pass_time_taken: f32 = 0,
        shadows: [3]struct {
            objects: usize = 0,
            chunk_layers: usize = 0,
            triangles: u64 = 0,
        } = @splat(.{}),
        main_pass_time_taken: f32 = 0,

        // ---
        /// Sum of the independent camera and three cascade queries.
        object_visibility: @import("scene_object_visibility.zig").Stats = .{},
        instances_written_count: u32 = 0,
    } = .{},

    // -- built-in models --
    cube_wireframe_model: *CubeWireframeModel,

    // -- temporary buffers --
    temp_buffers: struct {
        visible_objects_lists: std.ArrayList(*GameObject) = undefined,
        visible_objects_lists_chunks: std.ArrayList(usize) = undefined,
        visible_objects_current_chunk_index: usize = 0,
        visible_objects_current_offset: usize = 0,

        regular_objects: std.ArrayList(*GameObject) = undefined,
        skinned_objects: std.ArrayList(*GameObject) = undefined,
        wireframe_objects: std.ArrayList(*GameObject) = undefined,
        rest_objects: std.ArrayList(*GameObject) = undefined,

        fn init(allocator: std.mem.Allocator) @This() {
            return @This(){
                .visible_objects_lists = std.ArrayList(*GameObject).initCapacity(allocator, 4096) catch @panic("Failed to initialize visible objects lists buffer"),
                .visible_objects_lists_chunks = std.ArrayList(usize).initCapacity(allocator, 4) catch @panic("Failed to initialize visible objects lists chunks buffer"),

                .regular_objects = std.ArrayList(*GameObject).initCapacity(allocator, 1024) catch @panic("Failed to initialize regular objects buffer"),
                .skinned_objects = std.ArrayList(*GameObject).initCapacity(allocator, 1024) catch @panic("Failed to initialize skinned objects buffer"),
                .wireframe_objects = std.ArrayList(*GameObject).initCapacity(allocator, 1024) catch @panic("Failed to initialize wireframe objects buffer"),
                .rest_objects = std.ArrayList(*GameObject).initCapacity(allocator, 1024) catch @panic("Failed to initialize rest objects buffer"),
            };
        }

        fn deinit(buffers: *@This(), allocator: std.mem.Allocator) void {
            buffers.visible_objects_lists.deinit(allocator);
            buffers.visible_objects_lists_chunks.deinit(allocator);

            buffers.regular_objects.deinit(allocator);
            buffers.skinned_objects.deinit(allocator);
            buffers.wireframe_objects.deinit(allocator);
            buffers.rest_objects.deinit(allocator);
        }

        fn resetVisibleObjectsLists(buffers: *@This()) void {
            buffers.visible_objects_lists.clearRetainingCapacity();
            buffers.visible_objects_lists_chunks.clearRetainingCapacity();
            buffers.visible_objects_current_chunk_index = 0;
            buffers.visible_objects_current_offset = 0;
        }

        fn resetDrawingLists(buffers: *@This()) void {
            buffers.regular_objects.clearRetainingCapacity();
            buffers.skinned_objects.clearRetainingCapacity();
            buffers.wireframe_objects.clearRetainingCapacity();
            buffers.rest_objects.clearRetainingCapacity();
        }

        fn writeVisibleObjectsList(buffers: *@This(), visible_objects: []const *GameObject) void {
            buffers.visible_objects_lists_chunks.appendAssumeCapacity(visible_objects.len);
            const slice = buffers.visible_objects_lists.addManyAsSliceAssumeCapacity(visible_objects.len);
            @memcpy(slice, visible_objects);
        }

        fn getNextVisibleObjectsChunk(buffers: *@This()) []const *GameObject {
            const size = buffers.visible_objects_lists_chunks.items[buffers.visible_objects_current_chunk_index];
            const items = buffers.visible_objects_lists.items[buffers.visible_objects_current_offset .. buffers.visible_objects_current_offset + size];
            buffers.visible_objects_current_chunk_index += 1;
            buffers.visible_objects_current_offset += size;
            return items;
        }
    },

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        options: EngineInitOptions,
        callbacks: Callbacks,
    ) *Engine {
        if (Engine.is_instanced) {
            @panic("Engine is already initialized");
        }

        zstbi.init(allocator) catch @panic("Failed to initialize image loader");

        const window_context = options.window_context;
        const gctx = window_context.gctx;
        const clock_start = std.Io.Clock.awake.now(io);

        // -- textures --
        const w = gctx.swapchain_descriptor.width;
        const h = gctx.swapchain_descriptor.height;

        const depth_texture = DepthTexture.init(gctx, w, h);
        const first_pass_color_output_texture = ScreenTexture.init(gctx, w, h, COLOR_OUTPUT_FORMAT);
        const first_pass_normal_output_texture = ScreenTexture.init(gctx, w, h, NORMAL_OUTPUT_FORMAT);
        const ssao_output_texture = ScreenTexture.init(gctx, w, h, SSAO_OUTPUT_FORMAT);
        const shadow_map_texture = ShadowMapTexture.init(gctx);

        // -- samplers --
        const texture_sampler = gctx.createSampler(.{});
        const texture_repeat_sampler = gctx.createSampler(.{
            .address_mode_u = .repeat,
            .address_mode_v = .repeat,
        });
        const texture_mirror_sampler = gctx.createSampler(.{
            .address_mode_u = .mirror_repeat,
            .address_mode_v = .mirror_repeat,
        });

        // ---
        // bind group layouts
        // ---
        const bind_group_layouts = BindGroupLayouts.init(gctx);

        // ---
        // bind groups
        // ---
        const bind_group_debug_shadow_map_texture = bind_group_layouts.debug_texture.createBindGroup(
            gctx,
            texture_sampler,
            shadow_map_texture.array_view.view_handle,
        );
        const bind_group_shadow_map = bind_group_layouts.shadow_map.createBindGroup(
            gctx,
            shadow_map_texture.sampler,
            shadow_map_texture.array_view.view_handle,
        );
        const bind_group_lines = bind_group_layouts.lines.createBindGroup(gctx);
        const bind_group_block_outline = bind_group_layouts.block_outline.createBindGroup(gctx);

        const bind_group_ssao_pass = bind_group_layouts.ssao_pass.createBindGroup(
            gctx,
            texture_sampler,
            depth_texture.view_handle,
            // first_pass_color_output_texture.view_handle,
            first_pass_normal_output_texture.view_handle,
        );

        const bind_group_final_pass = bind_group_layouts.final_pass.createBindGroup(
            gctx,
            texture_sampler,
            first_pass_color_output_texture.view_handle,
            first_pass_normal_output_texture.view_handle,
            ssao_output_texture.view_handle,
        );

        // ---
        // pipelines
        // ---
        const pipelines = Pipelines.init(gctx, &bind_group_layouts);

        const engine = allocator.create(Engine) catch @panic("Failed to create engine");

        const input_controller = InputController(Engine).init(allocator, window_context.window, .{
            .context = engine,
            .on_key_press = onKeyPress,
            .on_key_release = onKeyRelease,
            .on_mouse_button_press = onMouseButtonPress,
            .on_mouse_button_release = onMouseButtonRelease,
        }) catch @panic("InputController can't be initialized");
        input_controller.listenWindowEvents();

        const content_dir_copied = allocator.dupe(u8, options.content_dir) catch @panic("Can't dupe");

        var uv_test_image = gltf_loader.StbiWrapper.loadTextureData(
            allocator,
            "content/uv-test.png",
            .{},
        ) catch @panic("uv-test texture can't be loaded");
        defer uv_test_image.deinit();

        const uv_test_texture = load_texture.loadTextureIntoGpu(
            gctx,
            allocator,
            uv_test_image,
            .{ .srgb = true },
        ) catch @panic("uv-test texture can't be loaded");

        var minecraft_texture_image = gltf_loader.StbiWrapper.loadTextureData(
            allocator,
            "content/minecraft.png",
            .{},
        ) catch @panic("minecraft texture can't be loaded");
        defer minecraft_texture_image.deinit();

        const minecraft_texture = load_texture.loadTextureIntoGpu(
            gctx,
            allocator,
            minecraft_texture_image,
            .{ .generate_mipmaps = true, .srgb = true },
        ) catch @panic("minecraft texture can't be loaded");

        const bind_group_debug_regular = bind_group_layouts.regular.createBindGroup(gctx, texture_repeat_sampler, uv_test_texture);
        const bind_group_minecraft_texture = bind_group_layouts.regular.createBindGroup(gctx, texture_repeat_sampler, minecraft_texture);

        const identity_joint_matrix_buffer = SkeletalAnimation.createIdentityJointMatrixBuffer(gctx) catch @panic("SkeletalAnimation buffer can't be created");

        const screen_size = .{
            @as(f32, @floatFromInt(gctx.swapchain_descriptor.width)),
            @as(f32, @floatFromInt(gctx.swapchain_descriptor.height)),
        };

        engine.* = .{
            .allocator = allocator,
            .io = io,
            .screen_size = screen_size,
            .aspect_ratio = screen_size[0] / screen_size[1],
            .window_context = window_context,
            .zgui = options.zgui,
            .lighting_preset_dir = if (debug_build) options.lighting_preset_dir else {},
            .callbacks = callbacks,
            .content_dir = content_dir_copied,
            .clock_start = clock_start,
            .time = 0,
            .gctx = gctx,
            .pipelines = pipelines,
            .world_pipeline_cache = .init(allocator, gctx),
            .bind_group_layouts = bind_group_layouts,

            .bind_group_shadow_map = bind_group_shadow_map,
            .bind_group_debug_shadow_map_texture = bind_group_debug_shadow_map_texture,
            .bind_group_lines = bind_group_lines,
            .bind_group_block_outline = bind_group_block_outline,
            .bind_group_ssao_pass = bind_group_ssao_pass,
            .bind_group_final_pass = bind_group_final_pass,
            .bind_group_debug_regular = bind_group_debug_regular,
            .bind_group_minecraft_texture = bind_group_minecraft_texture,

            // -- textures --
            .depth_texture = depth_texture,
            .first_pass_color_output_texture = first_pass_color_output_texture,
            .first_pass_normal_output_texture = first_pass_normal_output_texture,
            .ssao_output_texture = ssao_output_texture,
            .shadow_map_texture = shadow_map_texture,
            .uv_test_texture = uv_test_texture,
            .minecraft_texture = minecraft_texture,

            // -- samplers --
            .texture_sampler = texture_sampler,
            .texture_repeat_sampler = texture_repeat_sampler,
            .texture_mirror_sampler = texture_mirror_sampler,

            // rest
            .models_hash = std.AutoHashMap(LoadedModelId, *Model).init(allocator),

            .identity_joint_matrix_buffer = identity_joint_matrix_buffer,

            .active_scene = null,
            .input_controller = input_controller,

            // built-in models
            .cube_wireframe_model = undefined,

            .temp_buffers = .init(allocator),
        };

        engine.cube_wireframe_model = engine.loadCubeWireframeModel() catch @panic("Wireframe model can't be loaded");

        Engine.is_instanced = true;
        return engine;
    }

    /// All caller-owned scenes must have been destroyed before the engine.
    pub fn deinit(engine: *Engine) void {
        std.debug.assert(engine.live_scene_count == 0);
        std.debug.assert(engine.active_scene == null);
        if (debug_build) engine.lighting_presets.deinit(engine.allocator);
        engine.world_pipeline_cache.deinit();
        engine.temp_buffers.deinit(engine.allocator);

        var iterator = engine.models_hash.iterator();
        while (iterator.next()) |entry| {
            const model_ptr = entry.value_ptr.*;
            model_ptr.deinit(engine.gctx);
            engine.allocator.destroy(model_ptr);
        }

        engine.models_hash.deinit();
        for (engine.special_models.items) |model| switch (model) {
            inline else => |pointer| {
                pointer.deinit(engine.gctx);
                engine.allocator.destroy(pointer);
            },
        };
        engine.special_models.deinit(engine.allocator);

        engine.bind_group_debug_shadow_map_texture.deinit(engine.gctx);
        engine.bind_group_shadow_map.deinit(engine.gctx);
        engine.bind_group_lines.deinit(engine.gctx);
        engine.bind_group_block_outline.deinit(engine.gctx);
        engine.bind_group_ssao_pass.deinit(engine.gctx);
        engine.bind_group_final_pass.deinit(engine.gctx);
        engine.bind_group_debug_regular.deinit(engine.gctx);
        engine.bind_group_minecraft_texture.deinit(engine.gctx);
        engine.pipelines.deinit(engine.gctx);
        engine.identity_joint_matrix_buffer.deinit(engine.gctx);

        engine.depth_texture.deinit(engine.gctx);
        engine.first_pass_color_output_texture.deinit(engine.gctx);
        engine.first_pass_normal_output_texture.deinit(engine.gctx);
        engine.ssao_output_texture.deinit(engine.gctx);
        ShadowMapTexture.deinit(engine.gctx, engine.shadow_map_texture);
        engine.uv_test_texture.deinit(engine.gctx);
        engine.minecraft_texture.deinit(engine.gctx);
        engine.gctx.releaseResource(engine.texture_sampler);
        engine.gctx.releaseResource(engine.texture_repeat_sampler);
        engine.gctx.releaseResource(engine.texture_mirror_sampler);
        engine.bind_group_layouts.deinit(engine.gctx);
        engine.input_controller.deinit();
        engine.allocator.free(engine.content_dir);

        zstbi.deinit();
        engine.allocator.destroy(engine);
        Engine.is_instanced = false;
    }

    fn onKeyPress(engine: *Engine, key_params: KeyParams) void {
        if (engine.callbacks.onUIKeyPress) |callback| {
            if (callback(engine, key_params, engine.callbacks.argument)) return;
        }
        if (engine.gameplay_input_blocked) return;
        switch (key_params.key) {
            .e => if (key_params.mods.control) {
                if (engine.state.lighting_view == .ambient_occlusion) {
                    engine.state.ssao_enabled = true;
                    engine.state.lighting_view = .final;
                } else {
                    engine.state.ssao_enabled = !engine.state.ssao_enabled;
                }
                std.debug.print("SSAO = {}\n", .{engine.state.ssao_enabled});
            },
            .r => if (key_params.mods.control) {
                if (engine.state.lighting_view != .ambient_occlusion) {
                    engine.state.ssao_enabled = true;
                    engine.state.lighting_view = .ambient_occlusion;
                } else {
                    engine.state.lighting_view = .final;
                }
                std.debug.print("Debug SSAO = {}\n", .{engine.state.lighting_view == .ambient_occlusion});
            },
            .b => if (key_params.mods.control) {
                engine.state.ssao_blur_enabled = !engine.state.ssao_blur_enabled;
                std.debug.print("SSAO Blur = {}\n", .{engine.state.ssao_blur_enabled});
            },
            else => {},
        }

        if (engine.callbacks.onKeyPress) |callback| {
            callback(engine, key_params, engine.callbacks.argument);
        }
    }

    fn effectiveToneMapper(mapper: post_effect.ToneMapper) post_effect.ToneMapper {
        return if (debug_build) mapper else .pbr_neutral;
    }

    pub fn displaySettings(engine: *const Engine) GPU_DisplaySettings {
        return .{
            .exposure_ev = engine.exposure_ev,
            .tone_mapper = @backingInt(effectiveToneMapper(engine.state.tone_mapper)),
            .grading = if (engine.state.lighting_view == .final) .init(engine.color_grading) else .{},
        };
    }

    pub fn resetLighting(engine: *Engine) void {
        engine.state = .{};
        engine.exposure_ev = lighting_preset.default_exposure_ev;
        if (engine.active_scene) |scene| {
            if (scene.directional_light) |*sun| sun.params = default_directional_light;
            scene.ambient_light = .{};
        }
    }

    pub fn resetColorGrading(engine: *Engine) void {
        engine.color_grading = .defaults;
    }

    pub fn captureLightingPreset(engine: *const Engine) error{ NoScene, NoSun, InvalidPreset }!lighting_preset.Preset {
        const scene = engine.active_scene orelse return error.NoScene;
        const sun = if (scene.directional_light) |*sun| &sun.params else return error.NoSun;
        const preset: lighting_preset.Preset = .{
            .sun_direction = .{ sun.direction[0], sun.direction[1], sun.direction[2] },
            .sun_color = sun.color[0..3].*,
            .sun_intensity = sun.intensity,
            .ambient = scene.ambient_light,
            .diffuse = sun.diffuse,
            .ssao_enabled = engine.state.ssao_enabled,
            .ssao_blur_enabled = engine.state.ssao_blur_enabled,
            .ssao_strength = engine.state.ssao_strength,
            .exposure_ev = engine.exposure_ev,
            .tone_mapper = effectiveToneMapper(engine.state.tone_mapper),
            .grading = engine.color_grading,
        };
        try preset.validate();
        return preset;
    }

    pub fn applyLightingPreset(engine: *Engine, preset: lighting_preset.Preset) error{ NoScene, NoSun, InvalidPreset, UnsupportedToneMapper }!void {
        const scene = engine.active_scene orelse return error.NoScene;
        const sun = if (scene.directional_light) |*sun| sun else return error.NoSun;
        try preset.validate();
        if (preset.tone_mapper != effectiveToneMapper(preset.tone_mapper)) return error.UnsupportedToneMapper;
        sun.params.direction = .{ preset.sun_direction[0], preset.sun_direction[1], preset.sun_direction[2], 0 };
        sun.params.color[0..3].* = preset.sun_color;
        sun.params.intensity = preset.sun_intensity;
        sun.params.diffuse = preset.diffuse;
        scene.ambient_light = preset.ambient;
        engine.state.ssao_enabled = preset.ssao_enabled;
        engine.state.ssao_blur_enabled = preset.ssao_blur_enabled;
        engine.state.ssao_strength = preset.ssao_strength;
        engine.state.lighting_view = .final;
        engine.state.tone_mapper = preset.tone_mapper;
        engine.exposure_ev = preset.exposure_ev;
        engine.color_grading = preset.grading;
    }

    pub fn restoreLightingPreset(engine: *Engine) void {
        if (debug_build) {
            const directory = engine.lighting_preset_dir orelse return;
            engine.lighting_presets.restore(engine, .init(engine.io, directory));
        }
    }

    fn onKeyRelease(engine: *Engine, params: KeyParams) void {
        if (engine.callbacks.onKeyRelease) |callback|
            callback(engine, params, engine.callbacks.argument);
    }

    fn onMouseButtonRelease(engine: *Engine, params: MouseButtonParams) void {
        if (engine.callbacks.onMouseButtonRelease) |callback|
            callback(engine, params, engine.callbacks.argument);
    }

    fn onMouseButtonPress(engine: *Engine, params: MouseButtonParams) void {
        if (engine.callbacks.onUIMouseButtonPress) |callback| {
            if (callback(engine, params, engine.callbacks.argument)) return;
        }
        if (engine.gameplay_input_blocked) return;
        if (engine.callbacks.onMouseButtonPress) |callback|
            callback(engine, params, engine.callbacks.argument);
    }

    pub fn createScene(engine: *Engine, settings: WorldSettings) !*Scene {
        const scene = try Scene.init(
            engine,
            engine.allocator,
            settings,
        );

        if (engine.active_scene == null) {
            engine.active_scene = scene;
        }

        return scene;
    }

    pub fn update(engine: *Engine) !void {
        const now = std.Io.Clock.awake.now(engine.io);
        engine.real_time = @as(f64, @floatFromInt(engine.clock_start.durationTo(now).nanoseconds)) / std.time.ns_per_s;
        const elapsed = if (engine.previous_update) |previous|
            @as(f64, @floatFromInt(previous.durationTo(now).nanoseconds)) / std.time.ns_per_s
        else
            0;
        engine.previous_update = now;
        engine.advanceGameplayClock(elapsed);

        // resetting frame stats before each frame
        engine.frame_stats = .{};

        try engine.input_controller.updateMouseState(engine.time);

        if (engine.active_scene) |scene| {
            scene.camera.updateTargetScreenSize(engine.aspect_ratio);
            scene.update(engine.time);
        }

        if (engine.callbacks.onUpdate) |callback| {
            callback(engine, engine.callbacks.argument);
        }
    }

    /// Reserve draw scratch storage as part of fallible object creation.
    pub fn reserveObjectDrawCapacity(engine: *Engine, count: usize) !void {
        try engine.temp_buffers.visible_objects_lists.ensureTotalCapacity(engine.allocator, count * 4);
        try engine.temp_buffers.visible_objects_lists_chunks.ensureTotalCapacity(engine.allocator, 4);
        try engine.temp_buffers.regular_objects.ensureTotalCapacity(engine.allocator, count);
        try engine.temp_buffers.skinned_objects.ensureTotalCapacity(engine.allocator, count);
        try engine.temp_buffers.wireframe_objects.ensureTotalCapacity(engine.allocator, count);
        try engine.temp_buffers.rest_objects.ensureTotalCapacity(engine.allocator, count);
    }

    /// CPU-only collection, also used by visibility/lifecycle regressions. Each
    /// pass gets an independent query; off-camera shadow casters remain eligible.
    /// Refreshing CPU entries preserves upload-dirty state until preparation
    /// queues the GPU write, so callers may collect repeatedly before drawing.
    pub fn collectSceneObjects(engine: *Engine) @import("chunk_visibility.zig").InstanceRange {
        const View = @import("chunk_visibility.zig").View;
        var changed: @import("chunk_visibility.zig").InstanceRange = .{};
        engine.temp_buffers.resetVisibleObjectsLists();
        engine.frame_stats.object_visibility = .{};
        if (engine.active_scene) |scene| {
            const light = if (scene.directional_light) |*light| light else @panic("Configure a directional light with Scene.addDirectionalLight before drawing the scene");
            for (&light.cascades, 0..) |*cascade, pass| {
                light.applyCameraFrustum(cascade, scene.camera);
                const view = cascade.casterView(scene.layout);
                engine.collectObjectPass(scene, &view, .shadow, &changed);
                std.debug.assert(engine.temp_buffers.visible_objects_lists_chunks.items.len == pass + 1);
            }
            const view = View.init(scene.layout, scene.camera.chunk, scene.camera.clip_from_world_chunked);
            engine.collectObjectPass(scene, &view, .camera, &changed);
        }
        // Only current candidates were marked. Reset them before returning,
        // while their borrowed pointers are valid, with no total-object sweep.
        for (engine.temp_buffers.visible_objects_lists.items) |object| object.render_transform_collected = false;
        return changed;
    }

    fn collectObjectPass(
        engine: *Engine,
        scene: *Scene,
        view: *const @import("chunk_visibility.zig").View,
        pass: @import("object_bounds.zig").Pass,
        changed: *@import("chunk_visibility.zig").InstanceRange,
    ) void {
        const visible = scene.space_tree.query(view, pass);
        const stats = scene.space_tree.last_stats;
        engine.frame_stats.object_visibility.candidates += stats.candidates;
        engine.frame_stats.object_visibility.exact_tests += stats.exact_tests;
        engine.frame_stats.object_visibility.node_tests += stats.node_tests;
        for (visible) |object| {
            if (object.render_transform_collected) continue;
            object.render_transform_collected = true;
            if (object.instance_index) |index| {
                if (scene.instance_buffer.outdated_indices.isSet(index) or object.isBillboard()) {
                    scene.instance_buffer.buffer[index] = object.getRenderTransform(scene.camera);
                    scene.instance_buffer.outdated_indices.set(index);
                    changed.include(index, index + 1);
                }
            }
        }
        // Copy before the next pass reuses the index's query scratch storage.
        engine.temp_buffers.writeVisibleObjectsList(visible);
    }

    /// Gather scene visibility and upload transforms before encoding render passes.
    pub fn prepareSceneObjects(engine: *Engine) void {
        const changed = engine.collectSceneObjects();
        if (changed.first < changed.end) {
            const scene = engine.active_scene.?;
            scene.engine.gctx.queue.writeBuffer(
                scene.instance_buffer.gpu_buffer,
                @as(usize, changed.first) * @sizeOf(GPU_InstanceBufferEntry),
                GPU_InstanceBufferEntry,
                scene.instance_buffer.buffer[changed.first..changed.end],
            );
            // The contiguous upload may span stale, fully culled CPU entries.
            // Only candidates were refreshed, so only those dirty bits clear.
            for (engine.temp_buffers.visible_objects_lists.items) |object| {
                if (object.instance_index) |index| scene.instance_buffer.outdated_indices.unset(index);
            }
            engine.frame_stats.instances_written_count = changed.end - changed.first;
        }
    }

    /// Encode a scene's forward geometry into the caller's compatible pass.
    /// Camera candidates must come from the preceding collection/preparation.
    /// Keeping this shared also permits headless forward-pass readback tests.
    pub fn drawSceneForward(engine: *Engine, pass: wgpu.RenderPassEncoder, scene: *Scene, camera_objects: []const *GameObject) void {
        const gctx = engine.gctx;
        const timer = std.Io.Timestamp.now(engine.io, .awake);

        const clip_from_chunk_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
        clip_from_chunk_uniform.slice[0] = scene.camera.clip_from_world_chunked;
        const view_from_chunk_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
        view_from_chunk_uniform.slice[0] = scene.camera.view_from_world_chunked;
        const settings_uniform = engine.gctx.uniformsAllocate(GPU_SceneShaderRuntimeSettings, 1);
        settings_uniform.slice[0] = .{
            .ssao_enabled = engine.state.ssao_enabled,
        };
        const camera_chunk_uniform = engine.gctx.uniformsAllocate([3]i32, 1);
        camera_chunk_uniform.slice[0] = scene.camera.chunk;

        pass.setBindGroup(0, scene.scene_bind_group.wgpu_bind_group, &.{
            clip_from_chunk_uniform.offset,
            view_from_chunk_uniform.offset,
            settings_uniform.offset,
            clip_from_chunk_uniform.offset,
            camera_chunk_uniform.offset,
        });

        // The dedicated cubemap remains separate and draws first.
        if (scene.skybox_object) |skybox_object| {
            engine.drawGameObject(pass, scene, skybox_object);
        }

        // Foreground fills the front of the reserved rest buffer; backgrounds
        // borrow its unused tail. Their combined count cannot exceed candidates.
        const rest_objects = &engine.temp_buffers.rest_objects;
        std.debug.assert(rest_objects.items.len == 0);
        std.debug.assert(camera_objects.len <= rest_objects.capacity);
        const rest_storage = rest_objects.allocatedSlice();
        var background_start = rest_storage.len;
        for (camera_objects) |game_object| {
            switch (game_object.model) {
                .skybox_model, .skybox_cubemap_model => {
                    background_start -= 1;
                    std.debug.assert(rest_objects.items.len <= background_start);
                    rest_storage[background_start] = game_object;
                    continue;
                },
                else => {},
            }
            const target_buffer = switch (game_object.model) {
                .regular_model => |model| if (model.model_descriptor.has_skin)
                    &engine.temp_buffers.skinned_objects
                else
                    &engine.temp_buffers.regular_objects,
                else => &engine.temp_buffers.rest_objects,
            };
            target_buffer.appendAssumeCapacity(game_object);
            std.debug.assert(rest_objects.items.len <= background_start);

            if (DEBUG_SHOW_WIREFRAME_OBJECTS) {
                if (switch (game_object.model) {
                    .regular_model => true,
                    .window_box_model => true,
                    // Don't show bounding box for coordinates (they uses colorized primitives)
                    // .primitive_colorized => true,
                    else => false,
                }) {
                    engine.temp_buffers.wireframe_objects.appendAssumeCapacity(game_object);
                }
            }
        }

        // Swap-removal can make registry and spatial order disagree even for
        // skies sharing one cell. Draw every sky in the exact flat-registry order.
        const backgrounds = rest_storage[background_start..];
        std.mem.sort(*GameObject, backgrounds, {}, backgroundRegistryOrder);
        for (backgrounds) |background| engine.drawGameObject(pass, scene, background);

        pass.setPipeline(scene.pipelines.voxel_pipeline.pipeline_gpu);
        pass.setBindGroup(1, engine.bind_group_minecraft_texture.wgpu_bind_group, &.{});

        const global_light_clip_matrix_array = getGlobalLightClipMatrixArray(gctx, &scene.directional_light.?);
        pass.setBindGroup(2, engine.bind_group_shadow_map.wgpu_bind_group, &.{
            global_light_clip_matrix_array.offset,
        });

        pass.setBindGroup(3, scene.voxel_bind_group.wgpu_bind_group, &.{});

        const chunk_view = @import("chunk_visibility.zig").View.init(scene.layout, scene.camera.chunk, scene.camera.clip_from_world_chunked);
        const visible_chunks = scene.voxel_grid.visibleChunks(&chunk_view);
        for (visible_chunks) |slot| {
            const chunk = &scene.voxel_grid.chunks.items[slot];
            const info = chunk.gpu_residence_info orelse continue;

            const view_direction = scene.layout.getChunkDelta(chunk.chunk_origin, scene.camera.chunk);

            const dx = view_direction[0];
            const dy = view_direction[1];
            const dz = view_direction[2];

            const view_index: ?u3 = if (dx == 0 or dy == 0 or dz == 0) null else @as(u3, @intFromBool(dx < 0)) << 2 |
                @as(u3, @intFromBool(dy < 0)) << 1 |
                @as(u3, @intFromBool(dz < 0));
            _ = info.drawFaces(pass, view_index);
        }

        pass.setPipeline(scene.pipelines.basic.pipeline_gpu);
        for (engine.temp_buffers.regular_objects.items) |game_object| {
            engine.drawGameObject(pass, scene, game_object);
        }

        if (engine.temp_buffers.skinned_objects.items.len > 0) {
            pass.setPipeline(scene.pipelines.basic_skinned.pipeline_gpu);
            for (engine.temp_buffers.skinned_objects.items) |game_object| {
                engine.drawGameObject(pass, scene, game_object);
            }
        }

        for (engine.temp_buffers.rest_objects.items) |game_object| {
            engine.drawGameObject(pass, scene, game_object);
        }

        pass.setPipeline(scene.pipelines.custom_blocks.pipeline_gpu);
        pass.setBindGroup(0, scene.scene_bind_group.wgpu_bind_group, &.{
            clip_from_chunk_uniform.offset, view_from_chunk_uniform.offset,
            settings_uniform.offset,        clip_from_chunk_uniform.offset,
            camera_chunk_uniform.offset,
        });
        pass.setBindGroup(1, engine.bind_group_minecraft_texture.wgpu_bind_group, &.{});
        pass.setBindGroup(2, engine.bind_group_shadow_map.wgpu_bind_group, &.{global_light_clip_matrix_array.offset});
        pass.setBindGroup(3, scene.voxel_bind_group.wgpu_bind_group, &.{});
        _ = scene.voxel_grid.drawCustomBlocks(pass, visible_chunks);
        _ = scene.packed_renderer.draw(gctx, pass, false);

        if (DEBUG_SHOW_WIREFRAME_OBJECTS) {
            pass.setPipeline(engine.pipelines.lines.pipeline_gpu);
            for (engine.temp_buffers.wireframe_objects.items) |game_object| {
                engine.drawCubeWireframe(pass, scene, game_object);
            }
        }

        engine.temp_buffers.resetDrawingLists();

        engine.frame_stats.game_objects_drawn_count += @intCast(camera_objects.len);

        const duration = timer.untilNow(engine.io, .awake);
        engine.frame_stats.main_pass_time_taken = @as(f32, @floatFromInt(duration.nanoseconds)) * 0.000001;

        if (DEBUG_INTERNAL_TEXTURE) {
            engine.drawTextureDebugScreen(pass);
        }
    }

    fn backgroundRegistryOrder(_: void, a: *GameObject, b: *GameObject) bool {
        return a.visibility_index.? < b.visibility_index.?;
    }

    pub fn draw(engine: *Engine) GraphicsContextState {
        const drawn_scene = engine.active_scene;
        if (drawn_scene) |scene| {
            std.debug.assert(!scene.is_drawing);
            scene.is_drawing = true;
        }
        defer if (drawn_scene) |scene| {
            scene.is_drawing = false;
        };
        engine.prepareSceneObjects();

        const gctx = engine.gctx;
        const allocator = engine.allocator;

        if (engine.active_scene) |scene| {
            scene.voxel_grid.uploadCustomBlocks(gctx);
            scene.packed_renderer.upload(gctx);
        }

        const back_buffer_view = gctx.swapchain.getCurrentTextureView();
        defer back_buffer_view.release();

        const commands = commands: {
            const encoder = gctx.device.createCommandEncoder(null);
            defer encoder.release();

            const shader_settings = GPU_PostEffectShaderRuntimeSettings{
                .ssao_enabled = engine.state.ssao_enabled,
                .ssao_blur_enabled = engine.state.ssao_blur_enabled,
                .lighting_view = engine.state.lighting_view,
                .tone_mapper = effectiveToneMapper(engine.state.tone_mapper),
            };

            // shadow map pass
            {
                if (engine.active_scene) |scene| {
                    // var timer = std.time.Timer.start() catch @panic("Failed to start timer");
                    // defer engine.frame_stats.shadow_map_pass_time_taken = @as(f32, @floatFromInt(timer.read())) * 0.000001;
                    const timer = std.Io.Timestamp.now(engine.io, .awake);
                    defer {
                        const duration = timer.untilNow(engine.io, .awake);
                        engine.frame_stats.shadow_map_pass_time_taken = @as(f32, @floatFromInt(duration.nanoseconds)) * 0.000001;
                    }

                    const light = &scene.directional_light.?;
                    for (&light.cascades) |*cascade| {
                        const shadow_map_view = engine.shadow_map_texture.layers_views[@backingInt(cascade.layer)].view;
                        const depth_attachment = wgpu.RenderPassDepthStencilAttachment{
                            .view = shadow_map_view,
                            .depth_load_op = .clear,
                            .depth_store_op = .store,
                            .depth_clear_value = ShadowMapTexture.clear_depth,
                        };

                        const shadow_map_render_pass_info = wgpu.RenderPassDescriptor{
                            .color_attachments = null,
                            .color_attachment_count = 0,
                            .depth_stencil_attachment = &depth_attachment,
                        };

                        const shadow_map_pass = encoder.beginRenderPass(shadow_map_render_pass_info);
                        defer {
                            shadow_map_pass.end();
                            shadow_map_pass.release();
                        }
                        shadow_map_pass.setViewport(0, 0, ShadowMapTexture.resolution, ShadowMapTexture.resolution, 0, cascade.depth_scale);

                        shadow_map_pass.setPipeline(scene.pipelines.shadow_map.pipeline_gpu);

                        const potentially_visible_game_objects = engine.temp_buffers.getNextVisibleObjectsChunk();
                        const stats = &engine.frame_stats.shadows[@backingInt(cascade.layer)];
                        stats.* = .{ .objects = potentially_visible_game_objects.len };

                        const clip_from_chunk_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
                        clip_from_chunk_uniform.slice[0] = cascade.clip_from_chunk;

                        const settings_uniform = engine.gctx.uniformsAllocate(GPU_SceneShaderRuntimeSettings, 1);
                        settings_uniform.slice[0] = .{
                            .ssao_enabled = engine.state.ssao_enabled,
                        };
                        const camera_chunk_uniform = engine.gctx.uniformsAllocate([3]i32, 1);
                        camera_chunk_uniform.slice[0] = cascade.chunk;

                        shadow_map_pass.setBindGroup(0, scene.scene_bind_group.wgpu_bind_group, &.{
                            clip_from_chunk_uniform.offset,
                            clip_from_chunk_uniform.offset, // Shadow shaders do not read the view matrix.
                            settings_uniform.offset,
                            clip_from_chunk_uniform.offset,
                            camera_chunk_uniform.offset,
                        });

                        for (potentially_visible_game_objects) |game_object| {
                            const target_buffer = switch (game_object.model) {
                                // if (game_object.joints_bind_group != null) { ???
                                .regular_model => |model| if (model.model_descriptor.has_skin)
                                    &engine.temp_buffers.skinned_objects
                                else
                                    &engine.temp_buffers.regular_objects,
                                .primitive_colorized => &engine.temp_buffers.regular_objects,
                                .window_box_model => &engine.temp_buffers.regular_objects,
                                else => &engine.temp_buffers.rest_objects,
                            };
                            target_buffer.append(allocator, game_object) catch @panic("Failed to grow draw buffer");
                        }

                        shadow_map_pass.setPipeline(scene.pipelines.shadow_map.pipeline_gpu);

                        for (engine.temp_buffers.regular_objects.items) |game_object| {
                            engine.drawGameObjectToShadowMap(shadow_map_pass, scene, cascade, game_object);
                        }

                        if (engine.temp_buffers.skinned_objects.items.len > 0) {
                            shadow_map_pass.setPipeline(scene.pipelines.shadow_map_skinned.pipeline_gpu);
                            for (engine.temp_buffers.skinned_objects.items) |game_object| {
                                engine.drawGameObjectToShadowMap(shadow_map_pass, scene, cascade, game_object);
                            }
                        }

                        shadow_map_pass.setPipeline(scene.pipelines.shadow_map_voxel.pipeline_gpu);
                        shadow_map_pass.setBindGroup(1, scene.voxel_bind_group.wgpu_bind_group, &.{});
                        const chunk_view = cascade.casterView(scene.layout);
                        const visible_chunks = scene.voxel_grid.visibleChunks(&chunk_view);
                        stats.chunk_layers = visible_chunks.len;
                        for (visible_chunks) |slot| {
                            const chunk = &scene.voxel_grid.chunks.items[slot];
                            const info = chunk.gpu_residence_info orelse continue;
                            stats.triangles += info.drawFaces(shadow_map_pass, null);
                        }

                        for (engine.temp_buffers.rest_objects.items) |game_object| {
                            engine.drawGameObjectToShadowMap(shadow_map_pass, scene, cascade, game_object);
                        }

                        shadow_map_pass.setPipeline(scene.pipelines.shadow_map_custom_blocks.pipeline_gpu);
                        shadow_map_pass.setBindGroup(0, scene.scene_bind_group.wgpu_bind_group, &.{
                            clip_from_chunk_uniform.offset, clip_from_chunk_uniform.offset,
                            settings_uniform.offset,        clip_from_chunk_uniform.offset,
                            camera_chunk_uniform.offset,
                        });
                        shadow_map_pass.setBindGroup(1, scene.voxel_bind_group.wgpu_bind_group, &.{});
                        stats.triangles += scene.voxel_grid.drawCustomBlocks(shadow_map_pass, visible_chunks);

                        shadow_map_pass.setBindGroup(1, engine.bind_group_minecraft_texture.wgpu_bind_group, &.{});
                        stats.triangles += scene.packed_renderer.draw(gctx, shadow_map_pass, true);

                        engine.temp_buffers.resetDrawingLists();
                    }
                }
            }

            // Geometry pass
            {
                const color_attachments = [_]wgpu.RenderPassColorAttachment{
                    .{
                        .view = engine.first_pass_color_output_texture.view,
                        .load_op = .clear,
                        .store_op = .store,
                    },
                    .{
                        .view = engine.first_pass_normal_output_texture.view,
                        .load_op = .clear,
                        .store_op = .store,
                    },
                };
                const depth_attachment = wgpu.RenderPassDepthStencilAttachment{
                    .view = engine.depth_texture.view,
                    .depth_load_op = .clear,
                    .depth_store_op = .store,
                    .depth_clear_value = projection.camera_depth.clear,
                };
                const render_pass_info = wgpu.RenderPassDescriptor{
                    .color_attachments = &color_attachments,
                    .color_attachment_count = color_attachments.len,
                    .depth_stencil_attachment = &depth_attachment,
                };
                const pass = encoder.beginRenderPass(render_pass_info);
                defer {
                    pass.end();
                    pass.release();
                }

                if (engine.active_scene) |scene| {
                    const camera_objects = engine.temp_buffers.getNextVisibleObjectsChunk();
                    engine.drawSceneForward(pass, scene, camera_objects);
                }
            }

            // SSAO pass
            {
                const color_attachments = [_]wgpu.RenderPassColorAttachment{.{
                    .view = engine.ssao_output_texture.view,
                    .load_op = .clear,
                    .store_op = .store,
                }};
                const render_pass_info = wgpu.RenderPassDescriptor{
                    .color_attachments = &color_attachments,
                    .color_attachment_count = color_attachments.len,
                    .depth_stencil_attachment = null,
                };
                const pass = encoder.beginRenderPass(render_pass_info);
                defer {
                    pass.end();
                    pass.release();
                }

                const clip_from_view_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
                const view_from_clip_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
                const shader_run_time_settings_uniform = engine.gctx.uniformsAllocate(GPU_PostEffectShaderRuntimeSettings, 1);
                shader_run_time_settings_uniform.slice[0] = shader_settings;

                if (engine.active_scene) |scene| {
                    clip_from_view_uniform.slice[0] = scene.camera.clip_from_view;
                    view_from_clip_uniform.slice[0] = scene.camera.view_from_clip;
                }

                // render
                pass.setPipeline(engine.pipelines.ssao_pipeline.pipeline_gpu);
                pass.setBindGroup(0, engine.bind_group_ssao_pass.wgpu_bind_group, &.{
                    clip_from_view_uniform.offset,
                    view_from_clip_uniform.offset,
                    shader_run_time_settings_uniform.offset,
                });
                pass.draw(6, 1, 0, 0);
            }

            // render to screen pass (final)
            {
                const color_attachments = [_]wgpu.RenderPassColorAttachment{.{
                    .view = back_buffer_view,
                    .load_op = .clear,
                    .store_op = .store,
                }};
                const render_pass_info = wgpu.RenderPassDescriptor{
                    .color_attachments = &color_attachments,
                    .color_attachment_count = color_attachments.len,
                    .depth_stencil_attachment = null,
                };
                const pass = encoder.beginRenderPass(render_pass_info);
                defer {
                    pass.end();
                    pass.release();
                }

                const final_uniform = gctx.uniformsAllocate(GPU_FinalPassUniform, 1);
                final_uniform.slice[0] = .{
                    .settings = shader_settings,
                    .exposure_ev = engine.exposure_ev,
                    .ssao_strength = engine.state.ssao_strength,
                    .grading = engine.displaySettings().grading,
                };
                if (engine.active_scene) |scene| {
                    final_uniform.slice[0].setLighting(scene.camera.view_from_world_chunked, scene.directional_light.?.params, scene.ambient_light);
                }

                pass.setPipeline(engine.pipelines.screen_quad_pipeline.pipeline_gpu);
                pass.setBindGroup(0, engine.bind_group_final_pass.wgpu_bind_group, &.{final_uniform.offset});
                pass.draw(6, 1, 0, 0);
            }

            // Draw cell hints after post-processing; hidden hints remain faintly visible.
            if (engine.active_scene) |scene| {
                if (scene.highlighted_block != null or scene.block_overlays.count != 0) {
                    const outline = @import("block_outline.zig");
                    const color_attachments = [_]wgpu.RenderPassColorAttachment{.{
                        .view = back_buffer_view,
                        .load_op = .load,
                        .store_op = .store,
                    }};
                    const pass = encoder.beginRenderPass(.{
                        .color_attachments = &color_attachments,
                        .color_attachment_count = color_attachments.len,
                        .depth_stencil_attachment = &.{
                            .view = engine.depth_texture.view,
                            .depth_load_op = .load,
                            .depth_store_op = .store,
                        },
                    });
                    defer {
                        pass.end();
                        pass.release();
                    }
                    var instances: [outline.instance_capacity]outline.GPU_Instance = undefined;
                    var visible_count: u32 = @intCast(scene.block_overlays.count);
                    for (scene.block_overlays.cells[0..scene.block_overlays.count], 0..) |overlay, index| {
                        instances[index] = outline.overlayInstance(scene.camera, overlay, engine.screen_size);
                    }
                    if (scene.highlighted_block) |block| {
                        // A problem hint takes precedence over the ordinary focus color.
                        if (!scene.block_overlays.contains(.{ block[0], block[1], block[2] })) {
                            instances[visible_count] = outline.focusedInstance(scene.camera, block, engine.screen_size);
                            visible_count += 1;
                        }
                    }
                    if (visible_count != 0) {
                        const buffer = gctx.lookupResource(engine.bind_group_layouts.block_outline.instance_buffer_handle).?;
                        gctx.queue.writeBuffer(buffer, 0, outline.GPU_Instance, instances[0..visible_count]);
                        outline.drawBatch(pass, engine.pipelines.block_outline_occluded.pipeline_gpu, engine.pipelines.block_outline.pipeline_gpu, engine.bind_group_block_outline.wgpu_bind_group, 0, @intCast(scene.block_overlays.count), visible_count);
                    }
                }
            }

            if (engine.callbacks.onRenderWorldOverlay3D) |render_world_overlay| {
                const color_attachments = [_]wgpu.RenderPassColorAttachment{.{ .view = back_buffer_view, .load_op = .load, .store_op = .store }};
                const pass = encoder.beginRenderPass(.{ .color_attachments = &color_attachments, .color_attachment_count = color_attachments.len, .depth_stencil_attachment = &.{ .view = engine.depth_texture.view, .depth_load_op = .load, .depth_store_op = .store } });
                render_world_overlay(engine, pass, engine.callbacks.argument);
                pass.end();
                pass.release();
            }

            if (engine.callbacks.onRenderOverlay3D) |onRenderOverlay3D| {
                const color_attachments = [_]wgpu.RenderPassColorAttachment{.{
                    .view = back_buffer_view,
                    .load_op = .load,
                    .store_op = .store,
                }};
                // All scene-depth consumers have finished; reuse its attachment for
                // held geometry without letting terrain occlude the held item.
                const pass = encoder.beginRenderPass(.{
                    .color_attachments = &color_attachments,
                    .color_attachment_count = color_attachments.len,
                    .depth_stencil_attachment = &.{
                        .view = engine.depth_texture.view,
                        .depth_load_op = .clear,
                        .depth_clear_value = projection.camera_depth.clear,
                        .depth_store_op = .discard,
                    },
                });
                defer {
                    pass.end();
                    pass.release();
                }
                onRenderOverlay3D(engine, pass, engine.callbacks.argument);
            }

            if (engine.callbacks.onRender) |onRender| {
                const color_attachments = [_]wgpu.RenderPassColorAttachment{.{
                    .view = back_buffer_view,
                    .load_op = .load,
                    .store_op = .store,
                }};
                const render_pass_info = wgpu.RenderPassDescriptor{
                    .color_attachments = &color_attachments,
                    .color_attachment_count = color_attachments.len,
                };
                const pass = encoder.beginRenderPass(render_pass_info);
                defer {
                    pass.end();
                    pass.release();
                }

                if (engine.zgui) {
                    zgui_utils.beginFrame(engine.window_context.window);
                    zgui_utils.drawDiagnostics(engine);
                }

                onRender(engine, pass, engine.callbacks.argument);

                if (engine.zgui) {
                    zgui_utils.endFrame(pass);
                }
            }

            break :commands encoder.finish(null);
        };
        defer commands.release();

        gctx.submit(&.{commands});

        const gctx_state = gctx.present();

        return gctx_state;
    }

    fn drawGameObject(
        engine: *Engine,
        pass: wgpu.RenderPassEncoder,
        scene: *const Scene,
        game_object: *GameObject,
    ) void {
        switch (game_object.model) {
            .regular_model => |model| {
                const model_descriptor = model.model_descriptor;

                model_descriptor.position.applyVertexBuffer(pass, 0);
                model_descriptor.normal.applyVertexBuffer(pass, 1);
                model_descriptor.texcoord.applyVertexBuffer(pass, 2);
                if (model_descriptor.has_skin) {
                    model_descriptor.joints.applyVertexBuffer(pass, 3);
                    model_descriptor.weights.applyVertexBuffer(pass, 4);

                    game_object.updateAnimation(engine.gctx, @floatCast(engine.time));
                }
                model_descriptor.index.applyIndexBuffer(pass);
            },
            .terrain_height_map_model => {
                pass.setPipeline(engine.pipelines.terrain_height_map.pipeline_gpu);
            },
            .window_box_model => |window_box_model| {
                pass.setPipeline(engine.pipelines.window_box.pipeline_gpu);

                const model_descriptor = window_box_model.model_descriptor;
                model_descriptor.position.applyVertexBuffer(pass, 0);
            },
            .primitive_colorized => |primitive_colorized_model| {
                pass.setPipeline(engine.pipelines.primitive_colorized.pipeline_gpu);

                const model_descriptor = primitive_colorized_model.model_descriptor;
                model_descriptor.position.applyVertexBuffer(pass, 0);
            },
            .skybox_model => |skybox_model| {
                pass.setPipeline(engine.pipelines.skybox.pipeline_gpu);

                const model_descriptor = skybox_model.model_descriptor;
                model_descriptor.position.applyVertexBuffer(pass, 0);
                model_descriptor.uvs.applyVertexBuffer(pass, 1);
                model_descriptor.index.applyIndexBuffer(pass);
            },
            .skybox_cubemap_model => |skybox_cubemap_model| {
                pass.setPipeline(engine.pipelines.skybox_cubemap.pipeline_gpu);

                const model_descriptor = skybox_cubemap_model.model_descriptor;
                model_descriptor.position.applyVertexBuffer(pass, 0);
                model_descriptor.index.applyIndexBuffer(pass);
            },
        }

        const transform = getRenderTransform(game_object, scene.camera);
        const camera_chunk_from_model = transform.relativeTo(scene.layout, scene.camera.chunk);

        var clip_from_object = utils.matMul(scene.camera.clip_from_world_chunked, camera_chunk_from_model);
        if (game_object.model == .skybox_model or game_object.model == .skybox_cubemap_model) {
            clip_from_object = utils.matMul(
                scene.camera.clip_from_view,
                scene.camera.view_from_camera,
            );
            if (game_object.model == .skybox_cubemap_model) {
                clip_from_object = utils.matMul(clip_from_object, xRotate);
            }
        }

        const clip_from_object_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
        clip_from_object_uniform.slice[0] = clip_from_object;

        const camera_position_in_model_space_uniform = engine.gctx.uniformsAllocate(zmath.Vec, 1);
        camera_position_in_model_space_uniform.slice[0] = .{ 0, 0, 0, 1 };

        switch (game_object.model) {
            .regular_model => |model| {
                pass.setBindGroup(1, model.bind_group.wgpu_bind_group, &.{});

                pass.setBindGroup(2, engine.bind_group_shadow_map.wgpu_bind_group, &.{
                    getGlobalLightClipMatrixArray(engine.gctx, &scene.directional_light.?).offset,
                });

                if (game_object.joints_bind_group) |joints_bind_group| {
                    pass.setBindGroup(3, joints_bind_group.wgpu_bind_group, &.{});
                }

                pass.drawIndexed(model.model_descriptor.index.elements_count, 1, 0, 0, game_object.instance_index orelse 0);
            },
            .terrain_height_map_model => |model| {
                const light_clip_from_object_array_uniform = getLightClipMatrixArray(scene.layout, engine.gctx, &scene.directional_light.?, transform);
                const time_uniform = engine.gctx.uniformsAllocate(u32, 1);
                time_uniform.slice[0] = @intFromFloat(engine.time * 1000);

                const view_from_object_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
                view_from_object_uniform.slice[0] = utils.matMul(scene.camera.view_from_world_chunked, camera_chunk_from_model);

                pass.setBindGroup(0, model.bind_group.wgpu_bind_group, &.{
                    clip_from_object_uniform.offset,
                    time_uniform.offset,
                    view_from_object_uniform.offset,
                });
                pass.setBindGroup(1, engine.bind_group_shadow_map.wgpu_bind_group, &.{
                    light_clip_from_object_array_uniform.offset,
                });

                // TODO: make customizable
                pass.draw(getTerrainHeightMapElementsCountForSide(64), 1, 0, 0);
            },
            .window_box_model => |window_box_model| {
                const camera_position = scene.camera.getLocalPosition();

                // TODO:
                // Instead of inverse it will be better to just apply transposed
                // rotation matrix and negative position shift (and scale if needed).
                // inverse is much more compute intensive than listed below operations.
                const model_from_camera_chunk = zmath.inverse(camera_chunk_from_model);
                const camera_position_in_model_space = utils.matApply(
                    model_from_camera_chunk,
                    camera_position,
                );

                camera_position_in_model_space_uniform.slice[0] = camera_position_in_model_space;

                pass.setBindGroup(0, window_box_model.bind_group.wgpu_bind_group, &.{
                    clip_from_object_uniform.offset,
                    camera_position_in_model_space_uniform.offset,
                });

                const elements_count = window_box_model.model_descriptor.position.elements_count;

                pass.draw(elements_count, 1, 0, 0);
            },
            .skybox_model => |skybox_model| {
                pass.setBindGroup(1, skybox_model.bind_group.wgpu_bind_group, &.{
                    clip_from_object_uniform.offset,
                    camera_position_in_model_space_uniform.offset,
                });

                pass.drawIndexed(skybox_model.model_descriptor.index.elements_count, 1, 0, 0, 0);
            },
            .skybox_cubemap_model => |skybox_cubemap_model| {
                pass.setBindGroup(1, skybox_cubemap_model.bind_group.wgpu_bind_group, &.{
                    clip_from_object_uniform.offset,
                    camera_position_in_model_space_uniform.offset,
                });

                pass.drawIndexed(skybox_cubemap_model.model_descriptor.index.elements_count, 1, 0, 0, 0);
            },
            .primitive_colorized => |primitive_colorized_model| {
                const solid_color_uniform = engine.gctx.uniformsAllocate(zmath.Vec, 1);
                solid_color_uniform.slice[0] = game_object.debug.color;

                pass.setBindGroup(0, primitive_colorized_model.bind_group.wgpu_bind_group, &.{
                    clip_from_object_uniform.offset,
                    solid_color_uniform.offset,
                });

                const elements_count = primitive_colorized_model.model_descriptor.position.elements_count;

                pass.draw(elements_count, 1, 0, 0);
            },
        }
    }

    fn drawCubeWireframe(engine: *Engine, pass: wgpu.RenderPassEncoder, scene: *const Scene, game_object: *const GameObject) void {
        const model_descriptor = engine.cube_wireframe_model.model_descriptor;
        model_descriptor.position.applyVertexBuffer(pass, 0);

        const bounds = game_object.model.getBounds();
        const relative_model = GPU_ChunkTransform.init(scene.layout, game_object.aggregated_matrix).relativeTo(scene.layout, scene.camera.chunk);
        const bound_center = utils.matApply1(relative_model, bounds.offset);
        const scale = zmath.util.getScaleVec(relative_model);
        const radius = bounds.radius * scale[0];

        const camera_chunk_from_model =
            utils.matMul(
                // Ignoring rotation since box should be always axis-aligned.
                zmath.translationV(bound_center),
                zmath.scaling(radius, radius, radius),
            );

        const clip_from_object = utils.matMul(scene.camera.clip_from_world_chunked, camera_chunk_from_model);
        const clip_from_object_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
        clip_from_object_uniform.slice[0] = clip_from_object;

        const color_uniform = engine.gctx.uniformsAllocate(zmath.Vec, 1);
        color_uniform.slice[0] = .{ 0.0, 1.0, 0.0, 1.0 };

        pass.setBindGroup(0, engine.bind_group_lines.wgpu_bind_group, &.{
            clip_from_object_uniform.offset,
            color_uniform.offset,
        });

        pass.draw(model_descriptor.position.elements_count, 1, 0, 0);
    }

    pub fn drawGameObjectToShadowMap(
        engine: *Engine,
        pass: wgpu.RenderPassEncoder,
        scene: *const Scene,
        cascade: *const DirectionalLightCascade,
        game_object: *GameObject,
    ) void {
        const stats = &engine.frame_stats.shadows[@backingInt(cascade.layer)];
        switch (game_object.model) {
            .regular_model => |model| {
                const model_descriptor = model.model_descriptor;

                model_descriptor.position.applyVertexBuffer(pass, 0);
                if (model_descriptor.has_skin) {
                    model_descriptor.joints.applyVertexBuffer(pass, 1);
                    model_descriptor.weights.applyVertexBuffer(pass, 2);

                    game_object.updateAnimation(engine.gctx, @floatCast(engine.time));
                }
                model_descriptor.index.applyIndexBuffer(pass);

                if (game_object.joints_bind_group) |joints_bind_group| {
                    pass.setBindGroup(1, joints_bind_group.wgpu_bind_group, &.{});
                }
                stats.triangles += model_descriptor.index.elements_count / 3;
                pass.drawIndexed(model.model_descriptor.index.elements_count, 1, 0, 0, game_object.instance_index orelse 0);
            },
            .terrain_height_map_model => |model| {
                const relative_model = getRenderTransform(game_object, scene.camera).relativeTo(scene.layout, cascade.chunk);
                const clip_uniform = engine.gctx.uniformsAllocate(zmath.Mat, 1);
                clip_uniform.slice[0] = utils.matMul(cascade.clip_from_chunk, relative_model);
                const time_uniform = engine.gctx.uniformsAllocate(u32, 1);
                time_uniform.slice[0] = @intFromFloat(engine.time * 1000);
                pass.setPipeline(engine.pipelines.shadow_map_terrain.pipeline_gpu);
                pass.setBindGroup(0, model.bind_group.wgpu_bind_group, &.{
                    clip_uniform.offset,
                    time_uniform.offset,
                    clip_uniform.offset, // Shadow vertices do not use the view matrix.
                });
                stats.triangles += getTerrainHeightMapElementsCountForSide(64) - 2;
                pass.draw(getTerrainHeightMapElementsCountForSide(64), 1, 0, 0);
            },
            .window_box_model => |window_box_model| {
                const model_descriptor = window_box_model.model_descriptor;
                model_descriptor.position.applyVertexBuffer(pass, 0);
                stats.triangles += model_descriptor.position.elements_count / 3;
                pass.draw(window_box_model.model_descriptor.position.elements_count, 1, 0, game_object.instance_index orelse 0);
            },
            .primitive_colorized => |primitive_colorized_model| {
                const model_descriptor = primitive_colorized_model.model_descriptor;
                model_descriptor.position.applyVertexBuffer(pass, 0);
                stats.triangles += model_descriptor.position.elements_count / 3;
                pass.draw(primitive_colorized_model.model_descriptor.position.elements_count, 1, 0, game_object.instance_index orelse 0);
            },
            .skybox_model,
            .skybox_cubemap_model,
            => {
                return;
            },
        }
    }

    pub fn drawTextureDebugScreen(engine: *Engine, pass: wgpu.RenderPassEncoder) void {
        pass.setPipeline(engine.pipelines.debug_texture.pipeline_gpu);

        const debug_uniform = engine.gctx.uniformsAllocate([2]f32, 1);
        var depth_scale: f32 = 1;
        if (engine.active_scene) |scene| {
            if (scene.directional_light) |*light| depth_scale = light.cascades[0].depth_scale;
        }
        debug_uniform.slice[0] = .{ engine.aspect_ratio, depth_scale };

        pass.setBindGroup(0, engine.bind_group_debug_shadow_map_texture.wgpu_bind_group, &.{
            debug_uniform.offset,
        });

        // drawing 6 vertices for fullscreen quad
        pass.draw(6, 1, 0, 0);
    }

    pub fn initLoader(engine: *Engine, model_name: []const u8) !gltf_loader.GltfLoader {
        const model_filename = try std.fs.path.join(engine.allocator, &.{
            engine.content_dir,
            model_name,
        });
        defer engine.allocator.free(model_filename);

        return try gltf_loader.GltfLoader.init(engine.io, engine.allocator, model_filename);
    }

    pub const LoadModelOptions = struct {
        mesh_y_up: bool = false,
        animations: []const []const u8 = &.{},
        billboard_mode: BillboardMode = .none,
        color_texture_fallback: ?*const types.TextureDescriptor = null,
    };

    pub fn loadModel(
        engine: *Engine,
        loader: *const gltf_loader.GltfLoader,
        object: *const gltf_loader.SceneObject,
        options: LoadModelOptions,
    ) !LoadedModelId {
        const model_descriptor = try ModelDescriptor.init(
            engine.gctx,
            engine.allocator,
            loader,
            object,
            .{
                .billboard_mode = options.billboard_mode,
                .mesh_y_up = options.mesh_y_up,
                .color_texture_fallback = options.color_texture_fallback orelse &engine.uv_test_texture,
            },
        );
        errdefer model_descriptor.deinit(engine.gctx);

        const skeletal_animation_data = try SkeletalAnimation.SkeletalAnimationData.init(
            engine.allocator,
            loader,
            object,
            options.animations,
        );
        errdefer if (skeletal_animation_data) |data| {
            data.deinit();
        };

        const bind_group = engine.bind_group_layouts.regular.createBindGroup(
            engine.gctx,
            engine.texture_repeat_sampler,
            model_descriptor.color_texture,
        );
        errdefer bind_group.deinit(engine.gctx);

        const model = try engine.allocator.create(Model);
        errdefer engine.allocator.destroy(model);
        model.* = .{
            .model_descriptor = model_descriptor,
            .bind_group = bind_group,
            .skeletal_animation_data = skeletal_animation_data,
        };

        const loaded_model_id: LoadedModelId = @fromBackingInt(@intCast(Engine.next_loaded_model_id));
        try engine.models_hash.put(loaded_model_id, model);
        Engine.next_loaded_model_id += 1;

        return loaded_model_id;
    }

    pub const LoadTextureOptions = struct {
        forced_num_components: u32 = 4,
        generate_mipmaps: bool = false,
        format: ?wgpu.TextureFormat = null,
        /// Use sRGB for 8-bit RGBA color when no explicit format is provided.
        srgb: bool = false,
    };

    /// Returns a caller-owned texture. Borrowers must be destroyed before TextureDescriptor.deinit.
    pub fn loadTexture(engine: *Engine, filename: []const u8, options: LoadTextureOptions) !types.TextureDescriptor {
        var imageData = try gltf_loader.StbiWrapper.loadTextureData(
            engine.allocator,
            filename,
            .{ .forced_num_components = options.forced_num_components },
        );
        defer imageData.deinit();

        return try load_texture.loadTextureIntoGpu(
            engine.gctx,
            engine.allocator,
            imageData,
            .{
                .generate_mipmaps = options.generate_mipmaps,
                .format = options.format,
                .srgb = options.srgb,
            },
        );
    }

    /// All texture descriptors are borrowed and must outlive the engine-owned model.
    pub const CreateTerrainHeightMapDescriptorParams = struct {
        layers: [2]types.TextureDescriptor,
        mixing_texture: types.TextureDescriptor,
        depth_map_texture: types.TextureDescriptor,
    };

    pub fn createTerrainHeightMapModel(
        engine: *Engine,
        options: CreateTerrainHeightMapDescriptorParams,
    ) !*TerrainHeightMapModel {
        const depth_view = engine.gctx.lookupResourceInfo(options.depth_map_texture.view_handle) orelse return error.TextureIsNotReady;
        const max_height = try TerrainHeightMapModel.maxHeightForView(depth_view);
        const terrain_height_map_model = try engine.allocator.create(TerrainHeightMapModel);
        errdefer engine.allocator.destroy(terrain_height_map_model);

        const terrain_height_map_bind_group = engine.bind_group_layouts.terrain_height_map.createBindGroup(
            engine.gctx,
            engine.texture_repeat_sampler,
            options.layers[0],
            options.depth_map_texture,
            options.mixing_texture,
            options.layers[1],
        );

        terrain_height_map_model.* = .{
            .bind_group = terrain_height_map_bind_group,
            .max_height = max_height,
        };
        errdefer terrain_height_map_bind_group.deinit(engine.gctx);
        try engine.special_models.append(engine.allocator, .{ .terrain = terrain_height_map_model });
        return terrain_height_map_model;
    }

    pub fn loadSkyBoxModel(engine: *Engine, texture_filename: []const u8) !*SkyBoxModel {
        const texture_full_filename = try std.fs.path.join(engine.allocator, &.{
            engine.content_dir,
            texture_filename,
        });
        defer engine.allocator.free(texture_full_filename);

        const skybox_descriptor = try SkyBoxDescriptor.init(
            engine.gctx,
            engine.allocator,
            texture_full_filename,
        );
        errdefer skybox_descriptor.deinit(engine.gctx);

        const bind_group = engine.bind_group_layouts.regular_old.createBindGroup(
            engine.gctx,
            engine.texture_sampler,
            skybox_descriptor.color_texture,
        );
        errdefer bind_group.deinit(engine.gctx);

        const model = try engine.allocator.create(SkyBoxModel);
        errdefer engine.allocator.destroy(model);
        model.* = .{
            .model_descriptor = skybox_descriptor,
            .bind_group = bind_group,
        };

        try engine.special_models.append(engine.allocator, .{ .skybox = model });
        return model;
    }

    pub fn loadSkyBoxCubemapModel(engine: *Engine, texture_filenames: [6][]const u8) !*SkyBoxCubemapModel {
        var texture_full_filenames: [6][]const u8 = undefined;
        var filenames_loaded: usize = 0;
        defer for (texture_full_filenames[0..filenames_loaded]) |filename| engine.allocator.free(filename);
        for (0..6) |i| {
            texture_full_filenames[i] = try std.fs.path.join(engine.allocator, &.{
                engine.content_dir,
                texture_filenames[i],
            });
            filenames_loaded += 1;
        }

        const skybox_cubemap_descriptor = try SkyBoxCubemapDescriptor.init(
            engine.gctx,
            engine.allocator,
            texture_full_filenames,
        );
        errdefer skybox_cubemap_descriptor.deinit(engine.gctx);

        const bind_group = engine.bind_group_layouts.cubemap.createBindGroup(
            engine.gctx,
            engine.texture_sampler,
            skybox_cubemap_descriptor.color_texture,
        );
        errdefer bind_group.deinit(engine.gctx);

        const model = try engine.allocator.create(SkyBoxCubemapModel);
        errdefer engine.allocator.destroy(model);
        model.* = .{
            .model_descriptor = skybox_cubemap_descriptor,
            .bind_group = bind_group,
        };

        try engine.special_models.append(engine.allocator, .{ .cubemap = model });
        return model;
    }

    pub fn loadCubeWireframeModel(engine: *Engine) !*CubeWireframeModel {
        const cube_wireframe_descriptor = try CubeWireframeDescriptor.init(
            engine.gctx,
        );
        errdefer cube_wireframe_descriptor.deinit(engine.gctx);

        const model = try engine.allocator.create(CubeWireframeModel);
        errdefer engine.allocator.destroy(model);
        model.* = .{
            .model_descriptor = cube_wireframe_descriptor,
            .bind_group = engine.bind_group_lines,
        };

        try engine.special_models.append(engine.allocator, .{ .wireframe = model });
        return model;
    }

    pub fn loadWindowBoxModel(engine: *Engine, texture_filename: []const u8) !*WindowBoxModel {
        const texture_full_filename = try std.fs.path.join(engine.allocator, &.{
            engine.content_dir,
            texture_filename,
        });
        defer engine.allocator.free(texture_full_filename);

        const window_box_descriptor = try WindowBoxDescriptor.init(
            engine.gctx,
            engine.allocator,
            texture_full_filename,
        );
        errdefer window_box_descriptor.deinit(engine.gctx);

        const bind_group = engine.bind_group_layouts.regular.createBindGroup(
            engine.gctx,
            engine.texture_sampler,
            window_box_descriptor.color_texture,
        );
        errdefer bind_group.deinit(engine.gctx);

        const model = try engine.allocator.create(WindowBoxModel);
        errdefer engine.allocator.destroy(model);
        model.* = .{
            .model_descriptor = window_box_descriptor,
            .bind_group = bind_group,
        };

        try engine.special_models.append(engine.allocator, .{ .window_box = model });
        return model;
    }

    pub fn loadPrimitive(engine: *Engine, positions: GeometryData) !*PrimitiveModel {
        const primitive_descriptor = try PrimitiveDescriptor.init(engine.gctx, positions);
        errdefer primitive_descriptor.deinit(engine.gctx);

        const bind_group = engine.bind_group_layouts.primitive_colorized.createBindGroup(engine.gctx);
        errdefer bind_group.deinit(engine.gctx);

        const model = try engine.allocator.create(PrimitiveModel);
        errdefer engine.allocator.destroy(model);
        model.* = .{
            .model_descriptor = primitive_descriptor,
            .bind_group = bind_group,
        };

        try engine.special_models.append(engine.allocator, .{ .primitive = model });
        return model;
    }

    fn recreateScreenDependantTextures(engine: *Engine) void {
        const gctx = engine.gctx;

        engine.bind_group_ssao_pass.deinit(gctx);
        engine.bind_group_final_pass.deinit(gctx);

        // Cleanup old textures
        engine.depth_texture.deinit(gctx);
        engine.first_pass_color_output_texture.deinit(gctx);
        engine.first_pass_normal_output_texture.deinit(gctx);
        engine.ssao_output_texture.deinit(gctx);
        // Re-create textures
        const w = gctx.swapchain_descriptor.width;
        const h = gctx.swapchain_descriptor.height;

        engine.depth_texture = .init(gctx, w, h);
        engine.first_pass_color_output_texture = .init(gctx, w, h, COLOR_OUTPUT_FORMAT);
        engine.first_pass_normal_output_texture = .init(gctx, w, h, NORMAL_OUTPUT_FORMAT);
        engine.ssao_output_texture = .init(gctx, w, h, SSAO_OUTPUT_FORMAT);
        engine.bind_group_ssao_pass = engine.bind_group_layouts.ssao_pass.createBindGroup(
            gctx,
            engine.texture_sampler,
            engine.depth_texture.view_handle,
            engine.first_pass_normal_output_texture.view_handle,
        );
        engine.bind_group_final_pass = engine.bind_group_layouts.final_pass.createBindGroup(
            gctx,
            engine.texture_sampler,
            engine.first_pass_color_output_texture.view_handle,
            engine.first_pass_normal_output_texture.view_handle,
            engine.ssao_output_texture.view_handle,
        );
    }

    pub fn requestClose(engine: *Engine) bool {
        if (engine.callbacks.onCloseRequest) |callback| return callback(engine, engine.callbacks.argument);
        return true;
    }

    fn advanceGameplayClock(engine: *Engine, elapsed: f64) void {
        engine.frame_delta = if (engine.paused) 0 else elapsed;
        engine.time += engine.frame_delta;
    }

    /// Freeze gameplay time while rendering and asynchronous application work continue.
    pub fn setPaused(engine: *Engine, paused: bool) void {
        if (paused == engine.paused) return;
        engine.paused = paused;
        // Never apply the paused interval to the first resumed frame.
        engine.previous_update = null;
        engine.frame_delta = 0;
        if (engine.callbacks.onPauseChanged) |callback| callback(engine, engine.callbacks.argument);
    }

    /// Release the cursor and suppress gameplay controls without changing simulation time.
    pub fn setGameplayInputBlocked(engine: *Engine, blocked: bool) void {
        if (blocked == engine.gameplay_input_blocked) return;
        engine.gameplay_input_blocked = blocked;
        const input = engine.input_controller;
        if (blocked) engine.previous_cursor_capture = input.cursor_capture;
        input.cursor_capture = if (blocked) .never else engine.previous_cursor_capture;
        input.cursor_position_delta = .{ 0, 0 };
        if (engine.callbacks.onGameplayInputChanged) |callback| callback(engine, engine.callbacks.argument);
    }

    pub fn requestExit(engine: *Engine) void {
        if (engine.requestClose()) engine.window_context.window.setShouldClose(true);
    }

    pub fn runLoop(engine: *Engine) !void {
        if (engine.active_scene) |scene| {
            try scene.prepareForRendering();
        }

        const window = engine.window_context.window;

        while (true) {
            zglfw.pollEvents();

            if (window.shouldClose()) {
                if (engine.requestClose()) break;
                window.setShouldClose(false);
            }

            // slowOperation();

            try engine.update();
            const gctx_state = engine.draw();

            switch (gctx_state) {
                .normal_execution => {},
                .swap_chain_resized => {
                    engine.screen_size = .{
                        @as(f32, @floatFromInt(engine.gctx.swapchain_descriptor.width)),
                        @as(f32, @floatFromInt(engine.gctx.swapchain_descriptor.height)),
                    };
                    engine.aspect_ratio = engine.screen_size[0] / engine.screen_size[1];
                    engine.recreateScreenDependantTextures();
                },
            }

            engine.input_controller.flushQueue();
            // return;
        }
    }
};

test "input blocking releases the cursor, filters gameplay, and still delivers UI presses" {
    const Probe = struct {
        input_changes: usize = 0,
        presses: usize = 0,
        ui_presses: usize = 0,
        ui_button_presses: usize = 0,
        fn inputChanged(_: *Engine, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.input_changes += 1;
        }
        fn ui(_: *Engine, params: KeyParams, argument: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.ui_presses += 1;
            return params.key == .escape;
        }
        fn key(_: *Engine, _: KeyParams, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.presses += 1;
        }
        fn uiMouse(_: *Engine, params: MouseButtonParams, argument: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.ui_button_presses += 1;
            return params.button == .right;
        }
        fn mouse(_: *Engine, _: MouseButtonParams, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.presses += 1;
        }
    };
    var probe: Probe = .{};
    var input: @import("input_controller.zig").InputController(Engine) = undefined;
    input.cursor_capture = .while_left_button;
    input.cursor_position_delta = .{ 10, 20 };
    var engine: Engine = undefined;
    engine.paused = false;
    engine.gameplay_input_blocked = false;
    engine.state = .{};
    engine.input_controller = &input;
    engine.callbacks = .{
        .argument = &probe,
        .onUpdate = null,
        .onRender = null,
        .onGameplayInputChanged = Probe.inputChanged,
        .onUIKeyPress = Probe.ui,
        .onUIMouseButtonPress = Probe.uiMouse,
        .onKeyPress = Probe.key,
        .onMouseButtonPress = Probe.mouse,
    };
    engine.previous_update = std.Io.Timestamp.zero;
    engine.frame_delta = 0.25;
    engine.setGameplayInputBlocked(true);
    try std.testing.expect(!engine.paused);
    try std.testing.expectEqual(.never, input.cursor_capture);
    try std.testing.expectEqualDeep([2]f32{ 0, 0 }, input.cursor_position_delta);
    // Opening and closing UI must not discard multiplayer simulation time.
    try std.testing.expectEqual(std.Io.Timestamp.zero, engine.previous_update.?);
    try std.testing.expectEqual(0.25, engine.frame_delta);
    Engine.onKeyPress(&engine, .{ .key = .escape, .mods = .{} });
    Engine.onKeyPress(&engine, .{ .key = .e, .mods = .{ .control = true } });
    Engine.onMouseButtonPress(&engine, .{ .button = .left, .mods = .{} });
    try std.testing.expectEqual(2, probe.ui_presses);
    try std.testing.expectEqual(1, probe.ui_button_presses);
    try std.testing.expectEqual(0, probe.presses);
    try std.testing.expectEqualDeep(EngineState{}, engine.state);
    engine.setGameplayInputBlocked(false);
    try std.testing.expectEqual(.while_left_button, input.cursor_capture);
    try std.testing.expectEqual(0.25, engine.frame_delta);
    try std.testing.expectEqual(2, probe.input_changes);
    // Consumed UI keys never leak to gameplay, including when input is enabled.
    Engine.onKeyPress(&engine, .{ .key = .escape, .mods = .{} });
    Engine.onMouseButtonPress(&engine, .{ .button = .right, .mods = .{} });
    try std.testing.expectEqual(0, probe.presses);
    Engine.onKeyPress(&engine, .{ .key = .e, .mods = .{} });
    Engine.onMouseButtonPress(&engine, .{ .button = .left, .mods = .{} });
    try std.testing.expectEqual(2, probe.presses);
    try std.testing.expectEqual(3, probe.ui_button_presses);
    engine.setGameplayInputBlocked(false);
    try std.testing.expectEqual(2, probe.input_changes);
    const blur_enabled = engine.state.ssao_blur_enabled;
    Engine.onKeyPress(&engine, .{ .key = .b, .mods = .{} });
    try std.testing.expectEqual(blur_enabled, engine.state.ssao_blur_enabled);
    Engine.onKeyPress(&engine, .{ .key = .b, .mods = .{ .control = true } });
    try std.testing.expectEqual(!blur_enabled, engine.state.ssao_blur_enabled);
    engine.setGameplayInputBlocked(true);
    Engine.onKeyPress(&engine, .{ .key = .b, .mods = .{ .control = true } });
    try std.testing.expectEqual(!blur_enabled, engine.state.ssao_blur_enabled);
}

test "pausing freezes gameplay time independently of input and drops the resumed interval" {
    const Probe = struct {
        changes: usize = 0,
        fn changed(_: *Engine, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.changes += 1;
        }
    };
    var probe: Probe = .{};
    var engine: Engine = undefined;
    engine.paused = false;
    engine.gameplay_input_blocked = false;
    engine.time = 3;
    engine.callbacks = .{ .argument = &probe, .onUpdate = null, .onRender = null, .onPauseChanged = Probe.changed };
    engine.setPaused(true);
    try std.testing.expect(!engine.gameplay_input_blocked);
    engine.advanceGameplayClock(120);
    try std.testing.expectEqual(3, engine.time);
    try std.testing.expectEqual(0, engine.frame_delta);
    engine.setPaused(true);
    try std.testing.expectEqual(1, probe.changes);
    engine.previous_update = std.Io.Timestamp.zero;
    engine.setPaused(false);
    try std.testing.expectEqual(null, engine.previous_update);
    try std.testing.expectEqual(0, engine.frame_delta);
    try std.testing.expectEqual(2, probe.changes);
    engine.advanceGameplayClock(0.25);
    try std.testing.expectEqual(3.25, engine.time);
    try std.testing.expectEqual(0.25, engine.frame_delta);
    engine.gameplay_input_blocked = true;
    engine.advanceGameplayClock(0.25);
    try std.testing.expectEqual(3.5, engine.time);
}

test "engine forwards mouse presses and input releases to the application" {
    const Probe = struct {
        received: ?MouseButtonParams = null,
        released: ?MouseButtonParams = null,
        key_released: ?KeyParams = null,
        fn press(_: *Engine, params: MouseButtonParams, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.received = params;
        }
        fn mouseRelease(_: *Engine, params: MouseButtonParams, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.released = params;
        }
        fn keyRelease(_: *Engine, params: KeyParams, argument: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(argument));
            self.key_released = params;
        }
    };
    var probe: Probe = .{};
    var engine: Engine = undefined;
    engine.paused = false;
    engine.gameplay_input_blocked = false;
    engine.callbacks = .{ .argument = &probe, .onUpdate = null, .onRender = null, .onMouseButtonPress = Probe.press, .onMouseButtonRelease = Probe.mouseRelease, .onKeyRelease = Probe.keyRelease };
    const params: MouseButtonParams = .{ .button = .left, .mods = .{ .control = true } };
    Engine.onMouseButtonPress(&engine, params);
    try std.testing.expectEqualDeep(params, probe.received.?);
    // Releases still clear application-owned state while gameplay input is blocked.
    engine.gameplay_input_blocked = true;
    Engine.onMouseButtonRelease(&engine, params);
    try std.testing.expectEqualDeep(params, probe.released.?);
    const key: KeyParams = .{ .key = .e, .mods = .{} };
    Engine.onKeyRelease(&engine, key);
    try std.testing.expectEqualDeep(key, probe.key_released.?);
}

test "SSAO debug shortcuts require Ctrl and Ctrl E exits the debug view" {
    var context: u8 = 0;
    var engine: Engine = undefined;
    engine.state = .{};
    engine.paused = false;
    engine.gameplay_input_blocked = false;
    engine.callbacks = .{ .argument = &context, .onUpdate = null, .onRender = null };
    Engine.onKeyPress(&engine, .{ .key = .e, .mods = .{} });
    Engine.onKeyPress(&engine, .{ .key = .r, .mods = .{} });
    try std.testing.expectEqualDeep(EngineState{}, engine.state);
    Engine.onKeyPress(&engine, .{ .key = .e, .mods = .{ .control = true } });
    try std.testing.expect(!engine.state.ssao_enabled);
    Engine.onKeyPress(&engine, .{ .key = .r, .mods = .{ .control = true } });
    try std.testing.expect(engine.state.ssao_enabled and engine.state.lighting_view == .ambient_occlusion);
    Engine.onKeyPress(&engine, .{ .key = .e, .mods = .{ .control = true } });
    try std.testing.expect(engine.state.ssao_enabled and engine.state.lighting_view == .final);
}

fn slowOperation() void {
    const end = std.time.milliTimestamp() + 500;
    while (std.time.milliTimestamp() < end) {
        // noop
    }
}

test "visibility scratch storage grows beyond u16 object counts across all four passes" {
    const allocator = std.testing.allocator;
    var engine: Engine = undefined;
    engine.allocator = allocator;
    engine.temp_buffers = @TypeOf(engine.temp_buffers).init(allocator);
    defer engine.temp_buffers.deinit(allocator);
    const count = 65537;
    try engine.reserveObjectDrawCapacity(count);
    engine.temp_buffers.resetVisibleObjectsLists();
    const objects = try allocator.alloc(*GameObject, count);
    defer allocator.free(objects);
    var object: GameObject = undefined;
    @memset(objects, &object);
    for (0..4) |_| engine.temp_buffers.writeVisibleObjectsList(objects);
    for (0..4) |_| {
        const queried = engine.temp_buffers.getNextVisibleObjectsChunk();
        try std.testing.expectEqual(@as(usize, count), queried.len);
        try std.testing.expectEqual(&object, queried[count - 1]);
    }
}

fn getRenderTransform(game_object: *const GameObject, camera: *const @import("camera.zig").Camera) GPU_ChunkTransform {
    return game_object.getRenderTransform(camera);
}

fn getLightClipMatrixArray(
    layout: *const WorldLayout,
    gctx: *zgpu.GraphicsContext,
    light: *const DirectionalLight,
    transform: GPU_ChunkTransform,
) struct { slice: []zmath.Mat, offset: u32 } {
    const uniform = gctx.uniformsAllocate(zmath.Mat, 3);

    for (&light.cascades, 0..) |*cascade, i| {
        const light_clip_from_object = utils.matMul(
            cascade.receiverClipFromChunk(),
            transform.relativeTo(layout, cascade.chunk),
        );
        uniform.slice[i] = light_clip_from_object;
    }

    // Have to recreated the struct even though uniform and resulting struct
    // have the same underlaying types.
    // Zig can't understand that they are the same and will complain about it.
    return .{ .slice = uniform.slice, .offset = uniform.offset };
}

fn getGlobalLightClipMatrixArray(
    gctx: *zgpu.GraphicsContext,
    light: *const DirectionalLight,
) struct { slice: []zmath.Mat, offset: u32 } {
    const uniform = gctx.uniformsAllocate(zmath.Mat, 3);

    for (&light.cascades, 0..) |*cascade, i| {
        uniform.slice[i] = cascade.receiverClipFromChunk();
    }

    // Have to recreated the struct even though uniform and resulting struct
    // have the same underlaying types.
    // Zig can't understand that they are the same and will complain about it.
    return .{ .slice = uniform.slice, .offset = uniform.offset };
}

fn getTerrainHeightMapElementsCountForSide(side: u32) u32 {
    return (side * 2 + 4) * side;
}

test "application may defer close for async saving and later permit it" {
    const Probe = struct {
        ready: bool = false,
        calls: usize = 0,
        fn close(_: *Engine, context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return self.ready;
        }
    };
    var probe: Probe = .{};
    var engine: Engine = undefined;
    engine.paused = false;
    engine.gameplay_input_blocked = false;
    engine.callbacks = .{ .argument = &probe, .onUpdate = null, .onRender = null, .onCloseRequest = Probe.close };
    try std.testing.expect(!engine.requestClose());
    probe.ready = true;
    try std.testing.expect(engine.requestClose());
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    engine.callbacks.onCloseRequest = null;
    try std.testing.expect(engine.requestClose());
}
