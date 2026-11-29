#include <metal_stdlib>
using namespace metal;

// 566-A §24 — **the linear black offset, moved to the front of the source chain.**
//
// 071 put `light.blackOffset` inside S1 as an additive trim before the exposure gain. That was right
// for S1's own arithmetic, but by 566-A the denoiser (S1.5) and 修复 (S1.9-heal) both run *before*
// S1 on the decoded buffer — and the decoded buffer is where CIRAWFilter hands out RGB that can be
// negative in every channel while still carrying information (measured on L1030946: 17.2 % of the
// pixels have one negative channel, 13.7 % all three, min luma −0.0060). The denoiser was clamping
// that band to zero, so a fifth of the frame never reached the histogram.
//
// So the offset is now its own pointwise pass on the **decoded source**, before S1.5 and before S0:
//
//     v += blackOffset        (each of R, G, B; alpha untouched)
//
// Order is unchanged in the only sense the document means: the add still happens **before** S1's
// exposure gain, so `(v + c)·gain` is the arithmetic — a −0.01 trim at +1.6 EV is still −0.03. What
// moved is *which buffer* holds the sum: the lifted values now reach the denoiser, S0 and 修复 too,
// and S1 reads them instead of adding them (`s1_scene_linear.metal` has no `kTrim` any more).
//
// Dispatch rules, all of them structural rather than a branch:
//   · `blackOffset == 0` — the graph does not encode this pass at all: no texture, no key token, no
//     extra command. Every pre-566 document is byte-for-byte what it was.
//   · the pass runs at **source size**, before S0, so no window/canvas crop exists yet and the
//     window-vs-whole invariance S1.5 established is not disturbed.
//
// The alpha check is exact write-through, not an epsilon: alpha 0 means "there is no photograph at
// this pixel", the same rule S0's background and S1's matte guard hold. It is unreachable on the
// decoder's own buffer today, but a lifted 0 must never become grey if it ever is.
kernel void s1_4_black_offset(texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              constant float &offset [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float4 c = src.read(gid);
    if (c.a == 0.0) {
        dst.write(c, gid);
        return;
    }
    dst.write(float4(c.rgb + float3(offset), c.a), gid);
}
