#include <metal_stdlib>
using namespace metal;

// 566-A §24/§26 — **the source pass: decode → working primaries → black offset.**
//
// 075 used to put the decoded-primaries → working-primaries matrix at S0's *exit*. S0 samples the
// source (crop/rotate/flip/CA), so the matrix ran after a resample. §26 moves it to the decoded
// buffer itself, in the order the user named: 「解码 → Rec2020 → 黑电平」. The matrix is now one
// pointwise 3×3 on the source texels, and the black offset is the same pass's additive tail.
//
// Why: the working space is Rec.2020, and both the denoiser (S1.5) and 修复 (S1.9-heal) run on the
// decoded buffer before S0. Their chroma planes (`K = R − G`, `M = B − G`) only have one physical
// meaning in the working primaries. Running the matrix at S0's exit left those two stages doing
// arithmetic in linear sRGB and then mixing the channels again downstream.
//
// Order inside the pass is the user's order, not an accident:
//
//     rgb' = M_sRGB→Rec2020 · rgb
//     rgb'' = rgb' + blackOffset          (each of R, G, B; alpha untouched)
//
// The matrix is white-point preserving (row sums 1), so a neutral (v, v, v) stays neutral; the add
// is a scalar in the working space, which is why 071's −0.01 contribution keeps its meaning under
// the exposure gain that S1 applies later.
//
// Dispatch rules:
//   · The pass **always runs** on a non-decode render now: the matrix is not optional. At
//     `blackOffset == 0` only the additive tail is skipped, not the pass.
//   · 「显示原图」 (`decodeOnly`) still shows the decoder's own buffer plus the primaries matrix;
//     it does **not** apply the document's black offset (that view is the decode, not a development).
//   · It runs at **source size**, before S1.5 and before S0, so no window/canvas crop exists yet and
//     the window-vs-whole invariance S1.5 established is not disturbed.
//
// The alpha check is exact write-through, not an epsilon: alpha 0 means "there is no photograph at
// this pixel", the same rule S0's background and S1's matte guard hold. A converted 0 must never
// become grey if it ever is.
kernel void s1_4_black_offset(texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              constant float &offset [[buffer(0)]],
                              constant float4x4 &primaries [[buffer(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float4 c = src.read(gid);
    if (c.a == 0.0) {
        dst.write(c, gid);
        return;
    }
    // Column-major, as Metal and `simd_float4x4` both are; `RenderGraph` feeds it from
    // `ColorPrimaries.conversion(from: .decoded, to: .working)`, transposed once at the call site.
    //
    // 566-A §28 — a neutral source is written through unchanged. The matrix's rows sum to 1, so
    // `M · (v, v, v) = (v, v, v)` is an identity *in exact arithmetic*; evaluated as three rounded
    // products, one row can land a float32 ULP below `v`, and a half-float texture write rounds
    // toward zero — one ULP becomes a whole code on one channel, and S3.6's chroma gate then reads
    // a hue on a grey. Folding the row residual (see `ColorPrimaries.conversion`) removes the
    // systematic part but not that per-term rounding. Writing the neutral case straight through is
    // the exact form of "white maps to white": it touches no non-neutral pixel and no colour math.
    float3 rgb = c.rgb;
    float3 working = (rgb.x == rgb.y && rgb.y == rgb.z)
        ? rgb
        : (primaries * float4(rgb, 0.0)).xyz;
    dst.write(float4(working + float3(offset), c.a), gid);
}
