import AppKit
import DotCore
import QuartzCore
import XCTest
@testable import Dot

/// The cost of the menu write a take makes, measured against the full rebuild
/// it replaced. It runs only when `DOT_STOP_PATH_DIR` names a directory for its
/// report; it is measurement, not a gate.
@MainActor
final class MenuRefreshCostTests: XCTestCase {
    private struct Report: Encodable {
        let optimized: Bool
        let historyEntries: Int
        let warmUpCalls: Int
        let measuredCalls: Int
        let fullMedianMS: Double
        let fullP95MS: Double
        let glyphMedianMS: Double
        let glyphP95MS: Double
    }

    func testTheGlyphWriteAgainstTheFullRebuild() throws {
        let path = ProcessInfo.processInfo.environment["DOT_STOP_PATH_DIR"]
        try XCTSkipIf(path == nil, "DOT_STOP_PATH_DIR is not set")
        let directory = URL(fileURLWithPath: path!, isDirectory: true)
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-menu-cost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let historyURL = folder.appendingPathComponent("history.json")
        let entries = (0 ..< 200).map {
            HistoryStore.Entry(text: "History entry \($0) with a sentence of ordinary length.", addedAt: Date())
        }
        HistoryStore.saveEntries(entries, to: historyURL, limit: entries.count)

        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        let delegate = AppDelegate(hud: hud, recorder: Recorder(), historyURL: historyURL)
        delegate.installStatusItemForTesting()
        defer { delegate.removeStatusItemForTesting() }
        let loaded = delegate.statusMenuStateForTesting?.history.count ?? 0

        func measure(_ body: () -> Void) -> [Double] {
            for _ in 0 ..< 20 { body() }
            return (0 ..< 200).map { _ in
                let start = CACurrentMediaTime()
                body()
                return (CACurrentMediaTime() - start) * 1_000
            }
        }
        let full = measure { delegate.refreshMenuForTesting() }
        let glyph = measure { delegate.refreshMenuGlyphForTesting() }
        let report = Report(
            optimized: !_isDebugAssertConfiguration(),
            historyEntries: loaded,
            warmUpCalls: 20,
            measuredCalls: 200,
            fullMedianMS: HUDStopPathMeasurementTests.percentile(full, 0.5),
            fullP95MS: HUDStopPathMeasurementTests.percentile(full, 0.95),
            glyphMedianMS: HUDStopPathMeasurementTests.percentile(glyph, 0.5),
            glyphP95MS: HUDStopPathMeasurementTests.percentile(glyph, 0.95)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(report).write(to: directory.appendingPathComponent("menu-refresh-cost.json"))
        print(String(
            format: "MENU_COST history=%d full_p50=%.4f full_p95=%.4f glyph_p50=%.4f glyph_p95=%.4f",
            loaded, report.fullMedianMS, report.fullP95MS, report.glyphMedianMS, report.glyphP95MS
        ))
    }
}
