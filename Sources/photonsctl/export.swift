import Foundation
import PhotonsCore
import PhotonsExport
import PhotonsCatalog
import ImageIO

// MARK: - photonsctl export batch
//
//   photonsctl export batch <pkg> --out <dir> --preset <preset.json>
//                          [--ids id… | --rating N] [--limit N] [--concurrency 2] [--json]
//                          [--sharpen-amount <num>] [--sharpen-radius <num>]
//                          [--sharpen-masking <num>] [--resampling <area|lanczos3>]
//                          [--ceiling EV]
//
// 679 — `--preset` also accepts a file name (with or without `.json`) from the default preset
// directory (`~/Library/Application Support/Photons/export-presets`).
//
// 658 — the optional override flags are applied on top of the loaded preset for this invocation
// only; the preset file itself is never rewritten.
//
// One row per asset, rendered through the same graph as the screen (D12: export = scale 1,
// headroom 1) and encoded by `Exporter`. Everything export-shaped lives in `PhotonsExport`; this
// file is the plumbing between a catalog and that engine.
//
// `--preset` and `--concurrency` are not in `Args.valueFlags` (main.swift), so they are read off
// `CommandLine.arguments` the same way `develop.swift` reads `--asset`. That keeps this milestone's
// footprint on `main.swift` to the subcommand registration.

func exportFlag(_ name: String) -> String? {
    let argv = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < argv.count {
        let token = argv[i]
        if token == name, i + 1 < argv.count { return argv[i + 1] }
        if token.hasPrefix(name + "=") { return String(token.dropFirst(name.count + 1)) }
        i += 1
    }
    return nil
}

func exportDate(_ iso: String?) -> Date? {
    guard let iso, !iso.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    if let d = f.date(from: iso) { return d }
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: iso)
}

func cmdExport(_ a: Args) throws {
    guard let sub = a.positional.first else { die("export needs a subcommand: batch") }
    switch sub {
    case "batch": try cmdExportBatch(a)
    case "presets": try cmdExportPresets(a)
    default: die("unknown export verb '\(sub)' (batch, presets)")
    }
}

func cmdExportBatch(_ a: Args) throws {
    guard a.positional.count >= 2 else {
        die("export batch <pkg> --out <dir> --preset <file.json> "
            + "[--ids id… | --rating N] [--limit N] [--json] "
            + "[--sharpen-amount <num>] [--sharpen-radius <num>] "
            + "[--sharpen-masking <num>] [--resampling <area|lanczos3>] "
            + "[--ceiling EV]")
    }
    guard let outPath = a.value("--out") else { die("export batch needs --out <dir>") }
    guard let presetPath = exportFlag("--preset") else {
        die("export batch needs --preset <file.json>  (a saved ExportPreset; see docs)")
    }
    guard let presetURL = ExportPresetLocation.resolve(presetPath) else {
        die("no such preset: \(presetPath) (also tried "
            + "\(ExportPresetLocation.defaultDirectory().path)/\(presetPath)[.json])")
    }
    var preset = try ExportPreset.load(from: presetURL)

    // MARK: 658 — per-invocation overrides on top of the preset file.
    // The override flags are not in `Args.valueFlags` (main.swift), so like `--preset` and
    // `--concurrency` they are also read directly from argv via `exportFlag`.
    func stringOverride(_ flag: String) -> String? {
        a.value(flag) ?? exportFlag(flag)
    }
    func doubleOverride(_ flag: String) -> Double? {
        guard let raw = stringOverride(flag) else { return nil }
        guard let v = Double(raw), v.isFinite else { die("\(flag) expects a number") }
        return v
    }
    let resamplingRaw = stringOverride("--resampling")
    var resamplingOverride: ExportResampling?
    if let resamplingRaw {
        guard let r = ExportResampling(rawValue: resamplingRaw) else {
            die("--resampling must be one of area, lanczos3")
        }
        resamplingOverride = r
    }
    let overrides = ExportOverrides(
        sharpeningAmount: doubleOverride("--sharpen-amount"),
        sharpeningRadius: doubleOverride("--sharpen-radius"),
        sharpeningMasking: doubleOverride("--sharpen-masking"),
        resampling: resamplingOverride)
    overrides.apply(to: &preset)

    // 800 — export follows the screen's picture ceiling (`HighlightCeiling.current`); an explicit
    // `--ceiling EV` overrides it for this invocation, matching the render verb's unit.
    let highlightCeiling: Double
    if let raw = a.value("--ceiling") ?? exportFlag("--ceiling") {
        guard let ev = Double(raw), ev.isFinite else {
            die("--ceiling expects a number (EV above white)")
        }
        highlightCeiling = HighlightCeiling.linear(ev: ev)
    } else {
        highlightCeiling = HighlightCeiling.current
    }

    let outDir = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
    let catalog = openLibrary(a, index: 1)

    // 718 — parse/validate before selection so a bad --concurrency fails fast (not after an export scan).
    var requestedConcurrency = BatchExporter.defaultConcurrency
    if let raw = exportFlag("--concurrency") {
        guard let n = Int(raw), n > 0 else { die("--concurrency expects a positive integer") }
        requestedConcurrency = n
    }
    let concurrency = min(max(requestedConcurrency, 1), 2)

    // MARK: selection — the same filter the other CLI verbs use, so "rating ≥ 3" means one thing.
    var assets: [Asset] = []
    let ids = a.all("--ids")
    if !ids.isEmpty {
        for id in ids {
            guard let asset = try catalog.asset(id: id) else { die("no asset with id \(id)") }
            assets.append(asset)
        }
    } else {
        var filter = AssetFilter()
        if let raw = a.value("--rating") {
            guard let n = Int(raw), (0...5).contains(n) else {
                die("--rating expects an integer 0...5")
            }
            filter.ratingAtLeast = n
        }
        filter.cameraKey = a.value("--camera")
        if let raw = a.value("--limit") {
            guard let n = Int(raw), n > 0 else {
                die("--limit expects a positive integer")
            }
            filter.limit = n
        }
        assets = try catalog.assets(filter)
    }
    guard !assets.isEmpty else { die("no assets matched") }

    // MARK: items — the document is the catalog's, never a side file.
    var nativeSizes: [String: ImageSize] = [:]
    var items: [ExportItem] = []
    for asset in assets {
        let url = try catalog.fileURL(for: asset)
        if let w = asset.width, let h = asset.height, w > 0, h > 0 {
            nativeSizes[asset.id] = ImageSize(width: w, height: h)
        }
        items.append(ExportItem(id: asset.id,
                                name: (asset.filename as NSString).deletingPathExtension,
                                captureDate: exportDate(asset.captureTime),
                                rating: asset.rating,
                                edit: try catalog.develop(forAsset: asset.id),
                                sourceURL: url,
                                cameraKey: asset.cameraKey))
    }

    let decodedSoFar = catalog.developDecodeFailures
    if decodedSoFar > 0 {
        err("warning: \(decodedSoFar) develop blob(s) did not decode; those assets export as .neutral")
    }

    // MARK: the renderer — one decode + one render per asset, at the preset's scale.
    let renderer: (ExportItem, ExportPreset) throws -> DisplayImage = { item, preset in
        guard let url = item.sourceURL else {
            throw ExportError.encodeFailed("\(item.name): no source file")
        }
        let edit = item.edit ?? .neutral
        let decoder = try RAWDecoder()
        let native: ImageSize
        if let known = nativeSizes[item.id] {
            native = known
        } else {
            let probe = try decoder.probe(url)
            native = ImageSize(width: probe.nativeWidth, height: probe.nativeHeight)
        }
        // Long edge applies to the *cropped* picture, which is what the file will contain.
        let content = edit.geometry.outputPixels(in: native)
        let scale = preset.renderScale(content: content)
        let decodeScale = decodeScaleLadder(scale)
        // 194: develop at the document's own balance — the export is the settled picture, not a
        // prediction of it. The decoder version and the four detail amounts are decode inputs too:
        // exporting without them silently developed at Apple's default even when the document named
        // v9, and shipped the untouched NR/detail amounts while the screen showed the adjusted ones.
        let inputs = edit.decodeInputs
        let exportWhiteBalance = inputs.whiteBalance
        let outcome = try decoder.decodeDetailed(url, options: DecodeOptions(
            decoderVersion: inputs.decoderVersion,
            decoderVersionPolicy: inputs.decoderVersionPolicy,
            decoderStoredVersion: inputs.decoderStoredVersion,
            decoderResolvedVersion: inputs.decoderResolvedVersion,
            scale: decodeScale,
            whiteBalance: exportWhiteBalance,
            detail: inputs.detail))
        let decoded = outcome.image

        let identity = "export|\(item.id)|v\(decoded.decoderVersion)"
            + String(format: "|s%.4f", decodeScale)
        // 2026-10-28 (P1b) — the same one-shot pool policy the window's export uses (`UIExportRenderer`):
        // nothing retained between frames, no stage cache for a frame that can never hit one, and
        // everything handed back when the image is done, so a 60 Mpx batch runs at one export's
        // working set instead of accumulating one per image.
        let graph = try RenderGraph(input: RenderInput(image: decoded, identity: identity,
                                                      sourceURL: url,
                                                      lensProfile: outcome.lensProfile,
                                                      whiteBalance: exportWhiteBalance),
                                    textureRetention: .none)
        defer { graph.releaseAllTextures() }
        let renderScale = scale / Double(decodeScale)
        let linearRender: () throws -> DisplayImage = {
            let linearDisplay = ExportDisplayOptions.make(primaries: preset.colorSpace,
                                                          bitDepth: 16,
                                                          linearOutput: true,
                                                          ceiling: highlightCeiling)
            let linearResult = try graph.render(edit, options: RenderOptions(canvas: nil,
                                                                             scale: renderScale,
                                                                             display: linearDisplay,
                                                                             useCache: false,
                                                                             wantsPixels: true))
            guard let linear = linearResult.display else {
                throw BatchExportError.noPixels(item.name)
            }
            return linear
        }
        // 752 — PQ/HLG `Exporter.write` goes straight to `HDREncoding.write`, which reads only the
        // linear companion. The SDR render below (and its full-frame readback) is discarded for
        // those kinds, so do only the linear render and carry its pixels as the unused SDR base
        // (same width/height/primaries, so sharpening/watermark keep their input shape).
        if preset.isHDR && (preset.hdrKind == .hlg || preset.hdrKind == .pq) {
            let linear = try linearRender()
            return DisplayImage(width: linear.width, height: linear.height,
                                rgba: linear.rgba,
                                primaries: linear.primaries,
                                bitDepth: preset.effectiveBitDepth,
                                linear: LinearPixels(linear))
        }
        let display = ExportDisplayOptions.make(primaries: preset.colorSpace,
                                                bitDepth: preset.effectiveBitDepth,
                                                ceiling: highlightCeiling)
        let options = RenderOptions(canvas: nil,
                                    scale: renderScale,
                                    display: display,
                                    useCache: false,
                                    wantsPixels: true)
        let result = try graph.render(edit, options: options)
        guard let pixels = result.display else {
            throw BatchExportError.noPixels(item.name)
        }

        // 100 — HDR: the SDR frame above is the file's base and is exactly what a non-HDR export
        // renders (same options, same call). The linear exit is a second render of the *same*
        // document through S4 only (`s4_display_linear`): same matrix, no OETF, **and (503) the same
        // picture ceiling** — the exit clamps to `DisplayOptions.highlightCeiling` after the matrix,
        // so an HDR file cannot keep highlights the screen would have cut.
        guard preset.isHDR else { return pixels }
        let linear = try linearRender()
        return pixels.withLinear(LinearPixels(linear))
    }

    // M5's ceiling is two: the flag exists to *lower* it (serial for debugging), never to raise it.
    // `BatchExporter` itself accepts up to 8 so a later UI can make a different call.
    let t0 = CFAbsoluteTimeGetCurrent()
    let report = BatchExporter.run(items: items, preset: preset, outputDirectory: outDir,
                                   concurrency: concurrency, rendererAppliesPercent: true,
                                   render: renderer)
    let wall = CFAbsoluteTimeGetCurrent() - t0

    // MARK: report
    let written = report.written
    let failures = report.failures
    let perImage = written.isEmpty ? 0 : wall / Double(written.count)

    if a.has("--json") {
        note(jsonLine([
            "assets": items.count,
            "written": written.count,
            "failed": failures.count,
            "seconds": (wall * 1000).rounded() / 1000,
            "perImage": (perImage * 1000).rounded() / 1000,
            "p50": (report.p50 * 1000).rounded() / 1000,
            "p95": (report.p95 * 1000).rounded() / 1000,
            "concurrency": report.requestedConcurrency,
            "peakConcurrency": report.peakConcurrency,
            "bytes": report.bytes,
            "preset": preset.reportFields,
            "files": written.map { $0.fileURL?.path ?? "" },
            "failures": failures.map { "\($0.sourceName): \($0.error ?? "unknown")" },
        ]))
    } else {
        note("export     \(items.count) asset\(items.count == 1 ? "" : "s") → "
             + "\(written.count) file\(written.count == 1 ? "" : "s")"
             + (failures.isEmpty ? "" : ", \(failures.count) failed")
             + String(format: "  in %.2f s (%.2f s/image)", wall, perImage))
        note("preset     \(preset.summary)")
        note(String(format: "timing     p50 %.2f s  p95 %.2f s  peak %d of %d worker%@",
                    report.p50, report.p95, report.peakConcurrency, report.requestedConcurrency,
                    report.requestedConcurrency == 1 ? "" : "s"))
        note("output     \(outDir.path)  \(String(format: "%.1f MB", Double(report.bytes) / 1e6))")
        for outcome in written where !outcome.warnings.isEmpty {
            for warning in outcome.warnings {
                err("warning    \(outcome.sourceName): \(warning)")
            }
        }
        for failure in failures {
            err("failed     \(failure.sourceName): \(failure.error ?? "unknown")")
        }
    }
    if !failures.isEmpty { exit(2) }
}
