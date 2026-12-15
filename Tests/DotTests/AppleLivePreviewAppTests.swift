import AppKit
import AVFoundation
import XCTest
import DotCore
@testable import Dot

@MainActor
final class AppleLivePreviewAppTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) { self.value = value }

        func get() -> Value {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: Value) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private final class ExpectationSignal: @unchecked Sendable {
        let expectation: XCTestExpectation
        private let lock = NSLock()
        private var fulfilled = false

        init(_ expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        func fulfill() {
            lock.lock()
            guard !fulfilled else {
                lock.unlock()
                return
            }
            fulfilled = true
            lock.unlock()
            expectation.fulfill()
        }
    }

    private struct FixedProvider: Provider {
        let id: String = ProviderIdentifier.apple
        let displayName: String = "Apple Speech"
        let finalText: String

        func isAvailable() async -> Bool { true }

        func transcribe(wav: Data, model: String?, language: String?) async throws -> String {
            finalText
        }
    }

    private final class ScriptedEngine: AppleLiveSpeechEngine, @unchecked Sendable {
        private let handlerBox = Box<(@Sendable (AppleLiveSpeechResult) -> Void)?>(nil)
        private let fedBox = Box<[Int16]>([])
        private let startCountBox = Box(0)
        private let startErrorBox = Box<Error?>(nil)
        private let continuationBox = Box<CheckedContinuation<Void, Never>?>(nil)
        private let failureBox = Box<(@Sendable (Error) -> Void)?>(nil)
        private let suspendsStart: Bool
        let clearsHandlerOnCancel: Bool

        init(
            startError: Error? = nil,
            clearsHandlerOnCancel: Bool = false,
            suspendsStart: Bool = false
        ) {
            startErrorBox.set(startError)
            self.clearsHandlerOnCancel = clearsHandlerOnCancel
            self.suspendsStart = suspendsStart
        }

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {
            failureBox.set(onFailure)
            startCountBox.set(startCountBox.get() + 1)
            if let error = startErrorBox.get() { throw error }
            if suspendsStart {
                await withCheckedContinuation { continuationBox.set($0) }
            }
            handlerBox.set(onResult)
        }

        func resumeStart() {
            let continuation = continuationBox.get()
            continuationBox.set(nil)
            continuation?.resume()
        }

        func fail(_ error: Error) {
            failureBox.get()?(error)
        }

        func feed(_ samples: [Int16]) async throws {
            fedBox.set(fedBox.get() + samples)
        }

        func finishInput() {}

        func cancelAndFinishNow() async {
            if clearsHandlerOnCancel { handlerBox.set(nil) }
        }

        func emit(_ text: String, start: Double = 0, duration: Double = 1, isFinal: Bool = false) {
            handlerBox.get()?(AppleLiveSpeechResult(
                text: text,
                isFinal: isFinal,
                range: AppleLiveAudioRange(start: start, duration: duration)
            ))
        }

        var fed: [Int16] { fedBox.get() }
        var startCount: Int { startCountBox.get() }
    }

    private final class Capture: CaptureEngine, @unchecked Sendable {
        private typealias Tap = (AVAudioPCMBuffer, AVAudioTime) -> Void
        private let format: AVAudioFormat
        private let tapBox = Box<Tap?>(nil)
        private let runningBox = Box(false)
        private let identity = NSObject()

        init() throws {
            format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 1,
                interleaved: false
            ))
        }

        var configurationIdentity: AnyObject? { identity }

        func selectInputDevice(uid: String) throws {}

        func inputFormat(forBus bus: AVAudioNodeBus) -> AVAudioFormat { format }

        func installTap(
            onBus bus: AVAudioNodeBus,
            bufferSize: AVAudioFrameCount,
            format: AVAudioFormat?,
            block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) {
            tapBox.set(block)
        }

        func removeTap(onBus bus: AVAudioNodeBus) { tapBox.set(nil) }

        func prepare() {}

        func start() throws { runningBox.set(true) }

        func stop() { runningBox.set(false) }

        func reset() { runningBox.set(false) }

        var isRunning: Bool { runningBox.get() }

        func currentDeviceUID() -> String? { "test-device" }

        func push(frames: Int = 4_800) {
            guard let tap = tapBox.get() else { return }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let channel = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            for frame in 0..<frames {
                channel[frame] = 0.3 * Float(sin(2 * Double.pi * 440 * Double(frame) / format.sampleRate))
            }
            tap(buffer, AVAudioTime(sampleTime: 0, atRate: format.sampleRate))
        }
    }

    private final class SuspendGate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if open {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func openGate() {
            lock.lock()
            guard !open else {
                lock.unlock()
                return
            }
            open = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }
    }

    private final class AssetCounters: @unchecked Sendable {
        private let reserveBox = Box(0)
        private let releaseBox = Box(0)

        var reserveCount: Int { reserveBox.get() }
        var releaseCount: Int { releaseBox.get() }

        func makeAssets() -> AppleSpeechAssets {
            AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
                reserve: { _ in
                    _ = self.reserveBox.get()
                    self.reserveBox.set(self.reserveBox.get() + 1)
                    return self.reserveBox.get() == 1
                },
                release: { _ in
                    self.releaseBox.set(self.releaseBox.get() + 1)
                    return true
                }
            ))
        }
    }

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let capture: Capture
        let recorder: Recorder
        let historyURL: URL
        let folder: URL
        let engine: ScriptedEngine
    }

    private func makeRig(
        finalText: String = "the one-shot result",
        engine: ScriptedEngine? = nil,
        assets: AppleSpeechAssets? = nil
    ) throws -> Rig {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-apple-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let historyURL = folder.appendingPathComponent("history.json")
        let hud = HUD(offscreen: true)
        let capture = try Capture()
        let recorder = Recorder(environment: Recorder.Environment(
            makeEngine: { capture },
            isAuthorized: { true },
            deliver: { MainThreadTick.run($0) }
        ))
        let delegate = AppDelegate(hud: hud, recorder: recorder, historyURL: historyURL)
        delegate.suppressMenuRefreshForTesting(true)
        delegate.setConfigurationForTesting(provider: ProviderIdentifier.apple)
        delegate.setProviderForTesting(FixedProvider(finalText: finalText))
        delegate.microphoneAccess = AppDelegate.MicrophoneAccess(status: { .authorized }, request: { true })
        let engine = engine ?? ScriptedEngine()
        delegate.applePreviewEngineFactoryForTesting = { engine }
        delegate.setApplePreviewLocaleForTesting(Locale(identifier: "en_US"))
        delegate.setApplePreviewAssetsForTesting(assets ?? AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in true },
            release: { _ in true }
        )))
        return Rig(
            delegate: delegate,
            hud: hud,
            capture: capture,
            recorder: recorder,
            historyURL: historyURL,
            folder: folder,
            engine: engine
        )
    }

    private func clean(_ rig: Rig) {
        rig.hud.hide()
        try? FileManager.default.removeItem(at: rig.folder)
    }

    private func drainMainActor() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(
        _ message: String,
        timeout: TimeInterval = 5,
        predicate: @escaping @MainActor () -> Bool
    ) async {
        let signal = ExpectationSignal(expectation(description: message))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler {
            guard MainActor.assumeIsolated({ predicate() }) else { return }
            signal.fulfill()
            timer.cancel()
        }
        timer.resume()
        defer { timer.cancel() }
        await fulfillment(of: [signal.expectation], timeout: timeout)
    }

    private func startTake(_ rig: Rig) async {
        rig.delegate.beginRecordingForTesting()
        await waitUntil("recording state") { rig.delegate.state == .recording }
        rig.capture.push()
        await waitUntil("published samples") { rig.recorder.sampleCount > 0 }
        await waitUntil("preview engine start") { rig.engine.startCount == 1 }
    }

    private func waitForHistory(_ rig: Rig, text: String) async {
        await waitUntil("history text \(text)") {
            HistoryStore.loadEntries(from: rig.historyURL).first?.text == text
        }
    }

    func testLiveTextReachesTheHudBeforeStopAndTheFinalTextComesFromTheOneShot() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("preview words")
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "preview words")

        rig.delegate.stopRecordingForTesting()
        rig.engine.emit("late words")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "late words")

        await waitForHistory(rig, text: "the one-shot result")
    }

    /// A take writes only the menu bar glyph; the menu that opens after it
    /// rebuilds and lists the words the take delivered.
    func testTheMenuOpenedAfterATakeListsTheNewTranscript() async throws {
        _ = NSApplication.shared
        let words = "words the menu must list"
        let rig = try makeRig(finalText: words)
        defer {
            rig.delegate.removeStatusItemForTesting()
            clean(rig)
        }
        rig.delegate.suppressMenuRefreshForTesting(false)
        rig.delegate.installStatusItemForTesting()
        let rebuilds = rig.delegate.menuRebuildCount

        await startTake(rig)
        XCTAssertEqual(rig.delegate.statusMenuStateForTesting?.isRecording, true, "the glyph missed the recording")
        rig.delegate.stopRecordingForTesting()
        await waitForHistory(rig, text: words)
        await waitUntil("the take finished") { rig.delegate.state == .idle }

        XCTAssertEqual(rig.delegate.statusMenuStateForTesting?.isRecording, false, "the glyph still shows a recording")
        XCTAssertEqual(rig.delegate.menuRebuildCount, rebuilds, "the take rebuilt the whole menu")
        let menu = try XCTUnwrap(rig.delegate.openedStatusMenuForTesting())
        XCTAssertEqual(rig.delegate.menuRebuildCount, rebuilds + 1, "opening the menu did not rebuild it")
        XCTAssertTrue(
            Self.titles(in: menu).contains(words),
            "the opened menu does not list the new transcript: \(Self.titles(in: menu))"
        )
    }

    private static func titles(in menu: NSMenu) -> [String] {
        menu.items.flatMap { item in
            [item.title] + (item.submenu.map { titles(in: $0) } ?? [])
        }
    }

    func testLateScriptedResultDoesNotReachTheCardAfterStop() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("before stop")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "before stop")

        rig.delegate.stopRecordingForTesting()
        rig.hud.showRecording(elapsed: "0:00")
        await drainMainActor()
        rig.engine.emit("after stop")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "after stop")
    }

    func testLateScriptedResultDoesNotReachTheCardAfterEscape() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("before escape")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "before escape")

        rig.delegate.cancelRecordingForTesting()
        rig.hud.showRecording(elapsed: "0:00")
        rig.engine.emit("after escape")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "after escape")
    }

    func testLateScriptedResultDoesNotReachTheCardAfterQuit() async throws {
        _ = NSApplication.shared
        let rig = try makeRig(engine: ScriptedEngine(clearsHandlerOnCancel: true))
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("before quit")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "before quit")

        rig.delegate.beginQuit()
        rig.engine.emit("after quit")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "after quit")
    }

    func testLateResultFromAnEndedTakeDoesNotReachAnImmediateRestart() async throws {
        _ = NSApplication.shared
        let oldEngine = ScriptedEngine(clearsHandlerOnCancel: false)
        let rig = try makeRig(engine: oldEngine)
        defer { clean(rig) }

        await startTake(rig)
        rig.delegate.stopRecordingForTesting()
        await waitUntil("idle after stop") { rig.delegate.state == .idle }

        let nextEngine = ScriptedEngine()
        rig.delegate.applePreviewEngineFactoryForTesting = { nextEngine }
        rig.delegate.beginRecordingForTesting()
        await waitUntil("restarted recording state") { rig.delegate.state == .recording }
        oldEngine.emit("stale preview")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "stale preview")
        XCTAssertEqual(rig.hud.debugModel.liveText, "")
    }

    func testPreviewSetupFailureLeavesTheOneShotTextIntact() async throws {
        _ = NSApplication.shared
        let failing = ScriptedEngine(startError: ProviderError.unsupported("no asset"))
        let rig = try makeRig(engine: failing)
        defer { clean(rig) }

        await startTake(rig)
        await waitUntil("failing engine start") { failing.startCount == 1 }
        rig.capture.push()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "")

        rig.delegate.stopRecordingForTesting()
        await waitForHistory(rig, text: "the one-shot result")
    }

    func testAStaleStartupCannotCancelTheNextTake() async throws {
        _ = NSApplication.shared
        let counters = AssetCounters()
        let assets = counters.makeAssets()
        let first = ScriptedEngine(suspendsStart: true)
        let rig = try makeRig(engine: first, assets: assets)
        defer { clean(rig) }

        rig.delegate.beginRecordingForTesting()
        await waitUntil("first recording state") { rig.delegate.state == .recording }
        rig.capture.push()
        await waitUntil("first preview engine start") { first.startCount == 1 }

        rig.delegate.stopRecordingForTesting()
        await waitUntil("idle after first stop") { rig.delegate.state == .idle }

        let second = ScriptedEngine()
        rig.delegate.applePreviewEngineFactoryForTesting = { second }
        rig.delegate.beginRecordingForTesting()
        await waitUntil("second recording state") { rig.delegate.state == .recording }
        rig.capture.push()
        await waitUntil("second preview engine start") { second.startCount == 1 }

        first.resumeStart()
        await drainMainActor()
        await drainMainActor()
        second.emit("second words")
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "second words")
        let users = await assets.userCount(for: Locale(identifier: "en_US"))
        XCTAssertEqual(users, 1, "the stale startup did not leave only the next take as a user")
        XCTAssertEqual(counters.releaseCount, 1, "the stale startup did not release its own user")
    }

    func testStopDoesNotWaitForAssetRelease() async throws {
        _ = NSApplication.shared
        let gate = SuspendGate()
        let assets = AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in true },
            release: { _ in
                await gate.wait()
                return true
            }
        ))
        let rig = try makeRig(assets: assets)
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("live words")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "live words")

        rig.delegate.stopRecordingForTesting()
        await waitUntil("stop completed while release was held") {
            rig.delegate.state == .idle
                && HistoryStore.loadEntries(from: rig.historyURL).first?.text == "the one-shot result"
        }
        gate.openGate()
    }

    func testPublishGateRejectsStaleTokenWhileStillRecording() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        guard let flag = rig.delegate.applePreviewFlagForTesting() else {
            XCTFail("the preview flag was not installed")
            return
        }
        XCTAssertEqual(rig.delegate.state, .recording)
        XCTAssertFalse(
            rig.delegate.canPublishApplePreviewForTesting(
                token: rig.delegate.staleApplePreviewTokenForTesting(),
                flag: flag
            ),
            "a stale token passed while the take was still recording"
        )
    }

    func testPublishGateRejectsNonRecordingState() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        guard let flag = rig.delegate.applePreviewFlagForTesting() else {
            XCTFail("the preview flag was not installed")
            return
        }
        rig.delegate.setRecordingStateForTesting(.working)
        XCTAssertFalse(
            rig.delegate.canPublishApplePreviewForTesting(
                token: rig.delegate.staleApplePreviewTokenForTesting() - 1,
                flag: flag
            ),
            "a result passed after the card left recording"
        )
    }

    func testPublishGateRejectsWhileQuitIsPending() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        guard let flag = rig.delegate.applePreviewFlagForTesting() else {
            XCTFail("the preview flag was not installed")
            return
        }
        rig.delegate.setQuitPendingForTesting(true)
        XCTAssertFalse(
            rig.delegate.canPublishApplePreviewForTesting(
                token: rig.delegate.staleApplePreviewTokenForTesting() - 1,
                flag: flag
            ),
            "a result passed while quit was pending"
        )
    }

    func testAnalyzerFailureClearsPreviewTextWhileRecording() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("visible words")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "visible words")

        rig.engine.fail(ProviderError.transport("analyzer failed"))
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(rig.delegate.state, .recording)
        XCTAssertEqual(rig.hud.debugModel.liveText, "", "a failed preview left stale words on the recording card")
    }
}
