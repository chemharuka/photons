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
// 229 — `redeye` is mode 2 and it is **not a third repair**: it is `heal` with `w` gated by the
// destination pixel's display-encoded redness (`heal_redness`), plus a hue pull-to-neutral on a
// source that is itself red. Non-red pixels inside the disk get `w = 0`, which is what keeps the
// skin around a pupil byte-identical. The same redness definition lives in `RedEye.swift`.
//
// `P` is the boundary correction, and it is this build's version of Lightroom's Poisson step:
//
// ### What Poisson would do, and what this does instead
//
// The exact operation is "find the image whose Laplacian equals the source's inside Ω and whose
// values match the destination's on ∂Ω" — solving Δf = Δs on Ω with f|∂Ω = d|∂Ω. The membrane (the
// correction) is then the harmonic function with boundary values `d − s`:
//
//     Δm = 0 on Ω,   m|∂Ω = (d − s)|∂Ω,   f = s + m.
//
// On a disk, the exact solution of the Dirichlet problem is a **Poisson integral** (a full circle of
// boundary values, every one of them weighted by the Poisson kernel). Solving it needs a solve, and
// a solve needs iterations or a spectral basis — which is not what an L-sized task should put in a
// per-frame pass.
//
// This is the **second-order truncation** of that integral (607 — was first-order before). Expand
// the boundary data in Fourier series on the rim, `d − s = a₀ + Σ (aₙ cos nθ + bₙ sin nθ)`, and the
// harmonic extension of each term inside the disk is `rⁿ` times the same angular function (the
// Poisson kernel's own Taylor series: `P(r, θ−φ) = 1 + 2Σ rⁿ cos n(θ−φ)`). So
//
//     m(r, θ) = a₀ + Σ rⁿ (aₙ cos nθ + bₙ sin nθ),
//
// and this pass keeps **n ≤ 2**:
//
//     m(u, v) = a₀ + a₁·u + b₁·v + a₂·(u² − v²) + b₂·(2uv)     (u, v) = (q − c)/R,  |(u,v)| ≤ 1
//
// which is an affine **plane** plus the rim's second harmonic: the boundary's mean, its gradient and
// its cos 2θ / sin 2θ content. The dropped terms are the rim's third and higher harmonics, scaled by
// `rⁿ`:
//
//     |error| ≤ Σ_{n≥3} rⁿ √(aₙ² + bₙ²) ≤ r³ · max|d − s| · (2/π)  (Cauchy–Schwarz on the series)
//
// i.e. **the correction is exact for a quadratic light difference** and wrong by at most `r³` times
// the rim's third-order curvature content. The 607 real-photo fixture is where this matters: the
// first-order fit left a visible tone step on a curved falloff (`HealBrush607RealPhotoTests`), and
// the second harmonic is the smallest term that follows it.
//
// ### Where the coefficients come from
//
// They are a **least-squares fit of `d − s` over the rim ring**, not a single mean. Sampling the ring
// at `N = 256` equally spaced angles makes the normal equations of the fit
// `[1, u, v, u²−v², 2uv]` collapse to a diagonal (`Σ1 = Σu = Σv = Σ(u²−v²) = Σ(2uv) = 0`,
// `Σu² = Σv² = N/2`, `Σ(u²−v²)² = Σ(2uv)² = N/2`), so the fit has a closed form:
//
//     a₀ = (1/N) Σₖ (dₖ − sₖ)
//     a₁ = (2/N) Σₖ (dₖ − sₖ)·uₖ
//     b₁ = (2/N) Σₖ (dₖ − sₖ)·vₖ
//     a₂ = (2/N) Σₖ (dₖ − sₖ)·(uₖ² − vₖ²)
//     b₂ = (2/N) Σₖ (dₖ − sₖ)·(2uₖvₖ)
//
// One reduce over 256 texels per spot per channel, done once per frame by `s1_9_heal_stats` into a
// 6×float4 record (`HealStatU`), and read by every pixel of the apply pass. **No atomics, no
// order-dependent accumulation**: the ring is walked in a fixed order by one thread, so two renders
// of the same document produce the same bytes (the determinism contract every stage here has).
//
// ## 607c — the LightCraft (MIT) frequency split
//
// `lightcraft/crates/pipeline/src/spots/pinned.rs` (V14) keeps the **source's detail** and takes the
// **destination's tone** from the spot's edge. This pass does the same split in the form the existing
// kernel can afford:
//
//     out = source + (gain − 1)·(source − blur(source)) + P(q)
//
// `P` is the smooth low-frequency carrier (the n ≤ 2 boundary harmonic above), and `gain` is the
// per-spot scale of the source's fine detail. Two details are the reference's own:
//
// ① **the boundary values are a light blur** (σ = 1.5 px) of the **outside only** — a normalized
//    convolution of `target − source`. Blurring symmetrically would average the blemish into its own
//    boundary for a small spot (σ = 1.5 px is a fifth of a 7-px radius), which is the visible tone
//    error this fix exists to remove.
// ② **detail gain** (`HealStatU.d0.w`): the median `|log L − blur(log L)|` in the annulus
//    `1.05r…2r` outside the spot over the same inside the source, clamped to `[0.5, 2]`. A source
//    whose grain is stronger or weaker than its new surroundings lands as a flat block without it.
//    Both sides are measured with texel reads (not the bilinear sampler) so pixel noise cannot invent
//    a gain on a flat field.
//
// The exact membrane fill is a per-frame Poisson solve; the n ≤ 2 harmonic is this build's
// truncation of it, measured as enough for the `cos⁴` falloff in `HealBoundaryTests`.
//
// ## The blend
//
// `t = |q − c| / R`, and
//
//     band = min(feather, 3 px / R)
//     w    = opacity · (1 − smoothstep(1 − band, 1, t))     0 ≤ t < 1;  else 0
//
// so `w = 1` for `t ≤ 1 − band` (full coverage) and `w = 0` **at the rim** — the destination is
// untouched on ∂Ω by construction, which is what keeps the seam C⁰ even when the correction is
// imperfect. `feather = 0` is the hard edge: `w = 1` everywhere inside, `w = 0` outside, and then
// the rim's continuity is the correction's own doing — which is why `HealTests` measures the
// boundary jump with `feather = 0`: with a feather the measurement would be a tautology about the
// ramp instead of a claim about the arithmetic.
//
// **607 — the 3 px cap.** `feather` is a fraction of the radius, and the shipped 0.35 turned into a
// 35 %-of-the-spot transition. On a spot only a little larger than the blemish, that left the
// blemish itself visible inside the ramp (「修复后还是能明显看出来」). The cap keeps a short seam
// transition (C⁰ at the rim, and wide enough for the bilinear sampler) while the full-strength copy
// reaches the blemish. A spot smaller than ~9 px keeps its document feather — `3 px / R` is already
// larger than 0.35 there. `feather = 0` stays the hard edge, and a test-only `feather > 1` spelling
// restores the pre-607 wide ramp (the reverse gate).
//
// **607c — the true old baseline.** `HealParamsU.d.y` (set when the frequency split is off, or by
// the test-only `RenderOptions.healLegacy1792`) runs the exact `1792ae6a` arithmetic: `band =
// feather` (no 3 px cap), `n ≤ 1` (the n = 2 fields are zero), no detail gain. The six-cell
// `HealBrush607RealPhotoTests` renders its old arm through this branch, so the comparison is against
// the old kernel rather than a later build wearing its name.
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
    // 607c: x = frequency separation (1) / pre-607c plane (0); y = the **test-only** 1792ae6a
    // arithmetic (n ≤ 1, raw feather, no frequency split); zw unused.
    float4 d;
};

/// The fitted correction, one record per spot. `cN` = (a₀, a₁, b₁, 0) for channel N (R, G, B);
/// `dN` = (a₂, b₂, 0, gain), the 607 second-harmonic terms and the 607c detail gain.
struct HealStatU {
    float4 c0;
    float4 c1;
    float4 c2;
    float4 d0;
    float4 d1;
    float4 d2;
};

constant int kRingSamples = 256;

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
            float2 p = q + float2(dx, dy) + 0.5;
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
                            uint sid [[thread_position_in_grid]]) {
    if (int(sid) >= int(p.b.x)) { return; }
    HealSpotU s = spots[sid];
    float2 c = s.a.xy;
    float r = max(s.a.z, 1e-3);
    float2 size = float2(src.get_width(), src.get_height());
    float2 offset = s.b.xy;

    bool legacy = p.d.y > 0.5;
    // A clone copies the source verbatim; the frequency split (blurred ring + detail gain) is only
    // read by the heal/redeye apply, so a clone spot does not pay for it.
    bool frequency = p.d.x > 0.5 && !legacy && s.b.w < 0.5;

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
        float2 q = c + r * u;
        // The destination sample is a **texel read** (the ring has no sub-texel meaning), the source
        // sample is a bilinear one (its position is `q + offset`, i.e. wherever the user put it).
        int2 iq = clamp(int2(round(q)), int2(0), int2(size) - 1);
        float3 d;
        if (frequency) {
            // 607c ① — the edge values are LightCraft V14's light blur (σ = 1.5 px), taken over the
            // outside only so the blemish cannot bias its own boundary.
            d = heal_boundary_diff(src, samp, size, c, r, offset, q);
        } else {
            d = src.read(uint2(iq)).rgb
              - samp.sample(kHealSampler, (q + offset + 0.5) / size).rgb;
        }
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
        int na = 0;
        for (int ring = 0; ring < 3; ++ring) {
            float rr = r * (1.15 + 0.4 * float(ring));
            for (int a = 0; a < 24; ++a) {
                float th = 6.283185307179586 * (float(a) + 0.5) / 24.0;
                float2 q = c + rr * float2(cos(th), sin(th));
                around[na++] = heal_fine_read(src, size, q);
            }
        }
        int nw = 0;
        for (int ring = 0; ring < 3; ++ring) {
            float rr = r * (0.2 + 0.325 * float(ring));
            for (int a = 0; a < 24; ++a) {
                float th = 6.283185307179586 * (float(a) + 0.5) / 24.0;
                // Texel reads on both sides: the ratio must compare like with like. Reading the
                // source through the bilinear sampler would low-pass pixel noise and invent a gain
                // > 1 on a flat field (measured: 11.95 vs 8.47 code max error in `HealBoundaryTests`).
                float2 q = c + rr * float2(cos(th), sin(th)) + offset;
                within[nw++] = heal_fine_read(src, size, q);
            }
        }
        float mt = heal_median(around, na);
        float ms = heal_median(within, nw);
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

kernel void s1_9_heal_apply(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            texture2d<float, access::sample> samp [[texture(2)]],
                            texture2d<float, access::read> low [[texture(3)]],
                            constant HealSpotU *spots [[buffer(0)]],
                            constant HealParamsU &p [[buffer(1)]],
                            constant HealStatU *stats [[buffer(2)]],
                            uint2 gid0 [[thread_position_in_grid]]) {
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

        // 607 — the 3 px cap, except under the test-only 1792ae6a arithmetic (`p.d.y`), where the
        // document feather is the ramp itself and the pre-607 wide transition must really return.
        float feather = spot.a.w;
        float band = p.d.y > 0.5
            ? feather
            : (feather > 1.0 ? feather - 1.0 : min(feather, 3.0 / r));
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

        if (spot.b.w < 0.5 || redeye) {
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
            // The smooth low frequency is the n ≤ 2 boundary harmonic (607), fitted on the blurred
            // ring under 607c. (u, v) is the offset **inside the disk**, in radii, so the carrier
            // reproduces the rim's own mean, gradient and cos 2θ / sin 2θ content where the blend
            // hands over. The 1792ae6a test path writes zeros for the n = 2 fields, which is exactly
            // that commit's `[1, u, v]` plane.
            float2 uv = rel / r;
            float2 uv2 = float2(uv.x * uv.x - uv.y * uv.y, 2.0 * uv.x * uv.y);
            s4.r += st.c0.x + st.c0.y * uv.x + st.c0.z * uv.y
                  + st.d0.x * uv2.x + st.d0.y * uv2.y;
            s4.g += st.c1.x + st.c1.y * uv.x + st.c1.z * uv.y
                  + st.d1.x * uv2.x + st.d1.y * uv2.y;
            s4.b += st.c2.x + st.c2.y * uv.x + st.c2.z * uv.y
                  + st.d2.x * uv2.x + st.d2.y * uv2.y;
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
