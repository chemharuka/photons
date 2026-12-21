#include <metal_stdlib>
#include "oklch_bands.metal"
using namespace metal;

// S3.9 — 纹理 / 清晰度 (2026-10-28, P0-6; 078 B4 / 079); 164 adds the two **denoise** controls.
//
// The 效果 card's second block, in the place Lightroom puts the two Presence detail controls: the
// picture's detail is shaped here — and only then does S3c darken the corners, so the vignette's own
// falloff can never be mistaken for detail. 去雾 used to be the third operator of this stage; 117
// moved it to S1.9 (`s1_9_dehaze.metal`) in the scene-linear domain, where the airlight is a measured
// quantity instead of display white. This file is the guided filter only.
//
//   · **纹理 / 清晰度** — the **guided filter** of He/Sun/Tang (2010), steered by the picture's own
//     luma and used as the *base* layer: `base = a·I + b` with `a = var/(var+ε)`,
//     `b = mean_I·(1 − a)` (self-guidance, `p = I`), computed at `1/q` resolution and upsampled at
//     reconstruction — the same split `s1_7_mask_neighbourhood.metal`'s refine uses, for the same
//     reason (the regression at full resolution is nine times the frame budget).
//     The band is the **residual** `I − base`, boosted by the amount: `I' = I + amt·(I − base)`.
//
//     清晰度 is that residual at a mid radius (a few percent of the frame's short edge), 纹理 at a
//     small one (a few px). Three things make this *not* an unsharp mask, and the third is the one that
//     had to be added after measuring the first two:
//
//       1. where the window's variance is large — a **structural edge** — `a → 1`, so `base → I`, so
//          the residual shrinks. The statistics are solved on `q × q` block averages, so fine texture
//          averages out of the regression and only **structure** raises `a`: the gate follows scale as
//          well as amplitude, which is what lets 纹理 sit in the 2…8 px band and leave an edge alone.
//       2. `ε` is an amplitude threshold: a 0.05 texture (variance 2.5e-3) keeps ~60 % of its residual,
//          an edge's block (variance ~5e-2) keeps ~8 %.
//       3. **the gradient gate.** 1 + 2 are *not* enough: `base` is a window mean, so 3…6 px either
//          side of a strong edge `(I − base)` is still large while `a` has already fallen — the
//          classic guided-filter halo, merely reduced. So the coefficient pass also measures the
//          gradient of the **window mean** and writes `gate = 1 − smoothstep(g0, g1, |∇mean_I|)`:
//          a step moves `mean_I` by ~0.1 per 1/q texel, a texture pattern moves it not at all. The
//          gate is upsampled with the coefficients and multiplies the residual. Measured on the
//          suite's step edge: 0.00 codes of overshoot against 32.26 for the same-radius unsharp.
//
// Everything is in the **display-referred** domain (post S2/S3, pre S4), like S3c/S3.7. The stage
// exists only when at least one amount is non-zero (`RenderStage.pipeline(hasDetailFX:)`), so a
// neutral document never reaches this file: 中性 is "not encoded", not "encoded and multiplied by 0".
//
// 164 — **去噪 / 去彩噪**, the new 细节 card's two numbers:
//
//   · **luminance** reuses this file's own guided-filter residual at the smallest radius (the
//     texture band's statistics, one box pair), and mixes the luma **towards** the base layer:
//     `I' = I + amt·(base − I)`. At a flat patch `base` is the local mean, so noise is averaged; at a
//     structural edge `a → 1` so `base → I`, and the gradient gate holds the residual off. The
//     correction is applied equally to the three channels, so it moves luminance only.
//   · **chroma** converts to OKLab, scales `C` by `1 − 0.9·amt`, converts back, and restores the
//     **Rec.709 luminance** with one common gain. A grey card arrives at `C ≈ 1e-8` and is skipped
//     (`C <= 1e-6`), so it cannot gain a tint; a coloured pixel keeps its `Y` by construction.
//
// Both are inside the **same** full-resolution apply pass as 纹理/清晰度 (one extra coefficient map,
// no extra frame read), and both branches are skipped entirely at 0, which is what keeps the
// pre-164 frame byte for byte when the two new sliders are untouched.

// MARK: - parameters

struct DetailFXParams {
    // texture, clarity amounts (−1…1 each, i.e. the document's −100…100 after /100)
    float4 a;
    // luma weights (Rec.709), pad
    float4 luma;
    // texture: epsilon · clarity: epsilon · 320's picture ceiling (linear) · pad
    float4 d;
    // gradient gate: g0, g1 (luma per 1/q texel), pad, pad
    float4 e;
    // canvasW, canvasH, q (statistics block), radius in the 1/q domain
    int4 b;
    // qW, qH, segment length, pad
    int4 c;
    // 164: denoise luma amount, denoise chroma amount (0…1), pad, pad
    float4 f;
    // 181 — S3.9's **local** detail. `g.x` is how many masks carry a local 纹理/锐化 value; `g.yz`
    // and `h.xy` are the content rect, because a mask's detail must not touch the letterbox (the
    // same guard S2/S3/S3.5 carry). `g.x == 0` is the whole identity: the loop does not exist.
    int4 g;   // maskCount, contentOriginX, contentOriginY, 0
    int4 h;   // contentWidth, contentHeight, 0, 0
};

/// 181 — one mask that carries a local detail value, in atlas order **compacted** (a mask with both
/// fields at 0 is not in the list, so `maskCount` is a value and not a headcount). `b.x` is the S1.5
/// atlas slice, which is still the document's mask order — the compaction is this list's, not the
/// atlas's.
struct MaskDetailDesc {
    float4 a;   // texture (−1…1), sharpen (0…1), amount scale (0…1), enabled
    int4 b;     // atlas slice, 0, 0, 0
};

static inline float s3_8_luma(float3 rgb, float3 w) {
    return dot(rgb, w);
}

// MARK: - guided filter: statistics at 1/q

/// One texel per `q × q` block: `(mean I, mean I², 0, 1)`. The block average is what keeps fine
/// texture out of the regression (see the header): at `q = 4` a 2 px pattern averages away, a step
/// edge does not.
kernel void s3_8_guide_pack(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> packed [[texture(1)]],
                            texture2d<float, access::write> bounds [[texture(2)]],
                            constant DetailFXParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    int qW = p.c.x, qH = p.c.y, q = max(p.b.z, 1);
    if (int(gid.x) >= qW || int(gid.y) >= qH) { return; }
    int w = p.b.x, h = p.b.y;
    float3 lw = p.luma.xyz;

    float sumI = 0.0, sumII = 0.0;
    float lo = 1.0e9, hi = -1.0e9;
    int n = 0;
    for (int dy = 0; dy < q; ++dy) {
        int y = min(int(gid.y) * q + dy, h - 1);
        for (int dx = 0; dx < q; ++dx) {
            int x = min(int(gid.x) * q + dx, w - 1);
            float I = s3_8_luma(max(src.read(uint2(x, y)).rgb, 0.0), lw);
            sumI += I; sumII += I * I;
            lo = min(lo, I); hi = max(hi, I);
            n += 1;
        }
    }
    float inv = 1.0 / float(max(n, 1));
    packed.write(float4(sumI * inv, sumII * inv, 0.0, 1.0), gid);
    // 181 — the block's own **range**, one texel per q × q. It is the *clip window* a local 锐化 may
    // not leave (± `S3_9_LOCAL_ALLOWANCE_CODES` codes), not its base: the base is a 1 px 3×3 mean
    // (`s3_9_local_window`), but a halo is what a boost does **outside** the base's support — 3…6 px
    // away — so the window that bounds it has to be at least that wide. A 4 px block, bilinearly
    // upsampled, is that window for a sixteenth of the frame.
    bounds.write(float4(lo, hi, 0.0, 1.0), gid);
}

/// Separable box mean of the two statistics channels. Running sum (two reads per output whatever
/// the radius), edge-replicated, one thread per segment of `p.c.z` texels — the same shape as
/// `s1_7_box4_h/v`, so a 55 px clarity radius costs the same as a 4 px one.
kernel void s3_8_guide_box_h(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant DetailFXParams &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int qW = p.c.x, qH = p.c.y;
    int row = int(gid.y);
    if (row >= qH) { return; }
    int x0 = int(gid.x) * p.c.z;
    if (x0 >= qW) { return; }
    int x1 = min(x0 + p.c.z, qW);
    int r = max(p.b.w, 0);
    if (r == 0) {
        for (int x = x0; x < x1; ++x) { dst.write(src.read(uint2(x, row)), uint2(x, row)); }
        return;
    }
    float inv = 1.0 / float(2 * r + 1);
    float2 acc = float2(0.0);
    for (int i = x0 - r; i <= x0 + r; ++i) {
        acc += src.read(uint2(clamp(i, 0, qW - 1), row)).xy;
    }
    for (int x = x0; x < x1; ++x) {
        dst.write(float4(acc * inv, 0.0, 1.0), uint2(x, row));
        acc += src.read(uint2(clamp(x + r + 1, 0, qW - 1), row)).xy
             - src.read(uint2(clamp(x - r, 0, qW - 1), row)).xy;
    }
}

kernel void s3_8_guide_box_v(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant DetailFXParams &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int qW = p.c.x, qH = p.c.y;
    int col = int(gid.x);
    if (col >= qW) { return; }
    int y0 = int(gid.y) * p.c.z;
    if (y0 >= qH) { return; }
    int y1 = min(y0 + p.c.z, qH);
    int r = max(p.b.w, 0);
    if (r == 0) {
        for (int y = y0; y < y1; ++y) { dst.write(src.read(uint2(col, y)), uint2(col, y)); }
        return;
    }
    float inv = 1.0 / float(2 * r + 1);
    float2 acc = float2(0.0);
    for (int i = y0 - r; i <= y0 + r; ++i) {
        acc += src.read(uint2(col, clamp(i, 0, qH - 1))).xy;
    }
    for (int y = y0; y < y1; ++y) {
        dst.write(float4(acc * inv, 0.0, 1.0), uint2(col, y));
        acc += src.read(uint2(col, clamp(y + r + 1, 0, qH - 1))).xy
             - src.read(uint2(col, clamp(y - r, 0, qH - 1))).xy;
    }
}

/// `stats = (mean I, mean I²)` → `coeff = (a, b, gate)`, with `p = I`:
/// `a = (mean_II − mean_I²) / (mean_II − mean_I² + ε)`, `b = mean_I·(1 − a)`.
///
/// **The gate** is the third channel, and it is what actually keeps an edge still. The guided filter
/// alone is not enough: `base` is a window mean, so 3…6 px either side of a strong edge `(I − base)` is
/// still large while `a` has already fallen towards 0 — the classic halo, only reduced. So the
/// coefficient's own **gradient of the window mean** gates the residual: a step changes `mean_I` from
/// one 1/q texel to the next (0.44 of luma over 4 px), a texture pattern averages out of the block means
/// and changes nothing. `gate = 1 − smoothstep(g0, g1, |∇mean_I|)` is 1 in texture and 0 at an edge, and
/// it is bilinearly upsampled with the coefficients, so the transition is as smooth as they are.
kernel void s3_8_guide_coeff(texture2d<float, access::read> stats [[texture(0)]],
                             texture2d<float, access::write> coeff [[texture(1)]],
                             constant DetailFXParams &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int x = int(gid.x), y = int(gid.y);
    if (x >= p.c.x || y >= p.c.y) { return; }
    float2 s = stats.read(gid).xy;
    float mI = s.x, mII = s.y;
    float var = max(mII - mI * mI, 0.0);
    float eps = max(p.d.x, 1e-9);
    float a = var / (var + eps);
    float b = mI * (1.0 - a);

    // Central difference of the *window mean*, one 1/q texel each way (clamped at the border).
    int xm = max(x - 1, 0), xp = min(x + 1, p.c.x - 1);
    int ym = max(y - 1, 0), yp = min(y + 1, p.c.y - 1);
    float gx = 0.5 * (stats.read(uint2(xp, y)).x - stats.read(uint2(xm, y)).x);
    float gy = 0.5 * (stats.read(uint2(x, yp)).x - stats.read(uint2(x, ym)).x);
    float g = max(abs(gx), abs(gy));
    float gate = 1.0 - smoothstep(p.e.x, max(p.e.y, p.e.x + 1e-4), g);

    coeff.write(float4(a, b, gate, 1.0), gid);
}

/// Full-resolution reconstruction of **both bands in one pass**: `base = a·I + b` per band (the
/// coefficients bilinearly upsampled from the `1/q` grid), `detail = I − base`, and
///
///     out = rgb + amt_tex·gate_tex·(I − base_tex) + amt_cla·gate_cla·(I − base_cla)
///
/// One pass rather than two because the two bands share their source: the second full-resolution read
/// of the frame was ~1.2 ms of the 4.10 Mpx budget for nothing. An inactive band binds the other's
/// coefficient map with amount 0, so there is one kernel, not two, and no branch.
///
/// The residual is added to **all three channels equally**, so the boost moves luminance and leaves
/// the chroma ratios alone; clamping happens once, at the end.
///
/// 171: the denoise is a **joint bilateral grid** (see `s3_9_denoise.metal`), not a third guided
/// band. `nrGrid` (index 5) is the blurred grid, `nrSigma` (index 6) the frame's noise estimate.
/// The luma amount is `p.f.x`; the chroma amount `p.f.y`. Both branches are guarded by `> 0`, so an
/// untouched 细节 card executes exactly the pre-164 instruction stream.
#define S3_9_CELL 8

/// 553 — the linear toe of the headroom-normalised luma compander; must equal `S3_9_TOE` in
/// `s3_9_denoise.metal`, because splat and slice have to walk the same axis bit for bit.
#define S3_9_TOE 5.0f

/// 181 — how far a local 锐化 may leave the block range it is clipped to, in **codes** (1/255 of the
/// displayed value). The contract is ≤ 2 codes on a one-pixel edge; 1.5 is what is shipped, and the
/// suite measures **1.49** on both fixtures. The same-radius plain unsharp draws 32.26 codes there
/// (`DetailFXTests`), so this is the difference between a sharpen and a halo.
///
/// Expressed in codes, not in linear units, because the two are wildly different things at the two
/// ends of the picture: the sRGB OETF's slope is `0.4396·v^(−0.5833)`, so a constant linear allowance
/// would be ~25 codes in the shadows and ~2 in the highlights. `s3_9_code_allowance` inverts that
/// slope, so "1.5 codes" means 1.5 codes wherever the edge happens to be.
#define S3_9_LOCAL_ALLOWANCE_CODES 1.5f

static inline float s3_9_code_allowance(float I) {
    float v = max(I, 0.0031308);                      // the OETF's linear segment: slope 12.92
    return (S3_9_LOCAL_ALLOWANCE_CODES / 255.0) / (0.4396 * pow(v, -0.5833));
}

/// 181 — the **1 px radius** base the local 锐化 unsharp-masks against: the mean of `I`'s 3×3
/// neighbourhood. One pixel, deliberately, and **not** the 纹理 band's 5 px radius — a mask's 纹理
/// *is* the global 纹理 operator (one number, one operation), while 锐化 is its own control and the
/// card already has 纹理/清晰度 for the two wide bands.
///
/// The clip window is **not** this 3×3: a halo is what a boost does outside the base's support, so the
/// bound has to be at least that wide (see `bounds` in `s3_8_guide_pack`).
static inline float s3_9_local_base(texture2d<float, access::read> src, uint2 gid,
                                    int w, int h, float3 lw, float I) {
    float sum = I;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) { continue; }
            int x = clamp(int(gid.x) + dx, 0, w - 1);
            int y = clamp(int(gid.y) + dy, 0, h - 1);
            sum += s3_8_luma(max(src.read(uint2(x, y)).rgb, 0.0), lw);
        }
    }
    return sum / 9.0;
}

/// Manual trilinear read. `texture3d` linear filtering is not available everywhere — when it is not,
/// Metal silently falls back to nearest, which would turn the slice into a stair-stepped lookup — so
/// the eight corners are fetched and lerped by hand. `c` is in texel coordinates; corners clamp.
static inline float4 s3_9_grid_read(texture3d<float, access::read> g, float3 c, uint3 dim) {
    float3 f = floor(c);
    float3 t = c - f;
    int3 i0 = int3(f);
    int3 i1 = i0 + 1;
    int3 m = int3(dim) - 1;

    int3 a = clamp(i0, int3(0), m);
    int3 b = clamp(i1, int3(0), m);

    float4 c000 = g.read(uint3(a.x, a.y, a.z));
    float4 c100 = g.read(uint3(b.x, a.y, a.z));
    float4 c010 = g.read(uint3(a.x, b.y, a.z));
    float4 c110 = g.read(uint3(b.x, b.y, a.z));
    float4 c001 = g.read(uint3(a.x, a.y, b.z));
    float4 c101 = g.read(uint3(b.x, a.y, b.z));
    float4 c011 = g.read(uint3(a.x, b.y, b.z));
    float4 c111 = g.read(uint3(b.x, b.y, b.z));

    float4 c00 = mix(c000, c100, t.x);
    float4 c10 = mix(c010, c110, t.x);
    float4 c01 = mix(c001, c101, t.x);
    float4 c11 = mix(c011, c111, t.x);
    return mix(mix(c00, c10, t.y), mix(c01, c11, t.y), t.z);
}

kernel void s3_8_guide_apply(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::sample> coeffTex [[texture(1)]],
                             texture2d<float, access::sample> coeffCla [[texture(2)]],
                             texture2d<float, access::write> dst [[texture(3)]],
                             // 181 — the S1.5 atlas (coverage, R16F, one slice per enabled mask)
                             // and the 1/q block range the local 锐化 is clipped to.
                             texture2d_array<float, access::read> atlas [[texture(4)]],
                             texture3d<float, access::read> nrGrid [[texture(5)]],
                             texture2d<float, access::read> nrSigma [[texture(6)]],
                             texture2d<float, access::sample> boundsTex [[texture(7)]],
                             constant DetailFXParams &p [[buffer(0)]],
                             constant MaskDetailDesc *maskDetail [[buffer(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int w = p.b.x, h = p.b.y;
    if (int(gid.x) >= w || int(gid.y) >= h) { return; }
    constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    int q = max(p.b.z, 1);
    float2 uv = float2((float(gid.x) + 0.5) / (float(q) * float(p.c.x)),
                       (float(gid.y) + 0.5) / (float(q) * float(p.c.y)));
    // 779 — uniform branch (same for the whole dispatch): a band with amount 0 contributes nothing,
    // so its coefficient sample and `base` are skipped unless a local-detail mask still needs the
    // texture band (`p.g.x > 0`, conservative for a sharpen-only mask; no CPU flag needed).
    float amountTex = clamp(p.a.x, -1.0, 1.0);
    float amountCla = clamp(p.a.y, -1.0, 1.0);
    bool needTex = (amountTex != 0.0) || (p.g.x > 0);
    bool needCla = amountCla != 0.0;
    float4 t = float4(0.0);
    float4 c = float4(0.0);
    if (needTex) {
        t = coeffTex.sample(linearSampler, uv);
    }
    if (needCla) {
        c = coeffCla.sample(linearSampler, uv);
    }

    float4 px = src.read(gid);
    float3 rgb = max(px.rgb, 0.0);
    float I = s3_8_luma(rgb, p.luma.xyz);
    // 807 — the guided base lives in the same domain as the output: clamp it to the picture's
    // ceiling, not a literal 2.0. Above 2 the old bound clipped `a·I + b ≈ I` to 2, manufacturing a
    // residual `I − 2` on flat HDR highlights under a higher ceiling (ceiling=16, I=6 → +4).
    float ceiling = p.d.z > 0.0 ? p.d.z : 4.0;
    float baseTex = 0.0;
    float baseCla = 0.0;
    if (needTex) {
        baseTex = clamp(t.x * I + t.y, 0.0, ceiling);
    }
    if (needCla) {
        baseCla = clamp(c.x * I + c.y, 0.0, ceiling);
    }
    float delta = amountTex * clamp(t.z, 0.0, 1.0) * (I - baseTex)
                + amountCla * clamp(c.z, 0.0, 1.0) * (I - baseCla);

    // 181 — **局部纹理 / 局部锐化**, from the same band coefficients and the same atlas S1.5 wrote.
    //
    // 纹理 is the global operator with a *weight*: `w · amt · gate · (I − base)` is exactly the
    // global `amt · gate · (I − base)` at `w = 1`, so a full-canvas mask at amount 100 is the 效果
    // card's own number (079: one slider, one operation, whichever surface reads it). `w` is the
    // lerp weight `coverage · amount`, not a scale of the residual — the local pixel is `mix(I, I +
    // d, w)` for an additive `d`, the rule S1.6 and S3.5 already use.
    //
    // 锐化 has no global twin — the card's sharpen is a **decoder** input (031/042) — so this one is
    // an unsharp mask at the *纹理* band's radius and base, clipped to the block's own min/max ± one
    // code. The clip is the whole difference between a sharpening and a halo: the same-radius plain
    // unsharp measured 32.26 codes of overshoot on the suite's step edge (`DetailFXTests`), a
    // 2-code bound is the contract.
    //
    // `p.g.x == 0` means no mask carries a value, and then this text compiles to nothing executed:
    // the pre-181 instruction stream, frame and key stay byte for byte.
    if (p.g.x > 0
        && gid.x >= uint(p.g.y) && gid.y >= uint(p.g.z)
        && gid.x < uint(p.g.y + p.h.x) && gid.y < uint(p.g.z + p.h.y)) {
        float sharpBase = I;
        float4 sharpBounds = float4(I, I, I, I);
        bool windowReady = false;
        for (int i = 0; i < p.g.x; ++i) {
            MaskDetailDesc d = maskDetail[i];
            if (d.a.w < 0.5) { continue; }
            float w = clamp(atlas.read(gid, uint(max(d.b.x, 0))).r * d.a.z, 0.0, 1.0);
            if (w <= 0.0) { continue; }
            float lt = clamp(d.a.x, -1.0, 1.0);
            float ls = clamp(d.a.y, 0.0, 1.0);
            if (lt != 0.0) {
                delta += w * lt * clamp(t.z, 0.0, 1.0) * (I - baseTex);
            }
            if (ls > 0.0) {
                // The 3×3 window is the *same* for every mask at this pixel, so it is built once
                // (lazily — a document whose masks carry only 纹理 pays nothing for it).
                if (!windowReady) {
                    sharpBase = s3_9_local_base(src, gid, w, h, p.luma.xyz, I);
                    // Bilinearly upsampled block range: the picture's own levels over a ≥4 px window,
                    // which is where a halo would show. Sampled once per pixel, not once per mask.
                    sharpBounds = boundsTex.sample(linearSampler, uv);
                    windowReady = true;
                }
                // `s·(I − mean)`, clipped inside the window's own range ± `S3_9_LOCAL_ALLOWANCE_CODES`:
                // the clip is what keeps a step edge's shoulders out of the halo business, and it is
                // the only reason a 2-code bound is a fact rather than a hope.
                float allowance = s3_9_code_allowance(I);
                float lo = min(sharpBounds.x, I);
                float hi = max(sharpBounds.y, I);
                float sharpened = I + ls * (I - sharpBase);
                delta += w * (clamp(sharpened, lo - allowance, hi + allowance) - I);
            }
        }
    }

    // 171 — **one** grid slice serves both controls: the grid is joint, so the pixel's own luma
    // picks the same cell for the luma mix and for a/b. A neutral document never reaches here (the
    // stage is not encoded at all), and the `> 0` guard keeps the pre-171 instruction stream intact.
    //
    // 553 — the slice is read in the **same headroom-normalised domain the splat wrote** (`L / H`,
    // H = the 320 ceiling in `p.d.z`), then `× H` puts the mean back in linear light. The multiply is
    // the inverse of the splat's divide, not a highlight "restore": no value is clamped to 1.0 on
    // this side. `p.d.z <= 1` is the pre-553 index.
    //
    // 553 — **detail re-injection by a local-variance mask.** The grid is a wide low-pass (cell 8,
    // ±2 cells of spatial blur), so `amount = 100` used to replace the picture by that low-pass and
    // erase texture. The correction is therefore weighted by the picture's own **5×5 local variance**
    // (normalised to the frame's noise σ): a flat patch's variance is noise², so the denoise runs at
    // full strength; a checkerboard or a step is far above it, so the amount falls to 0 and the
    // original pixel — texture, edge and all — is re-injected unchanged.
    //
    // Measured on the input, not on the grid's residual: a residual-based gate cannot tell structure
    // from a grid that is simply *wrong* (a mis-indexed highlight looks exactly like texture), and it
    // would have hidden the 553 index bug behind its own protection. The literal
    // `low + (I − low)` is the identity and cannot denoise anything; this gate is the useful form of
    // "keep the high frequencies".
    float amountNR = clamp(p.f.x, 0.0, 1.0);
    float amountCNR = clamp(p.f.y, 0.0, 1.0);
    float abar = 0.0, bbar = 0.0;
    if (amountNR > 0.0 || amountCNR > 0.0) {
        float sigmaN = max(nrSigma.read(uint2(0, 0)).x, 0.0);
        float H = max(p.d.z, 1.0);
        bool normalised = p.d.z > 1.0001;
        float r = clamp((0.4 + 0.6 * amountNR) * sigmaN, 0.010, 0.050);
        uint3 dim = uint3(nrGrid.get_width(), nrGrid.get_height(), nrGrid.get_depth());
        float cz;
        if (normalised) {
            // Mirror of `s3_9_nr_splat`: log1p compander over `[0, H]`, linear toe below H/5.
            float toe = H / S3_9_TOE;
            float zTop = float(dim.z - 1);
            cz = clamp((log(1.0 + I / toe) / log(1.0 + H / toe)) * zTop, 0.0, zTop);
        } else {
            cz = clamp(I / r, 0.0, 39.0);
        }
        float3 gc = float3((float(gid.x) + 0.5) / float(S3_9_CELL) - 0.5,
                           (float(gid.y) + 0.5) / float(S3_9_CELL) - 0.5,
                           cz);
        float4 slice = s3_9_grid_read(nrGrid, gc, dim);
        float wsum = max(slice.w, 1e-6);
        abar = slice.y / wsum;
        bbar = slice.z / wsum;
        // luminance: add the difference from the pixel's own luma to all three channels, so the
        // chroma ratios stay put and only the luma moves.
        if (amountNR > 0.0) {
            float Lbar = slice.x / wsum * H;
            // 5×5 local variance of the input luma. 5, not 3: a 4 px checkerboard fits inside a 3×3
            // window at some centres, where 5×5 always straddles a transition. The window clamps at
            // the frame edge, like every other local operator in this file.
            float sum = 0.0, sumSq = 0.0;
            for (int dy = -2; dy <= 2; ++dy) {
                int yy = clamp(int(gid.y) + dy, 0, h - 1);
                for (int dx = -2; dx <= 2; ++dx) {
                    int xx = clamp(int(gid.x) + dx, 0, w - 1);
                    float v = s3_8_luma(max(src.read(uint2(xx, yy)).rgb, 0.0), p.luma.xyz);
                    sum += v; sumSq += v * v;
                }
            }
            float mean = sum / 25.0;
            float variance = max(sumSq / 25.0 - mean * mean, 0.0);
            // Noise floor: variance below (2σ)² is a flat patch (gate 1, the full denoise); above
            // (4σ)² it is structure (gate 0, the detail is re-injected untouched). The 1e-4 floor
            // keeps a noiseless frame (σ = 0) denoising.
            float tau = max(2.0 * sigmaN, 1e-4);
            float gate = 1.0 - smoothstep(tau * tau, 4.0 * tau * tau, variance);
            delta += amountNR * gate * (Lbar - I);
        }
    }
    // 320 — the upper bound is the picture's ceiling, not a literal 4.0: a halo may not lift a pixel
    // past the top the user set. `0` = a caller that predates the field keeps the old 4.0.
    float3 outRGB = clamp(rgb + delta, 0.0, ceiling);

    // 171 — chroma denoise: mix OKLab a/b towards the grid's mean. A neutral pixel has C ≈ 1e-8 and
    // is skipped entirely, so a grey card cannot be tinted by the fold's rounding. A common Rec.709
    // gain puts the luma back where it was.
    if (amountCNR > 0.0) {
        float3 lab = oklab_raw(outRGB);
        float chroma = length(lab.yz);
        if (chroma > 1e-6) {
            float a2 = mix(lab.y, abar, amountCNR);
            float b2 = mix(lab.z, bbar, amountCNR);
            float C = length(float2(a2, b2));
            float hue = atan2(b2, a2) * (180.0 / M_PI_F);
            float3 reduced = oklch_to_linear(lab.x, C, hue);
            // Hold the **Rec.709 luminance**, not merely OKLab L: a common gain puts `Y` back where
            // it was, so the control moves chroma and leaves the luma untouched by construction.
            float y0 = s3_8_luma(outRGB, p.luma.xyz);
            float y1 = s3_8_luma(reduced, p.luma.xyz);
            if (y1 > 1e-6) { reduced *= max(y0, 0.0) / y1; }
            outRGB = clamp(reduced, 0.0, ceiling);
        }
    }
    dst.write(float4(outRGB, px.a), gid);
}

