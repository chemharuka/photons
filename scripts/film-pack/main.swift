import Foundation
import CryptoKit

// Operates only on a disposable app copy, before signing. Never accepts keys on
// the command line or mutates the original resources in the Swift package.
let stocks = ["5203", "5207", "5213", "5219", "E100", "Ektar100", "Portra160",
              "Portra400", "ProImage100", "RDPIII", "RVP50", "UltraMax400"]
let names = Set(stocks.map { $0 + ".film" } +
                stocks.filter { !["ProImage100", "UltraMax400"].contains($0) }.map { $0 + ".mtf" })
let fm = FileManager.default
func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw NSError(domain: "FilmPack", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
func run() throws {
    let args = CommandLine.arguments
    try require(args.count == 4 && ["beta", "verify"].contains(args[1]),
                "Usage: film-pack beta|verify APP ORIGINAL_FILM_DIRECTORY")
    let app = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
    let source = URL(fileURLWithPath: args[3], isDirectory: true).standardizedFileURL
    try require(app.pathExtension == "app", "Expected a staged application")
    let mac = fm.fileExists(atPath: app.appendingPathComponent("Contents/Info.plist").path)
    let resources = mac ? app.appendingPathComponent("Contents/Resources") : app
    let target = resources.appendingPathComponent("Photons_PhotonsCore.bundle")
        .appendingPathComponent(mac ? "Contents/Resources/FilmData" : "FilmData")
    let actual = target.resolvingSymlinksInPath().path + "/"
    let inputs = source.resolvingSymlinksInPath().path + "/"
    try require(actual.hasPrefix(app.resolvingSymlinksInPath().path + "/") &&
                !actual.hasPrefix(inputs) && !inputs.hasPrefix(actual), "Refusing to modify the input directory")
    let packURL = target.appendingPathComponent(FilmResourcePack.fileName)
    let ticket = resources.appendingPathComponent(FilmResourcePack.ticketName)
    let tables = try Dictionary(uniqueKeysWithValues: names.map { name -> (String, Data) in
        let data = try Data(contentsOf: source.appendingPathComponent(name))
        try require(data.starts(with: (name.hasSuffix(".mtf") ? "MTF1" : "FL01").utf8), "Invalid table \(name)")
        return (name, data)
    })
    if args[1] == "beta" {
        try require(fm.fileExists(atPath: target.path), "Missing app FilmData directory")
        let key = SymmetricKey(size: .bits256)
        let pack = try FilmResourcePack(tables: tables, key: key)
        // Auto-activation is deliberately limited to the already public calibration.
        try require(pack.revision == FilmResourcePack.originalRevision, "Private calibration requires separate provisioning")
        try pack.serialized().write(to: packURL, options: .atomic)
        try key.withUnsafeBytes { try Data($0).write(to: ticket, options: .atomic) }
        for name in names {
            let file = target.appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        }
    }
    let pack = try FilmResourcePack.read(Data(contentsOf: packURL), expected: names)
    let bytes = try Data(contentsOf: ticket)
    try require(pack.validKey(bytes) && pack.revision == FilmResourcePack.originalRevision, "Unexpected auto-activation pack")
    let key = SymmetricKey(data: bytes)
    for (name, table) in tables {
        try require(try pack.open(name, using: key) == table, "Round-trip failed for \(name)")
    }
    let files = try fm.subpathsOfDirectory(atPath: app.path)
    try require(!files.contains { ["film", "mtf"].contains(($0 as NSString).pathExtension.lowercased()) },
                "Unencrypted film tables found in app")
    print("Verified 12 colour tables and 10 MTF tables, revision \(pack.revision.prefix(12))")
}
do { try run() } catch {
    FileHandle.standardError.write(Data("Film packaging failed: \(error.localizedDescription)\n".utf8))
    exit(1)
}
