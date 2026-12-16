import AppKit
import AVFoundation
import Combine
import Security
import SwiftUI
import XCTest

@testable import Dot
@testable import DotCore

/// The explanation belongs to an explicit keyed action, never to launch or a probe.
@MainActor
final class CredentialAccessNoticeTests: XCTestCase {
    private let runningSignature = "abcdef0123456789"

    /// A bundle whose stored key is bound to the loopback address these tests
    /// configure, the state a key saved for that address leaves behind.
    private func loopbackBundle() -> CredentialBundleStore {
        let keychain = MemoryCredentialKeychain()
        keychain.seed([
            ProviderIdentifier.openAI: "a-stored-key",
            "endpoint-origin:\(ProviderIdentifier.openAI)": "http://127.0.0.1:9",
        ])
        return keychain.store(account: "com.anandlo.dot.notice-memory")
    }

    func testTheAlertCarriesTheExactCopyAndTwoButtons() throws {
        let alert = CredentialAccessAlertFactory.make()
        XCTAssertEqual(alert.alertStyle, .informational)
        XCTAssertEqual(alert.messageText, "Allow Dot to read its saved API keys")
        XCTAssertEqual(
            alert.informativeText,
            "macOS may ask for your keychain password before Dot can use your saved API keys. Type it only into the macOS dialog. Choose Always Allow so macOS remembers this version of Dot. Allow lets Dot read the keys this time only."
        )
        XCTAssertEqual(alert.buttons.map(\.title), ["Continue", "Not Now"])
        XCTAssertEqual(alert.icon?.size, NSApplication.shared.applicationIconImage.size)
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
    }

    func testAContinuePressExplainsOnceReadsOnceAndRestoresFocus() async throws {
        let harness = try makeHarness { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }

        harness.delegate.recordPressed(from: .keyboard)
        XCTAssertEqual(harness.presenter.count, 1)
        await waitUntil { harness.reads.value == 1 && harness.focus.restores.value == 1 }
        XCTAssertEqual(harness.presenter.count, 1)
        XCTAssertEqual(harness.reads.value, 1)
        XCTAssertEqual(harness.focus.remembers.value, 1)
        XCTAssertEqual(harness.focus.activations.value, 1)
        XCTAssertEqual(harness.focus.restores.value, 1)
        XCTAssertEqual(harness.engine.startCount, 0)
        XCTAssertEqual(harness.marker.read()?.signature, runningSignature)
    }

    func testNotNowConsumesThePressWithoutARead() async throws {
        let harness = try makeHarness { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }
        harness.presenter.answer = { false }

        harness.delegate.recordPressed(from: .keyboard)
        await waitUntil { harness.focus.restores.value == 1 }
        XCTAssertEqual(harness.presenter.count, 1)
        XCTAssertEqual(harness.reads.value, 0)
        XCTAssertEqual(harness.engine.startCount, 0)
        XCTAssertNil(harness.marker.read())
    }

    func testADenialKeepsExplainingAndContinueRetries() async throws {
        let harness = try makeHarness { _ in .failed("the Keychain refused the read") }
        defer { harness.cleanUp() }
        harness.journal.record(
            providerID: ProviderIdentifier.openAI,
            found: false,
            missing: false,
            failure: .denied
        )

        harness.delegate.recordPressed(from: .keyboard)
        await waitUntil { harness.reads.value == 1 && harness.focus.restores.value == 1 }
        XCTAssertNil(harness.marker.read())
        XCTAssertTrue(harness.cache.readFailed(ProviderIdentifier.openAI))

        harness.delegate.recordPressed(from: .keyboard)
        await waitUntil { harness.presenter.count == 2 && harness.reads.value == 2 }
        XCTAssertEqual(harness.presenter.count, 2)
        XCTAssertEqual(harness.reads.value, 2, "the second Continue did not clear the refusal")
    }

    func testAResolvedCacheDoesNotExplainOrTouchTheMarker() async throws {
        let harness = try makeHarness { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }
        harness.cache.store("a-stored-key", for: ProviderIdentifier.openAI)
        harness.delegate.microphoneAccess = AppDelegate.MicrophoneAccess(
            status: { .denied },
            request: { false }
        )

        harness.delegate.recordPressed(from: .keyboard)
        XCTAssertEqual(harness.presenter.count, 0)
        XCTAssertEqual(harness.reads.value, 0)
        XCTAssertEqual(harness.engine.startCount, 0)
        XCTAssertNil(harness.marker.read())
    }

    func testSettingsChecksStillReadTheirInjectedStore() async throws {
        let reads = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return .key("a-stored-key")
        }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        checks.check(
            providerID: ProviderIdentifier.openAI,
            config: config,
            typedKey: nil,
            serviceName: "Speech",
            requiresKey: true,
            immediate: true
        )
        await waitUntil { reads.value > 0 && checks.status != .checking }
        XCTAssertGreaterThan(reads.value, 0)
    }

    func testLaunchingWithAStoredKeyNeverExplains() throws {
        let harness = try makeHarness { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }

        let queries = CredentialQueryRecorder()
        let context = CredentialKeychainContext(
            recorder: queries,
            copyHandler: { query in
                queries.record(CredentialQuery(
                    operation: "copy",
                    onMainThread: Thread.isMainThread,
                    service: query[kSecAttrService as String] as? String,
                    account: query[kSecAttrAccount as String] as? String,
                    returnsData: query[kSecReturnData as String] as? Bool == true,
                    returnsAttributes: query[kSecReturnAttributes as String] as? Bool == true
                ))
                return CredentialCopyResult(status: errSecItemNotFound)
            }
        )
        let store = CredentialBundleStore(context: context, account: "com.dot.notice.test")
        let probe = AppDelegate.credentialLaunchProbe(store: store)
        let configURL = harness.root.appendingPathComponent("config.json")
        try DotConfig.default.save(to: configURL)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any] ?? [:]
        json["provider"] = "retired-launch-provider"
        try JSONSerialization.data(withJSONObject: json).write(to: configURL)
        _ = ProviderMigration.loadConfiguration(from: configURL, probe: probe)
        XCTAssertNil(probe.readKey(ProviderIdentifier.openAI), "the safe probe has no key answer")

        let calls = queries.calls
        let decrypting = calls.filter(\.returnsData)
        XCTAssertEqual(decrypting.count, 0, "launch decrypted a Keychain item")
        XCTAssertFalse(calls.isEmpty, "launch asked the Keychain nothing")
        XCTAssertTrue(calls.allSatisfy(\.returnsAttributes))

        harness.delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let launchLogDirectory = AppDelegate.launchLogURL().deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: launchLogDirectory) }
        XCTAssertEqual(harness.presenter.count, 0)
        XCTAssertEqual(harness.reads.value, 0)
        XCTAssertNil(harness.marker.read())
    }

    func testASecondPressWhileThePresenterIsUpIsIgnored() async throws {
        let harness = try makeHarness { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }
        harness.presenter.answer = {
            harness.delegate.recordPressed(from: .mouse)
            return true
        }

        harness.delegate.recordPressed(from: .keyboard)
        XCTAssertEqual(harness.presenter.count, 1)
        await waitUntil { harness.reads.value == 1 }
        XCTAssertEqual(harness.presenter.count, 1)
        XCTAssertEqual(harness.reads.value, 1)
    }

    func testAPressDuringTheExplainedReadIsIgnored() async throws {
        let readEntered = expectation(description: "the explained read started")
        let releaseRead = DispatchSemaphore(value: 0)
        let harness = try makeHarness { _ in
            readEntered.fulfill()
            releaseRead.wait()
            return .key("a-stored-key")
        }
        defer {
            releaseRead.signal()
            harness.cleanUp()
        }

        harness.delegate.recordPressed(from: .keyboard)
        await fulfillment(of: [readEntered], timeout: 2)
        harness.delegate.recordPressed(from: .keyboard)
        XCTAssertEqual(harness.presenter.count, 1)
        releaseRead.signal()
        await waitUntil { harness.reads.value == 1 && harness.focus.restores.value == 1 }
        XCTAssertEqual(harness.reads.value, 1)
        XCTAssertEqual(harness.engine.startCount, 0)
    }

    func testAStopPressWorksWhileAccessIsBusy() async throws {
        let readEntered = expectation(description: "the deferred check read started")
        let releaseRead = DispatchSemaphore(value: 0)
        var configuration = DotConfig.default
        configuration.recordingMode = .toggle
        configuration.provider = ProviderIdentifier.apple
        let harness = try makeHarness(configuration: configuration) { _ in
            readEntered.fulfill()
            releaseRead.wait()
            return .key("a-stored-key")
        }
        defer {
            releaseRead.signal()
            harness.cleanUp()
        }
        let previousCatalog = MicrophoneCatalog.cache
        let catalog = CatalogCache(discovery: {
            CatalogCache.Snapshot(
                devices: [MicrophoneDevice(uid: "device", name: "Desk mic")],
                defaultInputUID: "device"
            )
        })
        MicrophoneCatalog.cache = catalog
        defer { MicrophoneCatalog.cache = previousCatalog }
        await waitUntil { catalog.snapshot().isLoaded }
        harness.delegate.microphoneAccess = AppDelegate.MicrophoneAccess(
            status: { .authorized },
            request: { true }
        )
        harness.cache.store("a-stored-key", for: ProviderIdentifier.openAI)
        harness.delegate.recordPressed(from: .keyboard)
        await waitUntil { harness.engine.startCount > 0 }
        await waitUntil { harness.delegate.state == .recording }
        harness.cache.invalidate(ProviderIdentifier.openAI)

        let consumed = harness.delegate.credentialAccessControl.request(ProviderIdentifier.openAI) { _ in }
        XCTAssertTrue(consumed)
        await fulfillment(of: [readEntered], timeout: 2)
        XCTAssertEqual(harness.presenter.count, 1)

        // The stop is decided on this turn: the card leaves recording before
        // the press returns, and the one drain of the engine is only queued
        // behind whatever the audio queue was doing.
        harness.delegate.recordPressed(from: .keyboard)
        XCTAssertEqual(
            harness.delegate.state,
            .working,
            "the stop press was not accepted while the access read was busy"
        )
        // The engine is stopped when that queue runs its drain, so the count is
        // waited for, not read off the caller's turn.
        await waitUntil(
            { harness.engine.stopCount == 1 },
            description: { "the stop drain did not reach the engine: stops=\(harness.engine.stopCount)" }
        )
        XCTAssertEqual(harness.engine.stopCount, 1, "the stop drained the take more or less than once")
        releaseRead.signal()
    }

    func testAnUnknownLaunchSignatureDoesNotForceAnExplanation() async throws {
        let signature = runningSignature
        let delayed: CodeIdentity.Reader = {
            Thread.sleep(forTimeInterval: 0.1)
            return signature
        }
        let harness = try makeHarness(
            recordedSignature: runningSignature,
            runningSignatureReader: delayed
        ) { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }

        harness.delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let launchLogDirectory = AppDelegate.launchLogURL().deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: launchLogDirectory) }
        try? await Task.sleep(for: .milliseconds(250))
        harness.delegate.recordPressed(from: .keyboard)
        XCTAssertEqual(harness.presenter.count, 0)
        XCTAssertEqual(harness.reads.value, 1, "a matching marker allows a silent read")
    }

    func testAutomaticSettingsEntriesDoNotDecryptBeforeExplanation() async {
        let reads = Counter()
        let noRead = expectation(description: "no decrypting read")
        noRead.isInverted = true
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            noRead.fulfill()
            return .key("a-stored-key")
        }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: CredentialAccessControl(
                decision: { _ in .explainFirst },
                request: { _, completion in
                    completion(false)
                    return true
                }
            ),
            credentialBundle: loopbackBundle(),
            credentialCache: cache
        )

        page.startCredentialCheck(immediate: true)
        page.refreshModels(userInitiated: false)
        await fulfillment(of: [noRead], timeout: 1)
        XCTAssertEqual(reads.value, 0)
        XCTAssertEqual(checks.status, .notChecked)
    }

    func testACompletedSharedReadRefreshesTheSpeechRow() async throws {
        let reads = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return .key("a-stored-key")
        }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        checks.markNotChecked()
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: CredentialAccessControl(
                decision: { _ in .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialBundle: loopbackBundle(),
            credentialCache: cache
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: .credentialAccessDidRead, object: "warm-up")
        checks.markNotChecked()
        defer { window.close() }

        let signature = runningSignature
        let recorder = CredentialReadRecorder(
            signature: { signature },
            record: { signature in
                NotificationCenter.default.post(name: .credentialAccessDidRead, object: signature)
            }
        )
        _ = CredentialCache.resolve(
            providerID: ProviderIdentifier.openAI,
            read: { _ in "a-stored-key" },
            hasKey: { _ in true },
            recorder: recorder
        )
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
        XCTAssertGreaterThan(reads.value, 0)
    }

    func testARelatedReadEventDoesNotRepeatThePagesOwnCheck() async throws {
        let reads = Counter()
        let modelFetches = Counter()
        let checkCache = CountingCheckCache()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .credentialAccessDidRead, object: "a-read")
            }
            return .key("a-stored-key")
        }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: checkCache, bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: CredentialAccessControl(
                decision: { _ in .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialBundle: loopbackBundle(),
            credentialCache: cache,
            modelFetch: { _, _, _, _ in
                modelFetches.increment()
                return []
            }
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        await waitUntil(
            { reads.value == 1 && checkCache.resultCount >= 1 && modelFetches.value >= 1 },
            description: {
                "the expected access flow did not settle: reads=\(reads.value) checks=\(checkCache.resultCount) models=\(modelFetches.value) status=\(checks.status)"
            }
        )
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(checkCache.resultCount, 1)
        XCTAssertLessThanOrEqual(modelFetches.value, 1)
    }

    func testAssistantRelatedReadEventDoesNotRepeatThePagesOwnCheck() async throws {
        let reads = Counter()
        let checks = Counter()
        let modelFetches = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .credentialAccessDidRead, object: "a-read")
            }
            return .key("a-stored-key")
        }, logsReads: false)
        var config = DotConfig.default
        config.assistant.serviceChosen = true
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat.providerID = "groq"
        config.assistant.chat.baseURL = "http://127.0.0.1:9/v\(UUID().uuidString)"
        let store = ConfigStore(config: config)
        let page = AssistantPage(
            config: store.configBinding,
            onChange: {},
            onSetKey: { _, _, _ in nil },
            onDeleteKey: { _ in nil },
            isActive: true,
            credentialAccessOverride: CredentialAccessControl(
                decision: { _ in .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialCache: cache,
            credentialBundle: loopbackBundle(),
            keyedProvidersOverride: ["groq"],
            checkObserver: { checks.increment() },
            modelFetch: { _, _ in
                modelFetches.increment()
                return ([], true, true)
            }
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        await waitUntil { reads.value == 1 && checks.value >= 1 && modelFetches.value >= 1 }
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(checks.value, 1)
        XCTAssertLessThanOrEqual(modelFetches.value, 1)
    }

    func testADelayedRelatedReadEventDoesNotRepeatTheSettingsCheck() async throws {
        let reads = Counter()
        let modelFetches = Counter()
        let checkCache = FreshCountingCheckCache()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NotificationCenter.default.post(name: .credentialAccessDidRead, object: "a-read")
            }
            return .key("a-stored-key")
        }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: checkCache, bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: CredentialAccessControl(
                decision: { _ in .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialBundle: loopbackBundle(),
            credentialCache: cache,
            modelFetch: { _, _, _, _ in
                modelFetches.increment()
                return []
            }
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        await waitUntil(
            { reads.value == 1 && checkCache.resultCount >= 1 && modelFetches.value >= 1 },
            description: {
                "the expected access flow did not settle: reads=\(reads.value) checks=\(checkCache.resultCount) models=\(modelFetches.value) status=\(checks.status)"
            }
        )
        await waitUntil { checks.status != .checking }
        try? await Task.sleep(for: .milliseconds(800))
        XCTAssertLessThanOrEqual(checkCache.resultCount, 1)
        XCTAssertLessThanOrEqual(modelFetches.value, 1)
    }

    func testADelayedRelatedReadEventDoesNotRepeatTheAssistantCheck() async throws {
        let reads = Counter()
        let checks = Counter()
        let modelFetches = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NotificationCenter.default.post(name: .credentialAccessDidRead, object: "a-read")
            }
            return .key("a-stored-key")
        }, logsReads: false)
        var config = DotConfig.default
        config.assistant.serviceChosen = true
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat.providerID = "groq"
        config.assistant.chat.baseURL = "http://127.0.0.1:9/v\(UUID().uuidString)"
        let serviceKey = AssistantConnectionCache.serviceKey(config.assistant.chat)
        let store = ConfigStore(config: config)
        let page = AssistantPage(
            config: store.configBinding,
            onChange: {},
            onSetKey: { _, _, _ in nil },
            onDeleteKey: { _ in nil },
            isActive: true,
            credentialAccessOverride: CredentialAccessControl(
                decision: { _ in .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialCache: cache,
            credentialBundle: loopbackBundle(),
            keyedProvidersOverride: ["groq"],
            checkObserver: { checks.increment() },
            modelFetch: { _, _ in
                modelFetches.increment()
                return ([], true, true)
            }
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        await waitUntil { reads.value == 1 && checks.value >= 1 && modelFetches.value >= 1 }
        for _ in 0..<500 {
            if await AssistantConnectionCache.shared.result(for: serviceKey, now: Date()) != nil { break }
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(800))
        XCTAssertLessThanOrEqual(checks.value, 1)
        XCTAssertLessThanOrEqual(modelFetches.value, 1)
    }

    func testASettingsCheckThatDidNotReadDoesNotSwallowALaterRead() async throws {
        let reads = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return .key("an-external-key")
        }, logsReads: false)
        cache.store("a-cached-key", for: ProviderIdentifier.openAI)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        checks.markNotChecked()
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: CredentialAccessControl(
                decision: { _ in .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialBundle: loopbackBundle(),
            credentialCache: cache,
            modelFetch: { _, _, _, _ in [] }
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        await waitUntil { checks.status != .checking && checks.status != .notChecked }
        XCTAssertEqual(reads.value, 0, "the page's own check used the cached key")
        checks.markNotChecked()
        cache.invalidate(ProviderIdentifier.openAI)
        _ = await cache.resolved(for: ProviderIdentifier.openAI)
        XCTAssertEqual(reads.value, 1)
        NotificationCenter.default.post(name: .credentialAccessDidRead, object: runningSignature)
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
        XCTAssertNotEqual(checks.status, .notChecked)
    }

    func testAnAssistantCheckThatDidNotReadDoesNotSwallowALaterRead() async throws {
        let reads = Counter()
        let checks = Counter()
        let modelFetches = Counter()
        let connection = ConnectionBox()
        let connectionBinding = Binding(
            get: { connection.current },
            set: { connection.set($0) }
        )
        let explainFirst = DecisionBox(true)
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return .key("an-external-key")
        }, logsReads: false)
        var config = DotConfig.default
        config.assistant.serviceChosen = true
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat.providerID = "groq"
        config.assistant.chat.baseURL = "http://127.0.0.1:9/v\(UUID().uuidString)"
        let store = ConfigStore(config: config)
        let page = AssistantPage(
            config: store.configBinding,
            onChange: {},
            onSetKey: { _, _, _ in nil },
            onDeleteKey: { _ in nil },
            isActive: true,
            credentialAccessOverride: CredentialAccessControl(
                decision: { _ in explainFirst.current ? .explainFirst : .readSilently },
                request: { _, completion in
                    completion(true)
                    return true
                }
            ),
            credentialCache: cache,
            credentialBundle: loopbackBundle(),
            keyedProvidersOverride: ["groq"],
            checkObserver: { checks.increment() },
            connectionBinding: connectionBinding,
            modelFetch: { _, _ in
                modelFetches.increment()
                return ([], true, true)
            }
        )
        let host = NSHostingView(rootView: AnyView(page))
        host.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: 600))
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        await waitUntil { connection.current == .notChecked }
        XCTAssertEqual(checks.value, 0)
        XCTAssertEqual(reads.value, 0)
        XCTAssertEqual(modelFetches.value, 0)
        explainFirst.current = false
        _ = await cache.resolved(for: "groq")
        XCTAssertEqual(reads.value, 1)
        NotificationCenter.default.post(name: .credentialAccessDidRead, object: runningSignature)
        await waitUntil { checks.value >= 1 && connection.current != .notChecked }
        XCTAssertEqual(checks.value, 1)
        XCTAssertNotEqual(connection.current, .notChecked)
    }

    func testADeferredRewriteKeepsThePreviousVersionOnTheCard() async {
        let provider = RewriteStreamSpy(deltas: ["a rewritten line"])
        let factory = RewriteFactorySpy(provider: provider)
        let runner = RewriteRunner(
            factory: factory,
            textFields: FakeTextFieldAccess(document: ""),
            copy: { _ in },
            frontmost: { 42 },
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 0.2)
        )
        let anchor = runner.captureAnchor(insertedText: "an original line", at: Date())
        _ = runner.begin(
            text: "an original line",
            delivery: .pasted,
            destination: "Mail",
            configuration: .default,
            anchor: anchor,
            at: Date()
        )
        runner.choose(.concise, configuration: .default)
        await waitUntil {
            guard let phase = runner.card?.phase else { return false }
            if case .rewriting = phase { return false }
            return (runner.card?.versions.count ?? 0) > 1
                && runner.card?.selectedVersion.id != 0
        }
        guard let card = runner.card else {
            XCTFail("the rewrite produced no card")
            return
        }
        XCTAssertTrue(runner.copySelected(card.selectedVersion.text))
        guard let copied = runner.card else {
            XCTFail("the copied version left no card")
            return
        }
        let phase = copied.phase
        let versionID = copied.selectedVersionID
        factory.error = RewriteAccessDeferredError.deferred
        runner.rerun(configuration: .default)
        await waitUntil { factory.makeCount == 2 }
        await waitUntil { runner.card?.phase == phase }
        XCTAssertEqual(runner.card?.phase, phase)
        XCTAssertEqual(runner.card?.selectedVersionID, versionID)
        XCTAssertNil(runner.card?.note)
    }

    func testAutomaticAssistantEntriesDoNotDecryptBeforeExplanation() async {
        let reads = Counter()
        let noRead = expectation(description: "no decrypting read")
        noRead.isInverted = true
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            noRead.fulfill()
            return .key("a-stored-key")
        }, logsReads: false)
        var config = DotConfig.default
        config.assistant.serviceChosen = true
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat.providerID = "groq"
        config.assistant.chat.baseURL = "http://127.0.0.1:9/v\(UUID().uuidString)"
        let store = ConfigStore(config: config)
        let page = AssistantPage(
            config: store.configBinding,
            onChange: {},
            onSetKey: { _, _, _ in nil },
            onDeleteKey: { _ in nil },
            isActive: true,
            credentialAccessOverride: CredentialAccessControl(
                decision: { _ in .explainFirst },
                request: { _, completion in
                    completion(false)
                    return true
                }
            ),
            credentialCache: cache,
            credentialBundle: loopbackBundle(),
            keyedProvidersOverride: ["groq"]
        )

        page.appeared()
        page.check(forced: false)
        page.loadModels()
        await fulfillment(of: [noRead], timeout: 1)
        XCTAssertEqual(reads.value, 0)
    }

    func testARewriteAsksBeforeItDecrypts() async throws {
        let reads = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return .key("a-stored-key")
        }, logsReads: false)
        let factory = AssistantRewriteProviderFactory(
            credentials: cache,
            configuration: {
                var config = DotConfig.default
                config.assistant.serviceChosen = true
                config.assistant.isSetUp = true
                config.assistant.rewrite.enabled = true
                config.assistant.chat.providerID = ProviderIdentifier.openAI
                return config.assistant
            },
            accessRequest: { _, completion in
                completion(false)
                return true
            }
        )
        do {
            _ = try await factory.makeProvider(temperature: 0.2)
            XCTFail("a deferred rewrite read still built a provider")
        } catch {
            XCTAssertTrue(error is RewriteAccessDeferredError)
        }
        XCTAssertEqual(reads.value, 0)
    }

    func testTypingAfterAnAnswerKeepsTheAnswerDuringTheEditPause() async throws {
        let cache = CredentialCache(reader: { _ in .key("a-stored-key") }, logsReads: false)
        let checkCache = CredentialCheckCache()
        let checks = SpeechCredentialChecks(cache: cache, checkCache: checkCache, bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        checks.check(
            providerID: ProviderIdentifier.openAI,
            config: config,
            typedKey: nil,
            serviceName: "Speech",
            requiresKey: true,
            immediate: true
        )
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
        let settled = checks.status
        checks.check(
            providerID: ProviderIdentifier.openAI,
            config: config,
            typedKey: "a-new-key",
            serviceName: "Speech",
            requiresKey: true,
            immediate: false
        )
        XCTAssertEqual(checks.status, settled)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(checks.status, settled)
        let typedEntry = CredentialCheckCache.entry(
            providerID: ProviderIdentifier.openAI,
            baseURL: "http://127.0.0.1:9/v1",
            authStyle: nil,
            credential: "a-new-key"
        )
        for _ in 0..<500 {
            if await checkCache.result(for: typedEntry, now: Date()) != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let typedResult = await checkCache.result(for: typedEntry, now: Date())
        XCTAssertNotNil(typedResult)
    }

    func testAnImmediateCheckWithAFreshAnswerNeverShowsChecking() async throws {
        let cache = CredentialCache(reader: { _ in .key("a-stored-key") }, logsReads: false)
        let checkCache = CredentialCheckCache()
        let checks = SpeechCredentialChecks(cache: cache, checkCache: checkCache, bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let check = {
            checks.check(
                providerID: ProviderIdentifier.openAI,
                config: config,
                typedKey: nil,
                serviceName: "Speech",
                requiresKey: true,
                immediate: true
            )
        }
        check()
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
        var collected: [SpeechCredentialStatus] = []
        let cancellable = checks.$status.sink { collected.append($0) }
        defer { cancellable.cancel() }
        collected.removeAll()
        check()
        // The row is already settled before the second check, so waiting for
        // `.settled` proves nothing. The second check's own answer is the
        // first value it publishes, so wait for that value to arrive.
        await waitUntil {
            collected.contains { if case .settled = $0 { return true } else { return false } }
        }
        XCTAssertFalse(collected.contains(.checking))
    }

    func testACheckFromNotCheckedShowsCheckingAtOnce() {
        let cache = CredentialCache(reader: { _ in .key("a-stored-key") }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        checks.markNotChecked()
        checks.check(
            providerID: ProviderIdentifier.openAI,
            config: config,
            typedKey: nil,
            serviceName: "Speech",
            requiresKey: true,
            immediate: true
        )
        XCTAssertEqual(checks.status, .checking)
    }

    func testAnotherAddressReplacesTheOldAnswerAtOnce() async throws {
        let cache = CredentialCache(reader: { _ in .key("a-stored-key") }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: CredentialCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        checks.check(
            providerID: ProviderIdentifier.openAI,
            config: config,
            typedKey: nil,
            serviceName: "Speech",
            requiresKey: true,
            immediate: true
        )
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
        config.providers[ProviderIdentifier.openAI]?.baseURL = "http://127.0.0.1:9/v2"
        checks.check(
            providerID: ProviderIdentifier.openAI,
            config: config,
            typedKey: nil,
            serviceName: "Speech",
            requiresKey: true,
            immediate: false
        )
        XCTAssertEqual(checks.status, .checking)
        checks.cancel()
    }

    func testADeniedReadLeavesTheRowNotCheckedInsteadOfAskingForAKey() async throws {
        let reads = Counter()
        let cache = CredentialCache(reader: { _ in
            reads.increment()
            return reads.value == 1 ? .failed("the Keychain refused the read") : .key("a-stored-key")
        }, logsReads: false)
        let checks = SpeechCredentialChecks(cache: cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let check = {
            checks.check(
                providerID: ProviderIdentifier.openAI,
                config: config,
                typedKey: nil,
                serviceName: "Speech",
                requiresKey: true,
                immediate: true
            )
        }
        checks.markNotChecked()
        check()
        await waitUntil { checks.status != .checking }
        XCTAssertEqual(checks.status, .notChecked)
        XCTAssertEqual(reads.value, 1)

        check()
        await waitUntil { checks.status != .checking }
        XCTAssertEqual(checks.status, .notChecked)
        XCTAssertEqual(reads.value, 1, "a denied read was asked again without an explicit action")

        cache.retryDenied(for: ProviderIdentifier.openAI)
        check()
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
        XCTAssertEqual(reads.value, 2)
        if case .settled(.needsSetup, _) = checks.status {
            XCTFail("a key read after Continue was still reported as missing")
        }
    }

    func testCheckRunsWhenNoExplanationIsOwed() async throws {
        let harness = try makeHarness { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }
        harness.cache.store("a-stored-key", for: ProviderIdentifier.openAI)
        let checks = SpeechCredentialChecks(cache: harness.cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let control = harness.delegate.credentialAccessControl
        XCTAssertEqual(control.decision(ProviderIdentifier.openAI), .readSilently)
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: control,
            credentialBundle: loopbackBundle(),
            credentialCache: harness.cache
        )
        checks.markNotChecked()

        page.startCredentialCheck(immediate: true, userInitiated: true)

        XCTAssertEqual(checks.status, .checking)
        XCTAssertEqual(harness.presenter.count, 0)
        await waitUntil {
            if case .settled = checks.status { return true }
            return false
        }
    }

    func testAKeyThatStillCannotBeReadAfterContinueAsksForTheKeyAgain() async throws {
        let harness = try makeHarness { _ in .failed("the item could not be decrypted") }
        defer { harness.cleanUp() }
        let checks = SpeechCredentialChecks(cache: harness.cache, checkCache: NoCheckCache(), bundle: loopbackBundle())
        var config = DotConfig.default
        config.provider = ProviderIdentifier.openAI
        config.providers[ProviderIdentifier.openAI] = ProviderConfig(
            model: "whisper-1",
            baseURL: "http://127.0.0.1:9/v1"
        )
        let page = SettingsView(
            store: ConfigStore(config: config),
            providers: MenuBuilder.providerRows(config: config) { _ in true },
            tab: 1,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: checks,
            allowsOffscreenChecks: true,
            credentialAccess: harness.delegate.credentialAccessControl,
            credentialBundle: loopbackBundle(),
            credentialCache: harness.cache
        )
        checks.markNotChecked()

        page.startCredentialCheck(immediate: true, userInitiated: true)

        await waitUntil {
            if case .settled(.needsSetup, _) = checks.status { return true }
            return false
        }
        XCTAssertEqual(harness.presenter.count, 1)
        XCTAssertEqual(harness.reads.value, 1)
        XCTAssertTrue(checks.status.message.contains("could not read the saved key"))

        harness.presenter.answer = { false }
        checks.markNotChecked()
        page.startCredentialCheck(immediate: true, userInitiated: true)
        await waitUntil { harness.presenter.count == 2 }
        XCTAssertEqual(checks.status, .notChecked)
        XCTAssertEqual(harness.reads.value, 1)
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        description: @MainActor () -> String = { "the expected access flow did not settle" }
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(description())
    }

    /// A test process that runs the launch with a recording mouse button
    /// configured holds neither the shortcuts nor a mouse tap.
    func testALaunchInATestProcessHoldsNoGlobalInput() throws {
        var configuration = DotConfig.default
        configuration.mouseTriggerButton = .back
        let harness = try makeHarness(configuration: configuration) { _ in .key("a-stored-key") }
        defer { harness.cleanUp() }
        harness.delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let launchLogDirectory = AppDelegate.launchLogURL().deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: launchLogDirectory) }
        let held = harness.delegate.debugHoldsGlobalInput
        XCTAssertFalse(held.shortcuts, "a test launch registered the global shortcuts")
        XCTAssertFalse(held.mouse, "a test launch claimed the recording mouse button")
    }

    private func makeHarness(
        recordedSignature: String? = nil,
        readsStoredConfiguration: Bool = false,
        launchProbe: CredentialProbe? = nil,
        configuration: DotConfig? = nil,
        configurationLoader: ((CredentialProbe) -> Void)? = nil,
        runningSignatureReader: CodeIdentity.Reader? = nil,
        reader: @escaping CredentialCache.Reader
    ) throws -> Harness {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = AccessSignatureStore(
            directory: root,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        if let recordedSignature {
            _ = try marker.write(signature: recordedSignature)
        }
        let reads = Counter()
        let journal = CredentialAccessJournal()
        let cache = CredentialCache(reader: { id in
            reads.increment()
            let outcome = reader(id)
            journal.record(
                providerID: id,
                found: { if case .key = outcome { return true } else { return false } }(),
                missing: outcome == .missing,
                failure: { if case .failed = outcome { return .failed } else { return nil } }()
            )
            return outcome
        }, logsReads: false)
        let signature = runningSignature
        let presenter = InjectedPresenter()
        let focusCounts = FocusCounts()
        let environment = CredentialAccessEnvironment(
            gate: CredentialAccessGate(),
            storedProviderIDs: { _ in [ProviderIdentifier.openAI] },
            runningSignature: runningSignatureReader ?? { signature },
            marker: marker,
            presenter: presenter,
            focus: CredentialAccessFocus(
                remember: { focusCounts.remembers.increment() },
                activate: { focusCounts.activations.increment() },
                restore: { focusCounts.restores.increment() }
            ),
            observation: { journal.observation(for: $0) },
            credentials: cache,
            launchProbe: launchProbe ?? CredentialProbe(
                hasKey: { _ in true },
                readKey: { _ in nil }
            )
        )
        let engine = AccessStubEngine()
        let recorder = Recorder(environment: Recorder.Environment(
            makeEngine: { engine },
            isAuthorized: { true },
            deliver: { MainThreadTick.run($0) }
        ))
        let hud = HUD(offscreen: true)
        let delegate = AppDelegate(
            hud: hud,
            recorder: recorder,
            historyURL: root.appendingPathComponent("history.json"),
            access: environment,
            readsStoredConfiguration: readsStoredConfiguration,
            configuration: configuration,
            configurationLoader: configurationLoader
        )
        return Harness(
            root: root,
            hud: hud,
            delegate: delegate,
            engine: engine,
            presenter: presenter,
            focus: focusCounts,
            reads: reads,
            journal: journal,
            cache: cache,
            marker: marker
        )
    }

    private final class Counter: @unchecked Sendable {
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

    private final class FocusCounts {
        let remembers = Counter()
        let activations = Counter()
        let restores = Counter()
    }

    @MainActor
    private final class InjectedPresenter: CredentialAccessPresenting {
        var answer: @MainActor () -> Bool = { true }
        private(set) var count = 0
        func present() -> Bool {
            count += 1
            return answer()
        }
    }

    private final class AccessStubEngine: CaptureEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var starts = 0
        private var stops = 0
        var onStart: (() -> Void)?
        var configurationIdentity: AnyObject? { self }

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
            onStart?()
        }
        func stop() {
            lock.lock()
            stops += 1
            lock.unlock()
        }
        func reset() {}
        var isRunning: Bool { false }
        func currentDeviceUID() -> String? { nil }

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

    @MainActor
    private struct Harness {
        let root: URL
        let hud: HUD
        let delegate: AppDelegate
        let engine: AccessStubEngine
        let presenter: InjectedPresenter
        let focus: FocusCounts
        let reads: Counter
        let journal: CredentialAccessJournal
        let cache: CredentialCache
        let marker: AccessSignatureStore

        func cleanUp() {
            hud.hide()
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private final class CountingCheckCache: CredentialCheckCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var resultCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    private func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    func result(for entry: String, now: Date) async -> CredentialCheckRecord? {
        increment()
        return nil
    }
    func store(_ check: CredentialCheck, for entry: String, at date: Date) async {}
    func remove(_ entry: String) async {}
}

private struct NoCheckCache: CredentialCheckCaching {
    func result(for entry: String, now: Date) async -> CredentialCheckRecord? { nil }
    func store(_ check: CredentialCheck, for entry: String, at date: Date) async {}
    func remove(_ entry: String) async {}
}

private final class FreshCountingCheckCache: CredentialCheckCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var resultCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    private func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    func result(for entry: String, now: Date) async -> CredentialCheckRecord? {
        increment()
        return CredentialCheckRecord(check: .verified, checkedAt: now)
    }
    func store(_ check: CredentialCheck, for entry: String, at date: Date) async {}
    func remove(_ entry: String) async {}
}

private final class DecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var current: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

private final class ConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AssistantConnectionState = .notSetUp
    var current: AssistantConnectionState {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func set(_ value: AssistantConnectionState) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}

