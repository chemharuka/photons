import Foundation

/// Map the whole rendered photo onto the selected virtual film. A zoomed-in
/// window samples this same surface, with its own origin but the same pitch.
struct FilmSpatialScale {
    let pixelsPerMillimetre: Double
    let equivalentEdge: Float

    init(frameSize: SIMD2<Float>, format: FilmFormat, exposure: Double) {
        let longEdge = Double(max(frameSize.x, frameSize.y))
        pixelsPerMillimetre = longEdge / format.longEdgeMM
        // FilmLab's kernels and grain calibration use a 36 mm long edge.
        // Apply the existing exposure dependence after the physical mapping.
        let referencePixels = Float(pixelsPerMillimetre * FilmFormat.film135.longEdgeMM)
        equivalentEdge = referencePixels * Float(exp2(-0.15 * exposure))
    }

    func grainPitch(iso: Int) -> Float {
        // The reference pitch at ISO 100 is 1.2 px on 6000 px / 36 mm.
        equivalentEdge / 6000 * 1.2 * pow(Float(iso) / 100, 0.28)
    }
}

/// FilmLab's small-signal spatial response. The square kernel and the
/// low-frequency correction together have unit gain on constant colours.
struct FilmMTF {
    /// Last calibrated equivalent edge in generate-film-mtf.py. Match the
    /// Gaussian to the FIR limit without clamping the physical grain pitch.
    static let maximumEdge: Float = 131072
    let kernel: [SIMD4<Float>]
    let radius: Int
    let wide: SIMD4<Float>

    // Keep the compact octants mapped across preview frames and batch exports.
    // The ten banks together are ~3 MB. Swift initializes this once on first use.
    private static let banks: [FilmStock: Data] = {
        var result = [FilmStock: Data]()
        for stock in FilmStock.allCases where stock.supportsMTF {
            if let url = Bundle.module.url(forResource: stock.rawValue, withExtension: "mtf",
                                           subdirectory: "FilmData") {
                result[stock] = try? Data(contentsOf: url, options: .mappedIfSafe)
            }
        }
        return result
    }()

    /// Interpolate between pre-fitted edges *within* a kernel size. The change
    /// at 2160 px corresponds to FilmLab's 60 pixels/mm on a 36 mm frame.
    static func load(stock: FilmStock, edge: Float) throws -> FilmMTF {
        let error = RenderError.executeFailed("Invalid FilmLab MTF data for \(stock.rawValue)")
        guard edge.isFinite, let bank = banks[stock], bank.count >= 8,
              bank.starts(with: "MTF1".utf8) else { throw error }
        return try bank.withUnsafeBytes { bytes in
            // scripts/generate-film-mtf.py stores two counts followed by the
            // 9×9 records, then the 19×19 records. All fields are little-endian.
            let small = Int(bytes.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
            let large = Int(bytes.loadUnaligned(fromByteOffset: 6, as: UInt16.self))
            func width(_ r: Int) -> Int { 4 + 3 * (r + 1) * (r + 2) / 2 }
            let split = small * width(4)
            guard small > 0, large > 0, bytes.count == 8 + 4 * (split + large * width(9)) else {
                throw error
            }
            func value(_ i: Int) -> Float {
                bytes.loadUnaligned(fromByteOffset: 8 + i * 4, as: Float.self)
            }
            let (base, count, r) = edge <= 2160 ? (0, small, 4) : (split, large, 9)
            let stride = width(r)
            let last = base + (count - 1) * stride
            var lo = base
            while lo < last && value(lo + stride) <= edge { lo += stride }
            let hi = min(lo + stride, last)
            let t = lo == hi ? 0 : max(0, (edge - value(lo)) / (value(hi) - value(lo)))
            func triple(_ i: Int) -> SIMD4<Float> {
                SIMD4(value(i), value(i + 1), value(i + 2), 0)
            }
            func sample(_ offset: Int) -> SIMD4<Float> {
                let a = triple(lo + offset)
                return a + (triple(hi + offset) - a) * t
            }
            // Each record starts with the edge and the three wide coefficients.
            // The remaining triples are the unique weights in the triangular
            // octant 0 ≤ w ≤ h ≤ r. Mirror it to a row-major square.
            let octant = (0..<((r + 1) * (r + 2) / 2)).map { sample(4 + $0 * 3) }
            let side = 2 * r + 1
            var kernel = [SIMD4<Float>]()
            kernel.reserveCapacity(side * side)
            for y in -r...r {
                for x in -r...r {
                    let h = max(abs(x), abs(y)), w = min(abs(x), abs(y))
                    kernel.append(octant[h * (h + 1) / 2 + w])
                }
            }
            return FilmMTF(kernel: kernel, radius: r, wide: sample(1))
        }
    }
}
