import Foundation
import Security

@testable import DotCore

/// The one `DOT_API_KEYS` item, held in memory.
///
/// A test that reaches the credential code with a key must hand it a bundle
/// store backed by this item instead of the shared one: the shared store reads
/// and writes the person's login Keychain. The same bytes an in-memory
/// `CredentialKeychainContext` hands back are what the production store reads
/// from the Keychain, so the binding rules are exercised unchanged.
final class MemoryCredentialKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var generic: Data?
    private(set) var writes = 0

    func context() -> CredentialKeychainContext {
        CredentialKeychainContext(
            copyHandler: { [self] query in copy(query) },
            addHandler: { [self] query in apply(query) },
            updateHandler: { [self] _, attributes in apply(attributes) },
            deleteHandler: { [self] _ in
                lock.lock()
                defer { lock.unlock() }
                guard data != nil else { return errSecItemNotFound }
                data = nil
                generic = nil
                return errSecSuccess
            }
        )
    }

    /// A bundle store over this item.
    ///
    /// - Parameter account: the item's account; each test uses its own so two
    ///   stores in one run cannot look like each other.
    /// - Returns: the store.
    func store(account: String = "com.anandlo.dot.memory-test") -> CredentialBundleStore {
        CredentialBundleStore(context: context(), account: account, legacyAccount: "anandlo-test")
    }

    /// Holds the given key map, the way a save leaves the item.
    ///
    /// - Parameter map: provider ids and reserved `endpoint-origin:` entries.
    func seed(_ map: [String: String]) {
        let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys])
        lock.lock()
        self.data = data
        self.generic = Data(
            map.keys.filter { !$0.hasPrefix("endpoint-origin:") }.sorted().joined(separator: ",").utf8
        )
        lock.unlock()
    }

    /// The stored JSON, read the way an older build reads it.
    func decoded() -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: String]
    }

    /// The attribute list, as the Keychain holds it.
    func genericList() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return generic.map { String(decoding: $0, as: UTF8.self) }
    }

    private func copy(_ query: [String: Any]) -> CredentialCopyResult {
        lock.lock()
        defer { lock.unlock() }
        guard let data else { return CredentialCopyResult(status: errSecItemNotFound) }
        if query[kSecReturnData as String] as? Bool == true {
            return CredentialCopyResult(status: errSecSuccess, item: data as CFTypeRef)
        }
        var attributes: [String: Any] = [:]
        if let generic { attributes[kSecAttrGeneric as String] = generic }
        return CredentialCopyResult(status: errSecSuccess, item: attributes as CFDictionary as CFTypeRef)
    }

    private func apply(_ values: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        if let newData = values[kSecValueData as String] as? Data { data = newData }
        if let newGeneric = values[kSecAttrGeneric as String] as? Data { generic = newGeneric }
        writes += 1
        return errSecSuccess
    }
}
