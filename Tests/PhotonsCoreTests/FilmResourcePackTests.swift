import CryptoKit
import XCTest
@testable import PhotonsCore

final class FilmResourcePackTests: XCTestCase {
    private let data = ["one.film": Data("FL01-one".utf8), "two.mtf": Data("MTF1-two".utf8)]

    func testContentRevisionIgnoresEncryptionRandomness() throws {
        let key = SymmetricKey(size: .bits256)
        let one = try FilmResourcePack(tables: data, key: key)
        let two = try FilmResourcePack(tables: data, key: key)
        XCTAssertEqual(one.revision, two.revision)
        XCTAssertNotEqual(try one.serialized(), try two.serialized())
        XCTAssertNotEqual(one.revision, try FilmResourcePack(tables: ["one.film": Data()], key: key).revision)
        let decoded = try FilmResourcePack.read(one.serialized(), expected: Set(data.keys))
        for (name, bytes) in data {
            XCTAssertEqual(try decoded.open(name, using: key), bytes)
            XCTAssertThrowsError(try decoded.open(name, using: SymmetricKey(size: .bits256)))
        }
        XCTAssertThrowsError(try FilmResourcePack.read(one.serialized(), expected: ["one.film"]))
        XCTAssertThrowsError(try FilmResourcePack(tables: data, key: .init(size: .bits128)))
    }

    func testTamperedOrSwappedTableCannotRender() throws {
        let key = SymmetricKey(size: .bits256)
        let pack = try FilmResourcePack(tables: data, key: key)
        let raw = try PropertyListSerialization.propertyList(from: pack.serialized(), format: nil)
        var object = try XCTUnwrap(raw as? [String: Any])
        let entries = try XCTUnwrap(object["entries"] as? [String: Data])
        var damaged = try XCTUnwrap(entries["one.film"])
        damaged[damaged.count - 1] ^= 1
        for replacement in [damaged, try XCTUnwrap(entries["two.mtf"])] {
            var changed = entries
            changed["one.film"] = replacement
            object["entries"] = changed
            let bytes = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
            let decoded = try FilmResourcePack.read(bytes, expected: Set(data.keys))
            XCTAssertThrowsError(try decoded.open("one.film", using: key))
        }
    }
}

private final class MemoryAccessStore: FilmAccessStore {
    var values: [String: Data] = [:]
    var writes = 0
    func read(_ account: String) -> Data? { values[account] }
    func write(_ data: Data, account: String) { values[account] = data; writes += 1 }
}

extension FilmResourcePackTests {
    func testAutoActivationOfflineReopenAndKeyRotation() throws {
        let files = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/PhotonsCore/FilmData")
        let tables = try Dictionary(uniqueKeysWithValues: FilmResources.inventory.map {
            ($0, try Data(contentsOf: files.appendingPathComponent($0)))
        })
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let keys = MemoryAccessStore()
        let packURL = tmp.appendingPathComponent(FilmResourcePack.fileName)
        let ticket = tmp.appendingPathComponent(FilmResourcePack.ticketName)
        for i in 1...2 {
            let key = SymmetricKey(size: .bits256)
            let pack = try FilmResourcePack(tables: tables, key: key)
            XCTAssertEqual(pack.revision, FilmResourcePack.originalRevision)
            try pack.serialized().write(to: packURL)
            let first = FilmResources(folder: tmp, ticket: ticket, keys: keys)
            XCTAssertThrowsError(try first.table(.vision5207, mtf: true))
            try key.withUnsafeBytes { try Data($0).write(to: ticket) }
            XCTAssertEqual(try first.table(.vision5207, mtf: true), tables["5207.mtf"])
            XCTAssertEqual(keys.writes, i)
            try FileManager.default.removeItem(at: ticket)
            let offline = FilmResources(folder: tmp, ticket: ticket, keys: keys)
            for stock in FilmStock.allCases {
                XCTAssertEqual(try offline.table(stock, mtf: false), tables[stock.rawValue + ".film"])
                if stock.supportsMTF {
                    XCTAssertEqual(try offline.table(stock, mtf: true), tables[stock.rawValue + ".mtf"])
                }
            }
            XCTAssertEqual(keys.writes, i)
        }
        try Data("invalid".utf8).write(to: packURL)
        try tables["5207.film"]!.write(to: tmp.appendingPathComponent("5207.film"))
        let damaged = FilmResources(folder: tmp, ticket: ticket, keys: keys)
        XCTAssertThrowsError(try damaged.table(.vision5207, mtf: false))
    }

    func testBetaTicketDoesNotAuthorizeOtherData() throws {
        let key = SymmetricKey(size: .bits256)
        let pack = try FilmResourcePack(tables: data, key: key)
        let keys = MemoryAccessStore()
        XCTAssertThrowsError(try pack.access(keys: keys) { key.withUnsafeBytes { Data($0) } })
        XCTAssertEqual(keys.writes, 0)
    }
}
