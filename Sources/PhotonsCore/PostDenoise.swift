import Foundation
import Metal

/// 566-A — the scene-linear multi-scale denoiser that replaced S3.9's joint-bilateral NR branch.
///
/// The ticket's later rounds moved the operator twice: it now runs on the **decoded source buffer**
/// (before S0), so every zoom and every window samples the same denoised picture (566-A §12), and the
/// strength controls are **output mixes**, not the Wiener threshold (566-A §13):
///
/// ```
/// out = in + amount/100 · (denoised − in)      // per axis, amount ∈ 0…100
/// ```
///
/// The operator itself is pinned at the evaluated strength (`k = 2` for luma; the joint-vector chroma
/// threshold ships at `k_c = 4.8` — §13's `1.5` left flat chroma at 77 % after the half mix and failed
/// §9.2's ≤60 % gate. The §11 joint weight makes the **hue exact**, so that threshold only decides how
/// much grain leaves; low-frequency colour is untouched because there is no coarse chroma stage). This
/// is what makes the sliders continuous: 0 is the byte-for-byte pre-566 frame, 100 is the accepted
/// strength, and 25/50/75 are the linear mixes between them.
///
/// 566-A §14 replaced the "skip the edge" flatness gate on the two finest scales with **edge-preserving
/// self-guided filters**. A gated Wiener multiplies the detail by 1 wherever the local gradient is
/// high, which is why the user saw "denoise in the flat areas, untouched noise along every edge". The
/// fine scales now average neighbours by **luma distance** as well as space: they average the same
/// side of a step without crossing it, so the noise falls and the step is kept. A third, gated pass
/// (larger reach, same guide) is dilated by the **net** change across a tile — a long edge crosses the
/// tile, a 4-px texture ends where it began — and runs only in the 8-px band beside a strong edge.
/// Only the coarse scale (step 4, 16–64 px blotches) keeps the quantile gate. Chroma uses the same
/// joint vector weight as §11, with a soft structure term rather than the old "multiply by 1 at the
/// edge".
///
/// Data flow (`y = 0.2126R + 0.7152G + 0.0722B`, `K = R − G`, `M = B − G`):
///
///   1. clamp negatives, write the three planes, one MAD histogram per plane;
///   2. one global σ per plane from `median(|∂|) / 0.6745 / √2`;
///   3. luma: two full-resolution self-guided filters (r = 5 each, covering the step-1/2 scales),
///      one edge-dilated pass in the §14 band, then one gated B3 step-4 coarse level;
///   4. chroma: three full-resolution à-trous levels with one **vector** Wiener weight
///      `c = |(K, M)|`, `w = c²/(c² + (k_c·σ_c·2^(i/2))²)`, and a soft chroma-structure term;
///   5. recombine with Rec709 (`G = y − 0.2126K − 0.0722M`), clamp negatives.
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
    static let tuningVersion = 5

    /// ── parameters, mirrored byte for byte by the shader below ─────────────────────────────────
    private struct Params {
        var size: SIMD4<Int32>   // w, h, quarter w, quarter h
        var cfg: SIMD4<Float>    // kY, kC, add-to-accumulator flag, level index
        var dim: SIMD4<Int32>    // guided radius / à-trous step, sample count, radius, spare
        var f: SIMD4<Float>      // luma enabled, chroma enabled, luma amount, chroma amount
    }

    private struct Stats {
        var s: SIMD4<Float>      // σY, σK, σM, active
        var g: SIMD4<Float>      // gate lo, gate hi, 0, 0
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
                           scratch: (String, Int, Int, MTLPixelFormat) throws -> MTLTexture) throws {
        try encode(cb: cb, source: source, destination: destination,
                   lumaNR: 100, chromaNR: 100, scratch: scratch)
    }

    /// 566-A §13 — one pointwise pass: `out = in + amount·(base − in)` in the `(y, K, M)` domain.
    /// This is exact for every amount because the operator's output is fixed; it is what makes the
    /// slider continuous and makes a drag cost one pass instead of the whole chain.
    static func mix(cb: MTLCommandBuffer, source: MTLTexture, base: MTLTexture,
                    destination: MTLTexture, lumaNR: Double, chromaNR: Double) throws {
        let w = destination.width, h = destination.height
        if w <= 0 || h <= 0 { return }
        var p = Params(size: SIMD4(Int32(w), Int32(h), 0, 0),
                       cfg: SIMD4(2, 1.5, 0, 0),
                       dim: SIMD4(1, 1, 1, 0),
                       f: SIMD4(1, 1, amount(lumaNR), amount(chromaNR)))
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
                       scratch: (String, Int, Int, MTLPixelFormat) throws -> MTLTexture) throws {
        let device = source.device
        let w = destination.width, h = destination.height
        if w <= 0 || h <= 0 { return }
        let qw = max(1, w / 4), qh = max(1, h / 4)
        // The MAD median needs ~1 M samples on any frame size; denser sampling only spends atomics.
        let stride = max(1, min(8, min(w, h) / 256))
        // Exact number of lattice points the shader's `x % stride == stride/2` test visits.
        let nx = stride == 1 ? w : max(0, (w - 1 - stride / 2) / stride + 1)
        let ny = stride == 1 ? h : max(0, (h - 1 - stride / 2) / stride + 1)
        let samples = max(1, nx * ny)

        let kY: Float = 2.0
        let kC: Float = 4.8
        let amountY = Float(amount(lumaNR))
        let amountC = Float(amount(chromaNR))
        let lumaOn: Float = amountY > 0 ? 1 : 0
        let chromaOn: Float = amountC > 0 ? 1 : 0

        // ── buffers ────────────────────────────────────────────────────────────────────────────
        guard let hist = device.makeBuffer(length: histBins * 3 * MemoryLayout<UInt32>.stride,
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
        blit.endEncoding()

        var p = Params(size: SIMD4(Int32(w), Int32(h), Int32(qw), Int32(qh)),
                       cfg: SIMD4(kY, kC, 0, 0),
                       dim: SIMD4(Int32(stride), Int32(samples), 1, 0),
                       f: SIMD4(lumaOn, chromaOn, amountY, amountC))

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

        // ── 3 · flatness gate, quarter-resolution statistics only ──────────────────────────────
        let yq = try scratch("gmw-yq", qw, qh, .r16Float)
        try run("gmw_downsample_y", { e in
            e.setTexture(source, index: 0)
            e.setTexture(yq, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)

        let q1 = try scratch("gmw-q1", qw, qh, .r16Float)
        let yqb = try scratch("gmw-yqb", qw, qh, .r16Float)
        try run("gmw_gauss_h", { e in
            e.setTexture(yq, index: 0)
            e.setTexture(q1, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)
        try run("gmw_gauss_v", { e in
            e.setTexture(q1, index: 0)
            e.setTexture(yqb, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)

        try run("gmw_gradient", { e in
            e.setTexture(yqb, index: 0)
            e.setTexture(q1, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)

        let q2 = try scratch("gmw-q2", qw, qh, .r16Float)
        let gn = try scratch("gmw-gn", qw, qh, .r16Float)
        try run("gmw_gauss_h", { e in
            e.setTexture(q1, index: 0)
            e.setTexture(q2, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: qw, height: qh)
        try run("gmw_gauss_hist_v", { e in
            e.setTexture(q2, index: 0)
            e.setTexture(gn, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(histG, offset: 0, index: 1)
            e.setBuffer(stats, offset: 0, index: 2)
        }, width: qw, height: qh)

        let gateReduce = try pipeline("gmw_gate_reduce", device: device)
        guard let eg = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        eg.setComputePipelineState(gateReduce)
        eg.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        eg.setBuffer(histG, offset: 0, index: 1)
        eg.setBuffer(stats, offset: 0, index: 2)
        eg.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        eg.endEncoding()

        let gate = try scratch("gmw-gate", qw, qh, .rg16Float)
        try run("gmw_gate_pack", { e in
            e.setTexture(gn, index: 0)
            e.setTexture(gate, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: qw, height: qh)

        // ── 4 · luma: two self-guided filters, one edge-band pass, then the coarse level ───────
        // The guide is luma itself. `r = 5` covers the 1-px and step-2 scales; every pass is full
        // resolution (566-A §6.1 forbids a half-resolution approximation).
        let yFine = try scratch("gmw-y-fine", w, h, .r16Float)
        p.dim.z = 5
        p.dim.w = 0
        try run("gmw_guided", { e in
            e.setTexture(planes, index: 0)
            e.setTexture(yFine, index: 1)
            e.setTexture(gate, index: 2)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)

        let yGuide = try scratch("gmw-y-guide", w, h, .r16Float)
        p.dim.z = 5
        p.dim.w = 0
        try run("gmw_guided", { e in
            e.setTexture(yFine, index: 0)
            e.setTexture(yGuide, index: 1)
            e.setTexture(gate, index: 2)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)

        // 566-A §14 — the 3–8 px band beside a strong edge is where the old gate left the noise
        // untouched. A third, gated pass of the same self-guided filter (larger spatial reach,
        // same range) runs **only where the coarse gate says "not flat"**; the quarter-resolution
        // gate is already a smooth 8-px measure, so it dilates the edge over exactly the band the
        // acceptance measures. Flat fields (plateau, sky, wall) see `edgeW = 0` and are unchanged,
        // which is what keeps the tone-curve mean shift of §13's mix out of this pass.
        let yEdge = try scratch("gmw-y-edge", w, h, .r16Float)
        p.dim.z = 6
        p.dim.w = 1
        try run("gmw_guided", { e in
            e.setTexture(yGuide, index: 0)
            e.setTexture(yEdge, index: 1)
            e.setTexture(gate, index: 2)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
        }, width: w, height: h)

        // Coarse luma: B3 spline at step 4, separably (two full-resolution passes).
        let coarseH = try scratch("gmw-coarse-h", w, h, .r16Float)
        let smoothY = try scratch("gmw-coarse-y", w, h, .r16Float)
        p.dim.z = 4
        try run("gmw_b3_h", { e in
            e.setTexture(yEdge, index: 0)
            e.setTexture(coarseH, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: w, height: h)
        try run("gmw_b3_v", { e in
            e.setTexture(coarseH, index: 0)
            e.setTexture(smoothY, index: 1)
            e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        }, width: w, height: h)

        // ── 5 · chroma: three full-resolution à-trous levels, one joint vector weight ──────────
        //   level 0: cur = planes, smooth = next,     accOut = accA
        //   level 1: cur = next,   smooth = planesB,  accIn = accA → accOut = accB
        //   level 2: cur = planesB, smooth = next,    accIn = accB → accOut = accC
        let next = try scratch("gmw-next", w, h, .rgba16Float)
        let planesB = try scratch("gmw-planes-b", w, h, .rgba16Float)
        let accA = try scratch("gmw-acc-a", w, h, .rgba16Float)
        let accB = try scratch("gmw-acc-b", w, h, .rgba16Float)
        let accC = try scratch("gmw-acc-c", w, h, .rgba16Float)
        let levels: [(cur: MTLTexture, smooth: MTLTexture, accIn: MTLTexture,
                      accOut: MTLTexture, step: Int32, add: Float)] = [
            (planes, next, planes, accA, 1, 0),
            (next, planesB, accA, accB, 2, 1),
            (planesB, next, accB, accC, 4, 1),
        ]
        for (index, level) in levels.enumerated() {
            p.dim.z = level.step
            p.cfg.z = level.add
            p.cfg.w = Float(index)
            try run("gmw_chroma_level", { e in
                e.setTexture(level.cur, index: 0)
                e.setTexture(level.smooth, index: 1)
                e.setTexture(level.accIn, index: 2)
                e.setTexture(level.accOut, index: 3)
                e.setTexture(gate, index: 4)
                e.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
                e.setBuffer(stats, offset: 0, index: 1)
            }, width: w, height: h)
        }

        // ── 6 · recombine, blend the two amounts, clamp ────────────────────────────────────────
        try run("gmw_finish", { e in
            e.setTexture(accC, index: 0)
            e.setTexture(next, index: 1)
            e.setTexture(yEdge, index: 2)
            e.setTexture(smoothY, index: 3)
            e.setTexture(gate, index: 4)
            e.setTexture(source, index: 5)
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
        int4 size;   // w, h, qw, qh
        float4 cfg;  // kY, kC, add flag, level
        int4 dim;    // guided radius / à-trous step, sample count, radius, spare
        float4 f;    // luma enabled, chroma enabled, luma amount, chroma amount
    };
    struct GMWStats {
        float4 s;    // sigmaY, sigmaK, sigmaM, active
        float4 g;    // gate lo, gate hi, -, -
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

    inline float3 gmw_planes(float3 rgb) {
        float3 a = max(rgb, 0.0f);
        float y = 0.2126f * a.x + 0.7152f * a.y + 0.0722f * a.z;
        return float3(y, a.x - a.y, a.z - a.y);
    }

    inline float3 gmw_recombine(float y, float k, float m) {
        float g = y - 0.2126f * k - 0.0722f * m;
        return float3(max(g + k, 0.0f), max(g, 0.0f), max(g + m, 0.0f));
    }

    // ── 1 · planes and the MAD histograms ─────────────────────────────────────────────────────
    kernel void gmw_prepare(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> planes [[texture(1)]],
                            device atomic_uint *hist [[buffer(1)]],
                            constant GMWParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y, stride = p.dim.x;
        int x = int(gid.x), y = int(gid.y);
        if (x >= w || y >= h) return;
        float3 a = gmw_planes(src.read(uint2(x, y)).rgb);
        planes.write(float4(a, 1.0f), uint2(x, y));

        // One deterministic lattice point per stride × stride cell feeds the MAD histograms.
        if ((x % stride) != stride / 2 || (y % stride) != stride / 2) return;
        int nx = min(x + 1, w - 1);
        float3 b = gmw_planes(src.read(uint2(nx, y)).rgb);
        atomic_fetch_add_explicit(&hist[gmw_bin(a.x - b.x)], 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&hist[GMW_BINS + gmw_bin(a.y - b.y)], 1u,
                                  memory_order_relaxed);
        atomic_fetch_add_explicit(&hist[2 * GMW_BINS + gmw_bin(a.z - b.z)], 1u,
                                  memory_order_relaxed);
    }

    // ── 2 · one global sigma per plane ────────────────────────────────────────────────────────
    kernel void gmw_sigma(device atomic_uint *hist [[buffer(1)]],
                          device GMWStats *st [[buffer(2)]],
                          constant GMWParams &p [[buffer(0)]],
                          uint tid [[thread_position_in_threadgroup]]) {
        if (tid != 0u) return;
        uint total = uint(p.dim.y);
        const float norm = 1.0f / 0.6745f / 1.41421356237f;
        float sy = gmw_quantile(hist, total, 0.5f) * norm;
        float sk = gmw_quantile(hist + GMW_BINS, total, 0.5f) * norm;
        float sm = gmw_quantile(hist + 2 * GMW_BINS, total, 0.5f) * norm;
        bool lumaOn = p.f.x > 0.5f && sy >= 1e-6f;
        bool chromaOn = p.f.y > 0.5f && (sk >= 1e-6f || sm >= 1e-6f);
        st->s = float4(sy, sk, sm, (lumaOn || chromaOn) ? 1.0f : 0.0f);
    }

    // ── 3 · flatness gate (quarter-resolution statistics; never pixels) ─────────────────────
    kernel void gmw_downsample_y(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 constant GMWParams &p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.x, h = p.size.y;
        if (int(gid.x) >= p.size.z || int(gid.y) >= p.size.w) return;
        float sum = 0.0f;
        for (int dy = 0; dy < 4; ++dy) {
            for (int dx = 0; dx < 4; ++dx) {
                int x = min(int(gid.x) * 4 + dx, w - 1);
                int y = min(int(gid.y) * 4 + dy, h - 1);
                sum += gmw_planes(src.read(uint2(x, y)).rgb).x;
            }
        }
        dst.write(sum / 16.0f, gid);
    }

    constant float gmw_w5[5] = { 1.0f / 16, 4.0f / 16, 6.0f / 16, 4.0f / 16, 1.0f / 16 };

    inline float gmw_gauss9(thread const float *v) {
        // sigma = 2.0 at the quarter-resolution grid (8 full-resolution pixels).
        const float w[9] = { 0.02763055f, 0.06628225f, 0.12383154f, 0.18017382f,
                             0.20416369f, 0.18017382f, 0.12383154f, 0.06628225f, 0.02763055f };
        float s = 0.0f;
        for (int i = 0; i < 9; ++i) s += w[i] * v[i];
        return s;
    }

    kernel void gmw_gauss_h(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant GMWParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.z, h = p.size.w;
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float v[9];
        for (int i = -4; i <= 4; ++i) {
            v[i + 4] = src.read(uint2(clamp(int(gid.x) + i, 0, w - 1), int(gid.y))).x;
        }
        dst.write(gmw_gauss9(v), gid);
    }

    kernel void gmw_gauss_v(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant GMWParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.z, h = p.size.w;
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float v[9];
        for (int i = -4; i <= 4; ++i) {
            v[i + 4] = src.read(uint2(int(gid.x), clamp(int(gid.y) + i, 0, h - 1))).x;
        }
        dst.write(gmw_gauss9(v), gid);
    }

    // `gn = smooth|∇y| / max(σ, floor)` — dimensionless, so the gate means the same thing on a
    // bright frame and a dark one. The absolute floor keeps a nearly noise-free input from dividing
    // the gradient by its own rounding. The shader used to histogram the raw gradient, which is not
    // scale-free; that is the one place it deviated from the design document.
    kernel void gmw_gauss_hist_v(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 device atomic_uint *histG [[buffer(1)]],
                                 constant GMWParams &p [[buffer(0)]],
                                 device const GMWStats *st [[buffer(2)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.z, h = p.size.w;
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float v[9];
        for (int i = -4; i <= 4; ++i) {
            v[i + 4] = src.read(uint2(int(gid.x), clamp(int(gid.y) + i, 0, h - 1))).x;
        }
        float g = gmw_gauss9(v);
        g /= max(st->s.x, 8e-4f);
        dst.write(g, gid);
        atomic_fetch_add_explicit(&histG[gmw_bin(g)], 1u, memory_order_relaxed);
    }

    kernel void gmw_gradient(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant GMWParams &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        int w = p.size.z, h = p.size.w;
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        int x = int(gid.x), y = int(gid.y);
        float l = src.read(uint2(max(x - 1, 0), y)).x;
        float r = src.read(uint2(min(x + 1, w - 1), y)).x;
        float u = src.read(uint2(x, max(y - 1, 0))).x;
        float d = src.read(uint2(x, min(y + 1, h - 1))).x;
        float dx = 0.5f * (r - l), dy = 0.5f * (d - u);
        dst.write(sqrt(dx * dx + dy * dy), gid);
    }

    kernel void gmw_gate_reduce(device atomic_uint *histG [[buffer(1)]],
                                device GMWStats *st [[buffer(2)]],
                                constant GMWParams &p [[buffer(0)]],
                                uint tid [[thread_position_in_threadgroup]]) {
        if (tid != 0u) return;
        uint total = uint(p.size.z) * uint(p.size.w);
        st->g = float4(gmw_quantile(histG, total, 0.40f),
                       gmw_quantile(histG, total, 0.85f), 0.0f, 0.0f);
    }

    kernel void gmw_gate_pack(texture2d<float, access::read> gn [[texture(0)]],
                              texture2d<float, access::write> gate [[texture(1)]],
                              constant GMWParams &p [[buffer(0)]],
                              device const GMWStats *st [[buffer(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= p.size.z || int(gid.y) >= p.size.w) return;
        float v = gn.read(gid).x;
        float lo = st->g.x, hi = st->g.y;
        float g = (st->s.w > 0.5f) ? clamp((hi - v) / max(hi - lo, 1e-6f), 0.0f, 1.0f) : 0.0f;
        // `v` is already `|∇y| / max(σ, floor)`, so `v / 6` is the prototype's dimensionless
        // `gmag / (6σ)` structure term.
        float structure = clamp(v / 6.0f, 0.0f, 1.0f);
        gate.write(float4(g, structure, 0.0f, 0.0f), gid);
    }

    // ── 4 · self-guided edge-preserving filter, full resolution, threadgroup tile ────────────
    // A linear guided filter cannot denoise within its radius of a strong edge: every window there
    // contains both sides, so the regression variance is huge and `a → 1` (the output is the noisy
    // input). That is exactly the "no denoise along edges" the user reported. The self-guided form
    // used here keeps the same guide (luma) and radius, but weights neighbours by **luma distance**
    // first: it averages the same side of the edge and leaves the other side alone, so the noise
    // falls without widening the step.
    kernel void gmw_guided(texture2d<float, access::read> cur [[texture(0)]],
                           texture2d<float, access::write> out [[texture(1)]],
                           texture2d<float, access::sample> gate [[texture(2)]],
                           constant GMWParams &p [[buffer(0)]],
                           device const GMWStats *st [[buffer(1)]],
                           uint2 tid [[thread_position_in_threadgroup]],
                           uint2 grp [[threadgroup_position_in_grid]]) {
        threadgroup float sY[32 * 32];
        threadgroup float sMax[256];
        threadgroup float sTileMax;
        int w = p.size.x, h = p.size.y, r = p.dim.z;
        int rw = 16 + 2 * r;
        int ox = int(grp.x) * 16, oy = int(grp.y) * 16;
        int sx = ox - r, sy = oy - r;
        float range = (p.dim.w > 0.5f ? 1.5f : 0.55f) * max(st->s.x, 1e-6f);
        float invRange = 1.0f / (2.0f * range * range);
        float invSpatial = 1.0f / 8.0f;   // spatial sigma = 2 px

        for (int i = int(tid.y); i < rw; i += 16) {
            for (int j = int(tid.x); j < rw; j += 16) {
                int gx = clamp(sx + j, 0, w - 1);
                int gy = clamp(sy + i, 0, h - 1);
                sY[i * rw + j] = cur.read(uint2(gx, gy)).x;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // The edge pass needs to know whether a **strong step** exists anywhere in its 2r+16 tile,
        // not only under the centre pixel: the band the acceptance measures is 8 px *away* from the
        // step. One tile-wide max of the horizontal difference finds it (a step is 10–15 σ, a flat
        // field's noise max over ~800 samples is ~3.5 σ, a 4-px checker ~2.5 σ).
        // The **net** change across a row/column, not the largest single step: a long edge crosses
        // the whole tile (the endpoints differ by the step), while a 4-px checker ends where it
        // began and its net is noise. That is the discriminator between "edge band" and "texture".
        float localMax = 0.0f;
        for (int i = int(tid.y); i < rw; i += 16) {
            localMax = max(localMax, fabs(sY[i * rw + rw - 1] - sY[i * rw]));
        }
        for (int j = int(tid.x); j < rw; j += 16) {
            localMax = max(localMax, fabs(sY[(rw - 1) * rw + j] - sY[j]));
        }
        sMax[int(tid.y) * 16 + int(tid.x)] = localMax;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid.x == 0 && tid.y == 0) {
            float m = 0.0f;
            for (int i = 0; i < 256; ++i) m = max(m, sMax[i]);
            sTileMax = m;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        int gx = ox + int(tid.x), gy = oy + int(tid.y);
        if (gx >= w || gy >= h) return;
        int ci = int(tid.y) + r, cj = int(tid.x) + r;
        float yc = sY[ci * rw + cj];
        float edgeW = 1.0f;
        if (p.dim.w > 0.5f) {
            edgeW = smoothstep(5.0f, 8.0f, sTileMax / max(st->s.x, 1e-6f));
            if (edgeW <= 0.01f) { out.write(yc, uint2(gx, gy)); return; }
        }
        float sum = 0.0f, weight = 0.0f;
        for (int dy = -r; dy <= r; ++dy) {
            for (int dx = -r; dx <= r; ++dx) {
                float v = sY[(ci + dy) * rw + (cj + dx)];
                float d = v - yc;
                float ws = exp(-float(dx * dx + dy * dy) * invSpatial);
                float wr = exp(-(d * d) * invRange);
                sum += ws * wr * v;
                weight += ws * wr;
            }
        }
        float q = sum / max(weight, 1e-20f);
        // Fine texture (a 4-px checkerboard, fabric, foliage) is a real signal despite a high local
        // gradient, while the quarter-resolution gate averages it away. Restore it from the input
        // where the full-resolution structure term is strong; flat noise and the 3–8 px band beside
        // a step have a noise-level gradient and keep the filter's work.
        float dl = sY[ci * rw + (cj - 1)], dr = sY[ci * rw + (cj + 1)];
        float du = sY[(ci - 1) * rw + cj], dd = sY[(ci + 1) * rw + cj];
        float dxs = 0.5f * (dr - dl), dys = 0.5f * (dd - du);
        float structure = clamp(sqrt(dxs * dxs + dys * dys) / max(6.0f * st->s.x, 1e-6f),
                                0.0f, 1.0f);
        // The two fine scales restore fine texture (4-px checker, fabric) from the input; the
        // gated edge pass must not, or it would put the edge-band noise back.
        float protect = (p.dim.w > 0.5f) ? 0.0f : smoothstep(0.10f, 0.35f, structure);
        float filtered = q + protect * (yc - q);
        out.write(yc + edgeW * (filtered - yc), uint2(gx, gy));
    }

    // ── 5 · the coarse luma level: B3 spline at step 4, separable ──────────────────────────────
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

    // ── 6 · one chroma à-trous level, separable in threadgroup memory, full resolution ───────
    kernel void gmw_chroma_level(texture2d<float, access::read> cur [[texture(0)]],
                                 texture2d<float, access::write> smoothOut [[texture(1)]],
                                 texture2d<float, access::read> accIn [[texture(2)]],
                                 texture2d<float, access::write> accOut [[texture(3)]],
                                 texture2d<float, access::sample> gate [[texture(4)]],
                                 constant GMWParams &p [[buffer(0)]],
                                 device const GMWStats *st [[buffer(1)]],
                                 uint2 tid [[thread_position_in_threadgroup]],
                                 uint2 grp [[threadgroup_position_in_grid]]) {
        threadgroup float smem[32 * 32 * 4];
        threadgroup float hsm[32 * 16 * 4];
        constexpr sampler lin(filter::linear, address::clamp_to_edge);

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
        // 566-A §14 — the edge term is a **soft** continuous weight, not "multiply by 1 at an edge":
        // the chroma detail is always at least partly shrunk, and a strong chroma edge keeps at most
        // half of it. The old hard `protectC` was one of the "no denoise along edges" causes.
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
        // A weak luma edge is allowed to protect chroma, but at most a quarter (566-A §8.1).
        float soft = min(1.0f, structureC + 0.25f * structure);
        float scale = exp2(float(p.cfg.w) * 0.5f);
        float tc = p.cfg.y * sigmaC * scale;
        float cc = d.y * d.y + d.z * d.z;
        float wc = (p.f.y > 0.5f) ? cc / (cc + tc * tc + 1e-20f) : 1.0f;
        float multC = wc + (1.0f - wc) * 0.5f * soft;
        float4 prev = (p.cfg.z > 0.5f) ? accIn.read(uint2(gx, gy)) : float4(0.0f);
        accOut.write(prev + float4(0.0f, multC * d.y, multC * d.z, 0.0f), uint2(gx, gy));
    }

    // ── 7 · recombine the luma coarse level and the chroma accumulation, blend, clamp ────────
    kernel void gmw_finish(texture2d<float, access::read> acc [[texture(0)]],
                           texture2d<float, access::read> coarse [[texture(1)]],
                           texture2d<float, access::read> yGuide [[texture(2)]],
                           texture2d<float, access::read> ySmooth [[texture(3)]],
                           texture2d<float, access::sample> gate [[texture(4)]],
                           texture2d<float, access::read> src [[texture(5)]],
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
        constexpr sampler lin(filter::linear, address::clamp_to_edge);
        float4 gv = gate.sample(lin, float2((float(gid.x) + 0.5f) / float(w),
                                            (float(gid.y) + 0.5f) / float(h)));
        float3 inP = gmw_planes(src.read(gid).rgb);
        float yg = yGuide.read(gid).x;
        float ys = ySmooth.read(gid).x;
        float dy = yg - ys;
        float ty = p.cfg.x * st->s.x * 2.0f;   // coarse level: 2^(2/2) = 2
        float wy = dy * dy / (dy * dy + ty * ty + 1e-20f);
        // Only the coarse scale is gated (566-A §14): `g = 1` on flat areas (shrink the blotch),
        // `g = 0` across a hard edge (keep the two sides apart). The full-resolution structure term
        // still protects 4–8 px texture from that shrink: the quarter-resolution gate averages a
        // 4-px checkerboard away and would otherwise read it as a flat blotch.
        int x = int(gid.x), y = int(gid.y);
        float yl = gmw_planes(src.read(uint2(max(x - 1, 0), y)).rgb).x;
        float yr = gmw_planes(src.read(uint2(min(x + 1, w - 1), y)).rgb).x;
        float yu = gmw_planes(src.read(uint2(x, max(y - 1, 0))).rgb).x;
        float yd = gmw_planes(src.read(uint2(x, min(y + 1, h - 1))).rgb).x;
        float gx = 0.5f * (yr - yl), gy = 0.5f * (yd - yu);
        float structure = clamp(sqrt(gx * gx + gy * gy) / max(6.0f * st->s.x, 1e-6f),
                                0.0f, 1.0f);
        float protectL = clamp(gv.x, 0.0f, 1.0f) * (1.0f - structure);
        float yDen = ys + ((1.0f - protectL) + protectL * wy) * dy;

        float4 a = acc.read(gid);
        float4 c = coarse.read(gid);
        float kDen = c.y + a.y;
        float mDen = c.z + a.z;

        float yy = inP.x + p.f.z * (yDen - inP.x);
        float k = inP.y + p.f.w * (kDen - inP.y);
        float m = inP.z + p.f.w * (mDen - inP.z);
        out.write(float4(gmw_recombine(yy, k, m), 1.0f), gid);
    }

    // ── 8 · the continuous strength: out = in + amount·(base − in), per axis ─────────────────
    kernel void gmw_mix(texture2d<float, access::read> src [[texture(0)]],
                        texture2d<float, access::read> base [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        constant GMWParams &p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= p.size.x || int(gid.y) >= p.size.y) return;
        float3 inP = gmw_planes(src.read(gid).rgb);
        float3 baseP = gmw_planes(base.read(gid).rgb);
        float y = inP.x + p.f.z * (baseP.x - inP.x);
        float k = inP.y + p.f.w * (baseP.y - inP.y);
        float m = inP.z + p.f.w * (baseP.z - inP.z);
        out.write(float4(gmw_recombine(y, k, m), 1.0f), gid);
    }
    """
}
