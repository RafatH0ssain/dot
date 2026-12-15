import AppKit
import AVFoundation
import DotCore
import SwiftUI
import XCTest

@testable import Dot
@testable import DotCore

/// The binding through the app's active uses: a press, a Check the person
/// pressed, a rewrite, and the passive model refresh.
@MainActor
final class CredentialEndpointPressTests: XCTestCase {
    private let provider = ProviderIdentifier.openAI
    private let key = "dot-test-key"
    private let signature = "abcdef0123456789"

    // MARK: - Helpers

    private final class Sink<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Value] = []
        func append(_ value: Value) {
            lock.lock()
            items.append(value)
            lock.unlock()
        }
        var values: [Value] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private final class NeverPresenter: CredentialAccessPresenting {
        func present() -> Bool { false }
    }

    /// A capture engine that opens and stops without touching a microphone, so
    /// a test can watch a take being stopped or cancelled.
    private final class StopStubEngine: CaptureEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var starts = 0
        private var stops = 0

        func selectInputDevice(uid: String) throws {}
        func inputFormat(forBus bus: AVAudioNodeBus) -> AVAudioFormat {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        }
        func installTap(onBus bus: AVAudioNodeBus, bufferSize: AVAudioFrameCount, format: AVAudioFormat?, block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) {}
        func removeTap(onBus bus: AVAudioNodeBus) {}
        func prepare() {}
        func start() {
            lock.lock()
            starts += 1
            lock.unlock()
        }
        func stop() {
            lock.lock()
            stops += 1
            lock.unlock()
        }
        func reset() {}
        var isRunning: Bool { false }
        func currentDeviceUID() -> String? { nil }
        var configurationIdentity: AnyObject? { self }

        var startCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return starts
        }

        var stopCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return stops
        }
    }

    /// A check cache that answers nothing, so every check sends its request.
    private struct NoChecks: CredentialCheckCaching {
        func result(for entry: String, now: Date) async -> CredentialCheckRecord? { nil }
        func store(_ check: CredentialCheck, for entry: String, at date: Date) async {}
        func remove(_ entry: String) async {}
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

    private func seededCache() -> CredentialCache {
        let cache = CredentialCache(reader: { _ in .missing }, logsReads: false)
        cache.store(key, for: provider)
        return cache
    }

    private func boundBundle(_ bound: String?) -> (
        keychain: MemoryCredentialKeychain,
        store: CredentialBundleStore
    ) {
        let keychain = MemoryCredentialKeychain()
        var map = [provider: key]
        if let bound { map["endpoint-origin:\(provider)"] = bound }
        keychain.seed(map)
        return (keychain, keychain.store(account: "com.anandlo.dot.press-memory-\(UUID().uuidString)"))
    }

    /// Hosts a Settings page the way a window would, without ordering one.
    private func hosted(_ view: SettingsView) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 600)
        for _ in 0 ..< 3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return host
    }

    private func waitUntil(
        within limit: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: - The press

    private struct PressHarness {
        let root: URL
        let delegate: AppDelegate
        let cache: CredentialCache
        let keychain: MemoryCredentialKeychain
        let bundle: CredentialBundleStore
        let asked: Sink<CredentialEndpointQuestion>

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makePressHarness(
        config: DotConfig,
        bound: String?,
        answer: Bool,
        control: CredentialEndpointControl? = nil
    ) throws -> PressHarness {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-endpoint-press-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = AccessSignatureStore(directory: root, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let (keychain, bundle) = boundBundle(bound)
        let cache = seededCache()
        let asked = Sink<CredentialEndpointQuestion>()
        let control = control ?? CredentialEndpointControl.answering(answer) { asked.append($0) }
        let running = signature
        let providerID = provider
        let environment = CredentialAccessEnvironment(
            gate: CredentialAccessGate(),
            storedProviderIDs: { _ in [providerID] },
            runningSignature: { running },
            marker: marker,
            presenter: NeverPresenter(),
            focus: CredentialAccessFocus(remember: {}, activate: {}, restore: {}),
            observation: { CredentialAccessJournal.shared.observation(for: $0) },
            credentials: cache,
            launchProbe: CredentialProbe(hasKey: { _ in true }, readKey: { _ in nil })
        )
        let delegate = AppDelegate(
            hud: HUD(offscreen: true),
            recorder: Recorder(),
            historyURL: root.appendingPathComponent("history.json"),
            access: environment,
            endpoints: CredentialEndpointEnvironment(control: control, bundle: bundle),
            readsStoredConfiguration: false,
            configuration: config
        )
        return PressHarness(
            root: root,
            delegate: delegate,
            cache: cache,
            keychain: keychain,
            bundle: bundle,
            asked: asked
        )
    }

    @MainActor
    private struct RecordingHarness {
        let root: URL
        let hud: HUD
        let delegate: AppDelegate
        let engine: StopStubEngine
        let cache: CredentialCache
        let bundle: CredentialBundleStore
        let probe: CredentialEndpointProbe
        let catalog: CatalogCache
        let previousCatalog: CatalogCache

        func cleanUp() {
            hud.hide()
            MicrophoneCatalog.cache = previousCatalog
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A press harness whose take runs on a stub engine, in toggle mode, with a
    /// stored OpenAI key bound to api.openai.com and no alert pending yet.
    private func makeRecordingHarness() throws -> RecordingHarness {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-endpoint-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = AccessSignatureStore(directory: root, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let (_, bundle) = boundBundle("https://api.openai.com:443")
        let cache = seededCache()
        let probe = CredentialEndpointProbe()
        let running = signature
        let providerID = provider
        let environment = CredentialAccessEnvironment(
            gate: CredentialAccessGate(),
            storedProviderIDs: { _ in [providerID] },
            runningSignature: { running },
            marker: marker,
            presenter: NeverPresenter(),
            focus: CredentialAccessFocus(remember: {}, activate: {}, restore: {}),
            observation: { CredentialAccessJournal.shared.observation(for: $0) },
            credentials: cache,
            launchProbe: CredentialProbe(hasKey: { _ in true }, readKey: { _ in nil })
        )
        let engine = StopStubEngine()
        let recorder = Recorder(environment: Recorder.Environment(
            makeEngine: { engine },
            isAuthorized: { true },
            deliver: { MainThreadTick.run($0) }
        ))
        let hud = HUD(offscreen: true)
        var config = DotConfig.default
        config.provider = ProviderIdentifier.apple
        config.recordingMode = .toggle
        let delegate = AppDelegate(
            hud: hud,
            recorder: recorder,
            historyURL: root.appendingPathComponent("history.json"),
            access: environment,
            endpoints: CredentialEndpointEnvironment(control: probe.control, bundle: bundle),
            readsStoredConfiguration: false,
            configuration: config
        )
        let previousCatalog = MicrophoneCatalog.cache
        let catalog = CatalogCache(discovery: {
            CatalogCache.Snapshot(
                devices: [MicrophoneDevice(uid: "device", name: "Desk mic")],
                defaultInputUID: "device"
            )
        })
        MicrophoneCatalog.cache = catalog
        return RecordingHarness(
            root: root,
            hud: hud,
            delegate: delegate,
            engine: engine,
            cache: cache,
            bundle: bundle,
            probe: probe,
            catalog: catalog,
            previousCatalog: previousCatalog
        )
    }

    /// Presses once and waits for the stub engine to open and the card to show
    /// a recording.
    private func startTake(_ harness: RecordingHarness) async {
        let loaded = await waitUntil { harness.catalog.snapshot().isLoaded }
        XCTAssertTrue(loaded, "the microphone catalog never loaded")
        harness.delegate.microphoneAccess = AppDelegate.MicrophoneAccess(
            status: { .authorized },
            request: { true }
        )
        harness.delegate.recordPressed(from: .keyboard)
        let started = await waitUntil {
            harness.engine.startCount > 0 && harness.delegate.state == .recording
        }
        XCTAssertTrue(started, "the press did not start a take")
    }

    /// Starts a confirmation from another surface (a Check, a model list, a
    /// rewrite) and waits until its alert is pending.
    private func askEndpointAlert(
        _ harness: RecordingHarness,
        endpoint: String = "https://other.example/v1/audio"
    ) async -> Task<CredentialEndpointBinding.Authorization, Never> {
        let url = URL(string: endpoint)!
        let probe = harness.probe
        let providerID = provider
        let task = Task { @MainActor in
            await CredentialEndpointFlow.authorize(
                providerID: providerID,
                endpoint: url,
                purpose: .active,
                control: probe.control,
                credentials: harness.cache,
                bundle: harness.bundle
            )
        }
        let asked = await waitUntil { probe.askCount == 1 }
        XCTAssertTrue(asked, "no endpoint alert was asked")
        XCTAssertTrue(probe.control.hasPendingQuestion, "the endpoint alert did not stay pending")
        return task
    }

    /// A press is the active use that asks before a stored key bound to another
    /// address goes to the address the configuration now names. Continue binds
    /// the new origin, the rebuilt provider carries the key, and the request to
    /// the new origin sends it.
    func testAPressAsksBeforeAKeyBoundElsewhereGoesToANewAddressAndContinueSendsIt() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let harness = try makePressHarness(
            config: config,
            bound: "https://api.openai.com:443",
            answer: true
        )
        defer { harness.cleanUp() }

        harness.delegate.recordPressed(from: .keyboard)
        let asked = await waitUntil { harness.asked.values.count == 1 }
        XCTAssertTrue(asked, "the press sent the key to the new address without asking")
        XCTAssertEqual(harness.asked.values.first?.providerID, provider)
        XCTAssertEqual(harness.asked.values.first?.oldHosts, ["api.openai.com"])
        XCTAssertEqual(
            harness.asked.values.first?.newHosts,
            ["127.0.0.1:\(server.port)"],
            "a custom port is named: the alert has to distinguish it from the scheme's own"
        )
        XCTAssertTrue(server.requests.isEmpty, "a request went out before the person answered")

        let answered = await waitUntil { harness.delegate.debugEndpointAnswers == 1 }
        XCTAssertTrue(answered, "Continue never finished the flow")
        XCTAssertEqual(
            try harness.bundle.endpointOrigin(for: provider),
            "http://127.0.0.1:\(server.port)",
            "Continue did not bind the new origin"
        )
        XCTAssertEqual(
            harness.delegate.debugBuiltProviderKey,
            key,
            "the provider rebuilt after Continue does not carry the key"
        )

        let built = try ProviderRegistry.makeProvider(
            id: provider,
            config: config,
            credentials: harness.cache,
            purpose: .active,
            bundle: harness.bundle
        )
        _ = try? await built.transcribe(
            wav: WAVWriter.encode(samples: [0, 100, -100]),
            model: "whisper-1",
            language: "en"
        )
        let sent = server.requests.first { $0.path == "/v1/audio/transcriptions" }
        XCTAssertEqual(sent?.header("Authorization"), "Bearer \(key)")
    }

    /// Not Now sends nothing with the key, keeps the old binding and does not
    /// ask again until the next press. That next press asks once more.
    func testNotNowSendsNothingWithTheKeyAndKeepsTheOldBinding() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let harness = try makePressHarness(
            config: config,
            bound: "https://api.openai.com:443",
            answer: false
        )
        defer { harness.cleanUp() }

        harness.delegate.recordPressed(from: .keyboard)
        let asked = await waitUntil { harness.asked.values.count == 1 }
        XCTAssertTrue(asked, "the press did not ask")
        let answered = await waitUntil { harness.delegate.debugEndpointAnswers == 1 }
        XCTAssertTrue(answered, "Not Now never finished the flow")

        XCTAssertNil(harness.delegate.debugBuiltProviderKey, "Not Now left the key in the provider")
        XCTAssertEqual(try harness.bundle.endpointOrigin(for: provider), "https://api.openai.com:443")
        XCTAssertFalse(
            server.requests.contains { request in
                request.header("Authorization") != nil
                    || request.headers.values.contains { $0.contains(key) }
            },
            "Not Now sent the key to the new address"
        )
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(harness.asked.values.count, 1, "Not Now asked again on its own")

        harness.delegate.recordPressed(from: .keyboard)
        let askedAgain = await waitUntil { harness.asked.values.count == 2 }
        XCTAssertTrue(askedAgain, "the next press did not ask again for the same question")
    }

    /// A key bound to the address the configuration names asks nothing and
    /// sends at once.
    func testAPressWithAMatchingBindingAsksNothing() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let harness = try makePressHarness(
            config: config,
            bound: "http://127.0.0.1:\(server.port)",
            answer: true
        )
        defer { harness.cleanUp() }

        harness.delegate.recordPressed(from: .keyboard)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(harness.asked.values.isEmpty, "a matching binding asked a question")
        XCTAssertEqual(harness.asked.values.count, 0)
    }

    // MARK: - A Check the person pressed

    /// A Check the person pressed is active: it asks before sending a key bound
    /// elsewhere, Continue binds the new origin and the check request goes there
    /// with the key.
    func testACheckThePersonPressedAsksAndContinueSendsToTheNewOrigin() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let cache = seededCache()
        let (_, bundle) = boundBundle("https://api.openai.com:443")
        let asked = Sink<CredentialEndpointQuestion>()
        let control = CredentialEndpointControl.answering(true) { asked.append($0) }
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoChecks(), bundle: bundle)
        checks.endpointControl = control

        checks.check(
            providerID: provider,
            config: config,
            typedKey: nil,
            serviceName: "OpenAI",
            requiresKey: true,
            immediate: true,
            userInitiated: true
        )
        let askedOnce = await waitUntil { asked.values.count == 1 }
        XCTAssertTrue(askedOnce, "the Check the person pressed did not ask")
        XCTAssertEqual(asked.values.first?.providerID, provider)
        XCTAssertEqual(asked.values.first?.oldHosts, ["api.openai.com"])
        XCTAssertEqual(asked.values.first?.newHosts, ["127.0.0.1:\(server.port)"])

        let sent = await waitUntil {
            server.requests.contains { $0.header("Authorization") == "Bearer \(self.key)" }
        }
        XCTAssertTrue(sent, "Continue did not send the key to the new origin")
        XCTAssertEqual(try bundle.endpointOrigin(for: provider), "http://127.0.0.1:\(server.port)")
    }

    /// Not Now on a Check sends nothing with the key and leaves the binding
    /// where it was.
    func testACheckThePersonPressedSendsNothingWithTheKeyOnNotNow() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let cache = seededCache()
        let (_, bundle) = boundBundle("https://api.openai.com:443")
        let asked = Sink<CredentialEndpointQuestion>()
        let control = CredentialEndpointControl.answering(false) { asked.append($0) }
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoChecks(), bundle: bundle)
        checks.endpointControl = control

        checks.check(
            providerID: provider,
            config: config,
            typedKey: nil,
            serviceName: "OpenAI",
            requiresKey: true,
            immediate: true,
            userInitiated: true
        )
        let askedOnce = await waitUntil { asked.values.count == 1 }
        XCTAssertTrue(askedOnce, "the Check the person pressed did not ask")
        let settled = await waitUntil { checks.status != .checking }
        XCTAssertTrue(settled, "the check never settled")
        XCTAssertEqual(checks.status, .notChecked)

        XCTAssertFalse(
            server.requests.contains { request in
                request.header("Authorization") != nil
                    || request.headers.values.contains { $0.contains(key) }
            },
            "Not Now sent the key to the new address"
        )
        XCTAssertEqual(try bundle.endpointOrigin(for: provider), "https://api.openai.com:443")
        XCTAssertEqual(asked.values.count, 1, "Not Now asked again on its own")
    }

    /// An automatic check is passive: an unbound key at a custom address binds
    /// nothing and sends nothing, and the row offers the Check button.
    func testAnAutomaticCheckSendsNothingForAnUnboundCustomKey() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let cache = seededCache()
        let (_, bundle) = boundBundle(nil)
        let asked = Sink<CredentialEndpointQuestion>()
        let control = CredentialEndpointControl.answering(true) { asked.append($0) }
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoChecks(), bundle: bundle)
        checks.endpointControl = control

        checks.check(
            providerID: provider,
            config: config,
            typedKey: nil,
            serviceName: "OpenAI",
            requiresKey: true,
            immediate: true
        )
        let settled = await waitUntil { checks.status != .checking }
        XCTAssertTrue(settled, "the automatic check never settled")
        XCTAssertEqual(checks.status, .notChecked)
        XCTAssertTrue(asked.values.isEmpty, "an automatic check asked a question")
        XCTAssertTrue(server.requests.isEmpty, "an automatic check sent an unbound custom key")
        XCTAssertNil(try bundle.endpointOrigin(for: provider), "an automatic check bound the key")
    }

    // MARK: - The passive model refresh

    /// The model list is a passive question: a stored key bound to another
    /// address, or never bound at a custom one, is not handed to the refresh.
    func testAPassiveModelRefreshHandsOutNoKeyForAMismatchedOrUnboundCustomBinding() async throws {
        let baseURL = "http://127.0.0.1:9/v1"
        var config = DotConfig.default
        config.provider = provider
        config.providers[provider] = ProviderConfig(model: "whisper-1", baseURL: baseURL)
        let cache = seededCache()

        for bound in ["https://api.openai.com:443", nil] {
            let (_, bundle) = boundBundle(bound)
            let before = try? bundle.endpointOrigin(for: provider)
            let seen = Sink<String?>()
            let view = SettingsView(
                store: ConfigStore(config: config),
                providers: MenuBuilder.providerRows(config: config) { _ in false },
                tab: 1,
                onChange: {},
                onSetAPIKey: { _, _, _ in nil },
                onChangeShortcut: {},
                credentials: SpeechCredentialChecks(cache: cache, checkCache: NoChecks(), bundle: bundle),
                allowsOffscreenChecks: true,
                credentialBundle: bundle,
                credentialCache: cache,
                modelFetch: { _, _, key, _ in
                    seen.append(key)
                    return []
                }
            )
            _ = hosted(view)
            view.refreshModels(userInitiated: false)
            let fetched = await waitUntil { seen.values.count >= 1 }
            XCTAssertTrue(fetched, "the model refresh never ran for binding \(bound ?? "none")")
            XCTAssertTrue(
                seen.values.first.map { $0 == nil } ?? false,
                "the passive model refresh was handed a key for binding \(bound ?? "none")"
            )
            XCTAssertEqual(
                try bundle.endpointOrigin(for: provider),
                before,
                "the model refresh wrote a binding"
            )
        }
    }

    /// The same refresh with the key bound to the address does hand it out, so
    /// the assertion above is about the binding and not about the page.
    func testAPassiveModelRefreshHandsOutTheKeyWhenBoundToTheAddress() async throws {
        let baseURL = "http://127.0.0.1:9/v1"
        var config = DotConfig.default
        config.provider = provider
        config.providers[provider] = ProviderConfig(model: "whisper-1", baseURL: baseURL)
        let cache = seededCache()
        let (_, bundle) = boundBundle("http://127.0.0.1:9")
        let seen = Sink<String?>()
        let view = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in false },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: SpeechCredentialChecks(cache: cache, checkCache: NoChecks(), bundle: bundle),
            allowsOffscreenChecks: true,
            credentialBundle: bundle,
            credentialCache: cache,
            modelFetch: { _, _, key, _ in
                seen.append(key)
                return []
            }
        )
        _ = hosted(view)
        view.refreshModels(userInitiated: false)
        let fetched = await waitUntil { seen.values.count >= 1 }
        XCTAssertTrue(fetched, "the model refresh never ran")
        XCTAssertEqual(seen.values.first ?? nil, key)
    }

    // MARK: - One confirmation at a time

    /// Two presses and a Check while one confirmation is on screen share its
    /// answer: exactly one alert is shown, nothing is sent before the person
    /// answers, and each request that waited acts on the same answer.
    func testTwoPressesAndACheckDuringOneConfirmationShowOneAlertAndSendNothingBeforeConsent() async throws {
        let server = try LoopbackStub(status: 200)
        let config = loopbackConfig(port: server.port)
        let probe = CredentialEndpointProbe()
        let harness = try makePressHarness(
            config: config,
            bound: "https://api.openai.com:443",
            answer: true,
            control: probe.control
        )
        defer { harness.cleanUp() }

        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-endpoint-busy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        // The press starts the one alert.
        harness.delegate.recordPressed(from: .keyboard)
        let askedOnce = await waitUntil { probe.askCount == 1 }
        XCTAssertTrue(askedOnce, "the press did not ask")
        XCTAssertTrue(probe.control.hasPendingQuestion)

        // A second press while the alert is up is ignored: no second alert and
        // no request.
        harness.delegate.recordPressed(from: .keyboard)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(probe.askCount, 1, "a second press stacked a second alert")
        XCTAssertTrue(server.requests.isEmpty, "a press sent a request before the person answered")

        // A Check the person pressed asks the same question: it waits for the
        // same answer instead of showing a second alert, and sends nothing yet.
        let checks = SpeechCredentialChecks(
            cache: harness.cache,
            checkCache: NoChecks(),
            bundle: harness.bundle
        )
        checks.endpointControl = probe.control
        checks.check(
            providerID: provider,
            config: config,
            typedKey: nil,
            serviceName: "OpenAI",
            requiresKey: true,
            immediate: true,
            userInitiated: true
        )
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(probe.askCount, 1, "the Check stacked a second alert")
        XCTAssertEqual(checks.status, .checking, "the Check settled without a person's answer")
        XCTAssertTrue(
            !server.requests.contains { $0.header("Authorization") == "Bearer \(self.key)" },
            "the Check sent the key before the person answered"
        )

        probe.answer(true)
        let answered = await waitUntil { harness.delegate.debugEndpointAnswers == 1 }
        XCTAssertTrue(answered, "Continue never finished the press flow")
        let sent = await waitUntil {
            server.requests.contains { $0.header("Authorization") == "Bearer \(self.key)" }
        }
        XCTAssertTrue(sent, "Continue did not let the Check send the key")
        XCTAssertEqual(
            try harness.bundle.endpointOrigin(for: provider),
            "http://127.0.0.1:\(server.port)"
        )
        XCTAssertEqual(probe.askCount, 1, "a second alert appeared after Continue")

        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(harness.delegate.debugEndpointAnswers, 1, "a queued press answered twice")
        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(
            text.contains("credential.endpoint.busy"),
            "a press while the alert was up was not logged"
        )
    }

    // MARK: - Stop and cancel while an endpoint alert waits

    /// A take that is already recording still stops on the record key while an
    /// endpoint alert from another surface is on screen: the busy guards cover
    /// the start paths only.
    func testAStopPressDuringAPendingEndpointAlertStopsTheTake() async throws {
        let harness = try makeRecordingHarness()
        defer { harness.cleanUp() }
        await startTake(harness)
        let pending = await askEndpointAlert(harness)

        harness.delegate.recordPressed(from: .keyboard)
        let stopped = await waitUntil { harness.engine.stopCount > 0 }
        XCTAssertTrue(stopped, "a stop press during an endpoint alert did not stop the take")
        XCTAssertFalse(
            harness.delegate.state == .recording,
            "the take stayed on the recording card during an endpoint alert"
        )
        XCTAssertEqual(harness.probe.askCount, 1, "the stop press stacked a second alert")
        XCTAssertTrue(
            harness.probe.control.hasPendingQuestion,
            "the stop press answered or dismissed the endpoint alert"
        )
        harness.probe.answer(false)
        let answer = await AnswerDeadline.wait(for: pending)
        XCTAssertEqual(
            try XCTUnwrap(answer, "the pending alert could not be answered after the stop"),
            .notChecked
        )
    }

    /// Escape's cancel path still cancels a take while an endpoint alert from
    /// another surface is on screen, and the alert stays up for its own answer.
    func testACancelDuringAPendingEndpointAlertCancelsTheTake() async throws {
        let harness = try makeRecordingHarness()
        defer { harness.cleanUp() }
        await startTake(harness)
        let pending = await askEndpointAlert(harness)

        harness.delegate.cancelRecordingForTesting()
        XCTAssertFalse(
            harness.delegate.state == .recording,
            "the take kept recording when it was cancelled during an endpoint alert"
        )
        let released = await waitUntil { harness.engine.stopCount > 0 }
        XCTAssertTrue(released, "the recorder was not released by the cancel")
        XCTAssertEqual(harness.probe.askCount, 1, "the cancel stacked a second alert")
        XCTAssertTrue(
            harness.probe.control.hasPendingQuestion,
            "the cancel answered or dismissed the endpoint alert"
        )
        harness.probe.answer(false)
        let answer = await AnswerDeadline.wait(for: pending)
        XCTAssertEqual(
            try XCTUnwrap(answer, "the pending alert could not be answered after the cancel"),
            .notChecked
        )
    }

    /// Launching with a stored key and a custom endpoint that has never been
    /// bound asks nothing and sends nothing: the alert belongs to a press, and
    /// the passive launch reads never bind.
    func testLaunchingWithAnUnboundCustomEndpointShowsNoAlertAndSendsNothing() async throws {
        var config = DotConfig.default
        config.provider = provider
        config.providers[provider] = ProviderConfig(
            model: "whisper-1",
            baseURL: "https://custom.example/v1"
        )
        let probe = CredentialEndpointProbe()
        let harness = try makePressHarness(
            config: config,
            bound: nil,
            answer: true,
            control: probe.control
        )
        defer { harness.cleanUp() }

        harness.delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification)
        )
        let launchLogDirectory = AppDelegate.launchLogURL().deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: launchLogDirectory) }

        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(probe.askCount, 0, "launching asked about an unbound custom endpoint")
        XCTAssertEqual(harness.delegate.debugEndpointAnswers, 0)
        XCTAssertNil(
            try harness.bundle.endpointOrigin(for: provider),
            "a launch read bound the key"
        )
        XCTAssertFalse(probe.control.hasPendingQuestion)
        XCTAssertNil(harness.delegate.debugBuiltProviderKey, "launch built a provider carrying the unbound key")
    }
}
