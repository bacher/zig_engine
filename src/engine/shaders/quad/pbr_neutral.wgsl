// Khronos PBR Neutral Tone Mapper, using the Khronos reference formula.
// https://github.com/KhronosGroup/ToneMapping/blob/main/PBR_Neutral/pbrNeutral.glsl
// Input and output use linear Rec.709 primaries. Output is in [0, 1].
fn pbrNeutral(color: vec3f) -> vec3f {
    const start_compression = 0.8 - 0.04;
    const desaturation = 0.15;
    let minimum = min(color.r, min(color.g, color.b));
    let offset = select(0.04, minimum - 6.25 * minimum * minimum, minimum < 0.08);
    let shifted = color - offset;
    let peak = max(shifted.r, max(shifted.g, shifted.b));
    if peak < start_compression {
        return shifted;
    }

    const range = 1.0 - start_compression;
    let new_peak = 1.0 - range * range / (peak + range - start_compression);
    let compressed = shifted * (new_peak / peak);
    let desaturate = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0);
    return mix(compressed, vec3f(new_peak), desaturate);
}
