import PhotonsLocalization
import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import PhotonsCore

// MARK: - 100 · HDR gain map HEIC
//
// A gain map is not a second picture: it is a per-pixel **ratio** between the linear HDR light and
// the SDR base's linear light, stored as an auxiliary image in the same HEIF container. A reader
// (Photos, Preview, iOS) decodes the base normally and, when it wants HDR, multiplies it by
// `2^(gain · GainMapMax)` (ISO) or `1 + gain · (headroom − 1)` (Apple's Rec.709-shaped map).
//
// The two spellings below are the two that actually decode on macOS/iOS:
//
//   · **ISO 21496-1** (`kCGImageAuxiliaryDataTypeISOGainMap`): an `hvc1` auxiliary item whose XMP uses
//     `http://ns.apple.com/HDRToneMap/1.0/` (the string `hdrgm` readers look for is the *namespace
//     of ISO's own XMP*, this build writes Apple's HDRToneMap keys because that is what ImageIO
//     emits and reads back — verified with `heif-item-dump.py` and `CIImage.contentHeadroom`).
//     Pixel formats: `32ARGB` for the RGB map, `OneComponent8` for the mono map.
//   · **Apple HDR gain map** (`kCGImageAuxiliaryDataTypeHDRGainMap`): a monochrome map written by
//     Core Image's `hdrGainMapImage` representation option, plus a `tmap` MakerNote item carrying the
//     headroom in stops ("33"/"48", the same private keys toGainMapHDR writes).
//
// Everything here is CoreGraphics/CoreImage/ImageIO. No libheif, no third-party encoder.
public enum GainMapHEICError: LocalizedError {
    case writeFailed(URL, String)
    case gainMapFailed(String)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let url, let why):
            return Loc.t("无法在 {0} 写出 HDR HEIC：{1}", String(describing: (url.path)), String(describing: (why)))
        case .gainMapFailed(let why):
            return Loc.t("无法建立增益图：{0}", String(describing: (why)))
        }
    }
}

public struct HDRGainMapOptions: Sendable {
    public var gainMap: HDRExport.GainMap
    public var halfSize: Bool
    public var headroom: HDRExport.Headroom
    public var quality: Double
    public var bitDepth: Int
    /// 206 — the SDR base's 8-bit quantiser. `true` (the export default) matches `Exporter.write`;
    /// the gain map itself is 8-bit by construction but is a smooth ratio field, not a display ramp.
    public var dither8Bit: Bool
    /// 218 — write the auxiliary map even when the measured peak is below `sdrThreshold`.
    ///
    /// The export path keeps `false` (an SDR photo must not grow a noise-amplifying map). A thumbnail
    /// is different: three views decode it through one HDR-capable path, so the *container shape* is
    /// fixed by its cache key (`hd1920q75gm23`, +2.3 EV) and must not vary with the photo's peak.
    /// A genuinely SDR source simply gets an all-zero map under the declared headroom.
    public var forceGainMap: Bool

    public init(gainMap: HDRExport.GainMap = .iso, halfSize: Bool = true,
                headroom: HDRExport.Headroom = .auto, quality: Double = 0.95, bitDepth: Int = 8,
                dither8Bit: Bool = true, forceGainMap: Bool = false) {
        self.gainMap = gainMap
        self.halfSize = halfSize
        self.headroom = headroom
        self.quality = quality
        self.bitDepth = bitDepth
        self.dither8Bit = dither8Bit
        self.forceGainMap = forceGainMap
    }
}

public struct HDRWriteResult: Sendable {
    /// The headroom the file claims (`contentHeadroom`), i.e. the peak ratio the map can reconstruct.
    public var headroom: Double
    /// False when the source measured SDR and the file is a plain SDR HEIC.
    public var isHDR: Bool
    public var warnings: [String]
}

public enum GainMapHEIC {

    /// The line toGainMapHDR draws: below this the source is SDR and a gain map would amplify noise.
    public static let sdrThreshold = 1.05
    /// The gain-map maths' guard against `0/0` in the shadows (ISO 21496-1's `k`).
    static let k: Float = 0.000_010

    // MARK: - measurement

    /// Peak linear channel value, `max(r, g, b)` over every pixel — the same statistic as
    /// `CIAreaMaximum` on the HDR image (a hotspot is a peak even when it is one texel).
    public static func peak(of image: LinearPixels) -> Double {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return 0 }
        let rgba = image.rgba
        var rowPeaks = [Float](repeating: 0, count: h)
        rgba.withUnsafeBufferPointer { buf in
            rowPeaks.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    var local: Float = 0
                    let base = y * w * 4
                    for x in 0..<w {
                        let o = base + x * 4
                        local = max(local, max(Float(buf[o]), max(Float(buf[o + 1]), Float(buf[o + 2]))))
                    }
                    out[y] = local
                }
            }
        }
        var peak: Float = 0
        for v in rowPeaks { peak = max(peak, v) }
        return Double(peak)
    }

    /// Peak of the 3×3 box-averaged picture — toGainMapHDR's `picHeadroom2`. A single hot texel
    /// should not define the map's whole range, and a downscaled reader would never see it.
    public static func coarsePeak(of image: LinearPixels, block: Int = 3) -> Double {
        let w = image.width, h = image.height
        let b = max(1, block)
        guard w > 0, h > 0 else { return 0 }
        let blockRows = (h + b - 1) / b
        let rgba = image.rgba
        var rowPeaks = [Float](repeating: 0, count: blockRows)
        rgba.withUnsafeBufferPointer { buf in
            rowPeaks.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: blockRows) { row in
                    var peak: Float = 0
                    let y = row * b
                    var x = 0
                    while x < w {
                        var r: Float = 0, g: Float = 0, bl: Float = 0
                        var n: Float = 0
                        for yy in y..<min(y + b, h) {
                            for xx in x..<min(x + b, w) {
                                let o = (yy * w + xx) * 4
                                r += Float(buf[o]); g += Float(buf[o + 1])
                                bl += Float(buf[o + 2]); n += 1
                            }
                        }
                        if n > 0 { peak = max(peak, max(r / n, max(g / n, bl / n))) }
                        x += b
                    }
                    out[row] = peak
                }
            }
        }
        var peak: Float = 0
        for v in rowPeaks { peak = max(peak, v) }
        return Double(peak)
    }

    /// 772 — fuse `peak(of:)` and `coarsePeak(of:block:)` into one block-row-parallel scan, reading
    /// each pixel once and accumulating both statistics with the exact same loop order as the two
    /// original functions so the results are bit-identical.
    static func peaks(of image: LinearPixels, block: Int = 3) -> (full: Double, coarse: Double) {
        let w = image.width, h = image.height
        let b = max(1, block)
        guard w > 0, h > 0 else { return (0, 0) }
        let blockRows = (h + b - 1) / b
        let blockCols = (w + b - 1) / b
        let rgba = image.rgba
        var rowPeaks = [Float](repeating: 0, count: h)
        var coarseRowPeaks = [Float](repeating: 0, count: blockRows)
        rgba.withUnsafeBufferPointer { buf in
            rowPeaks.withUnsafeMutableBufferPointer { fullOut in
                coarseRowPeaks.withUnsafeMutableBufferPointer { coarseOut in
                    DispatchQueue.concurrentPerform(iterations: blockRows) { row in
                        let y0 = row * b
                        var rSums = [Float](repeating: 0, count: blockCols)
                        var gSums = [Float](repeating: 0, count: blockCols)
                        var bSums = [Float](repeating: 0, count: blockCols)
                        var counts = [Float](repeating: 0, count: blockCols)
                        for yy in y0..<min(y0 + b, h) {
                            var local: Float = 0
                            let base = yy * w * 4
                            var col = 0
                            var nextColX = b
                            for x in 0..<w {
                                if x == nextColX { col += 1; nextColX += b }
                                let o = base + x * 4
                                let rr = Float(buf[o])
                                let gg = Float(buf[o + 1])
                                let bb = Float(buf[o + 2])
                                local = max(local, max(rr, max(gg, bb)))
                                rSums[col] += rr; gSums[col] += gg
                                bSums[col] += bb; counts[col] += 1
                            }
                            fullOut[yy] = local
                        }
                        var peak: Float = 0
                        for c in 0..<blockCols {
                            let n = counts[c]
                            if n > 0 { peak = max(peak, max(rSums[c] / n, max(gSums[c] / n, bSums[c] / n))) }
                        }
                        coarseOut[row] = peak
                    }
                }
            }
        }
        var full: Float = 0
        for v in rowPeaks { full = max(full, v) }
        var coarse: Float = 0
        for v in coarseRowPeaks { coarse = max(coarse, v) }
        return (Double(full), Double(coarse))
    }

    /// The headroom the map is normalized by: measured, then `min(full, coarse)` (spec §2.B.2), or the
    /// preset's manual value. Never below 1, so `log2` stays finite.
    public static func resolvedHeadroom(linear: LinearPixels,
                                        manual: HDRExport.Headroom) -> (peak: Double, used: Double) {
        switch manual {
        case .auto:
            let (full, coarse) = peaks(of: linear)
            let measured = max(1.0, min(full, coarse == 0 ? full : coarse))
            return (full, measured)
        case .manual(let value):
            let full = peak(of: linear)
            return (full, max(1.0, value))
        }
    }

    // MARK: - writing

    /// Write `sdr` as `format` and attach a gain map built from `linear`.
    ///
    /// `linear` must be the same picture through `s4_display_linear` in the **same** primaries; its
    /// values are extended-range linear light, while `sdr` is display-encoded (OETF applied).
    ///
    /// 163 — the writer is no longer HEIF-only: JPEG takes the same SDR base + ISO auxiliary image,
    /// and the Apple spelling through Core Image's JPEG representation. `format` defaults to HEIC so
    /// every pre-163 call site keeps its exact behaviour.
    @discardableResult
    public static func write(sdr inputSDR: DisplayImage, linear inputLinear: LinearPixels,
                             to url: URL,
                             options: HDRGainMapOptions = HDRGainMapOptions(),
                             metadata: ExportMetadataContext = ExportMetadataContext(),
                             format: ExportFormat = .heic)
        throws -> HDRWriteResult {
        guard format.supports(.gainMap) else {
            throw GainMapHEICError.writeFailed(
                url, "\(format.rawValue.uppercased()) cannot carry a gain map")
        }
        // 163 §1.6 — a half-size map needs an even base. Trim right/bottom *before* any pixel math,
        // so the map is exactly half and the base is the file the reader sees.
        var sdr = inputSDR
        var linear = inputLinear
        var cropWarnings: [String] = []
        if options.halfSize {
            let plan = GainMapSizing.plan(sdr.size, halfSize: true)
            if plan.crop.isNeeded {
                sdr = GainMapSizing.crop(sdr, plan.crop)
                linear = GainMapSizing.crop(linear, plan.crop)
                cropWarnings.append(plan.crop.exportNote(source: plan.input))
            }
        }
        guard sdr.width == linear.width, sdr.height == linear.height else {
            throw GainMapHEICError.gainMapFailed(
                "SDR base is \(sdr.width)×\(sdr.height) but the linear render is "
                + "\(linear.width)×\(linear.height)")
        }
        let (fullPeak, used) = resolvedHeadroom(linear: linear, manual: options.headroom)

        // SDR source: write the file the pre-HDR path would have written and say so. The caller keeps
        // the same filename; only the auxiliary image is missing. A caller that pins the container
        // (the 218 thumbnail) sets `forceGainMap` and gets the map regardless of the measurement.
        if fullPeak < sdrThreshold && !options.forceGainMap {
            try Exporter.write(sdr, to: url,
                               options: ExportOptions(format: format, quality: options.quality,
                                                      bitDepth: options.bitDepth,
                                                      dither8Bit: options.dither8Bit),
                               metadata: metadata)
            return HDRWriteResult(
                headroom: 1,
                isHDR: false,
                warnings: cropWarnings + ["HDR gain map skipped: source headroom "
                           + String(format: "%.3f", fullPeak)
                           + " is below \(sdrThreshold) (SDR) — wrote an SDR "
                           + format.rawValue.uppercased()])
        }

        let map = try GainMapPixels(sdr: sdr, linear: linear, headroom: used,
                                    mode: options.gainMap, halfSize: options.halfSize)

        switch options.gainMap {
        case .apple:
            if #available(macOS 14.1, *) {
                switch format {
                case .heic:
                    try writeAppleHEIF(sdr: sdr, map: map, headroom: used, to: url,
                                       options: options, metadata: metadata)
                case .jpeg:
                    try writeAppleJPEG(sdr: sdr, map: map, headroom: used, to: url,
                                       options: options, metadata: metadata)
                case .avif:
                    // Apple's spelling is stored by ImageIO's AVIF writer but reads back as SDR
                    // (163 probe: contentHeadroom 1.00). Refuse to mislabel it; the caller sees the
                    // same warning path it would for an unwritable spelling.
                    throw GainMapHEICError.gainMapFailed(
                        "Apple gain maps are not readable in AVIF — pick ISO RGB")
                case .tiff, .png:
                    throw GainMapHEICError.gainMapFailed(
                        "\(format.rawValue.uppercased()) cannot carry an auxiliary gain map")
                }
            } else {
                throw GainMapHEICError.writeFailed(url, "Apple gain maps need macOS 14.1")
            }
        case .iso, .mono:
            if #available(macOS 15.0, *) {
                try writeISO(sdr: sdr, map: map, headroom: used, to: url, options: options,
                             metadata: metadata, format: format)
            } else {
                throw GainMapHEICError.writeFailed(url, "ISO gain maps need macOS 15")
            }
        }

        var warnings = cropWarnings
        if used < fullPeak * 0.999 {
            warnings.append("headroom clipped: measured peak "
                            + String(format: "%.3f", fullPeak)
                            + " > map headroom " + String(format: "%.3f", used))
        }
        return HDRWriteResult(headroom: used, isHDR: true, warnings: warnings)
    }

    /// `CIImage.contentHeadroom` of a written file — the number a reader will use, not the number we
    /// intended. Available on macOS 15+; `nil` on older systems (the tests read it on this machine).
    public static func readHeadroom(at url: URL) -> Double? {
        if #available(macOS 15.0, *) {
            let options: [CIImageOption: Any] = [.expandToHDR: true]
            return CIImage(contentsOf: url, options: options).map { Double($0.contentHeadroom) }
        }
        return nil
    }

    // MARK: - ISO path (ImageIO auxiliary data)

    @available(macOS 15.0, *)
    private static func writeISO(sdr: DisplayImage, map: GainMapPixels, headroom: Double,
                                 to url: URL, options: HDRGainMapOptions,
                                 metadata: ExportMetadataContext,
                                 format: ExportFormat) throws {
        let baseCG = try Exporter.cgImage(sdr, bitDepth: options.bitDepth,
                                          space: HDREncoding.sdrColorSpace(for: sdr.primaries),
                                          dither: options.dither8Bit)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL,
                                                         format.utType.identifier as CFString,
                                                         1, nil) else {
            throw GainMapHEICError.writeFailed(url, "no \(format.rawValue.uppercased()) destination")
        }
        var properties = metadata.properties(outputWidth: sdr.width, outputHeight: sdr.height,
                                             format: format)
        if format.supportsQuality {
            // AVIF's HDR path rejects quality 1.0 (same reason as `HDREncoding`); 0.99 is still
            // visually lossless and keeps the auxiliary-image container writable.
            let quality = format == .avif ? min(options.quality, 0.99) : options.quality
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        if let xmp = metadata.xmpMetadata(outputWidth: sdr.width, outputHeight: sdr.height) {
            CGImageDestinationAddImageAndMetadata(dest, baseCG, xmp, properties as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, baseCG, properties as CFDictionary)
        }

        let isMono = options.gainMap == .mono
        let pixelFormat = isMono ? kCVPixelFormatType_OneComponent8 : kCVPixelFormatType_32ARGB
        let colorSpace = isMono ? CGColorSpace(name: CGColorSpace.linearGray)
                                : HDREncoding.linearSDRColorSpace(for: sdr.primaries)
        let description: [String: Any] = [
            "PixelFormat": pixelFormat,
            "Width": String(map.width),
            "Height": String(map.height),
            "BytesPerRow": String(map.rowBytes),
        ]
        var aux: [CFString: Any] = [
            kCGImageAuxiliaryDataInfoData: map.data,
            kCGImageAuxiliaryDataInfoDataDescription: description,
        ]
        if let colorSpace { aux[kCGImageAuxiliaryDataInfoColorSpace] = colorSpace }
        let xmp = isoXMP(gainMapMax: log2(headroom), channels: isMono ? 1 : 3)
        if let metadata = CGImageMetadataCreateFromXMPData(Data(xmp.utf8) as CFData) {
            aux[kCGImageAuxiliaryDataInfoMetadata] = metadata
        }
        CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeISOGainMap,
                                               aux as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw GainMapHEICError.writeFailed(url, "ImageIO did not finalize")
        }
    }

    /// ISO 21496-1 XMP. `GainMapMax`/`GainMapMin` are in **stops** (`log2` of the ratio), `Gamma` 1
    /// because the pixels are already linear codes, and `AlternateHeadroom` is the field ImageIO
    /// reads back as `contentHeadroom` (verified: a file written with 2.300450 reads back 4.926).
    static func isoXMP(gainMapMax: Double, channels: Int) -> String {
        func block() -> String {
            """
            <rdf:li rdf:parseType="Resource">
               <HDRToneMap:GainMapMin>0.000000</HDRToneMap:GainMapMin>
               <HDRToneMap:GainMapMax>\(String(format: "%.6f", gainMapMax))</HDRToneMap:GainMapMax>
               <HDRToneMap:Gamma>1.000000</HDRToneMap:Gamma>
               <HDRToneMap:BaseOffset>0.000010</HDRToneMap:BaseOffset>
               <HDRToneMap:AlternateOffset>0.000010</HDRToneMap:AlternateOffset>
            </rdf:li>
            """
        }
        let blocks = Array(repeating: block(), count: max(1, channels)).joined(separator: "\n")
        return """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
           <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about=""
                    xmlns:HDRToneMap="http://ns.apple.com/HDRToneMap/1.0/">
                 <HDRToneMap:Version>1</HDRToneMap:Version>
                 <HDRToneMap:BaseHeadroom>0.000000</HDRToneMap:BaseHeadroom>
                 <HDRToneMap:AlternateHeadroom>\(String(format: "%.6f", gainMapMax))</HDRToneMap:AlternateHeadroom>
                 <HDRToneMap:ChannelMetadata>
                    <rdf:Seq>
        \(blocks)
                    </rdf:Seq>
                 </HDRToneMap:ChannelMetadata>
                 <HDRToneMap:BaseColorIsWorkingColor>True</HDRToneMap:BaseColorIsWorkingColor>
              </rdf:Description>
           </rdf:RDF>
        </x:xmpmeta>
        """
    }

    // MARK: - Apple path (Core Image representation option + tmap MakerNote)

    @available(macOS 14.1, *)
    private static func writeAppleHEIF(sdr: DisplayImage, map: GainMapPixels, headroom: Double,
                                       to url: URL, options: HDRGainMapOptions,
                                       metadata: ExportMetadataContext) throws {
        let baseCG = try Exporter.cgImage(sdr, bitDepth: options.bitDepth,
                                          space: HDREncoding.sdrColorSpace(for: sdr.primaries),
                                          dither: options.dither8Bit)
        guard let gainCG = map.appleCGImage() else {
            throw GainMapHEICError.gainMapFailed("could not build the Apple gain map bitmap")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)

        // The `tmap` item is what Apple's decoder reads the headroom from. These are the reverse of
        // the formulas in "Applying Apple HDR effect to your photos" (maker 33/48), exactly as
        // toGainMapHDR encodes them.
        let maker = appleMaker(headroom: headroom)
        var properties: [String: Any] = [:]
        for (key, value) in metadata.properties(outputWidth: sdr.width,
                                                outputHeight: sdr.height,
                                                format: .heic) {
            properties[key as String] = value
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = maker
        let baseCI = CIImage(cgImage: baseCG, options: [.properties: properties])
        let gainCI = CIImage(cgImage: gainCG)

        guard let space = HDREncoding.sdrColorSpace(for: sdr.primaries) else {
            throw GainMapHEICError.gainMapFailed(
                "color space unavailable: \(sdr.primaries.displayName)")
        }
        var ciOptions: [CIImageRepresentationOption: Any] = [.hdrGainMapImage: gainCI]
        ciOptions[CIImageRepresentationOption(
            rawValue: kCGImageDestinationLossyCompressionQuality as String)] = options.quality
        let context = CIContext()
        do {
            // RGBA16 describes the input buffer. The generic HEIF writer still encodes
            // an 8-bit primary item even with that buffer and an Apple gain map.
            if options.bitDepth == 10 {
                try context.writeHEIF10Representation(of: baseCI, to: url,
                                                      colorSpace: space, options: ciOptions)
            } else {
                try context.writeHEIFRepresentation(of: baseCI, to: url, format: .RGBA8,
                                                    colorSpace: space, options: ciOptions)
            }
        } catch {
            throw GainMapHEICError.writeFailed(url, error.localizedDescription)
        }
        // Both HEIF writers honour `CIImage.properties` but not
        // `kCGImageDestinationMetadata`, so the XMP packet is merged into the finished container.
        // Copy-image-source keeps the primary image and its gain-map auxiliary image untouched.
        if let xmp = metadata.xmpMetadata(outputWidth: sdr.width, outputHeight: sdr.height) {
            try mergeXMP(xmp, into: url, format: .heic)
        }
    }

    /// The reverse of Apple's MakerNote 33/48 formulas (the same numbers toGainMapHDR writes).
    /// `33` selects the curve and `48` is the headroom on that curve, in stops.
    private static func appleMaker(headroom: Double) -> [String: Any] {
        let stops = log2(max(1.0001, headroom))
        switch stops {
        case 2.3...:
            return ["33": 1.0, "48": (3.0 - stops) / 70.0]
        case 1.8..<2.3:
            return ["33": 1.0, "48": (2.30303 - stops) / 0.303]
        case 1.6..<1.8:
            return ["33": 0.0, "48": (1.80 - stops) / 20.0]
        default:
            return ["33": 0.0, "48": (1.60101 - stops) / 0.101]
        }
    }

    /// 163 — Apple's gain map in a JPEG.
    ///
    /// Measured: `CGImageDestinationAddAuxiliaryDataInfo(…HDRGainMap…)` writes the auxiliary image but
    /// readers stay at headroom 1. Core Image's JPEG representation with `.hdrGainMapImage` **and** the
    /// `{MakerApple}` block on `CIImage.properties` is the one route that reads back as HDR. The
    /// quality option has the same spelling as ImageIO's destination property.
    @available(macOS 14.1, *)
    private static func writeAppleJPEG(sdr: DisplayImage, map: GainMapPixels, headroom: Double,
                                       to url: URL, options: HDRGainMapOptions,
                                       metadata: ExportMetadataContext) throws {
        let baseCG = try Exporter.cgImage(sdr, bitDepth: options.bitDepth,
                                          space: HDREncoding.sdrColorSpace(for: sdr.primaries),
                                          dither: options.dither8Bit)
        guard let gainCG = map.appleCGImage() else {
            throw GainMapHEICError.gainMapFailed("could not build the Apple gain map bitmap")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        var properties: [String: Any] = [:]
        for (key, value) in metadata.properties(outputWidth: sdr.width,
                                                outputHeight: sdr.height,
                                                format: .jpeg) {
            properties[key as String] = value
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = appleMaker(headroom: headroom)

        let baseCI = CIImage(cgImage: baseCG, options: [.properties: properties])
        let gainCI = CIImage(cgImage: gainCG)
        guard let space = HDREncoding.sdrColorSpace(for: sdr.primaries) else {
            throw GainMapHEICError.gainMapFailed(
                "color space unavailable: \(sdr.primaries.displayName)")
        }
        var ciOptions: [CIImageRepresentationOption: Any] = [.hdrGainMapImage: gainCI]
        ciOptions[CIImageRepresentationOption(
            rawValue: kCGImageDestinationLossyCompressionQuality as String)] = options.quality
        do {
            try CIContext().writeJPEGRepresentation(of: baseCI, to: url, colorSpace: space,
                                                    options: ciOptions)
        } catch {
            throw GainMapHEICError.writeFailed(url, error.localizedDescription)
        }
        if let xmp = metadata.xmpMetadata(outputWidth: sdr.width, outputHeight: sdr.height) {
            try mergeXMP(xmp, into: url, format: .jpeg)
        }
    }

    /// Merge `metadata` into an existing container without re-encoding the pixels (or dropping the
    /// auxiliary gain map). Used only on the Apple path, whose writer has no XMP option.
    private static func mergeXMP(_ metadata: CGImageMetadata, into url: URL,
                                 format: ExportFormat) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw GainMapHEICError.writeFailed(
                url, "cannot reopen the written \(format.rawValue.uppercased())")
        }
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).xmp-\(UUID().uuidString)"
                                    + ".\(format.fileExtension)")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL,
                                                         format.utType.identifier as CFString,
                                                         1, nil) else {
            throw GainMapHEICError.writeFailed(
                url, "no \(format.rawValue.uppercased()) destination for the XMP merge")
        }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: metadata,
                                        kCGImageDestinationMergeMetadata: true]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dest, source, options as CFDictionary, &error) else {
            let why = error.map { ($0.takeRetainedValue() as Error).localizedDescription }
                ?? "copy failed"
            try? FileManager.default.removeItem(at: tmp)
            throw GainMapHEICError.writeFailed(url, why)
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw GainMapHEICError.writeFailed(url, error.localizedDescription)
        }
    }

}

// MARK: - gain map pixels

/// One encoded gain map, ready to hand to ImageIO: RGB interleaved ARGB8, or 8-bit mono.
struct GainMapPixels {
    let width: Int
    let height: Int
    let channels: Int          // 4 (ARGB8) or 1 (L8)
    let data: Data

    var rowBytes: Int { width * channels }

    func appleCGImage() -> CGImage? {
        guard channels == 1, let space = CGColorSpace(name: CGColorSpace.linearGray),
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    /// All 65 536 `Float16` bit patterns through the sRGB piecewise EOTF, built once per process.
    /// A display frame arrives as `[Float16]`, so a table read keyed by `bitPattern` is bit-identical
    /// to `GainMapHEIC.srgbToLinear(Float(half))` without a `pow` per pixel.
    static let srgbHalfTable: [Float] = {
        var table = [Float](repeating: 0, count: 1 << 16)
        for bits in 0..<(1 << 16) {
            table[bits] = GainMapHEIC.srgbToLinear(Float(Float16(bitPattern: UInt16(bits))))
        }
        return table
    }()

    init(sdr: DisplayImage, linear: LinearPixels, headroom: Double,
         mode: HDRExport.GainMap, halfSize: Bool) throws {
        let hdrMax = Float(max(1.0001, headroom))
        let logMax = log2(hdrMax)
        guard logMax > 0 else { throw GainMapHEICError.gainMapFailed("headroom must exceed 1") }

        let w = sdr.width, h = sdr.height
        // Gain at full resolution -> (for `halfSize`) a 2×2 box average of the **gain**, not of
        // the pixels: averaging two linear pictures and then taking their ratio is a different
        // quantity near an edge. Both stages are fused into one row-parallel pass that writes the
        // final encoded bytes directly; no `full`/`reduced` Float arrays nor `[UInt8]` copy.
        let channels = mode == .iso ? 3 : 1
        let outChannels = channels == 3 ? 4 : 1
        let tw = halfSize ? max(1, w / 2) : w
        let th = halfSize ? max(1, h / 2) : h
        let srgbTable = GainMapPixels.srgbHalfTable
        let byteCount = tw * th * outChannels
        let raw = malloc(max(1, byteCount))!
        let out = raw.assumingMemoryBound(to: UInt8.self)
        sdr.rgba.withUnsafeBufferPointer { sBuf in
            linear.rgba.withUnsafeBufferPointer { lBuf in
                DispatchQueue.concurrentPerform(iterations: th) { y in
                    if halfSize {
                        for x in 0..<tw {
                            let y0 = min(h - 1, y * 2)
                            let y1 = min(h - 1, y * 2 + 1)
                            let x0 = min(w - 1, x * 2)
                            let x1 = min(w - 1, x * 2 + 1)
                            let g00 = GainMapPixels.gains(sBuf: sBuf, lBuf: lBuf,
                                                          table: srgbTable,
                                                          pixel: y0 * w + x0, mode: mode,
                                                          hdrMax: hdrMax, logMax: logMax)
                            let g01 = GainMapPixels.gains(sBuf: sBuf, lBuf: lBuf,
                                                          table: srgbTable,
                                                          pixel: y0 * w + x1, mode: mode,
                                                          hdrMax: hdrMax, logMax: logMax)
                            let g10 = GainMapPixels.gains(sBuf: sBuf, lBuf: lBuf,
                                                          table: srgbTable,
                                                          pixel: y1 * w + x0, mode: mode,
                                                          hdrMax: hdrMax, logMax: logMax)
                            let g11 = GainMapPixels.gains(sBuf: sBuf, lBuf: lBuf,
                                                          table: srgbTable,
                                                          pixel: y1 * w + x1, mode: mode,
                                                          hdrMax: hdrMax, logMax: logMax)
                            let i = y * tw + x
                            if channels == 3 {
                                out[i * 4] = 255
                                var s0: Float = 0
                                s0 += g00.r; s0 += g01.r; s0 += g10.r; s0 += g11.r
                                out[i * 4 + 1] = GainMapPixels.encode(s0 / 4)
                                var s1: Float = 0
                                s1 += g00.g; s1 += g01.g; s1 += g10.g; s1 += g11.g
                                out[i * 4 + 2] = GainMapPixels.encode(s1 / 4)
                                var s2: Float = 0
                                s2 += g00.b; s2 += g01.b; s2 += g10.b; s2 += g11.b
                                out[i * 4 + 3] = GainMapPixels.encode(s2 / 4)
                            } else {
                                var s: Float = 0
                                s += g00.r; s += g01.r; s += g10.r; s += g11.r
                                out[i] = GainMapPixels.encode(s / 4)
                            }
                        }
                    } else {
                        for x in 0..<tw {
                            let g = GainMapPixels.gains(sBuf: sBuf, lBuf: lBuf,
                                                        table: srgbTable,
                                                        pixel: y * w + x, mode: mode,
                                                        hdrMax: hdrMax, logMax: logMax)
                            let i = y * tw + x
                            if channels == 3 {
                                out[i * 4] = 255
                                out[i * 4 + 1] = GainMapPixels.encode(g.r)
                                out[i * 4 + 2] = GainMapPixels.encode(g.g)
                                out[i * 4 + 3] = GainMapPixels.encode(g.b)
                            } else {
                                out[i] = GainMapPixels.encode(g.r)
                            }
                        }
                    }
                }
            }
        }
        self.width = tw
        self.height = th
        self.channels = outChannels
        self.data = Data(bytesNoCopy: raw, count: byteCount, deallocator: .free)
    }

    /// Per-source-pixel gain(s): 3 channels for `.iso`, one luminance gain replicated for
    /// `.mono`/`.apple`. Same table lookup and Float expressions as the pre-fusion pass.
    @inline(__always)
    private static func gains(sBuf: UnsafeBufferPointer<Float16>,
                              lBuf: UnsafeBufferPointer<Float16>,
                              table: [Float], pixel: Int,
                              mode: HDRExport.GainMap,
                              hdrMax: Float, logMax: Float) -> (r: Float, g: Float, b: Float) {
        let o = pixel * 4
        switch mode {
        case .iso:
            let s0 = table[Int(sBuf[o].bitPattern)]
            let s1 = table[Int(sBuf[o + 1].bitPattern)]
            let s2 = table[Int(sBuf[o + 2].bitPattern)]
            let l0 = Float(lBuf[o])
            let l1 = Float(lBuf[o + 1])
            let l2 = Float(lBuf[o + 2])
            return (isoGain(hdr: l0, sdr: s0, logMax: logMax),
                    isoGain(hdr: l1, sdr: s1, logMax: logMax),
                    isoGain(hdr: l2, sdr: s2, logMax: logMax))
        case .mono:
            let s0 = table[Int(sBuf[o].bitPattern)]
            let s1 = table[Int(sBuf[o + 1].bitPattern)]
            let s2 = table[Int(sBuf[o + 2].bitPattern)]
            let l0 = Float(lBuf[o])
            let l1 = Float(lBuf[o + 1])
            let l2 = Float(lBuf[o + 2])
            let hdrL = 0.2126 * l0 + 0.7152 * l1 + 0.0722 * l2
            let sdrL = 0.2126 * s0 + 0.7152 * s1 + 0.0722 * s2
            let v = isoGain(hdr: hdrL, sdr: sdrL, logMax: logMax)
            return (v, v, v)
        case .apple:
            let s0 = table[Int(sBuf[o].bitPattern)]
            let s1 = table[Int(sBuf[o + 1].bitPattern)]
            let s2 = table[Int(sBuf[o + 2].bitPattern)]
            let l0 = Float(lBuf[o])
            let l1 = Float(lBuf[o + 1])
            let l2 = Float(lBuf[o + 2])
            let hdrL = 0.2126 * l0 + 0.7152 * l1 + 0.0722 * l2
            let sdrL = 0.2126 * s0 + 0.7152 * s1 + 0.0722 * s2
            let ratio = sdrL <= 0 ? 1 : hdrL / sdrL
            let v = appleGain(ratio: ratio, hdrMax: hdrMax)
            return (v, v, v)
        }
    }

    /// 2×2 box average, per channel. Base dimensions are even by construction (163 §1.6).
    private static func reduce(_ src: [Float], w: Int, h: Int, channels: Int) -> [Float] {
        let tw = max(1, w / 2), th = max(1, h / 2)
        var out = [Float](repeating: 0, count: tw * th * channels)
        let srcBuf = src
        out.withUnsafeMutableBufferPointer { outBuf in
            DispatchQueue.concurrentPerform(iterations: th) { y in
                for x in 0..<tw {
                    for c in 0..<channels {
                        var sum: Float = 0, n: Float = 0
                        for dy in 0..<2 {
                            let yy = min(h - 1, y * 2 + dy)
                            for dx in 0..<2 {
                                let xx = min(w - 1, x * 2 + dx)
                                sum += srcBuf[(yy * w + xx) * channels + c]
                                n += 1
                            }
                        }
                        outBuf[(y * tw + x) * channels + c] = sum / n
                    }
                }
            }
        }
        return out
    }

    private static func luma(_ rgb: [Float]) -> Float {
        0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
    }

    /// ISO: `log2((hdr+k)/(sdr+k)) / log2(hdrmax)`, clamped to the map's [0, 1] cube.
    private static func isoGain(hdr: Float, sdr: Float, logMax: Float) -> Float {
        let ratio = log2((hdr + GainMapHEIC.k) / (max(0, sdr) + GainMapHEIC.k))
        return min(max(ratio / logMax, 0), 1)
    }

    /// Apple: `(hdrLum/sdrLum − 1) / (hdrmax − 1)`, then Rec.709's OETF (the shape Apple's decoder
    /// inverts). Ratio below 1 (a darker alternate) clamps to no gain.
    private static func appleGain(ratio: Float, hdrMax: Float) -> Float {
        var r = (ratio - 1) / (hdrMax - 1)
        r = min(max(r, 0), 1)
        return r < 0.018 ? 4.5 * r : 1.099 * pow(r, 0.45) - 0.099
    }

    private static func encode(_ v: Float) -> UInt8 {
        UInt8(min(max(v, 0), 1) * 255 + 0.5)
    }
}

extension GainMapHEIC {
    /// The sRGB piecewise EOTF. Display P3 uses the same curve (S4's own comment), so one function
    /// decodes either base.
    static func srgbToLinear(_ v: Float) -> Float {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
}
