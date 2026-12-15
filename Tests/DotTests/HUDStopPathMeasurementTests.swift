import AppKit
import DotCore
import QuartzCore
import SwiftUI
import XCTest
@testable import Dot

/// Evidence for the per-take work of the island's stop path.
///
/// Every test here runs only when `DOT_STOP_PATH_DIR` names a directory for its
/// files; it is measurement, not a gate. Three readings:
///
/// - the streaming card drawn at fixed moments of one fixed stream, so a change
///   to how the draft is built can be held to the pixels it drew before;
/// - the main thread's time per frame while that stream arrives, on the real
///   island, one frame at a time on a clock the test owns;
/// - the text layouts the transcript's text view does while the card's size
///   spring runs, counted by the layout manager itself.
@MainActor
final class HUDStopPathMeasurementTests: XCTestCase {
    private nonisolated static var reportDirectory: URL? {
        ProcessInfo.processInfo.environment["DOT_STOP_PATH_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
    }

    override func setUpWithError() throws {
        try XCTSkipIf(Self.reportDirectory == nil, "DOT_STOP_PATH_DIR is not set")
        try super.setUpWithError()
        XCTAssertTrue(FontFixture.register(), "Satoshi must be registered for text cost to be real")
        try FileManager.default.createDirectory(at: Self.reportDirectory!, withIntermediateDirectories: true)
        XCTAssertTrue(Log.shared.openFile(
            at: Self.reportDirectory!.appendingPathComponent("measurement-log.jsonl")
        ))
    }

    // MARK: - The fixed stream

    /// The words of the stream, 250 of them, the same on every run.
    static let streamWords: [String] = {
        let source = """
        Thanks for sending the notes from Tuesday. I went through them this morning and \
        I think we agree on most of it, so here is where I landed. The workshop moves to \
        ten because the room is booked until then, and the budget for the microphones \
        needs one more quote before we order anything. The write up from the last \
        session still needs a short summary at the top and a list of the open questions \
        at the end, so that anyone who missed it can catch up in a few minutes. I would \
        also like to move the review to Friday afternoon, which gives everyone time to \
        read properly and come with comments ready rather than reading in the meeting \
        itself. If that works for you, I will send the invitation today and attach the \
        updated agenda, the two quotes we already have and the draft of the summary.
        """
        let words = source.split(separator: " ").map(String.init)
        return (0 ..< 250).map { words[$0 % words.count] }
    }()

    /// When each word arrives, in seconds after the first.
    static func arrival(_ index: Int) -> Double { Double(index) * 0.010 }

    /// The words the card was offered for.
    static let original = HUDPreview.transcript

    static func offeredCard() -> RewriteCard {
        RewriteCard(original: original, choices: RewriteStyle.builtIns, destination: "Mail")
    }

    static func streamingCard() -> RewriteCard {
        var card = offeredCard()
        card.phase = .rewriting(styleID: RewriteStyle.concise.id, title: RewriteStyle.concise.title)
        return card
    }

    /// The card as the runner holds it once every word up to `elapsed` has
    /// arrived, appended one delta at a time as the stream appends them.
    static func card(at elapsed: Double, base: Double) -> RewriteCard {
        var card = streamingCard()
        var accumulated = ""
        for index in streamWords.indices where arrival(index) <= elapsed + 1e-9 {
            accumulated += (index == 0 ? "" : " ") + streamWords[index]
            card.appendDraft(accumulated, at: base + arrival(index))
        }
        return card
    }

    // MARK: - The pixels

    /// The streaming card at 0, 100, 250, 500 and 1000 ms of the stream, at
    /// 2 pixels per point, written as PNGs for a comparison across builds.
    func testStreamingCardFramesAtFixedMoments() throws {
        _ = NSApplication.shared
        let directory = Self.reportDirectory!.appendingPathComponent("renders", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = 100.0
        for milliseconds in [0, 100, 250, 500, 1000] {
            let elapsed = Double(milliseconds) / 1000
            let bitmap = try render(Self.card(at: elapsed, base: base), time: base + elapsed)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let url = directory.appendingPathComponent(String(format: "stream-%04dms.png", milliseconds))
            try data.write(to: url, options: .atomic)
            print("STREAM_RENDER \(url.path) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
        }
    }

    private func render(_ card: RewriteCard, time: Double) throws -> NSBitmapImageRep {
        let scale = 2
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.time = time
        model.material = .black
        model.mode = .transcript(text: Self.original, delivery: .pasted, elapsed: "0:07", destination: "Mail")
        model.rewrite = card
        model.cardSize = HUD.transcriptSize(text: Self.original, rewrite: card)
        let frame = HUDFrameModel()
        frame.presence = 1
        frame.content = 1
        frame.emergence = 1
        frame.time = time
        frame.rewriteTime = time
        let size = model.cardSize
        let view = HUDView(
            model: model,
            frame: frame,
            showsShadow: false,
            animated: false,
            actions: HUDPreview.previewActions,
            reduceMotionOverride: false
        )
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark)
        .environment(\.displayScale, CGFloat(scale))
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .darkAqua)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * scale,
            pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: NSRect(origin: .zero, size: size), to: bitmap)
        return bitmap
    }

    // MARK: - The frames

    /// The main thread's time for every frame of the stream on the real island.
    ///
    /// One frame is: the deltas that arrived since the last frame, handed to
    /// the island as the runner's change callback hands them; the island's own
    /// tick; the hosting view's layout and display; and the Core Animation
    /// commit. One stream warms the process; five are measured.
    func testStreamFrameCost() throws {
        _ = NSApplication.shared
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.material = .black
        hud.visualizer = .matrix
        hud.debugSetReduceMotion(false)
        hud.showTranscript(text: Self.original, delivery: .pasted, elapsed: "0:07", destination: "Mail")
        hud.setRewrite(Self.offeredCard())
        hud.debugPointer(inside: true)
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        hud.debugStopRenderLoop()

        var streams: [[FrameCost]] = []
        var completions: [[FrameCost]] = []
        var identityBodies: [Int] = []
        for pass in 0 ..< 6 {
            hud.setRewrite(Self.offeredCard())
            settle(hud)
            FrameLeafProbe.reset()
            FrameLeafProbe.captures = true
            let (frames, completion) = runStream(on: hud)
            identityBodies.append(FrameLeafProbe.rewriteBodies)
            FrameLeafProbe.reset()
            if pass > 0 {
                streams.append(frames)
                completions.append(completion)
            }
            print(String(
                format: "STREAM_PASS %d frames=%d p50=%.3f p95=%.3f max=%.3f cpu_p95=%.3f model_cpu_p50=%.4f model_cpu_p95=%.4f model_cpu_max=%.4f",
                pass,
                frames.count,
                Self.percentile(frames.map(\.wallMS), 0.5),
                Self.percentile(frames.map(\.wallMS), 0.95),
                frames.map(\.wallMS).max() ?? 0,
                Self.percentile(frames.map(\.cpuMS), 0.95),
                Self.percentile(frames.map(\.modelCPUMS), 0.5),
                Self.percentile(frames.map(\.modelCPUMS), 0.95),
                frames.map(\.modelCPUMS).max() ?? 0
            ))
        }
        let report = StreamReport(
            optimized: !_isDebugAssertConfiguration(),
            words: Self.streamWords.count,
            deltaIntervalMS: 10,
            streams: streams.map(StreamSummary.init),
            completions: completions.map(StreamSummary.init),
            frames: streams,
            identityBodiesPerPass: identityBodies
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let name = ProcessInfo.processInfo.environment["DOT_STOP_PATH_NAME"] ?? "stream-frame-cost"
        try encoder.encode(report).write(
            to: Self.reportDirectory!.appendingPathComponent("\(name).json")
        )
        XCTAssertEqual(streams.count, 5)
    }

    private struct FrameCost: Encodable {
        let wallMS: Double
        let cpuMS: Double
        /// The island's own part of the frame: the deltas handed over and
        /// its tick, before SwiftUI lays out and draws.
        let modelWallMS: Double
        let modelCPUMS: Double
        let deltas: Int
    }

    private struct StreamSummary: Encodable {
        let frames: Int
        let wallP50MS: Double
        let wallP95MS: Double
        let wallMaxMS: Double
        let cpuP50MS: Double
        let cpuP95MS: Double
        let cpuMaxMS: Double
        let modelWallP50MS: Double
        let modelWallP95MS: Double
        let modelWallMaxMS: Double
        let modelCPUP50MS: Double
        let modelCPUP95MS: Double
        let modelCPUMaxMS: Double

        init(_ frames: [FrameCost]) {
            modelWallP50MS = HUDStopPathMeasurementTests.percentile(frames.map(\.modelWallMS), 0.5)
            modelWallP95MS = HUDStopPathMeasurementTests.percentile(frames.map(\.modelWallMS), 0.95)
            modelWallMaxMS = frames.map(\.modelWallMS).max() ?? 0
            modelCPUP50MS = HUDStopPathMeasurementTests.percentile(frames.map(\.modelCPUMS), 0.5)
            modelCPUP95MS = HUDStopPathMeasurementTests.percentile(frames.map(\.modelCPUMS), 0.95)
            modelCPUMaxMS = frames.map(\.modelCPUMS).max() ?? 0
            self.frames = frames.count
            wallP50MS = HUDStopPathMeasurementTests.percentile(frames.map(\.wallMS), 0.5)
            wallP95MS = HUDStopPathMeasurementTests.percentile(frames.map(\.wallMS), 0.95)
            wallMaxMS = frames.map(\.wallMS).max() ?? 0
            cpuP50MS = HUDStopPathMeasurementTests.percentile(frames.map(\.cpuMS), 0.5)
            cpuP95MS = HUDStopPathMeasurementTests.percentile(frames.map(\.cpuMS), 0.95)
            cpuMaxMS = frames.map(\.cpuMS).max() ?? 0
        }
    }

    private struct StreamReport: Encodable {
        let optimized: Bool
        let words: Int
        let deltaIntervalMS: Int
        let streams: [StreamSummary]
        let completions: [StreamSummary]
        let frames: [[FrameCost]]
        let identityBodiesPerPass: [Int]
    }

    /// Lays the island out and commits it, outside any measured frame.
    private func settle(_ hud: HUD) {
        hud.debugTick(now: CACurrentMediaTime())
        hud.debugRootView.layoutSubtreeIfNeeded()
        hud.debugPanel.displayIfNeeded()
        CATransaction.flush()
    }

    /// One stream, frame by frame at 60 Hz, then the frames that show the
    /// finished version.
    private func runStream(on hud: HUD) -> (stream: [FrameCost], completion: [FrameCost]) {
        let base = CACurrentMediaTime()
        var card = Self.streamingCard()
        hud.setRewrite(card)
        settle(hud)
        var accumulated = ""
        var next = 0
        var frames: [FrameCost] = []
        let lastArrival = Self.arrival(Self.streamWords.count - 1)
        let frameCount = Int(((lastArrival + 0.5) * 60).rounded(.up))
        for frame in 0 ... frameCount {
            let elapsed = Double(frame) / 60
            let wallStart = CACurrentMediaTime()
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var deltas = 0
            while next < Self.streamWords.count, Self.arrival(next) <= elapsed + 1e-9 {
                accumulated += (next == 0 ? "" : " ") + Self.streamWords[next]
                card.appendDraft(accumulated, at: base + Self.arrival(next))
                hud.setRewrite(card)
                next += 1
                deltas += 1
            }
            hud.debugTick(now: base + elapsed)
            let modelWall = CACurrentMediaTime()
            let modelCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            hud.debugRootView.layoutSubtreeIfNeeded()
            hud.debugPanel.displayIfNeeded()
            CATransaction.flush()
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            frames.append(FrameCost(
                wallMS: (CACurrentMediaTime() - wallStart) * 1000,
                cpuMS: Double(cpuEnd - cpuStart) / 1e6,
                modelWallMS: (modelWall - wallStart) * 1000,
                modelCPUMS: Double(modelCPU - cpuStart) / 1e6,
                deltas: deltas
            ))
        }
        // The answer is complete: the version is appended and selected.
        var finished = card
        finished.append(id: 1, style: .concise, text: accumulated)
        var completion: [FrameCost] = []
        for frame in 0 ..< 12 {
            let elapsed = Double(frameCount + 1 + frame) / 60
            let wallStart = CACurrentMediaTime()
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            if frame == 0 { hud.setRewrite(finished) }
            hud.debugTick(now: base + elapsed)
            let modelWall = CACurrentMediaTime()
            let modelCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            hud.debugRootView.layoutSubtreeIfNeeded()
            hud.debugPanel.displayIfNeeded()
            CATransaction.flush()
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            completion.append(FrameCost(
                wallMS: (CACurrentMediaTime() - wallStart) * 1000,
                cpuMS: Double(cpuEnd - cpuStart) / 1e6,
                modelWallMS: (modelWall - wallStart) * 1000,
                modelCPUMS: Double(modelCPU - cpuStart) / 1e6,
                deltas: frame == 0 ? 1 : 0
            ))
        }
        return (frames, completion)
    }

    nonisolated static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded(.up)))]
    }

    // MARK: - The layouts

    /// How many times the transcript's text is laid out while the card grows
    /// from the transcribing card to the transcript.
    ///
    /// The count comes from the layout manager's own completion callback, so
    /// it is a layout that happened, not one that was asked for. Each is
    /// filed under the 16.7 ms frame it landed in, counted from the moment
    /// the transcript was shown, and with the container width it was done at.
    func testTranscriptLayoutsDuringTheSizeSpring() throws {
        _ = NSApplication.shared
        var rounds: [LayoutRound] = []
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.material = .black
        hud.visualizer = .matrix
        hud.debugSetReduceMotion(false)
        for round in 0 ..< 3 {
            hud.showRecording(elapsed: "0:00")
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            hud.showTranscribing()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let shownAt = CACurrentMediaTime()
            hud.showTranscript(
                text: HUDPreview.longTranscript,
                delivery: .pasted,
                elapsed: "0:12",
                destination: "Notes"
            )
            hud.debugRootView.layoutSubtreeIfNeeded()
            var found: HUDTranscriptNSTextView?
            let deadline = CACurrentMediaTime() + 0.3
            while found == nil, CACurrentMediaTime() < deadline {
                found = Self.views(in: hud.debugRootView).compactMap { $0 as? HUDTranscriptNSTextView }.first
                if found == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
            }
            let textView = try XCTUnwrap(found, "the transcript's text view was not built")
            let attachedAfter = CACurrentMediaTime() - shownAt
            let layoutManager = try XCTUnwrap(textView.layoutManager)
            let counter = LayoutCounter(origin: shownAt)
            let previousDelegate = layoutManager.delegate
            layoutManager.delegate = counter
            let scrollView = textView.enclosingScrollView
            let widths = WidthLog()
            scrollView?.postsFrameChangedNotifications = true
            let token = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: nil
            ) { [weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let scrollView else { return }
                    widths.values.append(Double(scrollView.frame.width))
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            NotificationCenter.default.removeObserver(token)
            layoutManager.delegate = previousDelegate
            let frames = widths.values
            let result = LayoutRound(
                round: round,
                layouts: counter.layouts.count,
                layoutFrames: Dictionary(grouping: counter.layouts, by: { Int($0.time / (1.0 / 60)) })
                    .map { LayoutFrame(frame: $0.key, layouts: $0.value.count) }
                    .sorted { $0.frame < $1.frame },
                containerWidths: Array(Set(counter.layouts.map(\.width))).sorted(),
                scrollViewWidths: frames,
                textViewWidth: textView.frame.width,
                attachedAfterMS: attachedAfter * 1000
            )
            rounds.append(result)
            print("LAYOUT_ROUND \(round) layouts=\(result.layouts) frames=\(result.layoutFrames.count) widths=\(result.containerWidths) scroll_widths=\(frames.count) attached_ms=\(attachedAfter * 1000)")
            hud.hide()
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let name = ProcessInfo.processInfo.environment["DOT_STOP_PATH_NAME"] ?? "layout-passes"
        try encoder.encode(rounds).write(
            to: Self.reportDirectory!.appendingPathComponent("\(name).json")
        )
    }

    private struct LayoutFrame: Encodable {
        let frame: Int
        let layouts: Int
    }

    private struct LayoutRound: Encodable {
        let round: Int
        let layouts: Int
        let layoutFrames: [LayoutFrame]
        let containerWidths: [Double]
        let scrollViewWidths: [Double]
        let textViewWidth: Double
        let attachedAfterMS: Double
    }

    @MainActor
    private final class WidthLog {
        var values: [Double] = []
    }

    @MainActor
    private final class LayoutCounter: NSObject, @preconcurrency NSLayoutManagerDelegate {
        struct Layout {
            let time: Double
            let width: Double
        }

        let origin: CFTimeInterval
        private(set) var layouts: [Layout] = []

        init(origin: CFTimeInterval) {
            self.origin = origin
        }

        func layoutManager(
            _ layoutManager: NSLayoutManager,
            didCompleteLayoutFor textContainer: NSTextContainer?,
            atEnd layoutFinishedFlag: Bool
        ) {
            layouts.append(Layout(
                time: CACurrentMediaTime() - origin,
                width: Double(textContainer?.containerSize.width ?? 0)
            ))
        }
    }

    static func views(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views(in: $0) }
    }
}
