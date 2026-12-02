#include <metal_stdlib>
#include "primaries.metal"
#include "tone_shape.metal"
using namespace metal;

// S1.6 — local adjustments, between S1 (scene linear) and S2 (tone map).
//
// Why here (§3.1): local exposure and white balance are *scene-linear* gains. Applied after S2 they
// would multiply data the tone curve had already compressed, and highlights pressed flat by the
// curve could not come back. The predicate is still evaluated upstream in S1.5 so it sees the
// globally exposed frame; this pass only reads, per pixel, the atlas coverage and the mask's own
// slider set.
//
// **派单 079 §2.1.2 — the tone sliders are the global ones now.** Until this change the mask carried
// 019's arithmetic: an affine ±0.15 level for blacks/whites, a linear-light power for contrast, and
// the linear-luma windows `1 − smoothstep(0, 0.5, lum)` / `smoothstep(0.5, 1, lum)` for the two region
// lifts. Three of those four had already been replaced globally (073B/073C moved the end points to EV
// knees, 074 R2 moved the region lifts to EV windows, 0107 replaces the contrast power) — so the same
// `shadows = +100` lifted **the whole masked picture** (70 % of its weight landed on the mid-tones)
// while the global slider of the same name left the median alone. darktable cannot have that bug: a
// module runs one `process()` whether it is masked or not and the mask only decides alpha
// (`blend.c:833-859`).
//
// The fix is not new local numbers — it is that this pass now calls **the same functions** the global
// stages call, in the global order (`tone_shape.metal` is the one body per control):
//
//     S1               exposure · WB gain, then blacks/whites        (s1_end_points, 073B/073C)
//     S2               contrast, then shadows/mid/highlights         (tone_contrast, band_weights)
//     S1.6 (this file) the four tone sliders, same order, same bodies, blended by coverage
//
// What that buys, measured (`LocalToneTests`): a mask with `shadows = +100` no longer moves the
// masked picture's median (±1 code, p5 lifts +8…+12 codes); `contrast = +100` puts **0.00 %** of the
// masked samples on the display ceiling instead of 14.4 %; and a mask covering the whole frame with
// one slider at +100 is **bit-identical** to the global slider at +100. **581 extends that last
// sentence to 阴影 / 中间调 / 高光**: 306's normalized Gaussians and 299's shoulder are now this pass's
// bodies too, so the mask has a 中间调 and the same number means the same operation on both sides.
//
// The clamp moved to the exit (item ④ of the派单): the old `max(v, 0)` at the top of this function
// deleted the decoder's sub-black samples before the black end point could reach into them, and the
// `max(v, 1e-6)` inside the power ate them a second time. `local_adjust` is now arithmetic only; the
// single `max(v, 0)` at the write is the same "the clamp stays at the end of the stage" rule S2
// follows.
//
// Pointwise by construction: every stage in this kernel reads exactly the pixel it writes, which is
// what keeps 005d's tile recomputation honest (no halo).
//
// Tiling (005d): `p.a.z/.w` carry the origin of the rectangle being dispatched, so the graph can send
// one thread group per dirty tile instead of the whole canvas. The kernel still addresses pixels in
// *canvas* coordinates, and outside the mask's bounds the coverage is exactly 0, so a tile pass and a
// full-frame pass write the same half-floats — which is the 005d acceptance criterion, checked by
// hashing both frames rather than by looking at them.
//
// Real identity branch (M1-6): if no mask has an active adjustment, or a given mask's adjustments
// are neutral (or `amount == 0`, or its coverage is 0), the source pixel is written unchanged.
// That is what makes "a mask with no adjustments" bit-exact against "no mask at all".
//
// 派单 056: this pass no longer carries **hue or saturation** — they are display-referred operations
// and run in S3.5, from the same `color_hsl.metal` include S3 uses. A mask whose only sliders are
// hue/saturation is therefore *inactive here* (its `enabled` flag is 0), which is what keeps it
// bit-exact against no mask rather than shipping it through neutral arithmetic.

struct LocalParams {
    int4 a;   // anyActive, maskCount, originX, originY (canvas pixels)
};

struct LocalAdjustDesc {
    float4 a;   // gainR, gainG, gainB, amountScale (0…1, already includes adjustments.amount)
    float4 b;   // contrast, highlights, shadows, whites
    // blacks, contrast travel (EV of bend at |contrast| = 100 — `S2Contrast.travel`'s derivation, the
    // axis' own end points), pad, enabled. The travel rides a uniform rather than a kernel constant
    // for the same reason S2 takes it from the CPU: the axis may move (an HDR white), and then both
    // stages follow instead of the mask silently changing meaning.
    float4 c;
    // 581 — midEV, highSlopeK, pad, pad. 中间调 rides **its own** slot, never `b.x` (that is
    // contrast's). `highSlopeK` is `S2Regions.highSlope(highlights:)`, the same number S2 receives in
    // `S2Params.d.x`, so the mask's 高光 runs the identical band + shoulder expression.
    float4 d;
};

static inline float3 local_adjust(float3 v, LocalAdjustDesc d) {
    // ① Scene-linear gains: exposure and **the global white-balance gain**. First, as in S1, and
    //    **without** a clamp: the decoder's sub-black samples are picture (S2's header measures
    //    0.039 below zero with 23× more structure than noise), and the old `max(v, 0)` here deleted
    //    them before any end point could reach into that band.
    //
    //    The triple is `WhiteBalanceSolver.localGain` (079 A3), i.e. `WhiteBalanceSolver.gain` — the
    //    same linear-light Planckian fit the global card's Kelvin/tint are predicted with — times the
    //    exposure EV. It arrives already converted (the mask's ±100 units → `6500 K + 30 K/unit` →
    //    linear gain), so this line is exactly S1's `v *= p.a.x * p.a.yzw` and there is **no second
    //    fit in a kernel**: the mask used to ship `LightGroup.whiteBalanceGains`, which divides the
    //    display-encoded black-body colour and is 2.2× too weak, so the same temperature meant two
    //    different casts inside and outside a mask.
    v = v * d.a.xyz;

    // ② blacks/whites — S1's end points, the *same* function (073B/073C). `kHybrid = true` because a
    //    mask has no per-mask instantiation to spend; the level term's `m` is exactly 0 for
    //    `|blacks| ≤ 50`, so this agrees with S1's 073B entry bit for bit in that whole range. Signs
    //    are the global ones (派单 008 A): `blacks +` opens the shadows, `whites +` moves the white
    //    point up. The old affine ±0.15 level here is gone: it changed the *slope* of the whole masked
    //    picture, so `blacks +100` moved a 50 % grey by +25 codes instead of leaving it alone.
    v = s1_end_points<true>(v, d.c.x, d.b.w, d.c.z);

    // ③ contrast is **not here**. It left the scene-linear domain for S2.5 after the tone map (159),
    //    and 228 restored its **global gain-domain** body there (`s1_8_contrast.metal`): the same
    //    power curve for the global slider and for a mask's slider, scoped by coverage. S1.6 still
    //    receives the mask's contrast number in `d.b.x` so the atlas/descriptor layout is unchanged,
    //    but the display-domain pass owns the pixels.

    // ④ 阴影/中间调/高光 — **S2's own chain, verbatim** (581). `band_weights` and
    //    `high_shoulder_ev` are the two bodies `s2_tone_map` evaluates; the CPU already ran
    //    `S2Regions.travelEV` and `S2Regions.highSlope`, so `shadows +100` inside a mask is the
    //    global `shadows +100`, `midtones` is the same Gaussian band the card's 中间调 drives, and
    //    the HDR tail gets the same C¹ shoulder. `d.b.z/.y` are the gated shadow/high EVs (the b
    //    layout predates this change); `d.d.x` is midEV and `d.d.y` is the shoulder's `k`.
    float3 w = band_weights(v);
    float lum = max(dot(max(v, 0.0), kWorkingLumaWeights), 1e-9);
    v *= exp2(dot(w, float3(d.b.z, d.d.x, d.b.y)) + high_shoulder_ev(log2(lum), d.d.y));

    // ⑤ Nothing else. Hue and saturation are **not here** any more (派单 056): they are
    //    display-referred and run in S3.5 from the same include S3 uses; a rotation of linear RGB
    //    about its luma is not the same picture as a rotation in the display-referred domain, and only
    //    one of the two can agree with the global sliders.
    return v;
}

kernel void s1_6_local(texture2d<float, access::read> src [[texture(0)]],
                       texture2d_array<float, access::read> atlas [[texture(1)]],
                       texture2d<float, access::write> dst [[texture(2)]],
                       constant LocalParams &p [[buffer(0)]],
                       constant LocalAdjustDesc *adjust [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    // Canvas coordinates: a tiled dispatch offsets the grid instead of moving the texture.
    uint2 px = uint2(gid.x + uint(p.a.z), gid.y + uint(p.a.w));
    if (px.x >= src.get_width() || px.y >= src.get_height()) { return; }

    float4 c = src.read(px);
    if (p.a.x == 0) {
        dst.write(c, px);
        return;
    }

    float3 v = c.rgb;
    for (uint i = 0; i < uint(max(p.a.y, 0)); ++i) {
        LocalAdjustDesc d = adjust[i];
        if (d.c.w < 0.5) { continue; }                  // neutral adjustments: skip entirely
        float a = atlas.read(px, i).r;                  // opacity · combine · invert, from S1.5
        // `acc · amount`: the atlas already carries the mask-level opacity, `d.a.w` carries the
        // adjustment's amount (0…1). Zero weight returns before `local_adjust`, so a mask with
        // amount 0 is bit-identical to no mask even if a slider would have produced a NaN (§3.3).
        float w = clamp(a * d.a.w, 0.0, 1.0);
        if (w <= 0.0) { continue; }
        v = mix(v, local_adjust(v, d), w);
    }
    // The one clamp, at the exit — S2's rule, and now this stage's too: a sub-black value that the
    // end points pulled above zero is real picture by now and has to survive; whatever is still below
    // zero is what the display would clip anyway.
    dst.write(float4(max(v, 0.0), c.a), px);
}
