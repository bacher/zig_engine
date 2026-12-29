const zgpu = @import("zgpu");
const zmath = @import("zmath");

const BindGroup = @import("../bind_group.zig").BindGroup;
const GPU_ColorGrading = @import("../color_grading.zig").GPU_ColorGrading;
const GPU_PostEffectShaderRuntimeSettings = @import("./_types.zig").GPU_PostEffectShaderRuntimeSettings;
const light = @import("../light.zig");
const utils = @import("../utils.zig");

const GPU_DirectionalDiffuse = extern struct {
    model: light.DiffuseModel = .lambert,
    strength: f32 = 0,
    wrap: f32 = 0,
    bands: light.ToonBands = .two,
    lower_threshold: f32 = 0,
    upper_threshold: f32 = 0,
    softness: f32 = 0,

    fn init(input: light.DirectionalDiffuse) GPU_DirectionalDiffuse {
        const settings = input.clamped();
        return .{
            .model = settings.model,
            .strength = settings.strength,
            .wrap = settings.wrap,
            .bands = settings.bands,
            .lower_threshold = settings.lower_threshold,
            .upper_threshold = settings.upper_threshold,
            .softness = settings.transitionHalfWidth(),
        };
    }
};

pub const GPU_FinalPassUniform = extern struct {
    to_sun: [3]f32 align(16) = .{ 0, 0, 1 },
    sun_intensity: f32 = 0,
    world_up: [3]f32 align(16) = .{ 0, 0, 1 },
    exposure_ev: f32 = 0,
    sun_color: [3]f32 align(16) = @splat(0),
    settings: GPU_PostEffectShaderRuntimeSettings = .{},
    ambient_sky: [3]f32 align(16) = @splat(0),
    ssao_strength: f32 = 1,
    ambient_ground: [3]f32 align(16) = @splat(0),
    _ground_pad: f32 = 0,
    diffuse: GPU_DirectionalDiffuse align(16) = .{},
    _diffuse_pad: u32 = 0,
    grading: GPU_ColorGrading = .{},

    pub fn setLighting(
        self: *GPU_FinalPassUniform,
        view_from_world: zmath.Mat,
        sun: light.DirectionalLightParams,
        ambient: light.AmbientLight,
    ) void {
        // The cascade direction points along the incident light. Diffuse
        // lighting needs the direction from the surface toward the sun.
        const to_sun = utils.matApply(view_from_world, .{ -sun.direction[0], -sun.direction[1], -sun.direction[2], 0 });
        const up = utils.matApply(view_from_world, .{ 0, 0, 1, 0 });
        const direction = zmath.normalize3(to_sun);
        self.to_sun = .{ direction[0], direction[1], direction[2] };
        self.world_up = .{ up[0], up[1], up[2] };
        self.sun_color = sun.color[0..3].*;
        self.sun_intensity = sun.intensity;
        self.diffuse = .init(sun.diffuse);
        for (&self.ambient_sky, ambient.sky) |*result, color| result.* = color * ambient.sky_intensity;
        for (&self.ambient_ground, ambient.ground) |*result, color| result.* = color * ambient.ground_intensity;
    }
};

comptime {
    if (@sizeOf(GPU_FinalPassUniform) != 176 or @alignOf(GPU_FinalPassUniform) != 16)
        @compileError("Final pass uniform does not match its WGSL layout");
    if (@offsetOf(GPU_FinalPassUniform, "ssao_strength") != 60)
        @compileError("SSAO strength does not match its WGSL offset");
    if (@offsetOf(GPU_FinalPassUniform, "diffuse") != 80 or @sizeOf(GPU_DirectionalDiffuse) != 28)
        @compileError("Directional diffuse parameters do not match their WGSL layout");
    if (@offsetOf(GPU_FinalPassUniform, "grading") != 112)
        @compileError("Color grading parameters do not match their WGSL offset");
}

pub const FinalPassBindGroupLayout = struct {
    bind_group_layout_handle: zgpu.BindGroupLayoutHandle,

    pub fn init(gctx: *zgpu.GraphicsContext) FinalPassBindGroupLayout {
        return .{
            .bind_group_layout_handle = gctx.createBindGroupLayout(&.{
                zgpu.textureEntry(0, .{ .fragment = true }, .float, .tvdim_2d, false), // Albedo/visibility
                zgpu.textureEntry(1, .{ .fragment = true }, .float, .tvdim_2d, false), // Normal/lit flag
                zgpu.textureEntry(2, .{ .fragment = true }, .float, .tvdim_2d, false), // SSAO
                zgpu.samplerEntry(3, .{ .fragment = true }, .filtering),
                zgpu.bufferEntry(4, .{ .fragment = true }, .uniform, true, @sizeOf(GPU_FinalPassUniform)),
            }),
        };
    }

    pub fn deinit(bind_group_layout: FinalPassBindGroupLayout, gctx: *zgpu.GraphicsContext) void {
        gctx.releaseResource(bind_group_layout.bind_group_layout_handle);
    }

    pub fn createBindGroup(
        bind_group_layout: FinalPassBindGroupLayout,
        gctx: *zgpu.GraphicsContext,
        sampler: zgpu.SamplerHandle,
        color_texture_view_handle: zgpu.TextureViewHandle,
        normal_texture_view_handle: zgpu.TextureViewHandle,
        ssao_texture_view_handle: zgpu.TextureViewHandle,
    ) BindGroup {
        const bind_group_handle = gctx.createBindGroup(bind_group_layout.bind_group_layout_handle, &.{
            .{ .binding = 0, .texture_view_handle = color_texture_view_handle },
            .{ .binding = 1, .texture_view_handle = normal_texture_view_handle },
            .{ .binding = 2, .texture_view_handle = ssao_texture_view_handle },
            .{ .binding = 3, .sampler_handle = sampler },
            .{ .binding = 4, .buffer_handle = gctx.uniforms.buffer, .offset = 0, .size = @sizeOf(GPU_FinalPassUniform) },
        });
        return .{
            .wgpu_bind_group = gctx.lookupResource(bind_group_handle).?,
            .bind_group_handle = bind_group_handle,
        };
    }
};
