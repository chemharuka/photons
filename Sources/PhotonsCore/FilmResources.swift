import CryptoKit
import Foundation
import Security
import OSLog

/// One immutable pack per signed build. Reader instances share decrypted MTF
/// banks, but the much larger grids live only in the requesting render graph.
final class FilmResources: @unchecked Sendable {
    static let shared = FilmResources(bundle: .module, app: .main)
    private let folder: URL
    private let packURL: URL
    private let ticket: URL
    private let sealed: Bool
    private let keys: FilmAccessStore
    private let lock = NSLock()
    private var unlocked: (FilmResourcePack, SymmetricKey)?
    private var banks: [FilmStock: Data] = [:]

    static let inventory = Set(FilmStock.allCases.flatMap { stock in
        ([stock.rawValue + ".film"] + (stock.supportsMTF ? [stock.rawValue + ".mtf"] : []))
    })

    private convenience init(bundle: Bundle, app: Bundle) {
        self.init(folder: (bundle.resourceURL ?? bundle.bundleURL).appendingPathComponent("FilmData"),
                  ticket: (app.resourceURL ?? app.bundleURL).appendingPathComponent(FilmResourcePack.ticketName),
                  keys: FilmKeychain())
    }

    init(folder: URL, ticket: URL, keys: FilmAccessStore) {
        self.folder = folder
        packURL = folder.appendingPathComponent(FilmResourcePack.fileName)
        self.ticket = ticket
        self.keys = keys
        sealed = FileManager.default.fileExists(atPath: packURL.path)
            || FileManager.default.fileExists(atPath: ticket.path)
    }

    func table(_ stock: FilmStock, mtf: Bool) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if mtf, let bank = banks[stock] { return bank }
        let name = stock.rawValue + (mtf ? ".mtf" : ".film")
        guard Self.inventory.contains(name) else { throw FilmResourcePack.Failure.missingTable }
        let bytes: Data
        if sealed {
            if unlocked == nil {
                let pack = try FilmResourcePack.read(Data(contentsOf: packURL, options: .mappedIfSafe),
                                                    expected: Self.inventory)
                let key = try pack.access(keys: keys) { try Data(contentsOf: ticket) }
                unlocked = (pack, key)
            }
            guard let (pack, key) = unlocked else { throw FilmResourcePack.Failure.invalidKey }
            bytes = try pack.open(name, using: key)
        } else {
            // Unpackaged SwiftPM development and the original open source assets.
            bytes = try Data(contentsOf: folder.appendingPathComponent(name), options: .mappedIfSafe)
        }
        if mtf { banks[stock] = bytes }
        return bytes
    }
}

protocol FilmAccessStore {
    func read(_ account: String) -> Data?
    func write(_ data: Data, account: String)
}

extension FilmResourcePack {
    func access(keys: FilmAccessStore, ticket: () throws -> Data) throws -> SymmetricKey {
        if let cached = keys.read(revision), validKey(cached) { return SymmetricKey(data: cached) }
        // The automatic beta ticket must never authorize a new calibration.
        guard revision == Self.originalRevision else { throw Failure.invalidKey }
        let bytes = try ticket()
        guard validKey(bytes) else { throw Failure.invalidKey }
        keys.write(bytes, account: revision)
        return SymmetricKey(data: bytes)
    }
}

private struct FilmKeychain: FilmAccessStore {
    private func query(_ account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Photons") + ".film.beta.v1",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        #if os(macOS)
        // Locally ad-hoc signed copies use the login keychain. Signed applications
        // with an application identifier can use the data protection keychain.
        if let task = SecTaskCreateFromSelf(nil),
           SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) != nil {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        #endif
        return query
    }

    func read(_ account: String) -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess else { return nil }
        return value as? Data
    }

    func write(_ data: Data, account: String) {
        let identity = query(account)
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        if status != errSecSuccess {
            // A locked or unavailable keychain must not interrupt an open beta export.
            Logger().notice("Film activation cached in memory only (Keychain status \(status))")
        }
    }
}
