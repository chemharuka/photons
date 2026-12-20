import CryptoKit
import Foundation

/// Immutable, independently authenticated tables. Only ciphertext is serialized.
struct FilmResourcePack: Codable {
    static let fileName = "PhotonsFilm.pfp"
    static let ticketName = "PhotonsFilm.beta"
    static let originalRevision = "39df50fae355ba548c63114647e453f83224902a7c453db5975ae53a9c333edf"

    enum Failure: Error { case invalidPack, missingTable, invalidKey }
    private let version: Int
    let revision: String
    let keyID: String
    private let entries: [String: Data]

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func context(for name: String) -> Data {
        Data("PhotonsFilm|\(version)|\(revision)|\(keyID)|\(name)".utf8)
    }

    init(tables: [String: Data], key: SymmetricKey) throws {
        guard key.bitCount == 256, !tables.isEmpty else { throw Failure.invalidPack }
        var material = Data()
        for name in tables.keys.sorted() {
            material.append(contentsOf: name.utf8)
            material.append(0)
            material.append(contentsOf: SHA256.hash(data: tables[name]!))
        }
        version = 1
        revision = Self.digest(material)
        keyID = key.withUnsafeBytes { Self.digest(Data($0)) }
        let identity = "PhotonsFilm|\(version)|\(revision)|\(keyID)|"
        entries = try Dictionary(uniqueKeysWithValues: tables.map { name, data in
            let box = try AES.GCM.seal(data, using: key, authenticating: Data((identity + name).utf8))
            guard let combined = box.combined else { throw Failure.invalidPack }
            return (name, combined)
        })
    }

    func serialized() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func read(_ data: Data, expected: Set<String>) throws -> Self {
        let pack = try PropertyListDecoder().decode(Self.self, from: data)
        guard pack.version == 1, pack.revision.count == 64, pack.keyID.count == 64,
              Set(pack.entries.keys) == expected else { throw Failure.invalidPack }
        return pack
    }

    func validKey(_ bytes: Data) -> Bool {
        bytes.count == 32 && Self.digest(bytes) == keyID
    }

    func open(_ name: String, using key: SymmetricKey) throws -> Data {
        guard let combined = entries[name] else { throw Failure.missingTable }
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key, authenticating: context(for: name))
    }
}
