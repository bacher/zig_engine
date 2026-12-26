const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const shadow_debug = @import("shadow_debug.zig");
const Scene = @import("scene.zig").Scene;
const Pipeline = @import("pipeline.zig").Pipeline;
const packed_renderer = @import("packed_renderer.zig");
const mesh = @import("pipelines/shadow_map_pipeline.zig");
const skin = @import("pipelines/shadow_map_skinned_pipeline.zig");
const voxel = @import("pipelines/shadow_map_voxel_pipeline.zig");
const terrain = @import("pipelines/shadow_map_terrain_pipeline.zig");

pub fn cullOverride(culling: shadow_debug.Culling) ?wgpu.CullMode {
    return switch (culling) {
        .default => null,
        .back => .back,
        .front => .front,
        .none => .none,
    };
}

pub const Pipelines = struct {
    shadow_map: Pipeline,
    shadow_map_skinned: Pipeline,
    shadow_map_voxel: Pipeline,
    shadow_map_custom_blocks: Pipeline,
    shadow_map_terrain: Pipeline,
    cargo: [packed_renderer.category_count]zgpu.RenderPipelineHandle,

    pub fn init(scene: *Scene, settings: shadow_debug.Settings) !Pipelines {
        const gctx = scene.engine.gctx;
        const layouts = &scene.engine.bind_group_layouts;
        var depth = @import("textures/shadow_map_texture.zig").ShadowMapTexture.depth_stencil;
        depth.depth_bias_slope_scale = settings.hardwareSlope();
        const cull_mode = cullOverride(settings.culling);
        const world_shaders = .{
            .{ "shadow_map", mesh, mesh.shader_body },
            .{ "shadow_map_skinned", skin, skin.shader_body },
            .{ "shadow_map_voxel", voxel, voxel.shader_body },
            .{ "shadow_map_custom_blocks", voxel, @import("pipelines.zig").custom_shadow_shader },
        };
        var sources: [world_shaders.len][:0]u8 = undefined;
        var source_count: usize = 0;
        defer for (sources[0..source_count]) |source| scene.allocator.free(source);
        inline for (world_shaders, &sources) |spec, *source| {
            source.* = try scene.layout.shaderSource(scene.allocator, spec[2]);
            source_count += 1;
        }
        // Allocate the packed shader source before replacing any live handle.
        var result: Pipelines = undefined;
        result.cargo = try scene.packed_renderer.createDebugShadowPipelines(gctx, layouts, scene.layout, &depth, cull_mode);
        inline for (world_shaders, sources) |spec, source| {
            @field(result, spec[0]) = spec[1].createWithRasterState(gctx, layouts, source, &depth, cull_mode);
        }
        result.shadow_map_terrain = terrain.createWithRasterState(gctx, layouts, &depth, cull_mode);
        return result;
    }

    pub fn deinit(self: Pipelines, gctx: *zgpu.GraphicsContext) void {
        self.shadow_map.deinit(gctx);
        self.shadow_map_skinned.deinit(gctx);
        self.shadow_map_voxel.deinit(gctx);
        self.shadow_map_custom_blocks.deinit(gctx);
        self.shadow_map_terrain.deinit(gctx);
        for (self.cargo) |pipeline| gctx.releaseResource(pipeline);
    }
};
