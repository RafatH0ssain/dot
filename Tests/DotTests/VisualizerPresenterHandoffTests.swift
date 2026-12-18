import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// A take handed back from the visualizer's thread is the take as of the last
/// frame on screen, not as of whatever the thread drew after it.
@MainActor
final class VisualizerPresenterHandoffTests: XCTestCase {
    /// The frame the card draws from a handed-back take, built the way the
    /// island adopts one into its frame model.
    private func islandFrame(from handoff: VisualizerHandoff, config: VisualizerPresenterConfig) -> VisualizerFrame {
        let model = HUDFrameModel()
        model.level = handoff.level
        model.reveal = handoff.shownReveal
        model.history = handoff.history
        model.speechTops = handoff.speechTops
        model.writtenSamples = handoff.writtenSamples
        model.windowSpanDB = handoff.windowSpanDB
        model.spectrumHistory = handoff.spectrumHistory
        model.phase = handoff.phase
        model.ceiling = handoff.ceiling
        model.speechTop = handoff.speechTop
        model.time = handoff.time
        model.pulse = handoff.pulse
        model.wave = handoff.wave.frame
        return model.currentVisualizerFrame(
            visualizer: config.visualizer,
            material: config.material,
            reduceMotion: config.reduceMotion
        )
    }

    func testTheTakeIsHandedBackAsOfTheLastPresentedFrame() throws {
        let channel = VisualizerPresenterChannel()
        let interrupt = OSAllocatedUnfairLock(initialState: false)
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        // On the step the test marks, the main thread takes the take back
        // while the frame is being drawn, after the meter has written its
        // sample: that frame is never presented.
        let reader = VisualizerAudioReader {
            if interrupt.withLock({ $0 }) {
                channel.state.withLock { $0.config.generation += 1 }
            }
            return ScriptedVoice.reading(at: clock.withLock { $0 })
        }
        let worker = VisualizerPresenterWorker(
            channel: channel,
            reader: reader,
            options: VisualizerWorkerOptions(
                clock: .manual,
                delivery: nil,
                reportsPresentation: { true },
                makeDevice: { presenterTestDevice() }
            )
        )
        var config = VisualizerPresenterConfig()
        config.generation = 1
        config.boundsSize = CGSize(width: 316, height: 26)
        config.backingScale = 2
        config.visualizer = .matrix
        config.visible = true
        config.isRecording = true
        config.revealTarget = 1
        config.take = 1
        let initial = config
        channel.state.withLock { state in
            state.config = initial
            state.running = true
            state.epoch = 1
        }
        XCTAssertTrue(worker.reconcile())
        for index in 1...60 {
            let time = 900.0 + Double(index) / 60
            clock.withLock { $0 = time }
            XCTAssertEqual(worker.step(timestamp: time, deadline: nil, drawable: nil), .drawn)
        }
        let presented = try XCTUnwrap(channel.state.withLock { $0.publication })

        interrupt.withLock { $0 = true }
        let unpresented = 901.0 + 0.05
        clock.withLock { $0 = unpresented }
        XCTAssertEqual(worker.step(timestamp: unpresented, deadline: nil, drawable: nil), .skipped)
        let live = worker.debugLiveHandoff
        XCTAssertGreaterThan(
            live.meter.writtenSamples,
            presented.frame.writtenSamples ?? .max,
            "the unpresented step wrote no sample, so it proves nothing"
        )

        channel.state.withLock { state in
            state.running = false
            state.handoffRequested = true
        }
        XCTAssertTrue(worker.reconcile())
        let handoff = try XCTUnwrap(channel.state.withLock { $0.handoff })

        let differences = visualizerFrameDifferences(islandFrame(from: handoff, config: config), presented.frame)
        let liveDifferences = visualizerFrameDifferences(islandFrame(from: live, config: config), presented.frame)
        let meter = VoiceMeter()
        meter.restore(handoff.meter)
        var history: [Double] = []
        meter.copyOrderedHistory(into: &history)
        var spectrumRing: [AudioSpectrumFrame] = []
        handoff.spectrum.copyOrderedRing(into: &spectrumRing)
        let ringMatches = spectrumRing.count == presented.frame.spectrumHistory.count
            && zip(spectrumRing, presented.frame.spectrumHistory).allSatisfy { $0 == $1 && $0.sample == $1.sample }
        print(
            "PRESENTER-HANDOFF presented written \(presented.frame.writtenSamples ?? -1),"
                + " live written \(live.meter.writtenSamples), handed back \(handoff.meter.writtenSamples),"
                + " differing fields \(differences), live would differ in \(liveDifferences)"
        )
        XCTAssertTrue(differences.isEmpty, "the frozen waveform is not the presented frame: \(differences)")
        XCTAssertFalse(liveDifferences.isEmpty, "the live take equals the presented frame, so the check cannot fail")
        XCTAssertEqual(meter.writtenSamples, presented.frame.writtenSamples)
        XCTAssertEqual(history.map(\.bitPattern), presented.frame.history.map(\.bitPattern))
        XCTAssertTrue(ringMatches, "the spectrum handed back is not the presented frame's ring")
    }
}
