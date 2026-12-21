#include <metal_stdlib>
using namespace metal;

// S1.9 — **修复 / 克隆** (078 P0-1 / B9): Lightroom's spot removal, in the smallest form that is
// still the real operation.
//
// ## Where it runs, and why
//
// **249 — S1.9 runs first, on S1 source pixels, before S0 (geometry).** The pass repairs the decoded
// photograph, and S0 then applies perspective → rotation → crop to the repaired pixels. The name is
// historical (it names the pass, not its position); `RenderStage.order` is the authority.
//
// 1. **The user's rule is the reason.** 「修复统一应用在原图像上，然后再应用变换卡片的操作」. A spot
//    is anchored to the photograph: rotating, cropping or keystoning a document must not move the
//    repair. The pre-249 design ran here, after S0, and a straighten therefore slid every spot off
//    its feature — 249 reverses that argument.
// 2. **A keystone is a strong warp.** Repairing *before* it means a perspective edit only deforms the
//    patch; repairing after it would recompute a different patch on every keystone move (visible
//    flicker). Today's repair is a disk + a rim plane and does not understand structure, so sampling
//    on the corrected picture buys no quality yet.
// 3. **It is still a repair, not a look.** The pass stays before the curve/tone map/colour/effects,
//    in scene-linear light, so the plane it fits is a statement about the picture.
//
// Consequences, stated rather than hidden:
//
//   · **Masks (S1.6) run after this pass**, so they act on the already-repaired picture. That is the
//     requested order; no compensation layer is added.
//   · The kernel's buffer is the **decoded source grid**, not the canvas. `HealSpotU` is in source
//     pixels; `HealParamsU.a` is the source rectangle (there is no letterbox to guard).
//   · **When to revisit:** only if structural repair (252's C4/C5) lands, move the pass to “after
//     perspective+rotation, before crop” (darktable's position). 246 already split geometry into
//     three terms, so that is a move, not a rewrite. Until then this stays before S0, and
//     `HealSpot`'s header carries the same decision.
//
// ## The two modes
//
// `clone`  out = mix(dst, src(q + o), w)                       — a copy, verbatim.
//
// `heal`   out = mix(dst, src(q + o) + P(q), w)                — a copy **plus a smooth low**.
//
// 607c — under the shipped frequency split the source's **fine detail is scale-matched** to the
// detail around the spot and the smooth `P` carries only the destination ring's low frequency; the
// split and the two photographic fixes are described below.
//
// 229 / 808 (F104) — `redeye` is mode 2 and it is **not a third repair**: it is `heal` with `w`
// gated by the destination pixel's display-encoded redness (`heal_redness`). Inside the gate it
// does **not** add `heal`'s destination-boundary plane: on a uniform-skin rim that plane is skin
// colour and used to paint the pupil over. Instead the source sample is neutralised from the
// pixel's own non-red channels (`r = min(r, max(g, b))`, G/B kept), so the pupil keeps its own
// darkness; the hue pull-to-neutral remains as a last-resort guard. Non-red pixels inside the disk
// get `w = 0`, which is what keeps the skin around a pupil byte-identical. The same redness
// definition lives in `RedEye.swift`.
//
// `P` is the boundary correction — the 616 **exact harmonic membrane**, our form of the Poisson
// step used by the healing brushes this pass is modelled on:
//
//   · T. Georgiev, *Photoshop Healing Brush* (the difference-membrane idea);
//   · GIMP 3 `app/paint/gimpheal.c` (`gimp_heal_laplace_loop`: `diff = dst − src`, Laplace on
//     the mask, Dirichlet boundary = outside neighbours, red-black SOR, `MAX_ITER = 500`);
//   · darktable `src/common/heal.c` (`dt_heal`, same GIMP-lineage membrane, `max_iter = 1000`);
//   · Pérez, Gangnet & Blake 2003 (Poisson gradient-domain editing, the continuous operator);
//   · LightCraft V14 `crates/pipeline/src/spots/pinned.rs` (MIT: the detail-gain split this kernel
//     keeps from 607c).
//
// ### The membrane: exact Poisson integral truncated at 127 harmonics
//
// The operation is: find the image whose Laplacian equals the source's inside Ω and whose values
// match the destination's on ∂Ω — Δf = Δs on Ω with f|∂Ω = d|∂Ω. The membrane is the harmonic
// correction with boundary values `d − s`:
//
//     Δm = 0 on Ω,   m|∂Ω = (d − s)|∂Ω,   f = s + m.
//
// On a disk the exact Dirichlet solution is the **Poisson integral** of the rim values. Expanding
// the rim in Fourier series, `m(r, θ) = a₀ + Σ_{n≥1} rⁿ (aₙ cos nθ + bₙ sin nθ)`, because the
// Poisson kernel's own Taylor series is `P(r, θ−φ) = 1 + 2Σ rⁿ cos n(θ−φ)`. With complex
// `z = (u, v) = (q − c)/R` this pass keeps **n = 1…127**:
//
//     P(u, v) = a₀ + Σ_{n=1..127} [ aₙ Re(zⁿ) + bₙ Im(zⁿ) ],      |z| = t ≤ 1.
//
// 127 is the non-Nyquist upper limit of the 256-point ring DFT: the boundary data is sampled at
// `N = 256` angles `θₖ = 2π(k+½)/256`, `qₖ = c + R(cosθₖ, sinθₖ)`, with the **same bilinear sampler
// on both sides**:
//
//     dₖ = bilinear(src, qₖ) − bilinear(src, qₖ + offset)
//
// (no half-pixel bias on either side), and its DFT is
//
//     a₀ = (1/N) Σₖ dₖ
//     aₙ = (2/N) Σₖ dₖ cos(nθₖ),   bₙ = (2/N) Σₖ dₖ sin(nθₖ),   n = 1…127,
//
// per channel. (The Nyquist index 128 is not a cos/sin pair at this half-bin offset: cos(128θₖ) ≡ 0
// and the lone sin mode has scale 1/N, so the kept `1 + 2·127` coefficients leave that single
// alternating term out.) The coefficients live in a separate 765-float-per-spot `coef` buffer:
// `c·255 + 0 = a₀`, `+ 2n−1 = aₙ`, `+ 2n = bₙ` (c = 0,1,2; 255 = 1 + 2·127). `boundaryMatch == 0`
// writes every coefficient — including `a₀` — as zero.
//
// The membrane's boundary data carries the detail-gain term (607c ②) into the rim:
//
//     dEff_k = dₖ − (gain − 1)·(S(qₖ+offset) − blur(S)(qₖ+offset)),
//
// so the applied `S + (gain − 1)(S − blur S) + P` matches the destination's rim value by
// `P(∂Ω) = dEff`; the gain term no longer leaves a residual ring at the hard edge. The harmonic
// sums are partitioned across the group's threads (one thread per harmonic `n = 1…127`), each
// accumulating `k = 0…255` in the fixed ascending order with no atomics — so two renders produce
// the same bytes. One thread per spot was serial at N = 127 (≈9–10 ms/frame); with the per-harmonic
// threads stats is ≈0.5 ms/frame and flat in N.
//
// ### 607c — the LightCraft (MIT) detail split
//
// `LightCraft V14` keeps the **source's detail** and takes the **destination's tone** from the
// spot's edge. This pass keeps that half of 607c:
//
//     out = source + (gain − 1)·(source − blur(source)) + P(q)
//
// `gain` (`HealStatU.d0.w`) is the median `|log L − blur(log L)|` in the annulus `1.15r…2.35r`
// (72 samples) around the spot divided by the same inside the source (`0.2r…0.85r`), clamped to
// `[0.5, 2]`. Both sides use texel reads so pixel noise cannot invent a gain on a flat field. A
// source whose grain is stronger or weaker than its surroundings would otherwise land as a flat
// block.
//
// What 616 drops from 607c is its **boundary blur and n ≤ 2 fit**: the rim is now raw bilinear
// values on both sides and the DFT above carries the full 127-harmonic membrane. The old 607c
// arithmetic (outside-only σ = 1.5 px blurred ring of `dst − src`, closed-form least-squares
// `[1, u, v, u²−v², 2uv]`, `HealStatU` fields, and its cap) is preserved behind
// `HealParamsU.d.z` / `RenderOptions.healLegacy607c` (and forced by `HealHarmonic615.disabled`).
//
// ## The blend — hard edge for 616, old ramps preserved
//
// `t = |q − c| / R`, and for the 616 heal path
//
//     band = 0   (a hard edge; a test-only feather > 1 still restores feather − 1)
//     w    = opacity · (1 − smoothstep(1 − band, 1, t))     0 ≤ t < 1;  else 0
//
// Why hard edge: with the exact membrane the rim's continuity is the correction's own doing, the
// source already matches the boundary by `P(∂Ω) = d − s`, and a feather ramp **mixes the blemish
// back in**: on the 607c real-photo fixture the 3 px cap put ~0.8→0.16 of the 0.9r blemish into the
// measurement ring and was the main term of the 3.4-code jump (the 616 membrane at hard edge reads
// ~1.7 codes). `feather = 0` therefore is the shipped edge, and `HealTests` measures the boundary
// jump with it — the arithmetic, not a ramp that fades to zero, is what closes the seam.
//
// The legacy paths keep their exact old formulas, byte for byte:
//
//   · **607c** (`HealParamsU.d.z = 1`): the outside-only blurred ring, the n ≤ 2 fit in
//     `HealStatU`, and `band = feather > 1 ? feather − 1 : min(feather, 3 px / R)`.
//   · **1792ae6a** (`HealParamsU.d.y = 1`, set when the frequency split is off or by
//     `RenderOptions.healLegacy1792`): the raw texel-read ring, `n ≤ 1` plane (n = 2 fields zero),
//     no detail gain, and `band = feather` (no 3 px cap).
//   · **redeye** (`b.w = 2`, any `HealParamsU.d`): the red gate plus the 808 neutral fill from the
//     pixel's own G/B; no boundary plane is read, so the old `a0…b2` fields are ignored there.
//
// `clone` with `feather = 0` copies the source **verbatim** (`w = 1` ⇒ `out = src`, no `mix`
// arithmetic at all — `mix` with a weight of exactly 1 is `x + (y − x)` and that is not always `y`
// in IEEE), which is the setting under which the byte-for-byte claim of the acceptance holds.
//
// ## Multiple spots
//
// The apply pass walks the spot list in document order and **always samples the input texture**, not
// its own output: spot *k+1*'s source is the picture as S1.6 left it, so adding a spot cannot change
// what an earlier spot sampled. Two spots that overlap compose (`v` accumulates), two that do not
// are independent, and the third spot's own disk is untouched by the first two — `HealTests`
// measures all three.
//
// ## Geometry
//
// Everything arrives in **S1 source pixels** (`HealSpotU`, computed once on the CPU by
// `RenderGraph.healSpotU`): `center = c·sourceSize`, `radius = r·min(sourceSize)`,
// `offset = o·min(sourceSize)`. The pass runs before S0, so every render — fit, loupe window,
// export — repairs the same decoded pixels; a window or a zoom cannot clip or move the disk.

struct HealSpotU {
    float4 a;   // centerSource.xy, radiusPx, feather (0…1 of the radius)
    float4 b;   // offsetSource.xy, opacity, mode (0 = heal, 1 = clone, 2 = redeye)
    // 229 — the red gate. `x` threshold, `y` softness, both in display-encoded redness. A heal /
    // clone spot leaves them zero; a no-detection redeye spot carries a threshold no pixel can pass.
    float4 c;
};

struct HealParamsU {
    float4 a;   // sourceOrigin.xy, sourceSize.xy — the whole decoded photograph (0, 0, W, H)
    // spotCount, boundaryMatch (1 = fit the plane), dispatchOrigin.xy. 257 C2: the apply pass is
    // dispatched once per spot over its bbox, and the kernel starts from `thread_position_in_grid +
    // dispatchOrigin`; the pre-257 whole-source dispatch passes (0, 0), so its math is untouched.
    float4 b;
    // 257 C0: frequencySeparation (1/0), gaussian sigma (source px), lowpassOrigin.xy. Zero in the
    // pre-257 path, which is that path's uniform byte for byte.
    float4 c;
    // 607c / 616: x = frequency separation / heal (1) vs plane (0); y = the test-only 1792ae6a
    // arithmetic (n ≤ 1, raw feather, no frequency split); z = the test-only 607c arithmetic
    // (outside-only blurred ring, n ≤ 2, 3 px cap); w = 0. 616 membrane = (x=1, y=0, z=0).
    float4 d;
};

/// The fitted correction, one record per spot (unchanged for 1792 / 607c / redeye). `cN` =
/// (a₀, a₁, b₁, 0) for channel N (R, G, B); `dN` = (a₂, b₂, 0, gain), the 607 second-harmonic
/// terms and the 607c detail gain. The 616 membrane reads its 127 harmonics from `coef`.
struct HealStatU {
    float4 c0;
    float4 c1;
    float4 c2;
    float4 d0;
    float4 d1;
    float4 d2;
};

constant int kRingSamples = 256;
// 127 harmonics = 256-point ring DFT's non-Nyquist upper limit; per channel 1 + 2·127 = 255
// floats, three channels = 765.
constant int kHealHarmonics = 127;
constant int kChannelStride = 1 + 2 * kHealHarmonics;
constant int kCoefStride = 3 * kChannelStride;

constexpr sampler kHealSampler(coord::normalized, filter::linear, address::clamp_to_edge);

static inline float heal_smoothstep(float e0, float e1, float x) {
    float t = clamp((x - e0) / max(e1 - e0, 1e-6), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// 229 — the red gate's definition, byte for byte the one in `RedEye.redness(r:g:b:)`. Measuring in
// display encoding is what separates a red pupil from neutral skin: in scene linear a warm skin
// tone and a dim red eye can have the same `r − max(g,b)`.
static inline float heal_srgb(float x) {
    float c = max(x, 0.0);
    return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}

static inline float heal_redness(float3 c) {
    return heal_srgb(c.r) - max(heal_srgb(c.g), heal_srgb(c.b));
}

// MARK: - 607c — the LightCraft (MIT) detail split
//
// The reference heal (`lightcraft/crates/pipeline/src/spots/pinned.rs`, V14) is a frequency split in
// log light: the **source keeps its detail**, a smooth correction carries the **target's tone**, and
// two photographic fixes sit in front of it —
//
//   ① the values that pin the correction to the photo are a **light blur** (σ = 1.5 px) of the ring,
//      so one row of edge noise cannot ripple through the fill;
//   ② the source's finest detail is **scale-matched** to the detail around the spot (median of
//      |log L − blur(log L)|, ratio clamped to [0.5, 2]), so a source whose grain is stronger or
//      weaker than its new surroundings does not land as a flat block.
//
// This build keeps the n ≤ 2 boundary harmonic (the existing `s1_9_heal_stats` fit) as the smooth
// low-frequency carrier instead of a full Poisson solve: the exact membrane is a per-frame solve the
// L-sized pass cannot afford, and `HealBoundaryTests` measures the n ≤ 2 truncation as enough for the
// `cos⁴` falloff. The **high frequency is the source's own** (scaled by ②); only the low frequency
// comes from the destination ring. That split is what removes a textured blemish's visible trace:
// structure and grain cross over from the source, while the surrounding light is the target's.
constant float kDetailSigma = 1.5;
constant int kDetailRadius = 5;
constant float kLogFloor = 1.0 / 4096.0;

static inline float heal_log_luma(float3 c) {
    return log(max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0) + kLogFloor);
}

// A 5 × 5 (3σ) Gaussian at σ = 1.5. One radius for ①'s boundary values and ②'s detail base, so the
// two are on the same scale (the reference's `DETAIL_SIGMA`).
static inline float3 heal_blur_sample(texture2d<float, access::sample> samp, float2 size, float2 q) {
    float3 sum = float3(0.0);
    float wsum = 0.0;
    for (int dy = -kDetailRadius; dy <= kDetailRadius; ++dy) {
        for (int dx = -kDetailRadius; dx <= kDetailRadius; ++dx) {
            float w = exp(-float(dx * dx + dy * dy) / (2.0 * kDetailSigma * kDetailSigma));
            // 808 (F58) — `q` is already a pixel-centre coordinate; the neighbourhood centre is
            // `q + (dx, dy)` itself. The old `+ 0.5` shifted the blur by half a texel diagonally.
            float2 p = q + float2(dx, dy);
            sum += samp.sample(kHealSampler, p / size).rgb * w;
            wsum += w;
        }
    }
    return sum / wsum;
}

// |log L − blur(log L)| at a destination texel.
static inline float heal_fine_read(texture2d<float, access::read> src, float2 size, float2 q) {
    int2 base = int2(round(q));
    float center = heal_log_luma(src.read(uint2(clamp(base, int2(0), int2(size) - 1))).rgb);
    float baseValue = 0.0;
    float wsum = 0.0;
    for (int dy = -kDetailRadius; dy <= kDetailRadius; ++dy) {
        for (int dx = -kDetailRadius; dx <= kDetailRadius; ++dx) {
            float w = exp(-float(dx * dx + dy * dy) / (2.0 * kDetailSigma * kDetailSigma));
            int2 p = clamp(base + int2(dx, dy), int2(0), int2(size) - 1);
            baseValue += heal_log_luma(src.read(uint2(p)).rgb) * w;
            wsum += w;
        }
    }
    return abs(center - baseValue / wsum);
}

static inline float heal_median(thread float *v, int n) {
    for (int i = 1; i < n; ++i) {
        float x = v[i];
        int j = i - 1;
        while (j >= 0 && v[j] > x) { v[j + 1] = v[j]; --j; }
        v[j + 1] = x;
    }
    return n > 0 ? v[n / 2] : 0.0;
}

// 607c ① — the boundary value used by the low-frequency fit: a light blur of the **outside only**
// (`t ≥ 1`), normalized by the same weights (LightCraft's normalized convolution of the edge ratio).
// Blurring symmetrically would average the blemish itself into the boundary for a small spot
// (σ = 1.5 px is a fifth of a 7-px radius), which is exactly the visible-tone error this must avoid.
static inline float3 heal_boundary_diff(texture2d<float, access::read> src,
                                        texture2d<float, access::sample> samp,
                                        float2 size, float2 c, float r, float2 offset, float2 q) {
    float3 sum = float3(0.0);
    float wsum = 0.0;
    int2 base = int2(round(q));
    for (int dy = -kDetailRadius; dy <= kDetailRadius; ++dy) {
        for (int dx = -kDetailRadius; dx <= kDetailRadius; ++dx) {
            int2 p = clamp(base + int2(dx, dy), int2(0), int2(size) - 1);
            float2 pf = float2(p) + 0.5;
            if (length(pf - c) < r) { continue; }
            float w = exp(-float(dx * dx + dy * dy) / (2.0 * kDetailSigma * kDetailSigma));
            sum += (src.read(uint2(p)).rgb
                    - samp.sample(kHealSampler, (pf + offset) / size).rgb) * w;
            wsum += w;
        }
    }
    if (wsum > 0.0) { return sum / wsum; }
    int2 iq = clamp(base, int2(0), int2(size) - 1);
    return src.read(uint2(iq)).rgb - samp.sample(kHealSampler, (q + offset + 0.5) / size).rgb;
}

// MARK: - pass 1: the boundary ring's mean and gradient, per spot

kernel void s1_9_heal_stats(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::sample> samp [[texture(1)]],
                            constant HealSpotU *spots [[buffer(0)]],
                            constant HealParamsU &p [[buffer(1)]],
                            device HealStatU *stats [[buffer(2)]],
                            device float *coef [[buffer(3)]],
                            uint sid [[threadgroup_position_in_grid]],
                            uint lid [[thread_position_in_threadgroup]]) {
    if (int(sid) >= int(p.b.x)) { return; }
    threadgroup float4 dShared[kRingSamples];
    threadgroup float4 eShared[kRingSamples];
    threadgroup float aroundShared[72];
    threadgroup float withinShared[72];
    threadgroup float gShared;

    HealSpotU s = spots[sid];
    float2 c = s.a.xy;
    float r = max(s.a.z, 1e-3);
    float2 size = float2(src.get_width(), src.get_height());
    float2 offset = s.b.xy;

    bool legacy = p.d.y > 0.5;
    // A clone copies the source verbatim; the frequency split (blurred ring + detail gain) is only
    // read by the heal apply, so a clone spot does not pay for it.
    bool frequency = p.d.x > 0.5 && !legacy && s.b.w < 0.5;
    bool legacy607c = p.d.z > 0.5;
    // 616 — the default heal path: frequency on, not the 1792 plane, not the 607c legacy, heal mode
    // only (clone keeps its copy; redeye neutralises its own red channel in apply).
    bool membrane = frequency && !legacy607c;

    // 758 — one threadgroup per spot: the 256 ring samples are computed in parallel (each `lid`
    // evaluates the same k-indexed expression the serial loop used), then thread 0 accumulates the
    // shared samples in the original k order. The reduction order is untouched, so results are
    // bitwise identical to the old one-thread-per-spot kernel.
    if (lid < uint(kRingSamples)) {
        float th = 6.283185307179586 * (float(lid) + 0.5) / float(kRingSamples);
        float2 u = float2(cos(th), sin(th));
        float2 q = c + r * u;
        float3 d;
        if (membrane) {
            // 616 — no +0.5 on either side: both are pixel-centre coordinates through the bilinear
            // sampler `kHealSampler`. `eShared` is the source ring's detail term
            // `S(q+offset) − blur(S)(q+offset)` in apply's exact `heal_blur_sample` coordinates; it
            // lets the rim data carry the detail gain's contribution (`dEff = d − (g−1)·e`).
            float3 s = samp.sample(kHealSampler, (q + offset) / size).rgb;
            d = samp.sample(kHealSampler, q / size).rgb - s;
            eShared[lid] = float4(s - heal_blur_sample(samp, size, q + offset), 0.0);
        } else {
            // The destination sample is a **texel read** (the ring has no sub-texel meaning), the source
            // sample is a bilinear one (its position is `q + offset`, i.e. wherever the user put it).
            int2 iq = clamp(int2(round(q)), int2(0), int2(size) - 1);
            if (frequency) {
                // 607c ① — the edge values are LightCraft V14's light blur (σ = 1.5 px), taken over the
                // outside only so the blemish cannot bias its own boundary.
                d = heal_boundary_diff(src, samp, size, c, r, offset, q);
            } else {
                d = src.read(uint2(iq)).rgb
                  - samp.sample(kHealSampler, (q + offset + 0.5) / size).rgb;
            }
        }
        dShared[lid] = float4(d, 0.0);
    }

    // 607c ② — the detail gain's 144 texel reads, mapped to the original ring-major order:
    // lid 0..71 -> around[ring*24 + a], lid 72..143 -> within[(lid-72) ring*24 + a].
    if (frequency) {
        if (lid < 72) {
            int ring = int(lid) / 24;
            int a = int(lid) % 24;
            float rr = r * (1.15 + 0.4 * float(ring));
            float th = 6.283185307179586 * (float(a) + 0.5) / 24.0;
            float2 q = c + rr * float2(cos(th), sin(th));
            aroundShared[lid] = heal_fine_read(src, size, q);
        } else if (lid >= 72 && lid < 144) {
            int idx = int(lid) - 72;
            int ring = idx / 24;
            int a = idx % 24;
            float rr = r * (0.2 + 0.325 * float(ring));
            float th = 6.283185307179586 * (float(a) + 0.5) / 24.0;
            // Texel reads on both sides: the ratio must compare like with like. Reading the
            // source through the bilinear sampler would low-pass pixel noise and invent a gain
            // > 1 on a flat field (measured: 11.95 vs 8.47 code max error in `HealBoundaryTests`).
            float2 q = c + rr * float2(cos(th), sin(th)) + offset;
            withinShared[idx] = heal_fine_read(src, size, q);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (membrane) {
        // 127-harmonic membrane, parallel across the group. Thread 0 takes the detail gain; then
        // every harmonic n = 1…127 is one thread's fixed-order k = 0…255 sum of
        // `dEff_k = d_k − (g−1)·e_k`. No atomics; outputs are byte-deterministic.
        bool matched = p.b.y >= 0.5;
        if (lid == 0) {
            // 607c ② — the detail gain, unchanged formula (texel reads, median ratio, clamp [0.5, 2]).
            float gain = 1.0;
            const int kDetailSamples = 72;
            thread float around[kDetailSamples];
            thread float within[kDetailSamples];
            for (int i = 0; i < kDetailSamples; ++i) {
                around[i] = aroundShared[i];
                within[i] = withinShared[i];
            }
            float mt = heal_median(around, kDetailSamples);
            float ms = heal_median(within, kDetailSamples);
            if (mt > 0.0 && ms > 0.0) { gain = clamp(mt / ms, 0.5, 2.0); }
            gShared = gain;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float g = gShared;
        float gm1 = g - 1.0;
        device float *base = coef + sid * kCoefStride;
        if (lid == 0) {
            // a₀ = (1/256) Σ dEff in fixed k order.
            float3 sum0 = float3(0.0);
            for (int k = 0; k < kRingSamples; ++k) {
                float3 dEff = dShared[k].xyz - gm1 * eShared[k].xyz;
                sum0 += dEff;
            }
            float3 a0 = sum0 * (1.0 / float(kRingSamples));
            base[0] = matched ? a0.r : 0.0;
            base[kChannelStride] = matched ? a0.g : 0.0;
            base[2 * kChannelStride] = matched ? a0.b : 0.0;
            HealStatU outM;
            outM.c0 = float4(0.0);
            outM.c1 = float4(0.0);
            outM.c2 = float4(0.0);
            outM.d0 = float4(0.0, 0.0, 0.0, g);
            outM.d1 = float4(0.0);
            outM.d2 = float4(0.0);
            stats[sid] = outM;
        } else if (lid <= uint(kHealHarmonics)) {
            // One thread per harmonic n = 1…127: `sumC = Σ dEff cos(nθ_k)`, `sumS = Σ dEff sin(nθ_k)`
            // with θ_k = 2π(k+0.5)/256. cos/sin(nθ_k) is advanced by the exact n·θ rotation per k.
            const float kTwoPi = 6.283185307179586;
            int n = int(lid);
            float fn = float(n);
            float th0 = kTwoPi * 0.5 / float(kRingSamples);
            float dth = kTwoPi / float(kRingSamples);
            float c = cos(fn * th0);
            float s = sin(fn * th0);
            float cs = cos(fn * dth);
            float ss = sin(fn * dth);
            float3 sumC = float3(0.0);
            float3 sumS = float3(0.0);
            for (int k = 0; k < kRingSamples; ++k) {
                float3 dEff = dShared[k].xyz - gm1 * eShared[k].xyz;
                sumC += dEff * c;
                sumS += dEff * s;
                float nc = c * cs - s * ss;
                float ns = s * cs + c * ss;
                c = nc;
                s = ns;
            }
            float scale = 2.0 / float(kRingSamples);
            int ia = 2 * n - 1;
            int ib = 2 * n;
            base[ia] = matched ? sumC.r * scale : 0.0;
            base[ib] = matched ? sumS.r * scale : 0.0;
            base[kChannelStride + ia] = matched ? sumC.g * scale : 0.0;
            base[kChannelStride + ib] = matched ? sumS.g * scale : 0.0;
            base[2 * kChannelStride + ia] = matched ? sumC.b * scale : 0.0;
            base[2 * kChannelStride + ib] = matched ? sumS.b * scale : 0.0;
        }
        return;
    }

    if (lid != 0) { return; }

    float3 sum = float3(0.0);      // Σ d
    float3 sumU = float3(0.0);     // Σ d·u
    float3 sumV = float3(0.0);     // Σ d·v
    // 607 — second harmonic: the n = 2 term of the Poisson integral. `u = cos θ`, `v = sin θ`,
    // so `u² − v² = cos 2θ` and `2uv = sin 2θ` are exactly the boundary basis, and the closed forms
    // below stay diagonal because Σ1 = Σu = Σv = Σ(u²−v²) = Σ(2uv) = 0 and all cross-sums vanish.
    float3 sumUU = float3(0.0);    // Σ d·(u² − v²)
    float3 sumUV = float3(0.0);    // Σ d·(2uv)
    for (int k = 0; k < kRingSamples; ++k) {
        float th = 6.283185307179586 * (float(k) + 0.5) / float(kRingSamples);
        float2 u = float2(cos(th), sin(th));
        float3 d = dShared[k].xyz;
        sum += d;
        sumU += d * u.x;
        sumV += d * u.y;
        sumUU += d * (u.x * u.x - u.y * u.y);
        sumUV += d * (2.0 * u.x * u.y);
    }
    // The closed-form least squares of `[1, u, v, u²−v², 2uv]` over a uniform ring (see the header).
    float3 a0 = sum * (1.0 / float(kRingSamples));
    float3 a1 = sumU * (2.0 / float(kRingSamples));
    float3 b1 = sumV * (2.0 / float(kRingSamples));
    float3 a2 = legacy ? float3(0.0) : sumUU * (2.0 / float(kRingSamples));
    float3 b2 = legacy ? float3(0.0) : sumUV * (2.0 / float(kRingSamples));
    // 607c ② — the source's fine detail is scaled so its median amplitude matches the detail around
    // the spot (LightCraft `detail_gain`: median |log L − blur| in 1.05r…2r outside, within 0.9r of
    // the source, clamp [0.5, 2]). A source with stronger/weaker grain than its new neighbourhood is
    // exactly the 「糊块」 the frequency split alone leaves behind.
    float gain = 1.0;
    if (frequency) {
        const int kDetailSamples = 72;
        thread float around[kDetailSamples];
        thread float within[kDetailSamples];
        for (int i = 0; i < kDetailSamples; ++i) {
            around[i] = aroundShared[i];
            within[i] = withinShared[i];
        }
        float mt = heal_median(around, kDetailSamples);
        float ms = heal_median(within, kDetailSamples);
        if (mt > 0.0 && ms > 0.0) { gain = clamp(mt / ms, 0.5, 2.0); }
    }
    // `boundaryMatch == 0` is the **refutation** hook: the plane is zeroed, i.e. `heal` behaves as a
    // plain copy. `HealTests.testTheRefutationMakesTheBoundaryJumpFail` turns it on and shows the
    // acceptance's 「跳变 ≤ 2 码」 assertion going red — the proof the ring measurement is
    // load-bearing rather than a claim about a feather that ramps to zero anyway.
    if (p.b.y < 0.5) {
        a0 = float3(0.0); a1 = float3(0.0); b1 = float3(0.0);
        a2 = float3(0.0); b2 = float3(0.0);
    }
    HealStatU out;
    out.c0 = float4(a0.r, a1.r, b1.r, 0.0);
    out.c1 = float4(a0.g, a1.g, b1.g, 0.0);
    out.c2 = float4(a0.b, a1.b, b1.b, 0.0);
    // `w` carries the 607c detail gain to the apply pass (d0.w is unused by the harmonic itself).
    out.d0 = float4(a2.r, b2.r, 0.0, gain);
    out.d1 = float4(a2.g, b2.g, 0.0, gain);
    out.d2 = float4(a2.b, b2.b, 0.0, gain);
    stats[sid] = out;
}

// MARK: - pass 2: every source pixel, every spot in order

template <typename SrcTex, typename DstTex>
inline void s1_9_heal_apply_body(SrcTex src,
                                 DstTex dst,
                                 texture2d<float, access::sample> samp,
                                 texture2d<float, access::read> low,
                                 constant HealSpotU *spots,
                                 constant HealParamsU &p,
                                 constant HealStatU *stats,
                                 device const float *coef,
                                 uint2 gid0) {
    // 257 C2 — the only change to this kernel's coordinates: a per-spot dispatch starts at the
    // spot's bbox corner. The whole-source dispatch passes (0, 0), so every line below is the
    // pre-257 line with the same `gid`.
    uint2 gid = gid0 + uint2(uint(round(p.b.z)), uint(round(p.b.w)));
    float4 v = src.read(gid);
    float2 size = float2(src.get_width(), src.get_height());
    float2 local = float2(gid) + 0.5 - p.a.xy;
    int count = int(p.b.x);
    // Letterbox: never healed, never measured. Copied, so the matte is byte-identical.
    if (count == 0 || local.x < 0.0 || local.y < 0.0
        || local.x > p.a.z || local.y > p.a.w) {
        dst.write(v, gid);
        return;
    }

    for (int s = 0; s < count; ++s) {
        HealSpotU spot = spots[s];
        float2 rel = float2(gid) + 0.5 - spot.a.xy;
        float r = max(spot.a.z, 1e-3);
        float t = length(rel) / r;
        if (t >= 1.0) { continue; }

        // 616 — the exact membrane's hard edge (only a test-only feather > 1 still widens it). The
        // 607 3 px cap and the 1792 raw feather are preserved for the legacy paths.
        float feather = spot.a.w;
        bool membrane = p.d.x > 0.5 && p.d.y < 0.5 && p.d.z < 0.5 && spot.b.w < 0.5;
        float band;
        if (p.d.y > 0.5) {
            band = feather;
        } else if (membrane) {
            band = feather > 1.0 ? feather - 1.0 : 0.0;
        } else {
            band = feather > 1.0 ? feather - 1.0 : min(feather, 3.0 / r);
        }
        float w = spot.b.z * (1.0 - heal_smoothstep(1.0 - band, 1.0, t));
        if (w <= 0.0) { continue; }
        // 229 — red-eye is a **gated heal**: the disk decides *how much* of the repair can reach a
        // pixel, and the pixel's own redness decides whether it is a repair at all. Non-red pixels
        // therefore keep their bytes, which is the negative acceptance (a click on skin is a no-op)
        // and the reason the acceptance can demand "outside the circle unchanged".
        bool redeye = spot.b.w > 1.5;
        if (redeye) {
            float soft = max(spot.c.y, 1e-4);
            float redAlpha = heal_smoothstep(spot.c.x - soft, spot.c.x + soft, heal_redness(v.rgb));
            w *= redAlpha;
            if (w <= 0.0) { continue; }
        }

        // The source texel, bilinearly sampled at `p + offset` (clamped at the photograph's edge, which is
        // what a spot whose source runs off the picture means).
        // `q` is already a pixel centre (`gid + 0.5` plus the offset), so the normalized coordinate
        // is `q / size`; an integer offset lands exactly on a texel centre, which is what makes the
        // clone's copy byte-exact rather than merely close.
        float2 q = float2(gid) + 0.5 + spot.b.xy;
        float3 s4 = samp.sample(kHealSampler, q / size).rgb;

        if (redeye) {
            // 808 (F104) — red-eye neutralises the pixel's own red excess instead of adding heal's
            // destination-boundary DC plane (which pulled a uniform-skin ring over the pupil and
            // filled it with skin). Keep G/B and the original darkness; cap R at the larger of them
            // so the result is neutral (`redness <= 0`) and never lifted toward the boundary tone.
            s4 = float3(min(v.r, max(v.g, v.b)), v.g, v.b);
        } else if (spot.b.w < 0.5) {
            bool frequency = (p.d.x > 0.5) && p.d.y < 0.5 && spot.b.w < 0.5;
            HealStatU st = stats[s];
            if (frequency) {
                // 607c ② — LightCraft's detail gain: the source keeps its own detail, but its finest
                // amplitude is matched to the detail around the spot (the scalar is computed once per
                // spot in `s1_9_heal_stats`). This is the step that keeps a textured blemish from
                // landing as a flat block when the source's grain is stronger or weaker than its new
                // surroundings.
                float gain = st.d0.w;
                if (!(gain > 0.0)) { gain = 1.0; }
                if (abs(gain - 1.0) > 1e-3) {
                    float3 base = heal_blur_sample(samp, size, q);
                    s4 += (gain - 1.0) * (s4 - base);
                }
            }
            if (membrane) {
                // 616 — the exact harmonic membrane truncated at n = 127, evaluated from `coef` by
                // the complex recurrence z^n = z^{n−1}·z with z = (rel.x + i·rel.y)/r. Fixed
                // coefficient order; `s * kCoefStride` indexes the per-spot record.
                int base = s * kCoefStride;
                float2 uv = rel / r;
                float pr = 1.0;
                float pi = 0.0;
                float3 P = float3(coef[base], coef[base + kChannelStride],
                                  coef[base + 2 * kChannelStride]);
                for (int n = 1; n <= kHealHarmonics; ++n) {
                    float nr = pr * uv.x - pi * uv.y;
                    float ni = pr * uv.y + pi * uv.x;
                    pr = nr;
                    pi = ni;
                    int ia = base + 2 * n - 1;
                    int ib = base + 2 * n;
                    P.r += coef[ia] * pr + coef[ib] * pi;
                    P.g += coef[ia + kChannelStride] * pr + coef[ib + kChannelStride] * pi;
                    P.b += coef[ia + 2 * kChannelStride] * pr + coef[ib + 2 * kChannelStride] * pi;
                }
                s4 += P;
            } else {
                // Legacy 607 / 607c / 1792 — the n ≤ 2 boundary harmonic from `HealStatU`, unchanged
                // byte for byte. (u, v) is the offset inside the disk in radii.
                float2 uv = rel / r;
                float2 uv2 = float2(uv.x * uv.x - uv.y * uv.y, 2.0 * uv.x * uv.y);
                s4.r += st.c0.x + st.c0.y * uv.x + st.c0.z * uv.y
                      + st.d0.x * uv2.x + st.d0.y * uv2.y;
                s4.g += st.c1.x + st.c1.y * uv.x + st.c1.z * uv.y
                      + st.d1.x * uv2.x + st.d1.y * uv2.y;
                s4.b += st.c2.x + st.c2.y * uv.x + st.c2.z * uv.y
                      + st.d2.x * uv2.x + st.d2.y * uv2.y;
            }
        }

        if (redeye) {
            // 红瞳像素的色相拉回中性（`r ← (g+b)/2`）。The automatic source normally avoids red, but
            // two pupils in one face can put the `2r…4r` band on the other one; this is the last
            // line of defence, and it only fires when the sampled result is itself red.
            if (heal_redness(s4) > spot.c.x) {
                s4.r = 0.5 * (s4.g + s4.b);
            }
        }

        if (w >= 1.0) {
            // A full-strength copy is **the source**, not `mix(dst, src, 1)` — that expression is
            // `dst + (src − dst)` and is not `src` to the last bit. This branch is what makes the
            // clone acceptance a byte-for-byte claim.
            v.rgb = s4;
        } else {
            v.rgb = mix(v.rgb, s4, w);
        }
    }
    dst.write(v, gid);
}

kernel void s1_9_heal_apply(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            texture2d<float, access::sample> samp [[texture(2)]],
                            texture2d<float, access::read> low [[texture(3)]],
                            constant HealSpotU *spots [[buffer(0)]],
                            constant HealParamsU &p [[buffer(1)]],
                            constant HealStatU *stats [[buffer(2)]],
                            device const float *coef [[buffer(3)]],
                            uint2 gid0 [[thread_position_in_grid]]) {
    s1_9_heal_apply_body(src, dst, samp, low, spots, p, stats, coef, gid0);
}

kernel void s1_9_heal_apply_inplace(texture2d<float, access::read_write> io [[texture(0)]],
                                    texture2d<float, access::sample> samp [[texture(2)]],
                                    texture2d<float, access::read> low [[texture(3)]],
                                    constant HealSpotU *spots [[buffer(0)]],
                                    constant HealParamsU &p [[buffer(1)]],
                                    constant HealStatU *stats [[buffer(2)]],
                                    device const float *coef [[buffer(3)]],
                                    uint2 gid0 [[thread_position_in_grid]]) {
    s1_9_heal_apply_body(io, io, samp, low, spots, p, stats, coef, gid0);
}
