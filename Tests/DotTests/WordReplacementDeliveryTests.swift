import AppKit
import AVFoundation
import XCTest
import DotCore
@testable import Dot

@MainActor
final class WordReplacementDeliveryTests: XCTestCase {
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
        let id: String
        let displayName: String = "Fixed Provider"
        let finalText: String

        func isAvailable() async -> Bool { true }

        func transcribe(wav: Data, model: String?, language: String?) async throws -> String {
            finalText
        }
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

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let capture: Capture
        let historyURL: URL
        let archiveURL: URL
        let folder: URL
    }

    private func makeRig(
        rows: [WordReplacement],
        finalText: String = "the dog app"
    ) throws -> Rig {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-word-delivery-\(UUID().uuidString)", isDirectory: true)
        let archiveFolder = folder.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveFolder, withIntermediateDirectories: true)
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
        delegate.setConfigurationForTesting(provider: ProviderIdentifier.openAI)
        delegate.updateConfigurationForTesting { config in
            config.wordReplacements = rows
            config.transcriptArchive.enabled = true
            config.transcriptArchive.folderPath = archiveFolder.path
        }
        delegate.setProviderForTesting(FixedProvider(id: ProviderIdentifier.openAI, finalText: finalText))
        delegate.microphoneAccess = AppDelegate.MicrophoneAccess(status: { .authorized }, request: { true })
        return Rig(
            delegate: delegate,
            hud: hud,
            capture: capture,
            historyURL: historyURL,
            archiveURL: archiveFolder,
            folder: folder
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
        timeout: TimeInterval = 8,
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

    private func archiveText(in folder: URL) -> String {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil
        )) ?? []
        return files
            .filter { $0.pathExtension == "md" }
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
    }

    /// A take corrects the words once at delivery: the live ledger keeps what
    /// the service returned while the HUD preview shows the corrected words,
    /// and the final card, history, archive and stored transcript all hold one
    /// correction, never none and never two.
    func testATakeCorrectsWordsOnceAtDeliveryAndKeepsTheRawLedger() async throws {
        _ = NSApplication.shared
        let rig = try makeRig(rows: [
            WordReplacement(write: "dog house", heard: "dog"),
        ])
        defer { clean(rig) }

        rig.delegate.beginRecordingForTesting()
        await waitUntil("recording state") { rig.delegate.state == .recording }
        for _ in 0..<40 {
            rig.capture.push()
        }

        await waitUntil("raw service words in the ledger", timeout: 10) {
            rig.delegate.ledgerTextForTesting == "the dog app"
        }
        await drainMainActor()
        XCTAssertEqual(
            rig.delegate.ledgerTextForTesting,
            "the dog app",
            "the ledger did not keep the words the service returned"
        )
        XCTAssertEqual(
            rig.hud.debugModel.liveText,
            "the dog house app",
            "the live preview did not show the corrected words"
        )

        rig.delegate.stopRecordingForTesting()
        await waitUntil("corrected history", timeout: 10) {
            HistoryStore.loadEntries(from: rig.historyURL).first?.text == "the dog house app"
        }
        await waitUntil("corrected final card", timeout: 10) {
            rig.hud.displayedTranscript == "the dog house app"
        }
        await waitUntil("corrected stored transcript", timeout: 10) {
            rig.delegate.lastTranscriptForTesting == "the dog house app"
        }
        await waitUntil("corrected archive", timeout: 10) {
            self.archiveText(in: rig.archiveURL).contains("the dog house app")
        }

        let history = HistoryStore.loadEntries(from: rig.historyURL).map(\.text)
        let archive = archiveText(in: rig.archiveURL)
        XCTAssertEqual(history, ["the dog house app"], "history did not hold exactly one correction")
        XCTAssertEqual(
            rig.delegate.lastTranscriptForTesting,
            "the dog house app",
            "the stored transcript did not hold exactly one correction"
        )
        XCTAssertEqual(
            rig.hud.displayedTranscript,
            "the dog house app",
            "the final card did not hold exactly one correction"
        )
        XCTAssertTrue(archive.contains("the dog house app"), "the archive did not hold the corrected words")
        XCTAssertFalse(archive.contains("the dog house house app"), "the archive applied the correction twice")
    }
}
