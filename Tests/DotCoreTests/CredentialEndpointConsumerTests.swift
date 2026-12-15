import Foundation
import XCTest

@testable import DotCore

/// The binding through the consumers that put a key on a request: the provider
/// factory, the availability probe and the model catalog.
final class CredentialEndpointConsumerTests: XCTestCase {
    private let provider = ProviderIdentifier.openAI
    private let key = "dot-test-key"

    private func seededCache() -> CredentialCache {
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: provider)
        return cache
    }

    private func makeBundle(
        _ entries: [String: String]
    ) -> (keychain: MemoryCredentialKeychain, store: CredentialBundleStore) {
        let keychain = MemoryCredentialKeychain()
        keychain.seed(entries)
        return (keychain, keychain.store(account: "com.anandlo.dot.consumer-\(UUID().uuidString)"))
    }

    private func loopbackConfig(port: Int) -> DotConfig {
        var config = DotConfig.default
        config.provider = provider
        config.providers[provider] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:\(port)/v1"
        )
        return config
    }

    private func makeWAV() -> Data {
        WAVWriter.encode(samples: [0, 100, -100])
    }

    // MARK: - The provider factory

    /// A key bound to another address is not built into the provider, and the
    /// request the provider sends carries no key.
    func testAnActiveBuildWithAMismatchedBindingSendsNoKey() async throws {
        let server = try StubServer(responses: [.init(status: 200, json: #"{"text": "ok"}"#)])
        let (_, store) = makeBundle([
            provider: key,
            "endpoint-origin:\(provider)": "https://api.openai.com:443",
        ])
        let config = loopbackConfig(port: server.port)
        let built = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: seededCache(),
            purpose: .active,
            bundle: store
        )
        XCTAssertNil(
            (built as? OpenAICompatibleProvider)?.apiKey,
            "a key bound elsewhere was built into the provider"
        )

        _ = try? await built.transcribe(wav: makeWAV(), model: "whisper-1", language: "en")
        XCTAssertEqual(server.requests.count, 1)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertNil(request.header("Authorization"))
        XCTAssertFalse(
            request.headers.values.contains { $0.contains(key) },
            "the key reached a request sent to an address it is not bound to"
        )
        XCTAssertEqual(try store.endpointOrigin(for: provider), "https://api.openai.com:443")
    }

    /// After Continue bound the new origin, the provider carries the key and
    /// the request to the address the configuration names sends it.
    func testABoundNewOriginLetsTheProviderSendTheKey() async throws {
        let server = try StubServer(responses: [.init(status: 200, json: #"{"text": "ok"}"#)])
        let (_, store) = makeBundle([
            provider: key,
            "endpoint-origin:\(provider)": "https://api.openai.com:443",
        ])
        let config = loopbackConfig(port: server.port)
        let newOrigin = URL(string: "http://127.0.0.1:\(server.port)/v1")!
        XCTAssertTrue(
            CredentialEndpointBinding.bind(providerID: provider, endpoint: newOrigin, bundle: store)
        )
        XCTAssertEqual(
            try store.endpointOrigin(for: provider),
            "http://127.0.0.1:\(server.port)"
        )

        let built = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: seededCache(),
            purpose: .active,
            bundle: store
        )
        XCTAssertEqual((built as? OpenAICompatibleProvider)?.apiKey, key)
        _ = try? await built.transcribe(wav: makeWAV(), model: "whisper-1", language: "en")
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.header("Authorization"), "Bearer \(key)")
    }

    /// An unbound key at a custom address is not sent and not bound until a
    /// person answers the confirmation.
    func testAnUnboundKeyAtACustomAddressIsNotSentWithoutAnAnswer() throws {
        var config = DotConfig.default
        config.provider = provider
        config.providers[provider] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:8765/v1"
        )
        let (_, store) = makeBundle([provider: key])
        let built = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: seededCache(),
            purpose: .active,
            bundle: store
        )
        XCTAssertNil((built as? OpenAICompatibleProvider)?.apiKey)
        XCTAssertNil(
            try store.endpointOrigin(for: provider),
            "an active build bound the key without a person's answer"
        )
    }

    /// An unbound key at the provider's own address binds on an active build
    /// with no question, and the provider carries it.
    func testAnUnboundKeyAtTheOwnAddressBindsOnAnActiveBuild() throws {
        var config = DotConfig.default
        config.provider = ProviderIdentifier.groq
        let (_, store) = makeBundle([ProviderIdentifier.groq: key])
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: ProviderIdentifier.groq)
        let built = try ProviderRegistry.makeProvider(
            id: ProviderIdentifier.groq,
            config: config,
            credentials: cache,
            purpose: .active,
            bundle: store
        )
        XCTAssertEqual((built as? GroqProvider)?.apiKey, key)
        XCTAssertEqual(
            try store.endpointOrigin(for: ProviderIdentifier.groq),
            "https://api.groq.com:443"
        )
    }

    // MARK: - The availability probe

    /// A passive probe never binds a key and never sends one that is unbound at
    /// a custom address or bound elsewhere.
    func testAPassiveProbeNeverBindsAndNeverSends() async throws {
        let (_, unboundStore) = makeBundle([provider: key])
        var config = DotConfig.default
        config.provider = provider
        config.providers[provider] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:8765/v1"
        )
        let unbound = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: seededCache(),
            purpose: .passive,
            bundle: unboundStore
        )
        XCTAssertNil((unbound as? OpenAICompatibleProvider)?.apiKey)
        XCTAssertNil(
            try unboundStore.endpointOrigin(for: provider),
            "a passive probe bound the key"
        )
        let available = await ProviderRegistry.availableProviders(
            config: config,
            credentials: seededCache(),
            bundle: unboundStore
        )
        XCTAssertFalse(
            available.contains { $0.id == provider },
            "a passive probe built a provider with a key it may not send"
        )
        XCTAssertNil(
            try unboundStore.endpointOrigin(for: provider),
            "the availability probe bound the key"
        )

        // The key is bound elsewhere: the probe sends nothing either.
        let (_, mismatchStore) = makeBundle([
            provider: key,
            "endpoint-origin:\(provider)": "https://api.openai.com:443",
        ])
        let bound = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: seededCache(),
            purpose: .passive,
            bundle: mismatchStore
        )
        XCTAssertNil((bound as? OpenAICompatibleProvider)?.apiKey)

        // Bound to the address the probe asks about: a passive probe may use it.
        let (_, matchStore) = makeBundle([
            provider: key,
            "endpoint-origin:\(provider)": "http://127.0.0.1:8765",
        ])
        let matched = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: seededCache(),
            purpose: .passive,
            bundle: matchStore
        )
        XCTAssertEqual((matched as? OpenAICompatibleProvider)?.apiKey, key)
    }

    // MARK: - The model catalog

    /// A passive model-list read sends no request when the stored key is bound
    /// to another address or has never been bound at a custom one.
    func testAPassiveModelListReadSendsNothingForAMismatchedOrUnboundCustomKey() async throws {
        let session = RecordingURLProtocol.session()
        let baseURL = URL(string: "http://127.0.0.1:8765/v1")!
        RecordingURLProtocol.book.reset()

        let (_, mismatched) = makeBundle([
            provider: key,
            "endpoint-origin:\(provider)": "https://api.openai.com:443",
        ])
        let mismatchedKey = ProviderRegistry.apiKey(
            for: provider,
            endpoint: baseURL,
            credentials: seededCache(),
            purpose: .passive,
            bundle: mismatched
        )
        XCTAssertNil(mismatchedKey)
        let mismatchedModels = await ProviderModelCatalog.fetchModels(
            for: provider,
            baseURL: baseURL,
            apiKey: mismatchedKey,
            session: session
        )
        XCTAssertTrue(mismatchedModels.isEmpty)
        XCTAssertTrue(
            RecordingURLProtocol.book.requests.isEmpty,
            "a passive model refresh sent a request with a key bound elsewhere"
        )

        let (_, unbound) = makeBundle([provider: key])
        let unboundKey = ProviderRegistry.apiKey(
            for: provider,
            endpoint: baseURL,
            credentials: seededCache(),
            purpose: .passive,
            bundle: unbound
        )
        XCTAssertNil(unboundKey)
        let unboundModels = await ProviderModelCatalog.fetchModels(
            for: provider,
            baseURL: baseURL,
            apiKey: unboundKey,
            session: session
        )
        XCTAssertTrue(unboundModels.isEmpty)
        XCTAssertTrue(
            RecordingURLProtocol.book.requests.isEmpty,
            "a passive model refresh sent a request with an unbound custom key"
        )
    }

    /// The same read with the key bound to the address does send the request,
    /// so the assertion above is about the binding and not about the catalog.
    func testAPassiveModelListReadSendsTheKeyWhenBoundToTheAddress() async throws {
        let session = RecordingURLProtocol.session()
        let baseURL = URL(string: "http://127.0.0.1:8765/v1")!
        RecordingURLProtocol.book.reset()
        let (_, matched) = makeBundle([
            provider: key,
            "endpoint-origin:\(provider)": "http://127.0.0.1:8765",
        ])
        let allowed = ProviderRegistry.apiKey(
            for: provider,
            endpoint: baseURL,
            credentials: seededCache(),
            purpose: .passive,
            bundle: matched
        )
        XCTAssertEqual(allowed, key)
        let models = await ProviderModelCatalog.fetchModels(
            for: provider,
            baseURL: baseURL,
            apiKey: allowed,
            session: session
        )
        XCTAssertEqual(models.map(\.id), ["whisper-1"])
        XCTAssertEqual(RecordingURLProtocol.book.requests.count, 1)
        XCTAssertEqual(
            RecordingURLProtocol.book.requests.first?.value(forHTTPHeaderField: "Authorization"),
            "Bearer \(key)"
        )
    }
}

/// The requests a stubbed session sent, held for the test.
private final class RequestBook: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.lock()
        items.append(request)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        items.removeAll()
        lock.unlock()
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// A URL protocol that records every request and answers an OpenAI model list.
private final class RecordingURLProtocol: URLProtocol, @unchecked Sendable {
    static let book = RequestBook()

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.book.record(request)
        let url = request.url ?? URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"data":[{"id":"whisper-1"}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
