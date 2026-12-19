#include <metal_stdlib>
#include "primaries.metal"
using namespace metal;

// FilmLab's grid has a logarithmic input axis in scene-linear sRGB, but its
// *entries* are sRGB display codes. Interpolate before undoing the transfer.
static inline float3 film_read(texture3d<float, access::read> grid, float3 rgb) {
    float3 pos = log(1.0 + clamp(rgb.bgr, 0.0, 8.0) / 0.003) * (96.0 / log(1.0 + 8.0 / 0.003));
    uint3 i = min(uint3(pos), uint3(95));
    float3 w = saturate(pos - float3(i));
    const uint3 x(1,0,0), y(0,1,0), z(0,0,1);
    float3 lo = mix(mix(grid.read(i).rgb, grid.read(i+x).rgb, w.x),
                    mix(grid.read(i+y).rgb, grid.read(i+x+y).rgb, w.x), w.y);
    float3 hi = mix(mix(grid.read(i+z).rgb, grid.read(i+x+z).rgb, w.x),
                    mix(grid.read(i+y+z).rgb, grid.read(i+x+y+z).rgb, w.x), w.y);
    float3 v = mix(lo, hi, w.z);
    return select(pow((v + 0.055) / 1.055, float3(2.4)), v / 12.92, v <= 0.04045);
}

kernel void film_color(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       texture3d<float, access::read> grid [[texture(2)]],
                       constant float4x4 &toRGB [[buffer(0)]],
                       constant float4x4 &fromRGB [[buffer(1)]],
                       constant float &shift [[buffer(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 px = src.read(gid);
    if (px.a == 0.0) { dst.write(px, gid); return; }
    float3 scene = max((toRGB * float4(px.rgb, 0)).rgb, 0.0);
    float3 result = film_read(grid, scene);
    if (shift != 1.0) {
        // Sample another density range. Keep this stock's zero-shift luminance
        // at each pixel, including any exposure adjustment made by Light.
        float Y = dot(result, kDisplayRec709LumaWeights);
        float3 shifted = film_read(grid, scene * shift);
        float Y2 = dot(shifted, kDisplayRec709LumaWeights);
        if (Y2 > 1e-7) {
            float3 chroma = shifted * (Y / Y2) - Y;
            float peak = max(chroma.r, max(chroma.g, chroma.b));
            result = Y + chroma * saturate((1.0 - Y) / max(peak, 1e-7));
        }
    }
    dst.write(float4((fromRGB * float4(result, 0)).rgb, px.a), gid);
}
