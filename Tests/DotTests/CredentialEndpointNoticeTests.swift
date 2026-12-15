import AppKit
import Security
import XCTest

@testable import Dot
@testable import DotCore

/// The bundle item's bytes, held in memory, for the confirmation tests.
private final class FlowKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var generic: Data?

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

    func seed(_ map: [String: String]) {
        let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys])
        lock.lock()
        self.data = data
        self.generic = Data(
            map.keys.filter { !$0.hasPrefix("endpoint-origin:") }.sorted().joined(separator: ",").utf8
        )
        lock.unlock()
    }

    func stored() -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: String]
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
        return errSecSuccess
    }
}

/// The confirmation before a key goes to a new address, and what its two
/// answers do.
@MainActor
final class CredentialEndpointNoticeTests: XCTestCase {
    private let provider = ProviderIdentifier.openAI
    private let key = "dot-test-key"

    private func makeFlow(
        bound: String?,
        endpoint: String
    ) -> (
        keychain: FlowKeychain,
        store: CredentialBundleStore,
        cache: CredentialCache,
        url: URL
    ) {
        let keychain = FlowKeychain()
        var map = [provider: key]
        if let bound { map["endpoint-origin:\(provider)"] = bound }
        keychain.seed(map)
        let store = CredentialBundleStore(
            context: keychain.context(),
            account: "com.anandlo.dot.flow-test",
            legacyAccount: "anandlo-test"
        )
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: provider)
        return (keychain, store, cache, URL(string: endpoint)!)
    }

    func testTheAlertCarriesTheExactCopyAndTwoButtons() throws {
        let alert = CredentialEndpointAlertFactory.make(
            providerID: provider,
            oldHost: "api.openai.com",
            newHost: "other.example"
        )
        XCTAssertEqual(alert.alertStyle, .warning)
        XCTAssertEqual(alert.messageText, "Send your OpenAI key to other.example?")
        XCTAssertEqual(
            alert.informativeText,
            "This provider's address changed from api.openai.com to other.example. Only continue if you made this change."
        )
        XCTAssertEqual(alert.buttons.map(\.title), ["Continue", "Not Now"])
        XCTAssertEqual(alert.icon?.size, NSApplication.shared.applicationIconImage.size)
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
    }

    func testAnUnboundCustomAddressNamesNoOldHost() {
        let alert = CredentialEndpointAlertFactory.make(
            providerID: provider,
            oldHost: nil,
            newHost: "127.0.0.1"
        )
        XCTAssertEqual(alert.messageText, "Send your OpenAI key to 127.0.0.1?")
        XCTAssertEqual(
            alert.informativeText,
            "Dot has not sent this key to 127.0.0.1 before. Only continue if that is the address you set."
        )
    }

    /// The key is bound to api.openai.com and the configuration now names
    /// another host: the alert names it and Continue binds the key there.
    func testAChangedHostAsksAndContinueRebindsAndAllows() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "https://other.example/v1/audio")
        var asked: [(String, String?, String)] = []
        let control = CredentialEndpointControl.answering(true) { providerID, oldHost, newHost in
            asked.append((providerID, oldHost, newHost))
        }

        let result = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: flow.url,
            purpose: .active,
            control: control,
            credentials: flow.cache,
            bundle: flow.store
        )

        XCTAssertEqual(result, .allowed(key))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.0, provider)
        XCTAssertEqual(asked.first?.1, "api.openai.com")
        XCTAssertEqual(asked.first?.2, "other.example")
        XCTAssertEqual(try flow.store.endpointOrigin(for: provider), "https://other.example:443")
    }

    /// Not Now sends nothing: no key comes back and the old binding stands.
    func testNotNowReturnsNoKeyAndKeepsTheOldBinding() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "http://127.0.0.1:8765/v1/audio")
        var asked = 0
        let control = CredentialEndpointControl.answering(false) { _, _, _ in asked += 1 }

        let result = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: flow.url,
            purpose: .active,
            control: control,
            credentials: flow.cache,
            bundle: flow.store
        )

        XCTAssertEqual(result, .notChecked)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(try flow.store.endpointOrigin(for: provider), "https://api.openai.com:443")
        XCTAssertNotEqual(flow.keychain.stored()?["endpoint-origin:\(provider)"], "http://127.0.0.1:8765")
    }

    /// A passive request never shows the alert and gets no key.
    func testAPassiveRequestAsksNothingAndGetsNoKey() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "http://127.0.0.1:8765/v1/models")
        var asked = 0
        let control = CredentialEndpointControl.answering(true) { _, _, _ in asked += 1 }

        let result = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: flow.url,
            purpose: .passive,
            control: control,
            credentials: flow.cache,
            bundle: flow.store
        )

        XCTAssertEqual(result, .notChecked)
        XCTAssertEqual(asked, 0)
    }

    /// The same origin needs no alert at all.
    func testTheSameOriginAllowsWithNoAlert() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "https://api.openai.com/v1/audio")
        var asked = 0
        let control = CredentialEndpointControl.answering(true) { _, _, _ in asked += 1 }

        let result = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: flow.url,
            purpose: .active,
            control: control,
            credentials: flow.cache,
            bundle: flow.store
        )

        XCTAssertEqual(result, .allowed(key))
        XCTAssertEqual(asked, 0)
    }
}
