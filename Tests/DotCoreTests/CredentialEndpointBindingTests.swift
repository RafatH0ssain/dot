import Foundation
import Security
import XCTest

@testable import DotCore

/// The bundle item's bytes, held in memory, for the endpoint-binding tests.
private final class BindingKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var generic: Data?
    private(set) var writes = 0

    func context() -> CredentialKeychainContext {
        CredentialKeychainContext(
            copyHandler: { [self] query in copy(query) },
            addHandler: { [self] query in add(query) },
            updateHandler: { [self] query, attributes in update(query, attributes: attributes) },
            deleteHandler: { [self] query in delete(query) }
        )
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

    private func add(_ query: [String: Any]) -> OSStatus {
        apply(query)
    }

    private func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        apply(attributes)
    }

    private func delete(_ query: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        guard data != nil else { return errSecItemNotFound }
        data = nil
        generic = nil
        return errSecSuccess
    }

    private func apply(_ values: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        if let newData = values[kSecValueData as String] as? Data { data = newData }
        if let newGeneric = values[kSecAttrGeneric as String] as? Data { generic = newGeneric }
        writes += 1
        return errSecSuccess
    }

    /// The stored JSON, read the way an older build reads it.
    func decoded() -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: String]
    }

    func genericList() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return generic.map { String(decoding: $0, as: UTF8.self) }
    }

    func seed(_ map: [String: String]) {
        let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys])
        lock.lock()
        self.data = data
        self.generic = Data(
            map.keys.filter { !$0.hasPrefix("endpoint-origin:") }.sorted().joined(separator: ",").utf8
        )
        lock.unlock()
    }
}

/// Whether a stored key may go to an address, and where the binding lives.
///
/// A key belongs to one origin (scheme, lowercased host, effective port),
/// stored beside the key inside the one Keychain item. This file tests the
/// rules that decide whether the key may be sent, the reserved-entry layout,
/// and that an old flat `[String: String]` reader still decodes the item.
final class CredentialEndpointBindingTests: XCTestCase {
    private let provider = ProviderIdentifier.openAI
    private let key = "dot-test-key"
    private let account = "com.anandlo.dot.binding-test"

    private func makeStore(_ keychain: BindingKeychain) -> CredentialBundleStore {
        CredentialBundleStore(
            context: keychain.context(),
            account: account,
            legacyAccount: "anandlo-test"
        )
    }

    private func makeCache(key: String? = nil) -> CredentialCache {
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        if let key { cache.store(key, for: provider) }
        return cache
    }

    private func url(_ string: String) -> URL { URL(string: string)! }

    // MARK: - Origins

    func testAnOriginIsTheSchemeHostAndEffectivePort() {
        XCTAssertEqual(EndpointOrigin(url: url("https://API.OpenAI.com/v1/audio"))?.description, "https://api.openai.com:443")
        XCTAssertEqual(EndpointOrigin(url: url("https://api.openai.com:443/v1"))?.description, "https://api.openai.com:443")
        XCTAssertEqual(EndpointOrigin(url: url("https://api.openai.com:8443/v1"))?.description, "https://api.openai.com:8443")
        XCTAssertEqual(EndpointOrigin(url: url("http://127.0.0.1/v1"))?.description, "http://127.0.0.1:80")
        XCTAssertEqual(EndpointOrigin(url: url("http://127.0.0.1:8765/v1"))?.description, "http://127.0.0.1:8765")
        XCTAssertEqual(EndpointOrigin(url: url("http://[::1]:8080/v1"))?.description, "http://[::1]:8080")
        XCTAssertEqual(EndpointOrigin(string: "https://api.openai.com:443")?.description, "https://api.openai.com:443")
    }

    func testAnAddressWithNoHostOrAnUnspokenSchemeIsNotAnOrigin() {
        XCTAssertNil(EndpointOrigin(url: url("file:///etc/passwd")))
        XCTAssertNil(EndpointOrigin(url: url("ftp://example.com/file")))
        XCTAssertNil(EndpointOrigin(string: "https://api.openai.com:443/v1"))
        XCTAssertNil(EndpointOrigin(string: "not an origin"))
    }

    // MARK: - First use and mismatches

    func testAnUnboundKeyAtTheBuiltInEndpointBindsWithoutAQuestion() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)
        let cache = makeCache(key: key)

        let result = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("https://api.openai.com/v1/audio/transcriptions"),
            purpose: .active,
            credentials: cache,
            bundle: store
        )
        XCTAssertEqual(result, .allowed(key))
        XCTAssertEqual(try store.endpointOrigin(for: provider), "https://api.openai.com:443")
    }

    func testAnUnboundKeyAtACustomAddressNeedsConfirmationAndStaysUnbound() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)

        let result = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("http://127.0.0.1:8765/v1/audio/transcriptions"),
            purpose: .active,
            credentials: makeCache(key: key),
            bundle: store
        )
        XCTAssertEqual(result, .needsConfirmation(oldOrigin: nil, newOrigin: "http://127.0.0.1:8765"))
        XCTAssertNil(try store.endpointOrigin(for: provider))
    }

    func testABoundKeyAtTheSameOriginIsAllowedWithNoQuestion() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key, "endpoint-origin:\(provider)": "https://api.openai.com:443"])
        let store = makeStore(keychain)
        let result = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("https://api.openai.com/v1/models"),
            purpose: .active,
            credentials: makeCache(key: key),
            bundle: store
        )
        XCTAssertEqual(result, .allowed(key))
    }

    func testAChangedAddressNeedsConfirmationAndCarriesBothOrigins() throws {
        for (bound, endpoint, newOrigin) in [
            ("https://api.openai.com:443", "https://other.example/v1/audio", "https://other.example:443"),
            ("http://127.0.0.1:8765", "http://127.0.0.1:8766/v1/audio", "http://127.0.0.1:8766"),
            ("http://127.0.0.1:8765", "http://192.168.1.5:8765/v1/audio", "http://192.168.1.5:8765"),
            ("https://api.openai.com:443", "https://api.openai.com:8443/v1/audio", "https://api.openai.com:8443"),
            ("http://127.0.0.1:8765", "http://localhost:8765/v1/audio", "http://localhost:8765"),
        ] {
            let keychain = BindingKeychain()
            keychain.seed([provider: key, "endpoint-origin:\(provider)": bound])
            let store = makeStore(keychain)
            let result = CredentialEndpointBinding.authorize(
                providerID: provider,
                endpoint: url(endpoint),
                purpose: .active,
                credentials: makeCache(key: key),
                bundle: store
            )
            XCTAssertEqual(
                result,
                .needsConfirmation(oldOrigin: bound, newOrigin: newOrigin),
                "\(bound) -> \(endpoint)"
            )
            XCTAssertEqual(try store.endpointOrigin(for: provider), bound, "the old binding moved without a person's answer")
        }
    }

    func testAPassiveRequestNeverBindsAndNeverSendsAnUnboundOrMismatchedKey() throws {
        // Unbound key: no binding, no send.
        let unbound = BindingKeychain()
        unbound.seed([provider: key])
        let unboundStore = makeStore(unbound)
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: provider,
                endpoint: url("https://api.openai.com/v1/models"),
                purpose: .passive,
                credentials: makeCache(key: key),
                bundle: unboundStore
            ),
            .notChecked
        )
        XCTAssertNil(try unboundStore.endpointOrigin(for: provider), "a passive request bound the key")

        // Bound key, another address: no send.
        let mismatch = BindingKeychain()
        mismatch.seed([provider: key, "endpoint-origin:\(provider)": "https://api.openai.com:443"])
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: provider,
                endpoint: url("https://other.example/v1/models"),
                purpose: .passive,
                credentials: makeCache(key: key),
                bundle: makeStore(mismatch)
            ),
            .notChecked
        )

        // Bound key, its own address: allowed.
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: provider,
                endpoint: url("https://api.openai.com/v1/models"),
                purpose: .passive,
                credentials: makeCache(key: key),
                bundle: makeStore(mismatch)
            ),
            .allowed(key)
        )
    }

    func testAKeyThatWasNeverResolvedIsNotChecked() {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: provider,
                endpoint: url("https://api.openai.com/v1/audio"),
                purpose: .active,
                credentials: makeCache(key: nil),
                bundle: makeStore(keychain)
            ),
            .notChecked
        )
    }

    // MARK: - The reserved entry

    func testABindingIsAReservedEntryThatAnOldFlatReaderStillDecodes() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key, "endpoint-origin:\(provider)": "https://api.openai.com:443"])
        let store = makeStore(keychain)

        XCTAssertEqual(try store.key(for: provider), key)
        XCTAssertEqual(try store.endpointOrigin(for: provider), "https://api.openai.com:443")
        XCTAssertEqual(store.storedProviderIDs(), [provider], "the binding was listed as a provider id")

        // An older build reads the item as one flat map of provider id to key.
        let flat = try XCTUnwrap(keychain.decoded())
        XCTAssertEqual(flat[provider], key)
        XCTAssertEqual(flat["endpoint-origin:\(provider)"], "https://api.openai.com:443")
    }

    func testTheAttributeListNeverNamesABinding() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)
        try store.setEndpointOrigin("https://api.openai.com:443", for: provider)
        XCTAssertEqual(keychain.genericList(), provider)
        XCTAssertEqual(store.storedProviderIDs(), [provider])
    }

    func testSavingAKeyBindsItInTheSameWrite() throws {
        let keychain = BindingKeychain()
        let store = makeStore(keychain)
        try store.write(key, providerID: provider, endpointOrigin: "https://api.openai.com:443")

        XCTAssertEqual(keychain.writes, 1, "the key and the binding were not one Keychain write")
        XCTAssertEqual(try store.key(for: provider), key)
        XCTAssertEqual(try store.endpointOrigin(for: provider), "https://api.openai.com:443")
        XCTAssertEqual(keychain.genericList(), provider)
    }

    func testContinueBindsTheNewOriginAndDeletingTheKeyRemovesIt() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key, "endpoint-origin:\(provider)": "https://api.openai.com:443"])
        let store = makeStore(keychain)

        XCTAssertTrue(
            CredentialEndpointBinding.bind(
                providerID: provider,
                endpoint: url("http://127.0.0.1:8765/v1/audio"),
                bundle: store
            )
        )
        XCTAssertEqual(try store.endpointOrigin(for: provider), "http://127.0.0.1:8765")

        try store.delete(providerID: provider)
        XCTAssertNil(try store.key(for: provider))
        XCTAssertNil(try store.endpointOrigin(for: provider))
    }

    func testADeletedKeyTakesItsBindingWithIt() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key, "endpoint-origin:\(provider)": "https://api.openai.com:443"])
        try makeStore(keychain).delete(providerID: provider)
        XCTAssertNil(keychain.decoded()?["endpoint-origin:\(provider)"])
    }
}
