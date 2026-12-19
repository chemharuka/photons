#include <metal_stdlib>
#include "primaries.metal"
using namespace metal;

// FilmLab's grid has a logarithmic input axis in scene-linear sRGB, but its
// *entries* are sRGB display codes. Interpolate before undoing the transfer.
static inline float3 film_linear(float3 v) {
    return select(pow((v + 0.055) / 1.055, float3(2.4)), v / 12.92, v <= 0.04045);
}

static inline float3 film_encode(float3 v) {
    return select(1.055 * pow(max(v, 0.0), float3(1.0 / 2.4)) - 0.055, 12.92 * v, v <= 0.0031308);
}

static inline float3 film_read(texture3d<float, access::read> grid, float3 rgb) {
    float3 pos = log(1.0 + clamp(rgb.bgr, 0.0, 8.0) / 0.003) * (96.0 / log(1.0 + 8.0 / 0.003));
    uint3 i = min(uint3(pos), uint3(95));
    float3 w = saturate(pos - float3(i));
    const uint3 x(1,0,0), y(0,1,0), z(0,0,1);
    float3 lo = mix(mix(grid.read(i).rgb, grid.read(i+x).rgb, w.x),
                    mix(grid.read(i+y).rgb, grid.read(i+x+y).rgb, w.x), w.y);
    float3 hi = mix(mix(grid.read(i+z).rgb, grid.read(i+x+z).rgb, w.x),
                    mix(grid.read(i+y+z).rgb, grid.read(i+x+y+z).rgb, w.x), w.y);
    return film_linear(mix(lo, hi, w.z));
}

// Three centred random channels from a fixed lattice. Its coordinates are
// in the photograph, so a pan, a new frame and a same-size export agree.
static inline float3 film_lattice(int2 i) {
    uint h = (uint(i.x) * 0x9e3779b1u) ^ (uint(i.y) * 0x85ebca77u) ^ 0x7123765du;
    h ^= h >> 16;
    h *= 0x7feb352du;
    h ^= h >> 15;
    h *= 0x846ca68bu;
    h ^= h >> 16;
    return float3(uint3(h, h >> 10, h >> 20) & 1023u) * (2.0 / 1023.0) - 1.0;
}

static inline float3 film_noise(float2 p) {
    int2 i = int2(floor(p));
    float2 t = smoothstep(0.0, 1.0, fract(p));
    return mix(mix(film_lattice(i), film_lattice(i + int2(1,0)), t.x),
               mix(film_lattice(i + int2(0,1)), film_lattice(i + 1), t.x), t.y);
}

static inline float3 film_grain(float3 code, uint2 gid, float4 g) {
    if (g.w <= 0.0) return code;
    float2 p = (float2(gid) + 0.5 + g.xy) / g.z;
    // Two octaves with different orientations break up regular grid patterns.
    float3 n = 0.78 * film_noise(float2(0.8*p.x - 0.6*p.y, 0.6*p.x + 0.8*p.y))
             + 0.52 * film_noise(float2(p.x + 1.6*p.y, p.y - 1.6*p.x) + 19.0);
    float Y = saturate(dot(code, kDisplayRec709LumaWeights));
    float envelope = sqrt(4.0 * Y * (1.0 - Y));
    // Mostly shared grain, with a smaller independent colour component.
    return saturate(code + mix(float3(n.y), n, 0.18) * (g.w * envelope));
}

kernel void film_color(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       texture3d<float, access::read> grid [[texture(2)]],
                       constant float4x4 &toRGB [[buffer(0)]],
                       constant float4x4 &fromRGB [[buffer(1)]],
                       constant float2 &controls [[buffer(2)]],
                       constant float4 &grain [[buffer(3)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 px = src.read(gid);
    if (px.a == 0.0) { dst.write(px, gid); return; }
    float3 scene = max((toRGB * float4(px.rgb, 0)).rgb, 0.0);
    float3 result = film_read(grid, scene);
    float shift = controls.x;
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
    // MTF is measured on the rendered image. Keep display codes for the
    // spatial pass and postpone the return to working primaries until then.
    if (controls.y < 0.5 && grain.w > 0.0) {
        result = film_linear(film_grain(film_encode(result), gid, grain));
    }
    float3 output = controls.y > 0.5 ? film_encode(result) : (fromRGB * float4(result, 0)).rgb;
    dst.write(float4(output, px.a), gid);
}

// Reflect without repeating an end pixel (OpenCV BORDER_REFLECT_101).
static inline int film_reflect(int x, int n) {
    int last = max(n - 1, 0);
    int q = abs(x) % max(1, 2 * last);
    return min(q, 2 * last - q);
}

kernel void film_downsample(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant int4 &rect [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 sum = 0;
    for (int y = 0; y < 4; ++y) {
        for (int x = 0; x < 4; ++x) {
            int2 q = min(int2(gid) * 4 + int2(x,y), rect.zw - 1);
            float4 v = src.read(uint2(q + rect.xy));
            if (v.a > 0) sum += float4(v.rgb, 1.0);
        }
    }
    dst.write(sum / 16.0, gid);
}

kernel void film_blur(texture2d<float, access::read> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      constant int2 &axis [[buffer(0)]],
                      constant float *weight [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int x = int(gid.x), y = int(gid.y);
    float4 sum = 0;
    for (int t = -axis.y; t <= axis.y; ++t) {
        int2 q = axis.x ? int2(film_reflect(x+t, int(src.get_width())), y)
                        : int2(x, film_reflect(y+t, int(src.get_height())));
        sum += src.read(uint2(q)) * weight[abs(t)];
    }
    dst.write(sum, gid);
}

kernel void film_mtf(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     texture2d<float, access::sample> low [[texture(2)]],
                     constant float4 *taps [[buffer(0)]],
                     constant int4 &rect [[buffer(1)]],
                     constant float4 &wide [[buffer(2)]],
                     constant float4x4 &fromRGB [[buffer(3)]],
                     constant float4 &grain [[buffer(4)]],
                     uint2 gid [[thread_position_in_grid]],
                     uint2 group [[threadgroup_position_in_grid]],
                     uint2 local [[thread_position_in_threadgroup]],
                     uint tid [[thread_index_in_threadgroup]]) {
    threadgroup half4 tile[34*34];
    int r = int(wide.w);
    int pitch = 16 + 2*r;
    int2 start = int2(group) * 16 - r - rect.xy;
    for (int i = int(tid); i < pitch*pitch; i += 256) {
        int2 p = start + int2(i%pitch, i/pitch);
        int2 q = int2(film_reflect(p.x, rect.z), film_reflect(p.y, rect.w)) + rect.xy;
        tile[i] = half4(src.read(uint2(q)));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 px = src.read(gid);
    if (px.a == 0.0) { dst.write(px, gid); return; }

    float3 hi = 0;
    int k = 0;
    for (int y = 0; y <= 2*r; ++y) {
        int row = (int(local.y)+y)*pitch + int(local.x);
        for (int x = 0; x <= 2*r; ++x) {
            half4 v = tile[row+x];
            hi += taps[k++].rgb * (v.a > 0 ? float3(v.rgb) : px.rgb);
        }
    }
    // Divide out matte coverage to avoid a dark halo along rotated frame edges.
    constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
    float4 blurred = low.sample(linear, (float2(gid) - float2(rect.xy) + 0.5) / 4.0);
    float3 lo = blurred.a > 1e-5 ? blurred.rgb / blurred.a : px.rgb;
    float3 result = film_linear(film_grain(saturate(hi + wide.rgb * lo), gid, grain));
    dst.write(float4((fromRGB * float4(result, 0)).rgb, px.a), gid);
}
