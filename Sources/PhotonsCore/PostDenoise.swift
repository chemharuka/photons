import Foundation
import Metal

/// 566-A — the scene-linear multi-scale denoiser that replaced S3.9's joint-bilateral NR branch.
///
/// The operator runs on the **decoded source buffer** (before S0), so every zoom and every window
/// samples the same denoised picture (566-A §12), and the strength controls are **output mixes**,
/// not the Wiener threshold (566-A §13):
///
/// ```
/// out = in + amount/100 · (denoised − in)      // per axis, amount ∈ 0…100
/// ```
///
/// 566-A §24 — the buffer handed in is the decoder's own picture **with `light.blackOffset` already
/// added** (`s1_4_black_offset.metal`), so the all-negative band CIRAWFilter produces for deep
/// shadow enters the histogram and the filters instead of being clamped to 0 at `sqrt(max(y, 0))`.
/// The offset is not this operator's business: it neither knows nor re-adds it.
///
/// 566-A §25 — every channel is allowed to be negative and no stage of this operator clamps a
/// **pixel** to 0. CIRAWFilter emits linear sRGB, so a saturated colour outside that gamut has a
/// negative channel while its luma is still positive (546: 3.0 % of the frame). Clamping the RGB
/// triple before `K/M` (and again when rebuilding it) threw that gamut information away; the
/// variance-stabilised luma transform is now the odd extension `f(y) = sign(y)·√|y|` (inverse
/// `f⁻¹(v) = sign(v)·v²`), so a negative luma (the shadow band) is filtered rather than flattened.
/// Only mask/weight/threshold values are still clamped, never a pixel.
///
/// §17/§18/§19/§20 — the luma path is:
///
///   1. one **edge-band bilateral** (`r = 4`, `σs = 4 px`, `σr = 2.5·σ√y`) on the **raw** luma, in the
///      variance-stabilised `√y` domain. It averages along a step rather than across it, and it is
///      only blended in inside the soft 6-px dilation of the frame's strong edges (`|∇y| ≥ max(p97,
///      5σ)`), so flat fields and fine texture never pay for it. Running it in linear `y` at 2.5σ
///      was the §20 defect: in the bright half 2.5σ is only a fraction of the local shot noise, so
///      the band barely moved. `√y` makes the same threshold mean the same thing everywhere. The
///      step line itself (`|∇y| ≥ 1.5·t`, fully at `3·t`, with `t` the p97 threshold) is handed back
///      to the Wiener reconstruction (566-A §21): a step's 10–90 % rise must not be averaged, and
///      the band's grain lives a few pixels away, which is where the acceptance measures it;
///   2. three full-resolution à-trous B3 levels (steps 1 / 2 / 4) of that bilateral output, each
///      detail shrunk by its own Wiener weight `w = d²/(d² + (kY·σY·2^(i/2))²)`. Nothing is skipped
///      at an edge: the weight is continuous, and a quarter-resolution **fraction-above-1.2σ** map
///      pushes `w` back to 1 on busy texture (a lone step does not fill a cell; texture does);
///   3. the reconstruction is `smoothC + Σ w·d` outside the band and a **half-and-half** blend of the
///      bilateral and that reconstruction inside it (566-A §22: the band keeps half of the Wiener
///      output so the bilateral's own halo cannot take over the texture beside a step). The
///      three-level Wiener mixes the two sides of a step across its coarse support and would widen
///      it by up to 8 px, while the bilateral averages along the step. The soft mask makes the
///      hand-off continuous.
///
/// The base operator (both axes at 100 %) is calibrated so the real frames' flat grain falls
/// 45–55 %; the slider is the linear mix, so 0 is the byte-for-byte pre-566 frame and 25/50/75 are
/// evenly spaced between it and that strength.
///
/// Chroma uses one **joint vector** weight (566-A §11): `c = |(K, M)|`, `w = c²/(c² + (kC·σc·2^(i/2))²)`
/// applied to both components, so the K/M ratio — and therefore the hue — is preserved exactly.
///
/// 566-A §27 — the luma definition follows the buffer's primaries. §26 moved the exit matrix
/// (`075`, decoded linear sRGB → working Rec.2020) to *before* this operator, so the planes are
/// Rec.2020 triples; `y` is therefore `c_working · rgb` and the recombination inverts **that** pair
/// (`G = y − w_r·K − w_b·M`), with the three weights passed in from
/// `ColorPrimaries.working.luminanceWeights` — never a hard-coded Rec.709 triple. The mismatch cost a
/// saturated colour up to ~5 % of its luma weight, which showed up as "the same local contrast is
/// denoised more on a coloured line than on a grey one"; neutral content is unchanged either way.
///
/// 566-A §28 — one more guard on the luma path: a **structure gate** that raises the Wiener weight
/// to 1 wherever the pixel is a ridge (`min(pair) − centre > 2…4 σ` along one axis, ±1 and ±2 px).
/// A thin dark line is the case the Wiener cannot see: its level-0 coefficient is far above the
/// threshold (so `w ≈ 1` there) while its level-1/2 coefficients are not — the shrink then lifts the
/// line toward the background, i.e. "the black line turns grey". The gate is applied at **every**
/// level and costs one extra pass; it leaves grain alone (noise rarely beats both neighbours by 2 σ)
/// and it is sign-invariant, unlike any mean-of-the-detail statistic: a 1-px ridge's detail
/// coefficient changes sign across the ridge, so `|box(d)| / box(|d|)` reads ~0.1 on exactly the
/// structure it is supposed to find (measured).
///
/// Data flow (`y = w·rgb`, `K = R − G`, `M = B − G`, `w` the working primaries' weights):
///
///   1. write the three signed planes, one MAD histogram per plane (plus one for `f(y)`);
///   2. one global σ per plane from `median(|∂|) / 0.6745 / √2`;
///   3. luma: the masked edge-band bilateral on the raw planes, then three Wiener levels;
///   4. chroma: three full-resolution à-trous levels with the joint vector weight;
///   5. recombine with Rec709 (`G = y − 0.2126K − 0.0722M`), no gamut clamp (§25).
///
/// Robustness: when no enabled axis has a σ at or above `1e-6` (an extremely dark frame, e.g.
/// L1030479) the finish pass copies the source back verbatim — no division, no NaN, no "collapse to
/// black". A disabled axis passes through unchanged (`amount = 0` in the mix).
///
/// The base result (both axes at 100 %) is independent of the two amounts, so the graph caches it
/// once per `(identity, tuningVersion)` and turns every slider tick into one pointwise mix. At the
/// explicit 0/0 pair the caller never allocates or encodes any of this.
enum PostDenoise {

    /// 566-A — the operator generation. Any change that moves a pixel of the S1.5 result must bump
    /// this, because the graph's source-sized result cache is keyed by it: a cached texture from a
    /// previous arithmetic must never answer a request written by this one.
    ///
    /// 12 — 566-A §27: `y` is now the **working primaries'** luma (`0.2627/0.6780/0.0593` on the
    /// Rec.2020 buffer §26 produces) instead of Rec.709's triple. Every document with a non-zero
    /// amount moves a few pixels on saturated content.
    ///
    /// 13 — 566-A §28: the level-0 structure gate (see `gmw_luma_detail`). Every document with a
    /// non-zero luma amount moves pixels; the flat-grain calibration is unchanged because grain has
    /// no coherence.
    static let tuningVersion = 13

    /// ── parameters, mirrored byte for byte by the shader below ─────────────────────────────────
    private struct Params {
        var size: SIMD4<Int32>   // w, h, quarter w, quarter h
        var cfg: SIMD4<Float>    // kY, kC, add-to-accumulator flag, level index
        var dim: SIMD4<Int32>    // à-trous step, sample count, bilateral radius, spare
        var f: SIMD4<Float>      // luma enabled, chroma enabled, luma amount, chroma amount
        var tex: SIMD4<Float>    // texture-protection lo/hi for the Wiener weight
        var xtra: SIMD4<Float>   // bilateral range σ multiplier, edge threshold σ multiple, band α
        var yw: SIMD4<Float>     // §27 — working luma weights (r, g, b), w spare
        var gate: SIMD4<Float>   // §28 — coherence knee lo/hi, magnitude knee lo/hi
    }

    /// 566-A §27 — the luma weights of the buffer the operator reads. §26 puts the exit matrix in
    /// front of S1.5, so that buffer is in `ColorPrimaries.working`; one source of truth, no literal
    /// triple in the shader.
    private static let lumaWeights: SIMD4<Float> = {
        let w = ColorPrimaries.working.luminanceWeights
        return SIMD4(Float(w.x), Float(w.y), Float(w.z), 0)
    }()

    private struct Stats {
        var s: SIMD4<Float>      // σY, σK, σM, active
        var g: SIMD4<Float>      // edge p97 |∇y|, 0, 0, 0
    }

    private static let histBins = 2048

    /// One compile per process, the same discipline `KernelLibrary` follows for the bundled files.
    private static let lock = NSLock()
    private static var libraries: [String: MTLLibrary] = [:]
    private static var pipelines: [String: MTLComputePipelineState] = [:]

    private static func pipeline(_ name: String, device: MTLDevice) throws -> MTLComputePipelineState {
        let key = "dev\(device.registryID)|\(name)"
        lock.lock()
        defer { lock.unlock() }
        if let p = pipelines[key] { return p }
        let libKey = "dev\(device.registryID)"
        let library: MTLLibrary
        if let l = libraries[libKey] {
            library = l
        } else {
            do {
                library = try device.makeLibrary(source: source, options: nil)
            } catch {
                throw RenderError.kernelCompileFailed("post_denoise", error.localizedDescription)
            }
            libraries[libKey] = library
        }
        guard let fn = library.makeFunction(name: name) else {
            throw RenderError.missingKernelFunction("post_denoise", name)
        }
        do {
            let p = try device.makeComputePipelineState(function: fn)
            pipelines[key] = p
            return p
        } catch {
            throw RenderError.pipelineFailed("post_denoise", error.localizedDescription)
        }
    }

    private static func dispatch(_ enc: MTLComputeCommandEncoder, _ p: MTLComputePipelineState,
                                 width: Int, height: Int) {
        let threads = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: max(1, (width + 15) / 16),
                             height: max(1, (height + 15) / 16), depth: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
    }

    /// Encode the whole S1.5 chain at the operator's fixed strength. `amount` is only the final mix,
    /// so both axes are always computed here and `mix` can reuse this texture for any slider pair.
    static func encodeBase(cb: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture,
                           scratch: (String, Int, Int, MTLPixelFormat) throws -> MTLTexture,
                           isCancelled: @Sendable () -> Bool = { false }) throws {
        try encode(cb: cb, source: source, destination: destination,
                   lumaNR: 100, chromaNR: 100, scratch: scratch,
                   isCancelled: isCancelled)
    }

    /// 566-A §13 — one pointwise pass: `out = in + amount·(base − in)` in the `(y, K, M)` domain.
    /// This is exact for every amount because the operator's output is fixed; it is what makes the
    /// slider continuous and makes a drag cost one pass instead of the whole chain.
    static func mix(cb: MTLCommandBuffer, source: MTLTexture, base: MTLTexture,
                    destination: MTLTexture, lumaNR: Double, chromaNR: Double,
                    isCancelled: @Sendable () -> Bool = { false }) throws {
        let w = destination.width, h = destination.height
        if w <= 0 || h <= 0 { return }
        if isCancelled() { throw CancellationError() }
        var p = Params(size: SIMD4(Int32(w), Int32(h), 0, 0),
                       cfg: SIMD4(1, 1, 0, 0),
                       dim: SIMD4(1, 1, 1, 0),
                       f: SIMD4(1, 1, amount(lumaNR), amount(chromaNR)),
                       tex: SIMD4(0.55, 0.65, 0, 0),
                       xtra: SIMD4(2.5, 5.0, 0.5, 0),
                       yw: lumaWeights,
                       gate: SIMD4(0, 0, 0, 0))
        let pso = try pipeline("gmw_mix", device: source.device)
        guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e.setComputePipelineState(pso)
        e.setTexture(source, index: 0)
        e.setTexture(base, index: 1)
        e.setTexture(destination, index: 2)
        e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(e, pso, width: w, height: h)
        e.endEncoding()
    }

    /// Encode the whole S1.5 stage into `cb`. `scratch` is the graph's texture pool; the dependency
    /// is a closure so the graph keeps ownership of the allocation policy.
    static func encode(cb: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture,
                       lumaNR: Double, chromaNR: Double,
                       scratch: (String, Int, Int, MTLPixelFormat) throws -> MTLTexture,
                       isCancelled: @Sendable () -> Bool = { false }) throws {
        let device = source.device
        let w = destination.width, h = destination.height
        if w <= 0 || h <= 0 { return }
        if isCancelled() { throw CancellationError() }
        let qw = max(1, w / 4), qh = max(1, h / 4)
        // The MAD median needs ~1 M samples on any frame size; denser sampling only spends atomics.
        let stride = max(1, min(8, min(w, h) / 256))
        // Exact number of lattice points the shader's `x % stride == stride/2` test visits.
        let nx = stride == 1 ? w : max(0, (w - 1 - stride / 2) / stride + 1)
        let ny = stride == 1 ? h : max(0, (h - 1 - stride / 2) / stride + 1)
        let samples = max(1, nx * ny)

        // §19 calibration — the fixed operator's flat-grain reduction. `kY` puts the noise detail of
        // a three-level à-trous reconstruction at `w ≈ 0.5`, i.e. the base frame keeps 45–55 % of its
        // flat grain; the 50 slider then lands at 22–30 %. The edge-band bilateral is stronger (it may
        // use larger range weights) but only inside the mask.
        //
        // §25 — the luma σ is now the **signed** MAD, so the deep-shadow half no longer contributes
        // zero differences (the old `max(y, 0)` histogram under-counted it by 12–20 % on 546/946).
        // The "is this gradient noise?" texture gate below was calibrated as `1.2·σ_clamped`, so it
        // rescales itself by the measured negative-luma fraction (`1.2 → 1.0`): without that, 546's
        // texture-protection map shrinks by ~10 pp and real texture is eaten (§25 acceptance: no
        // metric may regress). `kY` is unchanged — its calibration is about the detail weight, and
        // 1.10 still puts the flat grain at the §19 target.
        let kY: Float = 1.10
        let kC: Float = 4.8
        let amountY = Float(amount(lumaNR))
        let amountC = Float(amount(chromaNR))
        let lumaOn: Float = amountY > 0 ? 1 : 0
        let chromaOn: Float = amountC > 0 ? 1 : 0

        // ── buffers ────────────────────────────────────────────────────────────────────────────
        guard let hist = device.makeBuffer(length: histBins * 5 * MemoryLayout<UInt32>.stride,
                                           options: .storageModePrivate),
              let histG = device.makeBuffer(length: histBins * MemoryLayout<UInt32>.stride,
                                            options: .storageModePrivate),
              let stats = device.makeBuffer(length: MemoryLayout<Stats>.stride,
                                            options: .storageModePrivate) else {
            throw RenderError.allocationFailed("gmw-histograms")
        }
        guard let blit = cb.makeBlitCommandEncoder() else { throw RenderError.commandBufferFailed }
        blit.fill(buffer: hist, range: 0..<hist.length, value: 0)
        blit.fill(buffer: histG, range: 0..<histG.length, value: 0)
        blit.fill(buffer: stats, range: 0..<stats.length, value: 0)
        blit.endEncoding()

        // 566-A §22 — the fixed operator. There is no runtime knob: every parameter comes from this
        // table (and the two `amount`s), never from the environment. `bandAlpha = 0.5` keeps half of
        // the Wiener output inside the edge band; `σr = 2.5·σ√y` is the pre-measured bilateral range.
        let bandAlpha: Float = 0.5
        var p = Params(size: SIMD4(Int32(w), Int32(h), Int32(qw), Int32(qh)),
                       cfg: SIMD4(kY, kC, 0, 0),
                       dim: SIMD4(1, Int32(samples), 4, 0),
                       f: SIMD4(lumaOn, chromaOn, amountY, amountC),
                       tex: SIMD4(0.55, 0.65, 0, 0),
                       xtra: SIMD4(2.5, 5.0, bandAlpha, 0),
                       yw: lumaWeights,
                       gate: SIMD4(2.0, 4.0, 0, 0))

        func run(_ name: String, _ configure: (MTLComputeCommandEncoder) -> Void,
                 width: Int, height: Int) throws {
            let pso = try pipeline(name, device: device)
            guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            e.setComputePipelineState(pso)
            configure(e)
            dispatch(e, pso, width: width, height: height)
            e.endEncoding()
        }

        // ── 1 · full-resolution planes + σ histograms ─────────────────────────────────────────
        let planes = try scratch("gmw-planes", w, h, .rgba16Float)
        try run("gmw_prepare", { e in
            e.setTexture(source, index: 0)
            e.setTexture(planes, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(hist, offset: 0, index: 1)
        }, width: w, height: h)

        // ── 2 · σ from the MAD histograms ──────────────────────────────────────────────────────
        let sigma = try pipeline("gmw_sigma", device: device)
        guard let es = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        es.setComputePipelineState(sigma)
        es.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        es.setBuffer(hist, offset: 0, index: 1)
        es.setBuffer(stats, offset: 0, index: 2)
        es.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        es.endEncoding()

        // ── 3 · the edge-band mask: |∇y| ≥ p97, dilated 6 px, softened ───────────────────────
        let grad = try scratch("gmw-grad", w, h, .r16Float)
        try run("gmw_grad_hist", { e in
            e.setTexture(planes, index: 0)
            e.setTexture(grad, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(histG, offset: 0, index: 1)
        }, width: w, height: h)

        let edgeReduce = try pipeline("gmw_edge_reduce", device: device)
        guard let er = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        er.setComputePipelineState(edgeReduce)
        er.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        er.setBuffer(histG, offset: 0, index: 1)
        er.setBuffer(stats, offset: 0, index: 2)
        er.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        er.endEncoding()

        let maskH = try scratch("gmw-mask-h", w, h, .r16Float)
        let maskV = try scratch("gmw-mask-v", w, h, .r16Float)
        let maskS = try scratch("gmw-mask-soft", w, h, .r16Float)
        let mask = try scratch("gmw-mask", w, h, .r16Float)
        try run("gmw_edge_max_h", { e in
            e.setTexture(grad, index: 0)
            e.setTexture(maskH, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)
        try run("gmw_edge_max_v", { e in
            e.setTexture(maskH, index: 0)
            e.setTexture(maskV, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: w, height: h)
        p.dim.z = 1
        try run("gmw_mask_blur_h", { e in
            e.setTexture(maskV, index: 0)
            e.setTexture(maskS, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: w, height: h)
        try run("gmw_mask_blur_v", { e in
            e.setTexture(maskS, index: 0)
            e.setTexture(mask, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: w, height: h)

        // ── 3b · the texture protection map (566-A §18's `texture ≥96 %`) ─────────────────────
        // A strong step puts one 1–2 px line of high gradient in a 4×4 cell; real texture fills most
        // of the cell. The **fraction of pixels above 1.2σ** therefore separates "edge" (denoise the
        // band) from "busy texture" (keep it). 3σ was too high: a 4-px checker's own step is only
        // ~2σ, and the whole texture map read zero. One quarter-resolution map, blurred, samples
        // back at full resolution.
        let texQ = try scratch("gmw-tex-q", qw, qh, .r16Float)
        let texQ1 = try scratch("gmw-tex-q1", qw, qh, .r16Float)
        let texture = try scratch("gmw-tex", qw, qh, .r16Float)
        try run("gmw_texture_quarter", { e in
            e.setTexture(grad, index: 0)
            e.setTexture(texQ, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: qw, height: qh)
        try run("gmw_tex_blur_h", { e in
            e.setTexture(texQ, index: 0)
            e.setTexture(texQ1, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)
        try run("gmw_tex_blur_v", { e in
            e.setTexture(texQ1, index: 0)
            e.setTexture(texture, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)

        // ── 4 · luma: the **raw** luma goes through the masked bilateral first, then the three
        //        Wiener levels. Applying the bilateral to the already-shrunk Wiener result would
        //        range-reject the remaining structure and average almost nothing (§20); on the raw
        //        picture the same-side neighbourhood is grain, which is exactly what it should eat.
        let bilateral = try scratch("gmw-luma-bilateral", w, h, .r16Float)
        p.dim.z = 4
        try run("gmw_luma_bilateral", { e in
            e.setTexture(planes, index: 0)
            e.setTexture(mask, index: 1)
            e.setTexture(bilateral, index: 2)
            e.setTexture(grad, index: 3)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)

        let smoothA = try scratch("gmw-luma-c1", w, h, .r16Float)
        let smoothB = try scratch("gmw-luma-c2", w, h, .r16Float)
        let smoothC = try scratch("gmw-luma-c3", w, h, .r16Float)
        let horizontal = try scratch("gmw-luma-h", w, h, .r16Float)
        let laccA = try scratch("gmw-luma-acc-a", w, h, .r16Float)
        let laccB = try scratch("gmw-luma-acc-b", w, h, .r16Float)

        let levels: [(cur: MTLTexture, smooth: MTLTexture, accIn: MTLTexture,
                      accOut: MTLTexture, step: Int32, add: Float, index: Float)] = [
            (bilateral, smoothA, laccA, laccB, 1, 0, 0),
            (smoothA, smoothB, laccB, laccA, 2, 1, 1),
            (smoothB, smoothC, laccA, laccB, 4, 1, 2),
        ]
        // 566-A §28 — the three smooths are the à-trous chain and do not depend on the details, so
        // they run first; that leaves `smoothA` on the table for the **level-0 structure gate**
        // below, which needs the finest detail `bilateral − smoothA` before any of it is shrunk.
        for level in levels {
            // 601 — one à-trous level is tens of milliseconds; this is the finest checkpoint the
            // Swift side owns. A cancel here leaves the caller's command buffer uncommitted.
            if isCancelled() { throw CancellationError() }
            p.dim.z = level.step
            try run("gmw_b3_h", { e in
                e.setTexture(level.cur, index: 0)
                e.setTexture(horizontal, index: 1)
                e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            }, width: w, height: h)
            try run("gmw_b3_v", { e in
                e.setTexture(horizontal, index: 0)
                e.setTexture(level.smooth, index: 1)
                e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            }, width: w, height: h)
        }

        // ── 4b · the structure gate (566-A §28) ───────────────────────────────────────────────
        // A pixel that is darker (or brighter) than BOTH of its neighbours along one axis, by more
        // than a couple of σ, is a line — not grain. That is the one thing a Wiener weight cannot
        // see: a 1-px dark ridge has a LARGE detail coefficient at level 0 (so `w ≈ 1` there) and
        // small ones at levels 1/2, where the shrink eats it; its own coefficient also changes sign
        // across the ridge, so any mean-of-the-detail statistic cancels (measured: `|box(d)| /
        // box(|d|)` reads 0.1 on a 1-px line). The min-of-a-neighbour-pair test is sign-invariant and
        // needs one pass. It is applied at **every** level, because the ridge's coarse coefficients
        // are the same structure: gating only level 0 changed nothing on a 1-px line (measured:
        // 97.0 → 97.0 %), gating all three gives 98.8 % at the same flat-grain reduction.
        let gate = try scratch("gmw-gate", w, h, .r16Float)
        try run("gmw_gate", { e in
            e.setTexture(bilateral, index: 0)
            e.setTexture(gate, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)

        for level in levels {
            if isCancelled() { throw CancellationError() }
            p.cfg.z = level.add
            p.cfg.w = level.index
            try run("gmw_luma_detail", { e in
                e.setTexture(level.cur, index: 0)
                e.setTexture(level.smooth, index: 1)
                e.setTexture(level.accIn, index: 2)
                e.setTexture(level.accOut, index: 3)
                e.setTexture(texture, index: 4)
                e.setTexture(gate, index: 5)
                e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
                e.setBuffer(stats, offset: 0, index: 1)
            }, width: w, height: h)
        }
        p.cfg.z = 0
        p.cfg.w = 0

        // ── 5 · chroma: three full-resolution à-trous levels, one joint vector weight ──────────
        //   level 0: cur = planes, smooth = next,     accOut = accA
        //   level 1: cur = next,   smooth = planesB,  accIn = accA → accOut = accB
        //   level 2: cur = planesB, smooth = next,    accIn = accB → accOut = accC
        let next = try scratch("gmw-next", w, h, .rgba16Float)
        let planesB = try scratch("gmw-planes-b", w, h, .rgba16Float)
        let accA = try scratch("gmw-acc-a", w, h, .rgba16Float)
        let accB = try scratch("gmw-acc-b", w, h, .rgba16Float)
        let accC = try scratch("gmw-acc-c", w, h, .rgba16Float)
        let chromaLevels: [(cur: MTLTexture, smooth: MTLTexture, accIn: MTLTexture,
                            accOut: MTLTexture, step: Int32, add: Float)] = [
            (planes, next, planes, accA, 1, 0),
            (next, planesB, accA, accB, 2, 1),
            (planesB, next, accB, accC, 4, 1),
        ]
        for (index, level) in chromaLevels.enumerated() {
            if isCancelled() { throw CancellationError() }
            p.dim.z = level.step
            p.cfg.z = level.add
            p.cfg.w = Float(index)
            try run("gmw_chroma_level", { e in
                e.setTexture(level.cur, index: 0)
                e.setTexture(level.smooth, index: 1)
                e.setTexture(level.accIn, index: 2)
                e.setTexture(level.accOut, index: 3)
                e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
                e.setBuffer(stats, offset: 0, index: 1)
            }, width: w, height: h)
        }
        p.cfg.z = 0
        p.cfg.w = 0

        // ── 6 · recombine, blend the two amounts, keep the signed values ───────────────────────
        try run("gmw_finish", { e in
            e.setTexture(accC, index: 0)
            e.setTexture(next, index: 1)
            e.setTexture(smoothC, index: 2)
            e.setTexture(laccB, index: 3)
            e.setTexture(bilateral, index: 4)
            e.setTexture(source, index: 5)
            e.setTexture(mask, index: 6)
            e.setTexture(grad, index: 7)
            e.setTexture(destination, index: 9)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)
    }

    private static func amount(_ value: Double) -> Float {
        Float(min(max(value, 0), 100) / 100)
    }

    // MARK: - shader

    /// The shader lives inline: the 566-A whitelist does not add a `.metal` file, and the runtime
    /// compiler needs no prebuilt metallib (the same reason `KernelLibrary` compiles at runtime).
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct GMWParams {
        int4 size;   // w, h, -, -
        float4 cfg;  // kY, kC, add flag, level
        int4 dim;    // à-trous step, sample count, bilateral radius, spare
        float4 f;    // luma enabled, chroma enabled, luma amount, chroma amount
        float4 tex;  // texture-protection lo / hi for the Wiener weight
        float4 xtra; // bilateral range σ multiplier, edge threshold σ multiple, band α
        float4 yw;   // §27 — working luma weights (r, g, b), w spare
        float4 gate; // §28 — coherence knee lo/hi, magnitude knee lo/hi
    };
    struct GMWStats {
        float4 s;    // sigmaY, sigmaK, sigmaM, active
        float4 g;    // edge p97 |grad y|, -, -, -
    };

    #define GMW_BINS 2048
    #define GMW_LOG_LO (-24.0f)
    #define GMW_BINS_PER_OCT 64.0f

    inline int gmw_bin(float v) {
        float a = fabs(v);
        if (!(a > 0.0f)) return 0;
        int b = int((log2(a) - GMW_LOG_LO) * GMW_BINS_PER_OCT);
        return clamp(b, 0, GMW_BINS - 1);
    }

    inline float gmw_bin_value(int b) {
        if (b <= 0) return 0.0f;
        return exp2(GMW_LOG_LO + (float(b) + 0.5f) / GMW_BINS_PER_OCT);
    }

    inline float gmw_quantile(device atomic_uint *h, uint total, float q) {
        if (total == 0u) return 0.0f;
        uint target = uint(clamp(q, 0.0f, 1.0f) * float(total - 1u));
        uint cum = 0u;
        for (int b = 0; b < GMW_BINS; ++b) {
            uint c = atomic_load_explicit(&h[b], memory_order_relaxed);
            if (cum + c > target) {
                return gmw_bin_value(b);
            }
            cum += c;
        }
        return gmw_bin_value(GMW_BINS - 1);
    }

    // 566-A §25 — `f` is the odd (sign-preserving) extension of the variance-stabilising square
    // root: continuous at 0, and `f⁻¹(f(y)) == y` for every sign. CIRAWFilter's linear-sRGB buffer
    // legitimately contains negative channels, so the transform must not be `sqrt(max(y, 0))`.
    inline float gmw_f(float v) {
        return v < 0.0f ? -sqrt(-v) : sqrt(v);
    }

    inline float gmw_invf(float v) {
        return v < 0.0f ? -(v * v) : v * v;
    }

    // §27 — `yw` is the **working primaries'** luma (Rec.2020 here, since §26 puts the exit matrix
    // before S1.5). `y` and its inverse must use the SAME triple, or the operator is not the identity
    // at `amount = 0` and a saturated colour changes brightness for free.
    inline float3 gmw_planes(float3 rgb, float3 yw) {
        // No `max(rgb, 0)`: K/M must see the true signed triple, or an out-of-gamut colour loses
        // its chroma before the Wiener weight is even computed (§25).
        float y = dot(rgb, yw);
        return float3(y, rgb.x - rgb.y, rgb.z - rgb.y);
    }

    inline float3 gmw_recombine(float y, float k, float m, float3 yw) {
        // No gamut clamp either: `G = y − w_r·K − w_b·M` inverts `y = w·rgb` exactly, and the signed
        // values go back untouched. Present/plate maps the gamut at the end (§25).
        float g = y - yw.x * k - yw.z * m;
        return float3(g + k, g, g + m);
    }

    // ── 1 · planes and the MAD histograms ─────────────────────────────────────────────────────
    kernel void gmw_prepare(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> planes [[texture(1)]],
                            device atomic_uint *hist [[buffer(1)]],
                            constant GMWParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int stride = max(1, min(8, min(w, h) / 256));
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float3 a = gmw_planes(src.read(uint2(x, y)).rgb, p.yw.xyz);
        planes.write(float4(a, 1.0f), uint2(x, y));

        // One deterministic lattice point per stride × stride cell feeds the MAD histograms.
        if ((x % stride) != stride / 2 || (y % stride) != stride / 2) return;
        int nx = min(x + 1, w - 1);
        float3 b = gmw_planes(src.read(uint2(nx, y)).rgb, p.yw.xyz);
        atomic_fetch_add_explicit(&hist[gmw_bin(a.x - b.x)], 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&hist[GMW_BINS + gmw_bin(a.y - b.y)], 1u,
                                  memory_order_relaxed);
        atomic_fetch_add_explicit(&hist[2 * GMW_BINS + gmw_bin(a.z - b.z)], 1u,
                                  memory_order_relaxed);
        // §25 — the deep-shadow fraction. The signed MAD above is unbiased, but it is 12–20 % larger
        // than the old clamped σ on frames with a negative-luma half; the texture gate's absolute
        // calibration must know that. Counting negatives (never clamping them) is enough to tell
        // those frames from a frame whose shadow is already above 0.
        if (a.x < 0.0f) {
            atomic_fetch_add_explicit(&hist[4 * GMW_BINS], 1u, memory_order_relaxed);
        }
        // The bilateral works in the variance-stabilised `f(y)` domain: shot noise is proportional to
        // `√y`, so its σ is nearly constant there and a single range threshold behaves the same in
        // the shadows and the highlights (in linear y a 2.5σ threshold is far too tight in the bright
        // half, which is why the band barely moved, §20). `f` is the odd extension (§25): a negative
        // luma keeps its sign through the transform instead of being flattened to 0.
        atomic_fetch_add_explicit(&hist[3 * GMW_BINS + gmw_bin(gmw_f(a.x) - gmw_f(b.x))], 1u,
                                  memory_order_relaxed);
    }

    // ── 2 · one global sigma per plane ────────────────────────────────────────────────────────
    kernel void gmw_sigma(device atomic_uint *hist [[buffer(1)]],
                          device GMWStats *st [[buffer(2)]],
                          constant GMWParams &p [[buffer(0)]],
                          uint tid [[thread_position_in_threadgroup]]) {
        if (tid != 0u) return;
        int w = p.size.x, h = p.size.y;
        int stride = max(1, min(8, min(w, h) / 256));
        int nx = stride == 1 ? w : max(0, (w - 1 - stride / 2) / stride + 1);
        int ny = stride == 1 ? h : max(0, (h - 1 - stride / 2) / stride + 1);
        uint total = uint(max(1, nx * ny));
        const float norm = 1.0f / 0.6745f / 1.41421356237f;
        float sy = gmw_quantile(hist, total, 0.5f) * norm;
        float sk = gmw_quantile(hist + GMW_BINS, total, 0.5f) * norm;
        float sm = gmw_quantile(hist + 2 * GMW_BINS, total, 0.5f) * norm;
        float sz = gmw_quantile(hist + 3 * GMW_BINS, total, 0.5f) * norm;
        bool lumaOn = p.f.x > 0.5f && sy >= 1e-6f;
        bool chromaOn = p.f.y > 0.5f && (sk >= 1e-6f || sm >= 1e-6f);
        // §25 — the fraction of lattice luma samples below zero. It only calibrates the texture gate
        // (a signed σ is 12–20 % larger when a deep-shadow half exists), never the filter itself.
        float negFrac = float(atomic_load_explicit(&hist[4 * GMW_BINS], memory_order_relaxed))
            / float(total);
        st->s = float4(sy, sk, sm, (lumaOn || chromaOn) ? 1.0f : 0.0f);
        st->g = float4(st->g.x, sz, negFrac, 0.0f);
    }

    // ── 3 · the strong-edge histogram and the 6-px band mask ────────────────────────────────
    kernel void gmw_grad_hist(texture2d<float, access::read> planes [[texture(0)]],
                              texture2d<float, access::write> grad [[texture(1)]],
                              device atomic_uint *histG [[buffer(1)]],
                              constant GMWParams &p [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float l = planes.read(uint2(max(x - 1, 0), y)).x;
        float r = planes.read(uint2(min(x + 1, w - 1), y)).x;
        float u = planes.read(uint2(x, max(y - 1, 0))).x;
        float d = planes.read(uint2(x, min(y + 1, h - 1))).x;
        float dx = 0.5f * (r - l), dy = 0.5f * (d - u);
        float g = sqrt(dx * dx + dy * dy);
        grad.write(g, gid);
        atomic_fetch_add_explicit(&histG[gmw_bin(g)], 1u, memory_order_relaxed);
    }

    kernel void gmw_edge_reduce(device atomic_uint *histG [[buffer(1)]],
                                device GMWStats *st [[buffer(2)]],
                                constant GMWParams &p [[buffer(0)]],
                                uint tid [[thread_position_in_threadgroup]]) {
        if (tid != 0u) return;
        uint total = uint(p.size.x) * uint(p.size.y);
        // The 97th percentile of a **raw** gradient on a smooth noisy frame is still noise, and a
        // 6-px dilation of 3 % of the pixels then covers the whole frame. On real frames the p97 is
        // far above 5σ, so the clamp only removes those false edges (§20). A 4-px checker's own step
        // is ~1.4σ, so it no longer seeds a band either.
        float t = max(gmw_quantile(histG, total, 0.97f), p.xtra.y * st->s.x);
        st->g = float4(t, st->g.y, st->g.z, 0.0f);
    }

    // p97 threshold and a separable ±6 max: a 13×13 square dilation, the same 6-px band 566-A §22
    // settled on (the wider 12-px band traded too much texture for edge grain). The two blur passes
    // below taper the band edge so the bilateral blend has no hard step of its own.
    kernel void gmw_edge_max_h(texture2d<float, access::read> grad [[texture(0)]],
                               texture2d<float, access::write> out [[texture(1)]],
                               device const GMWStats *st [[buffer(1)]],
                               constant GMWParams &p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float t = st->g.x;
        float m = 0.0f;
        if (t > 0.0f) {
            for (int dx = -6; dx <= 6; ++dx) {
                int xx = clamp(x + dx, 0, w - 1);
                if (grad.read(uint2(xx, y)).x >= t) { m = 1.0f; break; }
            }
        }
        out.write(m, uint2(x, y));
    }

    kernel void gmw_edge_max_v(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> out [[texture(1)]],
                               constant GMWParams &p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float m = 0.0f;
        for (int dy = -6; dy <= 6; ++dy) {
            int yy = clamp(y + dy, 0, h - 1);
            m = max(m, src.read(uint2(x, yy)).x);
            if (m >= 1.0f) break;
        }
        out.write(m, uint2(x, y));
    }

    constant float gmw_w5[5] = { 1.0f / 16, 4.0f / 16, 6.0f / 16, 4.0f / 16, 1.0f / 16 };

    kernel void gmw_mask_blur_h(texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> out [[texture(1)]],
                                constant GMWParams &p [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        int r = p.dim.z;
        float sum = 0.0f;
        for (int t = -2; t <= 2; ++t) {
            sum += gmw_w5[t + 2] * src.read(uint2(clamp(x + t * r, 0, w - 1), y)).x;
        }
        out.write(sum, uint2(x, y));
    }

    kernel void gmw_mask_blur_v(texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> out [[texture(1)]],
                                constant GMWParams &p [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        int r = p.dim.z;
        float sum = 0.0f;
        for (int t = -2; t <= 2; ++t) {
            sum += gmw_w5[t + 2] * src.read(uint2(x, clamp(y + t * r, 0, h - 1))).x;
        }
        out.write(sum, uint2(x, y));
    }

    // The fraction of pixels above a σ-scaled noise threshold in each 4×4 source cell: a step
    // contributes ~1 line, texture fills the cell. (The multiplier was 1.2 against the old clamped σ; §25's signed σ is
    // 12–20 % larger on frames with a deep-shadow half, so 1.0 keeps the same absolute threshold and
    // the same texture map. See the `kY` note in `encode`.) Blurred at the quarter grid (8 source px)
    // so a full-resolution sampler can read a smooth 0…1 protection map.
    kernel void gmw_texture_quarter(texture2d<float, access::read> grad [[texture(0)]],
                                    texture2d<float, access::write> out [[texture(1)]],
                                    constant GMWParams &p [[buffer(0)]],
                                    device const GMWStats *st [[buffer(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        int qw = p.size.z, qh = p.size.w, w = p.size.x, h = p.size.y;
        int qx = int(gid.x), qy = int(gid.y);
        if (qx >= qw || qy >= qh) return;
        // §25 — `1.2·σ_old` was the calibrated texture gate. The signed σ is 12–20 % larger on a frame
        // whose luma has a deep-shadow half, so there the same absolute gate is `1.0·σ`; a frame with
        // no negative luma (965, the synthetic fixtures) keeps the original 1.2. `st->g.z` is the
        // measured negative-luma fraction, so the rescale is smooth and content-driven, not a knob.
        float mult = 1.2f - 0.2f * smoothstep(0.0f, 0.01f, st->g.z);
        float t = mult * max(st->s.x, 1e-6f);
        int n = 0;
        for (int dy = 0; dy < 4; ++dy) {
            for (int dx = 0; dx < 4; ++dx) {
                int x = min(qx * 4 + dx, w - 1);
                int y = min(qy * 4 + dy, h - 1);
                if (grad.read(uint2(x, y)).x > t) n += 1;
            }
        }
        out.write(float(n) / 16.0f, gid);
    }

    kernel void gmw_tex_blur_h(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> out [[texture(1)]],
                               constant GMWParams &p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        int qw = p.size.z, qh = p.size.w;
        if (int(gid.x) >= qw || int(gid.y) >= qh) return;
        float v[9];
        for (int i = -4; i <= 4; ++i) {
            v[i + 4] = src.read(uint2(clamp(int(gid.x) + i, 0, qw - 1), int(gid.y))).x;
        }
        const float w[9] = { 0.02763055f, 0.06628225f, 0.12383154f, 0.18017382f,
                             0.20416369f, 0.18017382f, 0.12383154f, 0.06628225f, 0.02763055f };
        float s = 0.0f;
        for (int i = 0; i < 9; ++i) s += w[i] * v[i];
        out.write(s, gid);
    }

    kernel void gmw_tex_blur_v(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> out [[texture(1)]],
                               constant GMWParams &p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        int qw = p.size.z, qh = p.size.w;
        if (int(gid.x) >= qw || int(gid.y) >= qh) return;
        float v[9];
        for (int i = -4; i <= 4; ++i) {
            v[i + 4] = src.read(uint2(int(gid.x), clamp(int(gid.y) + i, 0, qh - 1))).x;
        }
        const float w[9] = { 0.02763055f, 0.06628225f, 0.12383154f, 0.18017382f,
                             0.20416369f, 0.18017382f, 0.12383154f, 0.06628225f, 0.02763055f };
        float s = 0.0f;
        for (int i = 0; i < 9; ++i) s += w[i] * v[i];
        out.write(s, gid);
    }

    // ── 4 · the à-trous low pass (B3 spline, separable) ──────────────────────────────────────
    kernel void gmw_b3_h(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant GMWParams &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y, s = p.dim.z;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float sum = 0.0f;
        for (int t = -2; t <= 2; ++t) {
            sum += gmw_w5[t + 2] * src.read(uint2(clamp(x + t * s, 0, w - 1), y)).x;
        }
        dst.write(sum, uint2(x, y));
    }

    kernel void gmw_b3_v(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant GMWParams &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y, s = p.dim.z;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float sum = 0.0f;
        for (int t = -2; t <= 2; ++t) {
            sum += gmw_w5[t + 2] * src.read(uint2(x, clamp(y + t * s, 0, h - 1))).x;
        }
        dst.write(sum, uint2(x, y));
    }

    // ── 5 · one Wiener level: `acc += w·(cur − smooth)`, w continuous everywhere ──────────────
    kernel void gmw_luma_detail(texture2d<float, access::read> cur [[texture(0)]],
                                texture2d<float, access::read> smooth [[texture(1)]],
                                texture2d<float, access::read> accIn [[texture(2)]],
                                texture2d<float, access::write> accOut [[texture(3)]],
                                texture2d<float, access::sample> tex [[texture(4)]],
                                texture2d<float, access::read> gateTex [[texture(5)]],
                                constant GMWParams &p [[buffer(0)]],
                                device const GMWStats *st [[buffer(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        constexpr sampler lin(filter::linear, address::clamp_to_edge);
        float freshness = clamp(tex.sample(lin, float2((float(gid.x) + 0.5f) / float(w),
                                                      (float(gid.y) + 0.5f) / float(h))).x,
                                0.0f, 1.0f);
        float d = cur.read(gid).x - smooth.read(gid).x;
        float scale = exp2(float(p.cfg.w) * 0.5f);
        float t = p.cfg.x * st->s.x * scale;
        float wt = d * d / (d * d + t * t + 1e-20f);
        // Busy texture keeps its detail: where the quarter-resolution fraction says "this is not
        // grain", blend the shrinking weight back to 1.
        wt = wt + (1.0f - wt) * smoothstep(p.tex.x, p.tex.y, freshness);
        // 566-A §28 — the level-0 structure gate. `C` is the coherence of the finest detail over a
        // 5 × 5 window: a line or ridge keeps its sign across the window (`C → 1`), zero-mean grain
        // does not (`C → 0`). The density map above answers "is this area busy"; this answers "is
        // this detail a structure", which is the case a lone dark line falls in — one pixel of a
        // 4 × 4 cell never trips the density map. The magnitude term (`box|d| / σ`) keeps a
        // low-contrast frame's own noise from raising `C` by chance.
        {
            float structure = smoothstep(p.gate.x, p.gate.y, gateTex.read(gid).x);
            wt = wt + (1.0f - wt) * structure;
        }
        float prev = (p.cfg.z > 0.5f) ? accIn.read(gid).x : 0.0f;
        accOut.write(float4(prev + wt * d, 0.0f, 0.0f, 0.0f), gid);
    }

    // ── 5b · the structure gate: how much of a line is this pixel? (566-A §28) ───────────────
    // `max over the two axes of (min(pair) − centre)`, in units of σ. A ridge — a dark line on a
    // lighter ground, or the reverse — scores its full contrast; grain scores negative half the
    // time and rarely above ~1 σ; the interior of a large step scores ~0 (its neighbour on the dark
    // side equals it), which is right: a step's own coefficient is far above the shrink threshold.
    kernel void gmw_gate(texture2d<float, access::read> bil [[texture(0)]],
                         texture2d<float, access::write> out [[texture(1)]],
                         constant GMWParams &p [[buffer(0)]],
                         device const GMWStats *st [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float v = bil.read(uint2(x, y)).x;
        // Both a 1-px line and a 2-px line must register. At ±1 a 2-px line's partner equals it
        // (`min(pair) − v = 0`), so the pairs one step further out are tested as well: for a 2-px
        // line those land outside it and carry the full contrast.
        float ridge = -1e9f;
        for (int k = 1; k <= 2; ++k) {
            float l = bil.read(uint2(max(x - k, 0), y)).x;
            float r = bil.read(uint2(min(x + k, w - 1), y)).x;
            float u = bil.read(uint2(x, max(y - k, 0))).x;
            float d = bil.read(uint2(x, min(y + k, h - 1))).x;
            ridge = max(ridge, max(min(l, r) - v, min(u, d) - v));
        }
        out.write(ridge / max(st->s.x, 1e-6f), gid);
    }

    // ── 6 · edge-band bilateral on the **raw** luma: same-side averaging, blended by the soft
    //        6-px mask. It runs before the Wiener levels (566-A §20): on the Wiener output the
    //        residual beside a step is structure, which the range test rejects; on the raw picture
    //        it is grain, which is what the bilateral is meant to average.
    kernel void gmw_luma_bilateral(texture2d<float, access::read> src [[texture(0)]],
                                   texture2d<float, access::read> mask [[texture(1)]],
                                   texture2d<float, access::write> out [[texture(2)]],
                                   texture2d<float, access::read> gradTex [[texture(3)]],
                                   constant GMWParams &p [[buffer(0)]],
                                   device const GMWStats *st [[buffer(1)]],
                                   uint2 tid [[thread_position_in_threadgroup]],
                                   uint2 grp [[threadgroup_position_in_grid]]) {
        threadgroup float sY[32 * 32];
        int w = p.size.x, h = p.size.y, r = p.dim.z;
        int rw = 16 + 2 * r;
        int ox = int(grp.x) * 16, oy = int(grp.y) * 16;
        int sx = ox - r, sy = oy - r;
        for (int i = int(tid.y); i < rw; i += 16) {
            for (int j = int(tid.x); j < rw; j += 16) {
                int gx = clamp(sx + j, 0, w - 1);
                int gy = clamp(sy + i, 0, h - 1);
                sY[i * rw + j] = gmw_f(src.read(uint2(gx, gy)).x);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int gx = ox + int(tid.x), gy = oy + int(tid.y);
        if (gx >= w || gy >= h) return;
        // The 5σ floor in `gmw_edge_reduce` keeps a low-contrast texture's own edges (≈2σ) out of
        // the mask, so the band is real steps only and needs no second texture gate here.
        float m = clamp(mask.read(uint2(gx, gy)).x, 0.0f, 1.0f);
        float gradLinear = gradTex.read(uint2(gx, gy)).x;
        // 566-A §21 — don't filter the step line itself. The 10–90 % rise lives on the
        // highest-gradient texels; handing those back to the unfiltered input keeps the edge crisp
        // without giving up the band's grain averaging a few pixels away (which is where the
        // acceptance measures it). This is not a sharpening term: the value written is the input's.
        float stepMask = smoothstep(1.5f * st->g.x, 3.0f * st->g.x, gradLinear);
        m *= 1.0f - stepMask;
        int ci = int(tid.y) + r, cj = int(tid.x) + r;
        float zc = sY[ci * rw + cj];
        float yc = gmw_invf(zc);
        if (m <= 0.001f) { out.write(yc, uint2(gx, gy)); return; }
        // §17/§18: r = 4 (σs = 4 px), σr = 2.5·σ in the `f(y)` domain. The square root (oddly
        // extended, §25) is the variance stabiliser for shot noise: the same threshold then means
        // the same thing in shadow and highlight, which the linear-domain range weight could not do
        // at any single multiple.
        float sr = p.xtra.x * max(st->g.y, 1e-6f);
        float invRange = 1.0f / (2.0f * sr * sr);
        float invSpatial = 1.0f / 32.0f;   // spatial sigma = 4 px
        float sum = 0.0f, weight = 0.0f;
        for (int dy = -r; dy <= r; ++dy) {
            for (int dx = -r; dx <= r; ++dx) {
                float v = sY[(ci + dy) * rw + (cj + dx)];
                float d = v - zc;
                float ws = exp(-float(dx * dx + dy * dy) * invSpatial);
                float wr = exp(-(d * d) * invRange);
                sum += ws * wr * v;
                weight += ws * wr;
            }
        }
        float q = sum / max(weight, 1e-20f);
        out.write(yc + m * (gmw_invf(q) - yc), uint2(gx, gy));
    }

    // ── 7 · one chroma à-trous level, one joint vector weight (§11) ──────────────────────────
    kernel void gmw_chroma_level(texture2d<float, access::read> cur [[texture(0)]],
                                 texture2d<float, access::write> smoothOut [[texture(1)]],
                                 texture2d<float, access::read> accIn [[texture(2)]],
                                 texture2d<float, access::write> accOut [[texture(3)]],
                                 constant GMWParams &p [[buffer(0)]],
                                 device const GMWStats *st [[buffer(1)]],
                                 uint2 tid [[thread_position_in_threadgroup]],
                                 uint2 grp [[threadgroup_position_in_grid]]) {
        threadgroup float smem[32 * 32 * 4];
        threadgroup float hsm[32 * 16 * 4];

        int w = p.size.x, h = p.size.y;
        int s = p.dim.z;
        int rw = 16 + 4 * s;
        int ox = int(grp.x) * 16, oy = int(grp.y) * 16;
        int sx = ox - 2 * s, sy = oy - 2 * s;

        for (int i = int(tid.y); i < rw; i += 16) {
            for (int j = int(tid.x); j < rw; j += 16) {
                int gx = clamp(sx + j, 0, w - 1);
                int gy = clamp(sy + i, 0, h - 1);
                float4 v = cur.read(uint2(gx, gy));
                int k = (i * rw + j) * 4;
                smem[k + 0] = v.x; smem[k + 1] = v.y; smem[k + 2] = v.z; smem[k + 3] = v.w;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (int i = int(tid.y); i < rw; i += 16) {
            for (int j = int(tid.x); j < 16; j += 16) {
                int c = j + 2 * s;
                float4 v = float4(0.0f);
                for (int t = 0; t < 5; ++t) {
                    int idx = (i * rw + (c + (t - 2) * s)) * 4;
                    v += gmw_w5[t] * float4(smem[idx], smem[idx + 1], smem[idx + 2], smem[idx + 3]);
                }
                int o = (i * 16 + j) * 4;
                hsm[o + 0] = v.x; hsm[o + 1] = v.y; hsm[o + 2] = v.z; hsm[o + 3] = v.w;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        int gx = ox + int(tid.x), gy = oy + int(tid.y);
        if (gx >= w || gy >= h) return;
        int row = int(tid.y) + 2 * s;
        float4 smooth = float4(0.0f);
        for (int t = 0; t < 5; ++t) {
            int o = ((row + (t - 2) * s) * 16 + int(tid.x)) * 4;
            smooth += gmw_w5[t] * float4(hsm[o], hsm[o + 1], hsm[o + 2], hsm[o + 3]);
        }
        smoothOut.write(smooth, uint2(gx, gy));

        float4 d = cur.read(uint2(gx, gy)) - smooth;
        // A weak luma edge may protect chroma a little, never more than a quarter (§8.1).
        int ci = int(tid.y) + 2 * s, cj = int(tid.x) + 2 * s;
        int il = (ci * rw + (cj - 1)) * 4;
        int ir = (ci * rw + (cj + 1)) * 4;
        int iu = ((ci - 1) * rw + cj) * 4;
        int id = ((ci + 1) * rw + cj) * 4;
        float dx = 0.5f * (smem[ir] - smem[il]);
        float dy = 0.5f * (smem[id] - smem[iu]);
        float structure = clamp(sqrt(dx * dx + dy * dy) / max(6.0f * st->s.x, 1e-6f),
                                0.0f, 1.0f);
        float dkx = 0.5f * (smem[ir + 1] - smem[il + 1]);
        float dky = 0.5f * (smem[id + 1] - smem[iu + 1]);
        float dmx = 0.5f * (smem[ir + 2] - smem[il + 2]);
        float dmy = 0.5f * (smem[id + 2] - smem[iu + 2]);
        float sigmaC = sqrt(st->s.y * st->s.y + st->s.z * st->s.z);
        float structureC = clamp(sqrt(dkx * dkx + dky * dky + dmx * dmx + dmy * dmy)
                                 / max(6.0f * sigmaC, 1e-6f), 0.0f, 1.0f);
        float soft = min(1.0f, structureC + 0.25f * structure);
        float scale = exp2(float(p.cfg.w) * 0.5f);
        float tc = p.cfg.y * sigmaC * scale;
        float4 prev = (p.cfg.z > 0.5f) ? accIn.read(uint2(gx, gy)) : float4(0.0f);
        // One weight on the vector length, applied to both components: the K/M ratio — and
        // therefore the hue — cannot move (§11).
        float cc = d.y * d.y + d.z * d.z;
        float wc = (p.f.y > 0.5f) ? cc / (cc + tc * tc + 1e-20f) : 1.0f;
        float multC = wc + (1.0f - wc) * 0.5f * soft;
        accOut.write(prev + float4(0.0f, multC * d.y, multC * d.z, 0.0f), uint2(gx, gy));
    }

    // ── 8 · recombine luma + chroma, blend the two amounts, no gamut clamp ───────────────────
    kernel void gmw_finish(texture2d<float, access::read> acc [[texture(0)]],
                           texture2d<float, access::read> coarse [[texture(1)]],
                           texture2d<float, access::read> lumaCoarse [[texture(2)]],
                           texture2d<float, access::read> lumaAcc [[texture(3)]],
                           texture2d<float, access::read> bil [[texture(4)]],
                           texture2d<float, access::read> src [[texture(5)]],
                           texture2d<float, access::read> mask [[texture(6)]],
                           texture2d<float, access::read> grad [[texture(7)]],
                           texture2d<float, access::write> out [[texture(9)]],
                           constant GMWParams &p [[buffer(0)]],
                           device const GMWStats *st [[buffer(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        if (st->s.w < 0.5f) {
            out.write(src.read(gid), gid);
            return;
        }
        float3 inP = gmw_planes(src.read(gid).rgb, p.yw.xyz);
        float4 a = acc.read(gid);
        float4 c = coarse.read(gid);
        // In the strong-edge band the **bilateral** result is the luma: the three-level Wiener
        // reconstruction mixes the two sides of a step inside its coarse support and would widen it
        // by up to 8 px, while the bilateral averages along the step. Everywhere else (flat fields,
        // texture) the Wiener owns it. The mask is already softened, so the hand-off is continuous.
        float yW = lumaCoarse.read(gid).x + lumaAcc.read(gid).x;
        float yB = bil.read(gid).x;
        float band = clamp(mask.read(gid).x, 0.0f, 1.0f);
        // 566-A §22 — inside the band the luma is half Wiener and half bilateral (`α = 0.5`): the
        // bilateral's along-edge average is worth having, but letting it own the band outright also
        // erased the fine texture that lives within 6 px of a strong edge. On the step line itself
        // the hand-off goes fully to the bilateral (which passes the input through there, §21), so
        // halving the band blend cannot widen a 10–90 % rise.
        float stepMask = smoothstep(1.5f * st->g.x, 3.0f * st->g.x, grad.read(gid).x);
        float bandAlpha = p.xtra.z + (1.0f - p.xtra.z) * stepMask;
        float yDen = yW + band * bandAlpha * (yB - yW);
        float kDen = c.y + a.y;
        float mDen = c.z + a.z;

        float yy = inP.x + p.f.z * (yDen - inP.x);
        float k = inP.y + p.f.w * (kDen - inP.y);
        float m = inP.z + p.f.w * (mDen - inP.z);
        out.write(float4(gmw_recombine(yy, k, m, p.yw.xyz), 1.0f), gid);
    }

    // ── 9 · the continuous strength: out = in + amount·(base − in), per axis ─────────────────
    kernel void gmw_mix(texture2d<float, access::read> src [[texture(0)]],
                        texture2d<float, access::read> base [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        constant GMWParams &p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= p.size.x || int(gid.y) >= p.size.y) return;
        float3 inP = gmw_planes(src.read(gid).rgb, p.yw.xyz);
        float3 baseP = gmw_planes(base.read(gid).rgb, p.yw.xyz);
        float y = inP.x + p.f.z * (baseP.x - inP.x);
        float k = inP.y + p.f.w * (baseP.y - inP.y);
        float m = inP.z + p.f.w * (baseP.z - inP.z);
        out.write(float4(gmw_recombine(y, k, m, p.yw.xyz), 1.0f), gid);
    }
    """
}
