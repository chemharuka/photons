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
