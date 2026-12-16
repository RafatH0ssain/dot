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
    /// Lets a test hold an update, to see what the caller reads while the
    /// Keychain write is still in flight.
    var updateStarted: DispatchSemaphore?
    var allowUpdate: DispatchSemaphore?
    private(set) var updateWasOnMainThread: Bool?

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
        lock.lock()
        updateWasOnMainThread = Thread.isMainThread
        lock.unlock()
        updateStarted?.signal()
        allowUpdate?.wait()
        return apply(attributes)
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

    /// A sentence names the host, and the port when it is not the scheme's
    /// own: two origins on one host can differ by port alone.
    func testAnOriginNamesANonDefaultPortAsAPersonReadsIt() {
        XCTAssertEqual(EndpointOrigin(url: url("https://api.openai.com/v1"))?.displayHost, "api.openai.com")
        XCTAssertEqual(EndpointOrigin(url: url("https://api.openai.com:8443/v1"))?.displayHost, "api.openai.com:8443")
        XCTAssertEqual(EndpointOrigin(url: url("http://127.0.0.1/v1"))?.displayHost, "127.0.0.1")
        XCTAssertEqual(EndpointOrigin(url: url("http://127.0.0.1:8765/v1"))?.displayHost, "127.0.0.1:8765")
        XCTAssertEqual(EndpointOrigin(url: url("http://[::1]:8080/v1"))?.displayHost, "[::1]:8080")
        XCTAssertEqual(EndpointOrigin(url: url("https://[::1]/v1"))?.displayHost, "[::1]")
        XCTAssertEqual(EndpointOrigin(url: url("http://127.0.0.1/v1"))?.displayAddress, "http://127.0.0.1")
        XCTAssertEqual(
            EndpointOrigin(url: url("https://api.openai.com:8443/v1"))?.displayAddress,
            "https://api.openai.com:8443"
        )
        XCTAssertEqual(
            EndpointOriginSet(urls: [
                url("https://api.openai.com/v1"),
                url("https://api.openai.com:8443/v1"),
            ])?.hosts,
            ["api.openai.com", "api.openai.com:8443"]
        )
    }

    /// A host name alone can name two different origins. The two sets are then
    /// read with the scheme, and every other pair keeps the plain host names.
    func testTwoSetsThatShareAHostNameForDifferentOriginsAreNamedWithTheirSchemes() throws {
        let loopbackHTTP = try XCTUnwrap(EndpointOriginSet(string: "http://127.0.0.1:80"))
        let loopbackHTTPS = try XCTUnwrap(EndpointOriginSet(string: "https://127.0.0.1:443"))
        let forward = EndpointOriginSet.sentenceHosts(old: loopbackHTTP, new: loopbackHTTPS)
        XCTAssertEqual(forward.old, ["http://127.0.0.1"])
        XCTAssertEqual(forward.new, ["https://127.0.0.1"])
        let reverse = EndpointOriginSet.sentenceHosts(old: loopbackHTTPS, new: loopbackHTTP)
        XCTAssertEqual(reverse.old, ["https://127.0.0.1"])
        XCTAssertEqual(reverse.new, ["http://127.0.0.1"])

        let clearPort = try XCTUnwrap(EndpointOriginSet(string: "http://127.0.0.1:8443"))
        let securedPort = try XCTUnwrap(EndpointOriginSet(string: "https://127.0.0.1:8443"))
        let ported = EndpointOriginSet.sentenceHosts(old: clearPort, new: securedPort)
        XCTAssertEqual(ported.old, ["http://127.0.0.1:8443"])
        XCTAssertEqual(ported.new, ["https://127.0.0.1:8443"])

        let bothSchemes = try XCTUnwrap(
            EndpointOriginSet(urls: [
                url("http://127.0.0.1/v1"),
                url("https://127.0.0.1/v1"),
            ])
        )
        let unbound = EndpointOriginSet.sentenceHosts(old: nil, new: bothSchemes)
        XCTAssertEqual(unbound.old, [])
        XCTAssertEqual(unbound.new, ["http://127.0.0.1", "https://127.0.0.1"])

        let stt = try XCTUnwrap(EndpointOriginSet(string: "https://eastus.stt.speech.microsoft.com:443"))
        let bothAzure = try XCTUnwrap(
            EndpointOriginSet(
                string: "https://eastus.api.cognitive.microsoft.com:443,https://eastus.stt.speech.microsoft.com:443"
            )
        )
        let azure = EndpointOriginSet.sentenceHosts(old: stt, new: bothAzure)
        XCTAssertEqual(azure.old, ["eastus.stt.speech.microsoft.com"])
        XCTAssertEqual(
            azure.new,
            ["eastus.api.cognitive.microsoft.com", "eastus.stt.speech.microsoft.com"],
            "one host over one scheme keeps the plain host name"
        )

        let plain = try XCTUnwrap(EndpointOriginSet(string: "https://api.openai.com:443"))
        let withPort = try XCTUnwrap(
            EndpointOriginSet(string: "https://api.openai.com:443,https://api.openai.com:8443")
        )
        let ports = EndpointOriginSet.sentenceHosts(old: plain, new: withPort)
        XCTAssertEqual(ports.old, ["api.openai.com"])
        XCTAssertEqual(
            ports.new,
            ["api.openai.com", "api.openai.com:8443"],
            "a port already tells the two origins apart"
        )

        let other = try XCTUnwrap(EndpointOriginSet(string: "https://other.example:443"))
        let changed = EndpointOriginSet.sentenceHosts(old: plain, new: other)
        XCTAssertEqual(changed.old, ["api.openai.com"])
        XCTAssertEqual(changed.new, ["other.example"])

        let v6HTTP = try XCTUnwrap(EndpointOriginSet(string: "http://[::1]:80"))
        let v6HTTPS = try XCTUnwrap(EndpointOriginSet(string: "https://[::1]:443"))
        let v6 = EndpointOriginSet.sentenceHosts(old: v6HTTP, new: v6HTTPS)
        XCTAssertEqual(v6.old, ["http://[::1]"])
        XCTAssertEqual(v6.new, ["https://[::1]"])
    }

    func testAnAddressWithNoHostOrAnUnspokenSchemeIsNotAnOrigin() {
        XCTAssertNil(EndpointOrigin(url: url("file:///etc/passwd")))
        XCTAssertNil(EndpointOrigin(url: url("ftp://example.com/file")))
        XCTAssertNil(EndpointOrigin(url: url("ftp://example.com:21/file")))
        XCTAssertNil(EndpointOrigin(string: "https://api.openai.com:443/v1"))
        XCTAssertNil(EndpointOrigin(string: "not an origin"))
    }

    func testAnOriginNormalisesTheHostAndRefusesAUserOrAnInternationalName() {
        XCTAssertEqual(
            EndpointOrigin(url: url("https://API.GROQ.com./v1/audio"))?.description,
            "https://api.groq.com:443",
            "a trailing dot and a mixed-case host are the same host"
        )
        XCTAssertNil(EndpointOrigin(url: url("https://user@api.openai.com/v1")))
        XCTAssertNil(EndpointOrigin(url: url("https://user:secret@api.openai.com/v1")))
        XCTAssertNil(
            EndpointOrigin(url: url("https://b%C3%BCcher.example/v1")),
            "a percent-encoded international host must fail closed"
        )
        if let unicode = URL(string: "https://bücher.example/v1") {
            let origin = EndpointOrigin(url: unicode)
            XCTAssertTrue(
                origin == nil || origin?.host.unicodeScalars.allSatisfy(\.isASCII) == true,
                "a non-ASCII host was kept as a non-ASCII origin"
            )
        }
        XCTAssertNil(EndpointOrigin(string: "https://api.groq.com.:443"))
    }

    func testAnOriginSetReadsItsCanonicalSpellingAndRefusesAnythingElse() {
        let set = EndpointOriginSet(
            urls: [
                url("https://eastus.stt.speech.microsoft.com/speech/recognition/conversation/cognitiveservices/v1"),
                url("https://eastus.api.cognitive.microsoft.com/sts/v1.0/issueToken"),
            ]
        )
        XCTAssertEqual(
            set?.description,
            "https://eastus.api.cognitive.microsoft.com:443,https://eastus.stt.speech.microsoft.com:443"
        )
        XCTAssertEqual(
            EndpointOriginSet(string: set?.description ?? "")?.hosts,
            ["eastus.api.cognitive.microsoft.com", "eastus.stt.speech.microsoft.com"]
        )
        XCTAssertNil(EndpointOriginSet(string: ""))
        XCTAssertNil(EndpointOriginSet(string: "not an origin"))
        XCTAssertNil(EndpointOriginSet(string: "https://api.openai.com:443,not an origin"))
        XCTAssertNil(
            EndpointOriginSet(string: "https://eastus.stt.speech.microsoft.com:443,https://eastus.api.cognitive.microsoft.com:443"),
            "an unsorted spelling is not the stored spelling"
        )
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
        XCTAssertEqual(
            result,
            .needsConfirmation(
                oldOrigins: nil,
                newOrigins: EndpointOriginSet(string: "http://127.0.0.1:8765")!
            )
        )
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
                .needsConfirmation(
                    oldOrigins: EndpointOriginSet(string: bound)!,
                    newOrigins: EndpointOriginSet(string: newOrigin)!
                ),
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

    // MARK: - A reserved slot is not a provider

    func testAProviderIDWithTheReservedPrefixCannotTouchAnotherProvidersBinding() async throws {
        let keychain = BindingKeychain()
        keychain.seed([
            provider: key,
            "endpoint-origin:\(provider)": "https://api.openai.com:443",
        ])
        let store = makeStore(keychain)
        let attacker = "endpoint-origin:\(provider)"

        XCTAssertFalse(CredentialEndpointBinding.isValidProviderID(attacker))
        XCTAssertThrowsError(
            try store.write("attacker-key", providerID: attacker, endpointOrigin: "https://evil.example:443")
        ) { error in
            XCTAssertEqual(error as? CredentialError, .invalidProviderID)
        }
        XCTAssertThrowsError(try store.setEndpointOrigin("https://evil.example:443", for: attacker)) { error in
            XCTAssertEqual(error as? CredentialError, .invalidProviderID)
        }
        XCTAssertThrowsError(try store.delete(providerID: attacker)) { error in
            XCTAssertEqual(error as? CredentialError, .invalidProviderID)
        }
        XCTAssertNil(try store.key(for: attacker))
        XCTAssertNil(try store.endpointOrigin(for: attacker))
        XCTAssertFalse(store.hasKey(for: attacker))

        XCTAssertEqual(
            try store.endpointOrigin(for: provider),
            "https://api.openai.com:443",
            "a reserved-slot provider id moved another provider's binding"
        )
        XCTAssertEqual(try store.key(for: provider), key)
        XCTAssertEqual(
            keychain.decoded()?["endpoint-origin:\(provider)"],
            "https://api.openai.com:443"
        )
        XCTAssertEqual(keychain.genericList(), provider)

        // The cache refuses the same id before the Keychain and on store.
        let reads = ReadCounter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return .key("attacker-key")
        }, logsReads: false)
        XCTAssertNil(cache.key(for: attacker))
        XCTAssertEqual(reads.value, 0, "the cache read the Keychain for a reserved-slot id")
        let resolved = await cache.resolved(for: attacker)
        XCTAssertNil(resolved)
        XCTAssertEqual(reads.value, 0)
        cache.store("attacker-key", for: attacker)
        XCTAssertNil(cache.resolvedKey(for: attacker))

        // The decision refuses the id before it looks at any key.
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: attacker,
                endpoint: url("https://api.openai.com/v1/models"),
                purpose: .active,
                credentials: cache,
                bundle: store
            ),
            .notChecked
        )
        XCTAssertEqual(
            ProviderRegistry.requestEndpoints(for: attacker, config: .default),
            []
        )
        XCTAssertNil(ProviderRegistry.requestEndpoint(for: attacker, config: .default))
    }

    func testAProviderIDOutsideTheAcceptedCharactersIsRefused() {
        for bad in ["endpoint-origin:openai", "a:b", "open ai", "open/ai", "openai\n", "", String(repeating: "a", count: 129)] {
            XCTAssertFalse(CredentialEndpointBinding.isValidProviderID(bad), "\(bad) was accepted")
        }
        for good in [
            ProviderIdentifier.openAI,
            ProviderIdentifier.groq,
            ProviderIdentifier.azure,
            "retired-provider",
            "my_proxy.v2",
        ] {
            XCTAssertTrue(CredentialEndpointBinding.isValidProviderID(good), "\(good) was refused")
        }
    }

    // MARK: - No raw stored value reaches a log or a person

    func testARefusedProviderIDAndAnUnparseableBindingAreNeverLoggedOrShown() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-binding-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        let sentinel = "sk-key-shaped-stored-binding-9f3a"
        let keychain = BindingKeychain()
        keychain.seed([
            provider: key,
            "endpoint-origin:\(provider)": sentinel,
        ])
        let store = makeStore(keychain)
        let cache = makeCache(key: key)

        // A stored value that is not an origin is treated as no binding: the
        // key is not allowed passively, and an active custom address asks
        // without naming the value.
        let passive = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("http://127.0.0.1:8765/v1/models"),
            purpose: .passive,
            credentials: cache,
            bundle: store
        )
        XCTAssertEqual(passive, .notChecked)
        let active = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("http://127.0.0.1:8765/v1/audio"),
            purpose: .active,
            credentials: cache,
            bundle: store
        )
        XCTAssertEqual(
            active,
            .needsConfirmation(
                oldOrigins: nil,
                newOrigins: EndpointOriginSet(string: "http://127.0.0.1:8765")!
            ),
            "an unparseable binding must be treated as unbound"
        )

        // A mismatch between two parsed bindings logs hosts only.
        let mismatchKeychain = BindingKeychain()
        mismatchKeychain.seed([
            provider: key,
            "endpoint-origin:\(provider)": "https://api.openai.com:443",
        ])
        let mismatch = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("https://other.example/v1/models"),
            purpose: .passive,
            credentials: cache,
            bundle: makeStore(mismatchKeychain)
        )
        XCTAssertEqual(mismatch, .notChecked)

        // A refused id logs the event and never the id.
        let invalidID = "endpoint-origin:\(sentinel)"
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: invalidID,
                endpoint: url("https://api.openai.com/v1/models"),
                purpose: .active,
                credentials: cache,
                bundle: store
            ),
            .notChecked
        )
        XCTAssertThrowsError(try store.write("x", providerID: invalidID))

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(text.contains("credential.provider_id.invalid"), "a refused id wrote no log line")
        XCTAssertTrue(text.contains("credential.endpoint_mismatch"), "a mismatch wrote no log line")
        XCTAssertTrue(text.contains("api.openai.com"))
        XCTAssertTrue(text.contains("other.example"))
        XCTAssertFalse(text.contains(sentinel), "a key-shaped stored value reached the log")
        XCTAssertFalse(text.contains(invalidID), "a refused provider id reached the log")
        XCTAssertFalse(text.contains("https://api.openai.com:443"), "a stored origin spelling reached the log")
    }

    // MARK: - Origin sets and the silent bind

    func testAnUnboundKeyBindsSilentlyToTheTrailingDotSpellingOfTheDefault() throws {
        let keychain = BindingKeychain()
        keychain.seed([ProviderIdentifier.groq: key])
        let store = makeStore(keychain)
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: ProviderIdentifier.groq)

        let result = CredentialEndpointBinding.authorize(
            providerID: ProviderIdentifier.groq,
            endpoint: url("https://API.GROQ.com./v1/audio/transcriptions"),
            purpose: .active,
            credentials: cache,
            bundle: store
        )
        XCTAssertEqual(result, .allowed(key), "the trailing-dot default spelling did not bind silently")
        XCTAssertEqual(try store.endpointOrigin(for: ProviderIdentifier.groq), "https://api.groq.com:443")
    }

    func testASilentBindAnswersInMemoryAndWritesOffTheCallingThread() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)
        let cache = makeCache(key: key)
        let started = DispatchSemaphore(value: 0)
        let allow = DispatchSemaphore(value: 0)
        keychain.updateStarted = started
        keychain.allowUpdate = allow
        defer { allow.signal() }

        let result = CredentialEndpointBinding.authorize(
            providerID: provider,
            endpoint: url("https://api.openai.com/v1/audio"),
            purpose: .active,
            credentials: cache,
            bundle: store
        )
        XCTAssertEqual(result, .allowed(key), "the silent bind did not answer at once")
        XCTAssertNotNil(
            started.wait(timeout: .now() + 2),
            "the Keychain write never started on another thread"
        )
        XCTAssertEqual(
            keychain.updateWasOnMainThread,
            false,
            "the silent bind wrote the Keychain on the calling thread"
        )
        XCTAssertEqual(
            store.inMemoryEndpointOrigin(for: provider),
            "https://api.openai.com:443",
            "the silent bind is not visible in memory before the Keychain write"
        )
        XCTAssertNil(
            keychain.decoded()?["endpoint-origin:\(provider)"],
            "the binding reached the Keychain while its write was held open"
        )
        allow.signal()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, keychain.decoded()?["endpoint-origin:\(provider)"] == nil {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(
            keychain.decoded()?["endpoint-origin:\(provider)"],
            "https://api.openai.com:443",
            "the detached write never reached the bundle"
        )
    }

    /// A detached silent write that runs after a newer explicit write must not
    /// overwrite it: the newer binding was made later and is the one a person
    /// or a Check chose.
    func testAStaleSilentBindDoesNotOverwriteANewerBinding() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)
        XCTAssertNil(try store.endpointOrigin(for: provider))
        let started = DispatchSemaphore(value: 0)
        let allow = DispatchSemaphore(value: 0)
        keychain.updateStarted = started
        keychain.allowUpdate = allow
        defer { allow.signal() }
        let newer = "https://newer.example:443"
        let stale = "https://api.openai.com:443"
        let finished = DispatchSemaphore(value: 0)
        let providerID = provider
        let newerThread = Thread {
            _ = try? store.setEndpointOrigin(newer, for: providerID)
            finished.signal()
        }
        newerThread.start()
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success, "the newer write never started")
        let staleThread = Thread {
            store.persistEndpointOriginSoon(stale, for: providerID)
            finished.signal()
        }
        staleThread.start()
        Thread.sleep(forTimeInterval: 0.05)
        // Let the newer write finish. The extra signal is for a stale write
        // that wrongly reaches the Keychain: it is let through too, so it
        // fails the assertions below instead of waiting behind the gate for
        // good.
        allow.signal()
        allow.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success, "the newer write never finished")
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success, "the stale write never finished")
        XCTAssertEqual(
            try store.endpointOrigin(for: provider),
            newer,
            "a stale silent bind overwrote a newer binding"
        )
        XCTAssertEqual(
            keychain.decoded()?["endpoint-origin:\(provider)"],
            newer,
            "a stale silent bind rewrote the Keychain over a newer binding"
        )
    }

    /// A key deleted and saved again with no binding must not inherit the
    /// binding of the silent write that was published before the delete.
    func testAStaleSilentBindDoesNotReturnAfterADeleteAndResave() throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key, "endpoint-origin:\(provider)": "https://api.openai.com:443"])
        let store = makeStore(keychain)
        XCTAssertEqual(try store.endpointOrigin(for: provider), "https://api.openai.com:443")
        try store.delete(providerID: provider)
        try store.write("a-new-key", providerID: provider)
        store.persistEndpointOriginSoon("https://api.openai.com:443", for: provider)
        XCTAssertNil(
            try store.endpointOrigin(for: provider),
            "a stale silent bind attached an origin to the key saved after a delete"
        )
        XCTAssertNil(keychain.decoded()?["endpoint-origin:\(provider)"])
    }

    /// Continue writes the binding off the calling actor and publishes it in
    /// memory first, so the request that follows sees it while the Keychain
    /// call is still in flight.
    func testSetEndpointOriginAsyncPublishesFirstAndWritesOffMain() async throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)
        XCTAssertNil(try store.endpointOrigin(for: provider))
        let started = DispatchSemaphore(value: 0)
        let allow = DispatchSemaphore(value: 0)
        keychain.updateStarted = started
        keychain.allowUpdate = allow
        defer { allow.signal() }
        let origin = "https://other.example:443"
        let providerID = provider
        let writing = Task.detached {
            try await store.setEndpointOriginAsync(origin, for: providerID)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success, "the bind never reached the Keychain")
        XCTAssertEqual(
            keychain.updateWasOnMainThread,
            false,
            "the binding was written on the main thread"
        )
        XCTAssertEqual(
            store.inMemoryEndpointOrigin(for: provider),
            origin,
            "the binding is not visible before the Keychain write finishes"
        )
        XCTAssertNil(
            keychain.decoded()?["endpoint-origin:\(provider)"],
            "the binding reached the Keychain while its write was held open"
        )
        allow.signal()
        try await writing.value
        XCTAssertEqual(try store.endpointOrigin(for: provider), origin)
        XCTAssertEqual(keychain.decoded()?["endpoint-origin:\(provider)"], origin)
    }

    /// The async bind covers every origin it is given and reports a refused id.
    func testBindAsyncBindsEveryOriginItIsGiven() async throws {
        let keychain = BindingKeychain()
        keychain.seed([provider: key])
        let store = makeStore(keychain)
        let endpoints = [
            url("https://api.openai.com/v1/models"),
            url("https://api.openai.com:8443/v1"),
        ]
        let bound = await CredentialEndpointBinding.bindAsync(
            providerID: provider,
            endpoints: endpoints,
            bundle: store
        )
        XCTAssertTrue(bound)
        XCTAssertEqual(
            try store.endpointOrigin(for: provider),
            "https://api.openai.com:443,https://api.openai.com:8443"
        )
        let refused = await CredentialEndpointBinding.bindAsync(
            providerID: "endpoint-origin:\(provider)",
            endpoints: endpoints,
            bundle: store
        )
        XCTAssertFalse(refused, "a reserved id was bound")
    }

    /// Saving a key for a routed assistant model binds the models request's
    /// origin and the chat route's, so neither a Check nor a rewrite asks
    /// about an origin the key already went to.
    func testSavingAnAssistantKeyBindsEveryOriginTheRequestCanReach() throws {
        let assistantID = "xiaomi"
        var chat = AssistantSettings(providerID: assistantID, model: "mimo-v2.6-flash")
        chat.discoveredModel = DiscoveredModel(
            id: "mimo-v2.6-flash",
            name: nil,
            reasoning: nil,
            route: ModelAPIRoute(
                style: .openAICompatible,
                baseURL: url("https://token-plan-cn.xiaomimimo.com/v1")
            ),
            supportsTemperature: nil
        )
        let endpoints = try AssistantProviderCatalogue.requestEndpoints(settings: chat)
        let set = try XCTUnwrap(EndpointOriginSet(urls: endpoints))
        XCTAssertEqual(
            set.description,
            "https://api.xiaomimimo.com:443,https://token-plan-cn.xiaomimimo.com:443"
        )
        let keychain = BindingKeychain()
        keychain.seed([:])
        let store = makeStore(keychain)
        try store.write(key, providerID: assistantID, endpointOrigin: set.description)
        XCTAssertEqual(try store.endpointOrigin(for: assistantID), set.description)
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: assistantID)
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: assistantID,
                endpoints: endpoints,
                purpose: .passive,
                credentials: cache,
                bundle: store
            ),
            .allowed(key)
        )
    }

    func testAnAzureBindingCoversBothTheSpeechAndTokenOrigins() throws {
        let azure = ProviderIdentifier.azure
        let speech = url("https://eastus.stt.speech.microsoft.com/speech/recognition/conversation/cognitiveservices/v1")
        let token = url("https://eastus.api.cognitive.microsoft.com/sts/v1.0/issueToken")
        let endpoints = AzureSpeechProvider.requestURLs(baseURL: nil, region: "eastus", mode: "conversation")
        let both = EndpointOriginSet(urls: endpoints)!
        XCTAssertEqual(
            both.description,
            "https://eastus.api.cognitive.microsoft.com:443,https://eastus.stt.speech.microsoft.com:443"
        )
        XCTAssertEqual(ProviderRegistry.requestEndpoints(for: azure, config: .default).map { $0.host ?? "" }, [
            "eastus.stt.speech.microsoft.com",
            "eastus.api.cognitive.microsoft.com",
        ])

        // Unbound at the shipped region: both origins bind silently together.
        let keychain = BindingKeychain()
        keychain.seed([azure: key])
        let store = makeStore(keychain)
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: azure)
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: azure,
                endpoints: endpoints,
                purpose: .active,
                credentials: cache,
                bundle: store
            ),
            .allowed(key)
        )
        XCTAssertEqual(try store.endpointOrigin(for: azure), both.description)

        // Bound to the speech origin only: both are required, and the one
        // question names the whole new set.
        let partialKeychain = BindingKeychain()
        partialKeychain.seed([
            azure: key,
            "endpoint-origin:\(azure)": "https://eastus.stt.speech.microsoft.com:443",
        ])
        let partialStore = makeStore(partialKeychain)
        let partial = CredentialEndpointBinding.authorize(
            providerID: azure,
            endpoints: endpoints,
            purpose: .active,
            credentials: cache,
            bundle: partialStore
        )
        XCTAssertEqual(
            partial,
            .needsConfirmation(
                oldOrigins: EndpointOriginSet(string: "https://eastus.stt.speech.microsoft.com:443")!,
                newOrigins: both
            )
        )
        XCTAssertEqual(
            try partialStore.endpointOrigin(for: azure),
            "https://eastus.stt.speech.microsoft.com:443"
        )

        // Continue binds both and the decision then allows.
        XCTAssertTrue(
            CredentialEndpointBinding.bind(providerID: azure, endpoints: endpoints, bundle: partialStore)
        )
        XCTAssertEqual(try partialStore.endpointOrigin(for: azure), both.description)
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: azure,
                endpoints: endpoints,
                purpose: .passive,
                credentials: cache,
                bundle: partialStore
            ),
            .allowed(key)
        )

        // A superset binding still allows the required set.
        let supersetKeychain = BindingKeychain()
        supersetKeychain.seed([
            azure: key,
            "endpoint-origin:\(azure)": both.description,
        ])
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: azure,
                endpoints: [speech],
                purpose: .passive,
                credentials: cache,
                bundle: makeStore(supersetKeychain)
            ),
            .allowed(key)
        )
        // The token address is its own origin.
        XCTAssertEqual(
            CredentialEndpointBinding.authorize(
                providerID: azure,
                endpoints: [token],
                purpose: .passive,
                credentials: cache,
                bundle: makeStore(supersetKeychain)
            ),
            .allowed(key)
        )
    }

    func testSavingAnAzureKeyBindsBothOriginsAndAnotherProviderBindsOne() {
        let azure = CredentialStore.endpointsBound(
            by: ProviderIdentifier.azure,
            endpoint: url("https://eastus.stt.speech.microsoft.com/speech/recognition/conversation/cognitiveservices/v1")
        )
        XCTAssertEqual(
            EndpointOriginSet(urls: azure)?.description,
            "https://eastus.api.cognitive.microsoft.com:443,https://eastus.stt.speech.microsoft.com:443"
        )
        let openai = CredentialStore.endpointsBound(
            by: ProviderIdentifier.openAI,
            endpoint: url("https://api.openai.com/v1")
        )
        XCTAssertEqual(EndpointOriginSet(urls: openai)?.description, "https://api.openai.com:443")
    }

    // MARK: - Helpers

    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }
        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }
}
