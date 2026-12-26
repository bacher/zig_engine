pub const LightingView = enum(u3) {
    final = 0,
    albedo = 1,
    normal = 2,
    shadow_visibility = 3,
    ambient_occlusion = 4,
    direct = 5,
    ambient = 6,
};

pub const ToneMapper = enum(u2) {
    pbr_neutral = 0,
    agx = 1,
    aces = 2,
};

pub const GPU_PostEffectShaderRuntimeSettings = packed struct(u32) {
    ssao_enabled: bool = true,
    ssao_blur_enabled: bool = true,
    lighting_view: LightingView = .final,
    tone_mapper: ToneMapper = .pbr_neutral,

    _padding: u25 = 0,
};
