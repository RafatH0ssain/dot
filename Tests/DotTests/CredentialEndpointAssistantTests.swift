import DotCore
import XCTest

@testable import Dot
@testable import DotCore

/// The assistant's binding decisions: the check, the model list, a rewrite,
/// and the key saved on the page all ask about every origin the key can reach.
@MainActor
final class CredentialEndpointAssistantTests: XCTestCase {
    private struct VerifyCall: Sendable {
        let settings: AssistantSettings
        let key: String?
    }

    private final class VerifyLog: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [VerifyCall] = []

        func record(_ settings: AssistantSettings, key: String?) {
            lock.lock()
            calls.append(VerifyCall(settings: settings, key: key))
            lock.unlock()
        }

        var values: [VerifyCall] {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    private final class ModelFetchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [String?] = []

        func record(_ key: String?) {
            lock.lock()
            keys.append(key)
            lock.unlock()
        }

        var values: [String?] {
            lock.lock()
            defer { lock.unlock() }
            return keys
        }
    }

    private final class BuiltFlag {
        var value = false
    }

    /// Polls a condition on the main actor until it holds or the deadline
    /// passes. The deadline leaves room for the check's task to be scheduled
    /// when the machine is busy, while a check that wrongly sends still fails
    /// after it rather than passing.
    private func waitUntil(
        within limit: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func chatSettings(providerID: String, model: String, route: String) -> AssistantSettings {
        var chat = AssistantSettings(providerID: providerID, model: model)
        chat.discoveredModel = DiscoveredModel(
            id: model,
            name: nil,
            reasoning: nil,
            route: ModelAPIRoute(style: .openAICompatible, baseURL: URL(string: route)!),
            supportsTemperature: nil
        )
        return chat
    }

    private func config(chat: AssistantSettings) -> DotConfig {
        var config = DotConfig.default
        config.assistant.isSetUp = true
        config.assistant.serviceChosen = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat = chat
        return config
    }

    private func boundedBundle(
        providerID: String,
        key: String,
        bound: String
    ) -> (keychain: MemoryCredentialKeychain, bundle: CredentialBundleStore) {
        let keychain = MemoryCredentialKeychain()
        keychain.seed([providerID: key, "endpoint-origin:\(providerID)": bound])
        return (
            keychain,
            keychain.store(account: "com.anandlo.dot.endpoint-assistant-\(UUID().uuidString)")
        )
    }

    /// A trusted discovered route on another host of the same vendor moves
    /// the chat request to the subscription host, while the check and the
    /// model list still post to the row's own host. The check asks about both,
    /// names the models host it really contacts, and sends nothing until the
    /// person answers.
    func testACheckAsksAboutEveryOriginWhenTheSubscriptionRouteMovesTheChatAddress() async throws {
        let providerID = "xiaomi"
        let key = "tp-dot-test-key"
        let chat = chatSettings(
            providerID: providerID,
            model: "mimo-v2.6-flash",
            route: "https://token-plan-cn.xiaomimimo.com/v1"
        )
        let (_, bundle) = boundedBundle(
            providerID: providerID,
            key: key,
            bound: "https://token-plan-cn.xiaomimimo.com:443"
        )
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: providerID)
        let probe = CredentialEndpointProbe()
        defer { probe.answer(false) }
        let verifies = VerifyLog()
        let fetches = ModelFetchLog()
        let page = AssistantPage(
            config: .constant(config(chat: chat)),
            onChange: {},
            onSetKey: { _, _, _ in nil },
            onDeleteKey: { _ in nil },
            isActive: true,
            credentialEndpointOverride: probe.control,
            credentialCache: cache,
            credentialBundle: bundle,
            keyedProvidersOverride: [providerID],
            modelFetch: { _, apiKey in
                fetches.record(apiKey)
                return ([], false, false)
            },
            connectionVerify: { settings, apiKey in
                verifies.record(settings, key: apiKey)
                return .notConnected("stub")
            }
        )

        page.check(forced: true, userInitiated: true)
        let asked = await waitUntil { probe.askCount == 1 }
        XCTAssertTrue(asked, "the check sent the key without asking about the models host")
        let question = try XCTUnwrap(probe.questions.first)
        XCTAssertEqual(question.oldHosts, ["token-plan-cn.xiaomimimo.com"])
        XCTAssertEqual(
            question.newHosts,
            ["api.xiaomimimo.com", "token-plan-cn.xiaomimimo.com"],
            "the alert does not name the models host the check really contacts"
        )
        XCTAssertTrue(verifies.values.isEmpty, "a check request went out before the person answered")

        page.loadModels()
        let listed = await waitUntil { fetches.values.count == 1 }
        XCTAssertTrue(listed, "the model list was not read")
        XCTAssertNil(fetches.values.first ?? nil, "the passive model list sent the key")
        XCTAssertEqual(probe.askCount, 1, "the passive model list asked another question")
        XCTAssertTrue(verifies.values.isEmpty, "a check request went out before the person answered")

        probe.answer(true)
        let sent = await waitUntil { verifies.values.count == 1 }
        XCTAssertTrue(sent, "Continue never sent the check")
        let call = try XCTUnwrap(verifies.values.first)
        XCTAssertEqual(call.key, key)
        let modelsURL = try AssistantModelCatalog.requestURL(settings: call.settings)
        XCTAssertEqual(modelsURL.host, "api.xiaomimimo.com")
        XCTAssertEqual(
            EndpointOriginSet(urls: [modelsURL])?.description,
            "https://api.xiaomimimo.com:443",
            "the check was sent to an origin other than the models request's"
        )
        XCTAssertEqual(
            try bundle.endpointOrigin(for: providerID),
            "https://api.xiaomimimo.com:443,https://token-plan-cn.xiaomimimo.com:443",
            "Continue did not bind every origin the key can go to"
        )
    }

    /// A trusted route on a non-default port is a different origin from the
    /// models request on the scheme's own port. The alert names both, and the
    /// key is not sent before the person answers.
    func testACheckAsksAboutANonDefaultPortRouteOnATrustedHost() async throws {
        let providerID = "openai"
        let key = "sk-dot-test-key"
        let chat = chatSettings(
            providerID: providerID,
            model: "gpt-6-luna",
            route: "https://api.openai.com:8443/v1"
        )
        let (_, bundle) = boundedBundle(
            providerID: providerID,
            key: key,
            bound: "https://api.openai.com:8443"
        )
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: providerID)
        let probe = CredentialEndpointProbe()
        defer { probe.answer(false) }
        let verifies = VerifyLog()
        let page = AssistantPage(
            config: .constant(config(chat: chat)),
            onChange: {},
            onSetKey: { _, _, _ in nil },
            onDeleteKey: { _ in nil },
            isActive: true,
            credentialEndpointOverride: probe.control,
            credentialCache: cache,
            credentialBundle: bundle,
            keyedProvidersOverride: [providerID],
            modelFetch: { _, _ in ([], false, false) },
            connectionVerify: { settings, apiKey in
                verifies.record(settings, key: apiKey)
                return .notConnected("stub")
            }
        )

        page.check(forced: true, userInitiated: true)
        let asked = await waitUntil { probe.askCount == 1 }
        XCTAssertTrue(asked, "the check sent the key without asking about the models port")
        let question = try XCTUnwrap(probe.questions.first)
        XCTAssertEqual(question.oldHosts, ["api.openai.com:8443"])
        XCTAssertEqual(
            question.newHosts,
            ["api.openai.com", "api.openai.com:8443"],
            "the alert does not name both origins of the trusted host"
        )
        XCTAssertTrue(verifies.values.isEmpty, "a check request went out before the person answered")

        probe.answer(true)
        let sent = await waitUntil { verifies.values.count == 1 }
        XCTAssertTrue(sent, "Continue never sent the check")
        let call = try XCTUnwrap(verifies.values.first)
        XCTAssertEqual(call.key, key)
        let modelsURL = try AssistantModelCatalog.requestURL(settings: call.settings)
        XCTAssertEqual(
            EndpointOriginSet(urls: [modelsURL])?.description,
            "https://api.openai.com:443",
            "the check was sent to an origin other than the models request's"
        )
        XCTAssertEqual(
            try bundle.endpointOrigin(for: providerID),
            "https://api.openai.com:443,https://api.openai.com:8443",
            "Continue did not bind every origin the key can go to"
        )
    }

    /// A rewrite is the chat path: a key bound only to the models origin asks
    /// before the routed chat host, and Continue binds both origins and lets
    /// the provider be built at the route it named.
    func testARewriteAsksAboutTheRoutedChatOriginAndBindsEveryOrigin() async throws {
        let providerID = "xiaomi"
        let key = "tp-dot-test-key"
        let chat = chatSettings(
            providerID: providerID,
            model: "mimo-v2.6-flash",
            route: "https://token-plan-cn.xiaomimimo.com/v1"
        )
        let (_, bundle) = boundedBundle(
            providerID: providerID,
            key: key,
            bound: "https://api.xiaomimimo.com:443"
        )
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: providerID)
        let probe = CredentialEndpointProbe()
        defer { probe.answer(false) }
        let built = BuiltFlag()
        let configuration = config(chat: chat).assistant
        let factory = AssistantRewriteProviderFactory(
            credentials: cache,
            configuration: { configuration },
            endpointControl: probe.control,
            bundle: bundle
        )

        let rewrite = Task { @MainActor () -> (any ChatProvider)? in
            do {
                let provider = try await factory.makeProvider(temperature: 0.2)
                built.value = true
                return provider
            } catch {
                return nil
            }
        }
        let asked = await waitUntil { probe.askCount == 1 }
        XCTAssertTrue(asked, "the rewrite did not ask about the routed chat origin")
        XCTAssertFalse(built.value, "a provider was built before the person answered")
        let question = try XCTUnwrap(probe.questions.first)
        XCTAssertEqual(question.oldHosts, ["api.xiaomimimo.com"])
        XCTAssertEqual(
            question.newHosts,
            ["api.xiaomimimo.com", "token-plan-cn.xiaomimimo.com"]
        )

        probe.answer(true)
        let returned = await AnswerDeadline.wait(for: rewrite)
        let provider = try XCTUnwrap(returned ?? nil, "the rewrite did not build a provider")
        let chatProvider = try XCTUnwrap(provider as? OpenAIChatProvider)
        XCTAssertEqual(
            chatProvider.chatURL.absoluteString,
            "https://token-plan-cn.xiaomimimo.com/v1/chat/completions",
            "the rewrite posts to the route the binding decision named"
        )
        XCTAssertEqual(
            try bundle.endpointOrigin(for: providerID),
            "https://api.xiaomimimo.com:443,https://token-plan-cn.xiaomimimo.com:443"
        )
    }

    /// The key saved on the page is bound to the chat route and the models
    /// request address together.
    func testTheKeySavedOnTheAssistantPageIsBoundToEveryOrigin() {
        let chat = chatSettings(
            providerID: "xiaomi",
            model: "mimo-v2.6-flash",
            route: "https://token-plan-cn.xiaomimimo.com/v1"
        )
        let endpoints = AssistantPage.saveEndpoints(for: chat)
        XCTAssertEqual(
            EndpointOriginSet(urls: endpoints ?? [])?.description,
            "https://api.xiaomimimo.com:443,https://token-plan-cn.xiaomimimo.com:443"
        )
    }
}
