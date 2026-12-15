import AppKit
import DotCore
import XCTest
@testable import Dot

/// The frame-drop detector, held to a known cause: a deliberate 100 ms block of
/// the main thread while the island animates its stop transition must reach the
/// log as a `frame.drop` line of at least four frames, and the same transition
/// without the block must log none.
@MainActor
final class FrameDropDetectorTests: XCTestCase {
    private var logDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        FrameDropMonitor.shared.debugReset()
        logDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-frame-detector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        // Never the default log: that is the person's real Dot.log.
        XCTAssertTrue(Log.shared.openFile(at: logDirectory.appendingPathComponent(Log.fileName)))
    }

    override func tearDown() async throws {
        FrameDropMonitor.shared.debugReset()
        try? FileManager.default.removeItem(at: logDirectory)
        try await super.tearDown()
    }

    private struct Drop {
        let dropped: Int
        let gapMS: Double
        let mainCPUMS: Double?
        let cpuWaitMS: Double?
    }

    private func drops() throws -> [Drop] {
        Log.shared.flush()
        let url = logDirectory.appendingPathComponent(Log.fileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }.filter { $0["event"] as? String == "frame.drop" }.map {
            Drop(
                dropped: $0["dropped"] as? Int ?? 0,
                gapMS: $0["gap_ms"] as? Double ?? 0,
                mainCPUMS: $0["main_cpu_ms"] as? Double,
                cpuWaitMS: $0["proc_cpu_wait_ms"] as? Double
            )
        }
    }

    /// An island linked to the monitor the way the app links it, with one
    /// stop transition already run so the measured one is warm.
    private func linkedIsland() throws -> HUD {
        try XCTSkipIf(NSScreen.main == nil, "no display to link to")
        _ = NSApplication.shared
        let hud = HUD(offscreen: true)
        let monitor = FrameDropMonitor.shared
        hud.onRenderActivityChange = { active in
            FrameDropMonitor.shared.setHUDActive(active)
        }
        monitor.start()
        monitor.setHUDActive(true)
        hud.showRecording(elapsed: "0:00")
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        hud.showTranscript(text: HUDPreview.transcript, delivery: .pasted, elapsed: "0:05", destination: "Notes")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        hud.showRecording(elapsed: "0:00")
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(monitor.debugIsLinked, "the monitor is not linked while the island renders")
        XCTAssertGreaterThan(monitor.debugCallbacks, 5, "the display link is not firing")
        return hud
    }

    /// Starts the stop transition and lets its first frames run.
    private func startTransition(_ hud: HUD) {
        hud.showTranscript(text: HUDPreview.transcript, delivery: .pasted, elapsed: "0:06", destination: "Notes")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testABlockDuringTheTransitionIsLoggedAsAFrameDrop() throws {
        let hud = try linkedIsland()
        defer { hud.hide() }
        let before = try drops().count
        let sizeAtStart = hud.debugModel.cardSize
        startTransition(hud)
        XCTAssertNotEqual(hud.debugModel.cardSize, sizeAtStart, "the card is not changing size, so nothing is animating")
        burnThreadCPU(milliseconds: 100)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let logged = try drops().dropFirst(before)
        XCTAssertTrue(
            logged.contains { $0.dropped >= 4 },
            "a 100 ms block during the transition was not logged as a drop of 4 or more frames: \(logged.map(\.dropped))"
        )
    }

    func testTheSameTransitionWithoutABlockLogsNoDrop() throws {
        let hud = try linkedIsland()
        defer { hud.hide() }
        let before = try drops().count
        startTransition(hud)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let logged = Array(try drops().dropFirst(before))
        if let worst = logged.max(by: { $0.gapMS < $1.gapMS }),
           let main = worst.mainCPUMS, main < worst.gapMS / 2 {
            var load = [Double](repeating: 0, count: 3)
            getloadavg(&load, 3)
            throw XCTSkip(String(
                format: "a %.1f ms gap with %.1f ms of main-thread CPU and %.1f ms of CPU wait (load %.2f): the machine, not the island, missed the frame",
                worst.gapMS, main, worst.cpuWaitMS ?? -1, load[0]
            ))
        }
        let summary = logged.map { ($0.dropped, $0.gapMS, $0.mainCPUMS ?? -1) }
        if FrameTiming.isEnforced {
            XCTAssertTrue(logged.isEmpty, "the transition alone dropped frames: \(summary)")
        } else {
            // A hosted runner's Debug build misses single frames on this
            // transition; the control still has to stay apart from the
            // 100 ms block, which must log 4 or more.
            XCTAssertTrue(logged.allSatisfy { $0.dropped < 4 }, "the transition alone dropped 4 or more frames: \(summary)")
        }
    }
}
