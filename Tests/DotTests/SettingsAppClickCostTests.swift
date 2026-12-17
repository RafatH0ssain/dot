import AppKit
import DotCore
import Darwin
import SwiftUI
import XCTest
@testable import Dot

/// One click on General's first switch through the real AppDelegate: its
/// ConfigStore onWrite, its onChange closure and the page redraw.
///
/// The Settings window is opened off screen through the AppDelegate's DEBUG
/// seam, the configuration is supplied rather than read from disk, and the
/// debounced save is suppressed, so the test never reads or writes the
/// person's configuration. The delegate is released when the test returns.
@MainActor
final class SettingsAppClickCostTests: XCTestCase {
    private struct Mounted {
        let window: NSWindow
        let container: DotPageScrollHostView
        let hosting: NSHostingView<AnyView>
        let clip: NSClipView
    }

    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            AppDelegate.settingsOffscreenForTesting = true
            AppDelegate.configurationSavesSuppressedForTesting = true
            AssistantStoredKeysCache.keys = []
            AboutEntranceGate.lastStartedAt = 1_000_000
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            DotMotion.reducesMotionOverride = nil
            AssistantStoredKeysCache.keys = nil
            AboutEntranceGate.lastStartedAt = nil
            AppDelegate.settingsOffscreenForTesting = false
            AppDelegate.configurationSavesSuppressedForTesting = false
        }
        super.tearDown()
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func visibleContainer(in view: NSView?) -> DotPageScrollHostView? {
        guard let view, !view.isHidden else { return nil }
        if let host = view as? DotPageScrollHostView { return host }
        for sub in view.subviews {
            if let found = visibleContainer(in: sub) { return found }
        }
        return nil
    }

    private func mounted(in window: NSWindow) throws -> Mounted {
        let container = try XCTUnwrap(visibleContainer(in: window.contentView), "the Settings window drew no page container")
        container.layoutSubtreeIfNeeded()
        return Mounted(
            window: window,
            container: container,
            hosting: container.hostingView,
            clip: container.scrollView.contentView
        )
    }

    private func proxies(in view: NSView) -> [NSView] {
        var found: [NSView] = []
        if String(describing: type(of: view)).contains("KeyViewProxy") { found.append(view) }
        for sub in view.subviews { found += proxies(in: sub) }
        return found
    }

    private func switchProxies(in mounted: Mounted) -> [NSView] {
        proxies(in: mounted.hosting)
            .filter { abs($0.frame.width - 40) < 0.6 && abs($0.frame.height - 23) < 0.6 }
            .sorted { $0.frame.minY < $1.frame.minY }
    }

    private func scrollIntoView(_ mounted: Mounted, y: CGFloat) {
        let clip = mounted.clip
        let maxY = max(0, mounted.hosting.frame.height - clip.bounds.height)
        let target = min(max(0, y - clip.bounds.height / 2), maxY)
        clip.scroll(to: NSPoint(x: 0, y: target))
        mounted.container.scrollView.reflectScrolledClipView(clip)
        pump(0.08)
    }

    private func click(_ mounted: Mounted, at viewPoint: CGPoint, settle: TimeInterval = 0.3) throws {
        let windowPoint = mounted.hosting.convert(viewPoint, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: windowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: mounted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            mounted.window.sendEvent(event)
        }
        pump(settle)
    }

    private func renderedIsOn(_ mounted: Mounted, _ proxy: NSView) -> Bool {
        let view = mounted.hosting
        let size = view.bounds.size
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: Int(size.width),
                  pixelsHigh: Int(size.height),
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              )
        else { return false }
        rep.size = size
        view.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep)
        let r = proxy.frame.insetBy(dx: 1, dy: 1)
        var green = 0
        var total = 0
        let x0 = max(0, Int(r.minX)), x1 = min(rep.pixelsWide - 1, Int(r.maxX))
        let y0 = max(0, Int(r.minY)), y1 = min(rep.pixelsHigh - 1, Int(r.maxY))
        guard x0 <= x1, y0 <= y1 else { return false }
        for x in x0...x1 {
            for y in y0...y1 {
                guard let colour = rep.colorAt(x: x, y: y) else { continue }
                total += 1
                if colour.greenComponent - max(colour.redComponent, colour.blueComponent) > 0.12 {
                    green += 1
                }
            }
        }
        return total > 0 && Double(green) / Double(total) > 0.1
    }

    private func instructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_instructions : 0
    }

    private func threadCPU() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    func testAppWiredClickOnGeneral() throws {
        XCTAssertTrue(FontFixture.register())
        let motion = ProcessInfo.processInfo.environment["CLICK_MOTION"] == "1"
        DotMotion.reducesMotionOverride = motion
        var config = DotConfig.default
        config.reduceMotion = motion
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-app-click-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let hud = HUD(offscreen: true)
        let windowsBefore = Set(NSApplication.shared.windows.map { ObjectIdentifier($0) })
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: folder.appendingPathComponent("history.json"),
            readsStoredConfiguration: false,
            configuration: config
        )
        delegate.handleReopen()
        pump(0.5)
        let window = try XCTUnwrap(
            NSApplication.shared.windows.first {
                $0.title == "Dot Settings" && $0.isVisible
                    && !windowsBefore.contains(ObjectIdentifier($0))
            },
            "the AppDelegate opened no new visible Dot Settings window"
        )
        defer { window.close() }
        let view = try mounted(in: window)
        let target = try XCTUnwrap(switchProxies(in: view).first, "the General page drew no first switch")
        scrollIntoView(view, y: target.frame.midY)
        let drawnBefore = renderedIsOn(view, target)
        let beforeInstructions = instructions()
        let beforeCPU = threadCPU()
        try click(view, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
        let usedInstructions = instructions() &- beforeInstructions
        let usedCPU = threadCPU() &- beforeCPU
        var drawnAfter = renderedIsOn(view, target)
        var waited = 0.3
        while drawnAfter == drawnBefore && waited < 2.0 {
            pump(0.2)
            waited += 0.2
            drawnAfter = renderedIsOn(view, target)
        }
        print("APP-CLICK-COST motion=\(motion) instructions=\(usedInstructions) thread_cpu_us=\(Double(usedCPU) / 1_000) drawn=\(drawnBefore)->\(drawnAfter)")
        XCTAssertNotEqual(drawnAfter, drawnBefore, "motion=\(motion): the AppDelegate-wired click did not flip the drawn switch")
    }
}
