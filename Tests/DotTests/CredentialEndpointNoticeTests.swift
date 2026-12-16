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
    /// Lets a test hold an update open, to see what the caller reads while
    /// the Keychain write is still in flight.
    var updateStarted: DispatchSemaphore?
    var allowUpdate: DispatchSemaphore?
    private(set) var updateWasOnMainThread: Bool?

    /// Whether an update handler has been entered, readable from the main
    /// actor while the handler waits on the gate.
    var updateBegan: Bool {
        lock.lock()
        defer { lock.unlock() }
        return updateWasOnMainThread != nil
    }

    func context() -> CredentialKeychainContext {
        CredentialKeychainContext(
            copyHandler: { [self] query in copy(query) },
            addHandler: { [self] query in apply(query) },
            updateHandler: { [self] _, attributes in update(attributes) },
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

    private func update(_ attributes: [String: Any]) -> OSStatus {
        lock.lock()
        updateWasOnMainThread = Thread.isMainThread
        lock.unlock()
        updateStarted?.signal()
        allowUpdate?.wait()
        return apply(attributes)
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
            oldHosts: ["api.openai.com"],
            newHosts: ["other.example"]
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
            oldHosts: [],
            newHosts: ["127.0.0.1"]
        )
        XCTAssertEqual(alert.messageText, "Send your OpenAI key to 127.0.0.1?")
        XCTAssertEqual(
            alert.informativeText,
            "Dot has not sent this key to 127.0.0.1 before. Only continue if that is the address you set."
        )
    }

    /// An Azure key goes to two hosts, and one alert names both of them.
    func testTwoHostsAreNamedTogetherInOneSentence() throws {
        let azure = ProviderIdentifier.azure
        let alert = CredentialEndpointAlertFactory.make(
            providerID: azure,
            oldHosts: ["eastus.stt.speech.microsoft.com"],
            newHosts: ["eastus.api.cognitive.microsoft.com", "eastus.stt.speech.microsoft.com"]
        )
        XCTAssertEqual(
            alert.messageText,
            "Send your Azure Speech key to eastus.api.cognitive.microsoft.com and eastus.stt.speech.microsoft.com?"
        )
        XCTAssertEqual(
            alert.informativeText,
            "This provider's address changed from eastus.stt.speech.microsoft.com to eastus.api.cognitive.microsoft.com and eastus.stt.speech.microsoft.com. Only continue if you made this change."
        )

        let unbound = CredentialEndpointAlertFactory.make(
            providerID: azure,
            oldHosts: [],
            newHosts: ["eastus.api.cognitive.microsoft.com", "eastus.stt.speech.microsoft.com"]
        )
        XCTAssertEqual(
            unbound.informativeText,
            "Dot has not sent this key to eastus.api.cognitive.microsoft.com and eastus.stt.speech.microsoft.com before. Only continue if those are the addresses you set."
        )
    }

    func testAHostListNamesItsHostsOrFallsBackToADifferentAddress() {
        XCTAssertEqual(CredentialEndpointNotice.hostList([]), "a different address")
        XCTAssertEqual(CredentialEndpointNotice.hostList(["a"]), "a")
        XCTAssertEqual(CredentialEndpointNotice.hostList(["a", "b"]), "a and b")
        XCTAssertEqual(CredentialEndpointNotice.hostList(["a", "b", "c"]), "a, b and c")
    }

    /// The key is bound to api.openai.com and the configuration now names
    /// another host: the alert names it and Continue binds the key there.
    func testAChangedHostAsksAndContinueRebindsAndAllows() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "https://other.example/v1/audio")
        var asked: [CredentialEndpointQuestion] = []
        let control = CredentialEndpointControl.answering(true) { asked.append($0) }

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
        XCTAssertEqual(asked.first?.providerID, provider)
        XCTAssertEqual(asked.first?.oldHosts, ["api.openai.com"])
        XCTAssertEqual(asked.first?.newHosts, ["other.example"])
        XCTAssertEqual(try flow.store.endpointOrigin(for: provider), "https://other.example:443")
    }

    /// A binding on `http://127.0.0.1` and a configuration naming
    /// `https://127.0.0.1` are two origins on one host name. The alert names
    /// each scheme, so it does not say the address changed from 127.0.0.1 to
    /// 127.0.0.1.
    func testASchemeChangeOnOneLoopbackHostNamesBothSchemesInTheAlert() async throws {
        let flow = makeFlow(bound: "http://127.0.0.1:80", endpoint: "https://127.0.0.1/v1/audio")
        var asked: [CredentialEndpointQuestion] = []
        let control = CredentialEndpointControl.answering(true) { asked.append($0) }

        let result = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: flow.url,
            purpose: .active,
            control: control,
            credentials: flow.cache,
            bundle: flow.store
        )

        XCTAssertEqual(result, .allowed(key))
        let question = try XCTUnwrap(asked.first)
        XCTAssertEqual(question.oldHosts, ["http://127.0.0.1"])
        XCTAssertEqual(question.newHosts, ["https://127.0.0.1"])
        let alert = CredentialEndpointAlertFactory.make(
            providerID: question.providerID,
            oldHosts: question.oldHosts,
            newHosts: question.newHosts
        )
        XCTAssertEqual(alert.messageText, "Send your OpenAI key to https://127.0.0.1?")
        XCTAssertEqual(
            alert.informativeText,
            "This provider's address changed from http://127.0.0.1 to https://127.0.0.1. Only continue if you made this change."
        )
        XCTAssertEqual(try flow.store.endpointOrigin(for: provider), "https://127.0.0.1:443")

        let reverse = makeFlow(bound: "https://127.0.0.1:443", endpoint: "http://127.0.0.1/v1/audio")
        var reverseAsked: [CredentialEndpointQuestion] = []
        let reverseControl = CredentialEndpointControl.answering(true) { reverseAsked.append($0) }
        let reverseResult = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: reverse.url,
            purpose: .active,
            control: reverseControl,
            credentials: reverse.cache,
            bundle: reverse.store
        )
        XCTAssertEqual(reverseResult, .allowed(key))
        let reverseQuestion = try XCTUnwrap(reverseAsked.first)
        XCTAssertEqual(reverseQuestion.oldHosts, ["https://127.0.0.1"])
        XCTAssertEqual(reverseQuestion.newHosts, ["http://127.0.0.1"])
        let reverseAlert = CredentialEndpointAlertFactory.make(
            providerID: reverseQuestion.providerID,
            oldHosts: reverseQuestion.oldHosts,
            newHosts: reverseQuestion.newHosts
        )
        XCTAssertEqual(reverseAlert.messageText, "Send your OpenAI key to http://127.0.0.1?")
        XCTAssertEqual(
            reverseAlert.informativeText,
            "This provider's address changed from https://127.0.0.1 to http://127.0.0.1. Only continue if you made this change."
        )
        XCTAssertEqual(try reverse.store.endpointOrigin(for: provider), "http://127.0.0.1:80")
    }

    /// Not Now sends nothing: no key comes back and the old binding stands.
    func testNotNowReturnsNoKeyAndKeepsTheOldBinding() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "http://127.0.0.1:8765/v1/audio")
        var asked = 0
        let control = CredentialEndpointControl.answering(false) { _ in asked += 1 }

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
        let control = CredentialEndpointControl.answering(true) { _ in asked += 1 }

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
        let control = CredentialEndpointControl.answering(true) { _ in asked += 1 }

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

    /// Continue on a pending alert writes the new binding off the main actor.
    /// The binding is published in memory before the Keychain write starts,
    /// the Keychain still holds the old one while the write is held open, and
    /// the request that answered Continue goes on only after the write lands.
    func testContinueWritesTheBindingOffMainAndPublishesItBeforeTheWriteFinishes() async throws {
        let flow = makeFlow(bound: "https://api.openai.com:443", endpoint: "https://other.example/v1/audio")
        let gate = DispatchSemaphore(value: 0)
        flow.keychain.allowUpdate = gate
        defer { gate.signal() }
        let probe = CredentialEndpointProbe()

        let continuing = Task { @MainActor in
            await CredentialEndpointFlow.authorize(
                providerID: provider,
                endpoint: flow.url,
                purpose: .active,
                control: probe.control,
                credentials: flow.cache,
                bundle: flow.store
            )
        }
        let asked = await poll { probe.askCount == 1 }
        XCTAssertTrue(asked, "the flow did not ask")
        probe.answer(true)

        let held = await poll { flow.keychain.updateBegan }
        XCTAssertTrue(held, "Continue never reached the Keychain write")
        XCTAssertEqual(
            flow.keychain.updateWasOnMainThread,
            false,
            "Continue wrote the binding on the main actor"
        )
        XCTAssertEqual(
            flow.store.inMemoryEndpointOrigin(for: provider),
            "https://other.example:443",
            "the binding the person continued to was not published while its write was in flight"
        )
        XCTAssertEqual(
            flow.keychain.stored()?["endpoint-origin:\(provider)"],
            "https://api.openai.com:443",
            "the write finished before the gate was opened"
        )

        gate.signal()
        let result = await AnswerDeadline.wait(for: continuing)
        XCTAssertEqual(
            try XCTUnwrap(result, "Continue's flow never returned"),
            .allowed(key),
            "Continue did not allow the request after its write"
        )
        XCTAssertEqual(try flow.store.endpointOrigin(for: provider), "https://other.example:443")
        XCTAssertEqual(
            flow.keychain.stored()?["endpoint-origin:\(provider)"],
            "https://other.example:443"
        )
    }

    // MARK: - A raw stored value never reaches the alert

    /// A stored binding that is not an origin is treated as no binding: the
    /// alert names no old host and never shows the stored value, which may be
    /// key-shaped.
    func testAnUnparseableBindingIsNeverShownAsAnAddress() async throws {
        let sentinel = "sk-key-shaped-stored-binding-9f3a"
        let keychain = FlowKeychain()
        keychain.seed([provider: key, "endpoint-origin:\(provider)": sentinel])
        let store = CredentialBundleStore(
            context: keychain.context(),
            account: "com.anandlo.dot.flow-test",
            legacyAccount: "anandlo-test"
        )
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: provider)
        var asked: [CredentialEndpointQuestion] = []
        let control = CredentialEndpointControl.answering(true) { asked.append($0) }

        let result = await CredentialEndpointFlow.authorize(
            providerID: provider,
            endpoint: URL(string: "https://other.example/v1/audio")!,
            purpose: .active,
            control: control,
            credentials: cache,
            bundle: store
        )

        XCTAssertEqual(result, .allowed(key))
        let question = try XCTUnwrap(asked.first)
        XCTAssertNil(question.oldOrigins, "an unparseable binding was read as an origin")
        XCTAssertEqual(question.oldHosts, [])
        XCTAssertEqual(question.newHosts, ["other.example"])
        let alert = CredentialEndpointAlertFactory.make(
            providerID: question.providerID,
            oldHosts: question.oldHosts,
            newHosts: question.newHosts
        )
        XCTAssertFalse(alert.messageText.contains(sentinel), "a key-shaped stored value reached the alert title")
        XCTAssertFalse(alert.informativeText.contains(sentinel), "a key-shaped stored value reached the alert body")
        XCTAssertEqual(alert.messageText, "Send your OpenAI key to other.example?")
        XCTAssertEqual(
            alert.informativeText,
            "Dot has not sent this key to other.example before. Only continue if that is the address you set."
        )
        XCTAssertEqual(try store.endpointOrigin(for: provider), "https://other.example:443")
    }

    // MARK: - One alert for every surface

    /// Azure posts a check to one host and a transcription to another. A key
    /// bound to one of them asks about the whole new set in one alert, naming
    /// both hosts, and Continue binds both.
    func testAnAzureQuestionNamesBothHostsAndContinueBindsBoth() async throws {
        let azure = ProviderIdentifier.azure
        let endpoints = ProviderRegistry.requestEndpoints(for: azure, config: .default)
        let both = try XCTUnwrap(EndpointOriginSet(urls: endpoints))
        let keychain = FlowKeychain()
        keychain.seed([
            azure: key,
            "endpoint-origin:\(azure)": "https://eastus.stt.speech.microsoft.com:443",
        ])
        let store = CredentialBundleStore(
            context: keychain.context(),
            account: "com.anandlo.dot.flow-test",
            legacyAccount: "anandlo-test"
        )
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: azure)
        var asked: [CredentialEndpointQuestion] = []
        let control = CredentialEndpointControl.answering(true) { asked.append($0) }

        let result = await CredentialEndpointFlow.authorize(
            providerID: azure,
            endpoints: endpoints,
            purpose: .active,
            control: control,
            credentials: cache,
            bundle: store
        )

        XCTAssertEqual(result, .allowed(key))
        let question = try XCTUnwrap(asked.first)
        XCTAssertEqual(question.oldHosts, ["eastus.stt.speech.microsoft.com"])
        XCTAssertEqual(question.newHosts, [
            "eastus.api.cognitive.microsoft.com",
            "eastus.stt.speech.microsoft.com",
        ])
        let alert = CredentialEndpointAlertFactory.make(
            providerID: question.providerID,
            oldHosts: question.oldHosts,
            newHosts: question.newHosts
        )
        XCTAssertEqual(alert.buttons.map(\.title), ["Continue", "Not Now"])
        XCTAssertEqual(try store.endpointOrigin(for: azure), both.description)
    }

    /// Two requests while an alert is up: the one asking the same question
    /// waits for the same answer, one asking a different question is refused,
    /// and only one alert is shown.
    func testOneAlertAtATimeJoinsTheSameQuestionAndRefusesAnother() async throws {
        let probe = CredentialEndpointProbe()
        let control = probe.control
        let first = try XCTUnwrap(question(new: "https://other.example:443"))
        let second = try XCTUnwrap(question(new: "https://second.example:443"))
        let answers = EndpointAnswerLog()

        let join = Task { @MainActor in
            let answer = await control.ask(first)
            answers.values.append(answer)
            return answer
        }
        for _ in 0 ..< 100 where !control.hasPendingQuestion {
            await Task.yield()
        }
        XCTAssertTrue(control.hasPendingQuestion)
        XCTAssertEqual(probe.askCount, 1)

        let duplicate = Task { @MainActor in
            let answer = await control.ask(first)
            answers.values.append(answer)
            return answer
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        let refusedAsk = Task { @MainActor in
            await control.ask(second)
        }
        let refused = await AnswerDeadline.wait(for: refusedAsk)
        XCTAssertEqual(
            refused,
            false,
            "a different question was answered or a second alert stacked on the one on screen"
        )
        XCTAssertEqual(probe.askCount, 1, "a second alert stacked on the one on screen")
        XCTAssertEqual(probe.questions.first?.newHosts, ["other.example"])

        probe.answer(true)
        let joined = await AnswerDeadline.wait(for: join)
        XCTAssertEqual(joined, true, "the ask on screen never got the answer")
        let duplicated = await AnswerDeadline.wait(for: duplicate)
        XCTAssertEqual(duplicated, true, "the ask that joined never got the answer")
        XCTAssertEqual(answers.values, [true, true])
        XCTAssertFalse(control.hasPendingQuestion)

        let beforeNext = probe.askCount
        let next = Task { @MainActor in
            let answer = await control.ask(second)
            answers.values.append(answer)
            return answer
        }
        for _ in 0 ..< 100 where probe.askCount == beforeNext {
            await Task.yield()
        }
        XCTAssertEqual(probe.askCount, 2, "the gate did not clear after the answer")
        probe.answer(false)
        let nextAnswer = await AnswerDeadline.wait(for: next)
        XCTAssertEqual(nextAnswer, false, "the next question never got its answer")
        XCTAssertEqual(answers.values, [true, true, false])
    }

    // MARK: - Focus

    /// The alert brings Dot forward and hands focus back to the application it
    /// interrupted, whether the person continues or not.
    func testTheNativePresenterBringsBackTheApplicationItInterrupted() throws {
        let log = FocusLog()
        let focus = CredentialEndpointFocus(
            remember: { log.steps.append("remember") },
            activate: { log.steps.append("activate") },
            restore: { log.steps.append("restore") }
        )
        let question = try XCTUnwrap(question(new: "https://other.example:443"))
        let decline = NativeCredentialEndpointPresenter(offer: { _ in false }, focus: focus)
        XCTAssertFalse(decline.present(question: question))
        XCTAssertEqual(log.steps, ["remember", "activate", "restore"])

        let accept = NativeCredentialEndpointPresenter(offer: { _ in true }, focus: focus)
        XCTAssertTrue(accept.present(question: question))
        XCTAssertEqual(
            log.steps,
            ["remember", "activate", "restore", "remember", "activate", "restore"]
        )
    }

    // MARK: - Helpers

    /// Answers whether `condition` holds before the deadline, yielding to the
    /// main actor between checks so a held write or a pending ask can proceed.
    private func poll(
        within seconds: TimeInterval = 3,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private func question(new: String) -> CredentialEndpointQuestion? {
        guard let newOrigins = EndpointOriginSet(string: new) else { return nil }
        return CredentialEndpointQuestion(
            providerID: provider,
            oldOrigins: EndpointOriginSet(string: "https://api.openai.com:443"),
            newOrigins: newOrigins
        )
    }
}

/// A confirmation gate whose answer a test decides, with no dialog.
@MainActor
final class CredentialEndpointProbe {
    private(set) var questions: [CredentialEndpointQuestion] = []
    private var completions: [@MainActor (Bool) -> Void] = []

    private(set) lazy var control: CredentialEndpointControl = CredentialEndpointControl {
        [weak self] question, completion in
        guard let self else { return false }
        self.questions.append(question)
        self.completions.append(completion)
        return true
    }

    var askCount: Int { questions.count }

    /// Answers every alert the probe has been handed.
    func answer(_ allow: Bool) {
        let pending = completions
        completions.removeAll()
        for completion in pending {
            completion(allow)
        }
    }
}

/// The values a test task returns, written on the main actor.
@MainActor
final class EndpointAnswerLog {
    var values: [Bool] = []
}

/// A clock deadline for a value a test task hands back.
///
/// A continuation that is never resumed hangs the whole test run, so an ask
/// whose answer never arrives turns into `nil` after `seconds` and the test
/// fails on its own assertion instead.
@MainActor
enum AnswerDeadline {
    @MainActor
    private final class Gate {
        var settled = false
    }

    static func wait<T: Sendable>(
        for task: Task<T, Never>,
        within seconds: TimeInterval = 2
    ) async -> T? {
        let gate = Gate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            Task { @MainActor in
                let value = await task.value
                guard !gate.settled else { return }
                gate.settled = true
                continuation.resume(returning: value)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1_000)))
                guard !gate.settled else { return }
                gate.settled = true
                continuation.resume(returning: nil)
            }
        }
    }
}

/// The steps the focus handover takes, written on the main actor.
@MainActor
private final class FocusLog {
    var steps: [String] = []
}
