import AppKit
import Darwin
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// What a Settings page costs when it is shown again and what one click costs
/// on General, measured as the main thread's CPU time and the process's
/// retired instructions (`proc_pid_rusage` RUSAGE_INFO_V4).
///
/// The counters are evidence for the redraw fix: a retained page keeps its
/// hosting view, and a visible page installs its root on every update. The
/// counts show that scrolling and an idle open window install nothing, while a
/// revisit and a reopen install the root once the page is shown again.
@MainActor
final class SettingsRedrawCostTests: XCTestCase {
    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            for window in NSApplication.shared.windows where window.title == "Dot Settings" {
                window.close()
            }
            DotMotion.reducesMotionOverride = nil
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    // MARK: - Fixtures

    @MainActor
    private final class Session {
        let controller = SettingsWindowController(offscreen: true, headless: true)
        let store: ConfigStore
        let providers: [MenuProvider]
        let credentialBundle: CredentialBundleStore
        let selection = SettingsReplaySelection()
        private(set) var window: NSWindow?

        init(config: DotConfig, bundle: CredentialBundleStore) {
            store = ConfigStore(config: config)
            providers = MenuBuilder.providerRows(config: config) { _ in false }
            credentialBundle = bundle
        }

        func show(_ tab: Int) {
            let existing = Set(NSApplication.shared.windows.map { ObjectIdentifier($0) })
            controller.show(
                store: store,
                providers: providers,
                tab: tab,
                onChange: {},
                onSetAPIKey: { _, _, _ in nil },
                onChangeShortcut: {},
                credentialBundle: credentialBundle,
                selectionBinding: selection
            )
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
            if let created = NSApplication.shared.windows.first(where: {
                !existing.contains(ObjectIdentifier($0)) && $0.title == "Dot Settings"
            }) {
                window = created
            }
        }

        func close() {
            controller.close()
        }
    }

    private struct Mounted {
        let controller: SettingsWindowController
        let store: ConfigStore
        let window: NSWindow
        let container: DotPageScrollHostView
        let hosting: NSHostingView<AnyView>
        let clip: NSClipView
    }

    private func bundle() -> CredentialBundleStore {
        MemoryCredentialKeychain().store(account: "com.andlo.dot.redraw-cost")
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// A configuration with the AI rewrite page fully drawn: the assistant is
    /// on a local keyless service, so the Styles card and its controls appear
    /// without reading a Keychain.
    private var richConfig: DotConfig {
        var config = DotConfig.default
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        return config
    }

    private func visibleContainer(in view: NSView?) -> DotPageScrollHostView? {
        guard let view, !view.isHidden else { return nil }
        if let host = view as? DotPageScrollHostView { return host }
        for sub in view.subviews {
            if let found = visibleContainer(in: sub) { return found }
        }
        return nil
    }

    private func mounted(_ session: Session) throws -> Mounted {
        let window = try XCTUnwrap(session.window, "the session did not record its Settings window when it showed")
        let container = try XCTUnwrap(visibleContainer(in: window.contentView), "the Settings window drew no page container")
        container.layoutSubtreeIfNeeded()
        return Mounted(
            controller: session.controller,
            store: session.store,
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

    private func click(_ mounted: Mounted, at viewPoint: CGPoint) throws {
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
        pump(0.3)
    }

    private func rawPixels(_ mounted: Mounted) -> Data? {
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
        else { return nil }
        rep.size = size
        view.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep)
        guard let data = rep.bitmapData else { return nil }
        return Data(bytes: data, count: rep.bytesPerRow * rep.pixelsHigh)
    }

    /// Whether the switch's track is drawn green (on) in the page's bitmap.
    private func renderedIsOn(_ mounted: Mounted, _ proxy: NSView) -> Bool {
        guard let pixels = rawPixels(mounted) else { return false }
        let view = mounted.hosting
        let size = view.bounds.size
        let pixelsWide = Int(size.width)
        let pixelsHigh = Int(size.height)
        let bytesPerRow = pixels.count / max(1, pixelsHigh)
        let r = proxy.frame.insetBy(dx: 1, dy: 1)
        var green = 0
        var total = 0
        let x0 = max(0, Int(r.minX)), x1 = min(pixelsWide - 1, Int(r.maxX))
        let y0 = max(0, Int(r.minY)), y1 = min(pixelsHigh - 1, Int(r.maxY))
        guard x0 <= x1, y0 <= y1 else { return false }
        pixels.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for x in x0...x1 {
                for y in y0...y1 {
                    let offset = y * bytesPerRow + x * 4
                    guard offset + 2 < bytes.count else { continue }
                    let red = Double(bytes[offset]) / 255
                    let greenC = Double(bytes[offset + 1]) / 255
                    let blue = Double(bytes[offset + 2]) / 255
                    total += 1
                    if greenC - max(red, blue) > 0.12 {
                        green += 1
                    }
                }
            }
        }
        return total > 0 && Double(green) / Double(total) > 0.1
    }

    // MARK: - Counters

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

    private func summary(_ values: [UInt64], unit: String) -> String {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return "none" }
        let middle = sorted.count / 2
        let median: Double
        if sorted.count % 2 == 0 {
            median = (Double(sorted[middle - 1]) + Double(sorted[middle])) / 2
        } else {
            median = Double(sorted[middle])
        }
        let p95Index = min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.95).rounded()))
        let p95 = sorted[p95Index]
        let divisor: Double = unit == "us" ? 1_000 : 1
        return String(
            format: "median=%.1f min=%.1f p95=%.1f max=%.1f %@",
            median / divisor, Double(sorted[0]) / divisor, Double(p95) / divisor, Double(sorted[sorted.count - 1]) / divisor, unit
        )
    }

    private func requireCostMeasurement() throws {
        guard ProcessInfo.processInfo.environment["DOT_SETTINGS_COST"] == "1" else {
            throw XCTSkip("Set DOT_SETTINGS_COST=1 to measure Settings revisit and click cost.")
        }
    }

    // MARK: - Root installations

    /// Counts each page host's `setRootView` installations
    /// (`debugRootViewUpdateCount`) for the four operations the retention
    /// test names.
    func testRootViewInstallCountsForScrollIdleReopenAndTabSwitch() throws {
        XCTAssertTrue(FontFixture.register())
        DotMotion.reducesMotionOverride = false
        defer { DotMotion.reducesMotionOverride = nil }
        let session = Session(config: richConfig, bundle: bundle())
        defer { session.close() }
        session.show(0)
        pump(0.5)
        let first = try mounted(session)
        let generalHost = first.container

        // (b) One idle second with the window open.
        let idleBefore = generalHost.debugRootViewUpdateCount
        pump(1.0)
        let idle = generalHost.debugRootViewUpdateCount - idleBefore

        // (a) A 3 s scripted page scroll up and back, 180 steps.
        let clip = first.clip
        let maxY = max(0, first.hosting.frame.height - clip.bounds.height)
        let steps = 180
        let scrollBefore = generalHost.debugRootViewUpdateCount
        for index in 0..<steps {
            let phase = Double(index) / Double(steps - 1)
            let y = maxY * 0.5 * (1 - cos(phase * 2 * .pi))
            clip.scroll(to: NSPoint(x: 0, y: y))
            first.container.scrollView.reflectScrolledClipView(clip)
            pump(3.0 / Double(steps))
        }
        let scroll = generalHost.debugRootViewUpdateCount - scrollBefore
        clip.scroll(to: .zero)
        first.container.scrollView.reflectScrolledClipView(clip)
        pump(0.1)

        // (c) Close and reopen the retained window.
        session.close()
        pump(0.25)
        let reopenBefore = generalHost.debugRootViewUpdateCount
        session.show(0)
        pump(0.3)
        let reopened = try mounted(session)
        let reopenHost = reopened.container
        XCTAssertTrue(reopenHost === generalHost, "a reopen replaced the retained General page host")
        let reopen = reopenHost.debugRootViewUpdateCount - reopenBefore

        // (d) A tab switch to a visited page: visit Assistant, return to
        // General, then measure the revisit to Assistant.
        session.selection.page = .assistant
        pump(0.3)
        let assistantHost = try mounted(session).container
        session.selection.page = .general
        pump(0.3)
        let tabSwitchBefore = assistantHost.debugRootViewUpdateCount
        session.selection.page = .assistant
        pump(0.3)
        let shownAssistantHost = try mounted(session).container
        XCTAssertTrue(shownAssistantHost === assistantHost, "the revisit to Assistant replaced its retained page host")
        let tabSwitch = assistantHost.debugRootViewUpdateCount - tabSwitchBefore

        print("ROOT-COUNT idle=\(idle) scroll=\(scroll) reopen=\(reopen) tabSwitch=\(tabSwitch) scrollSteps=\(steps) scrollRange=\(maxY) generalHostUpdates=\(generalHost.debugRootViewUpdateCount) assistantHostUpdates=\(assistantHost.debugRootViewUpdateCount)")
        XCTAssertEqual(idle, 0, "an idle second with the window open installed the page root \(idle) times")
        XCTAssertEqual(scroll, 0, "a scripted page scroll installed the page root \(scroll) times")
        XCTAssertGreaterThan(reopen, 0, "reopening the retained window installed no page root")
        XCTAssertGreaterThan(tabSwitch, 0, "a revisit to a visited page installed no page root")
    }

    /// Paired retired instructions and main-thread CPU for a reopen of the
    /// retained window and for a tab switch to Assistant, five runs each.
    func testReopenAndTabSwitchInstructions() throws {
        try requireCostMeasurement()
        XCTAssertTrue(FontFixture.register())
        DotMotion.reducesMotionOverride = false
        defer { DotMotion.reducesMotionOverride = nil }
        let session = Session(config: richConfig, bundle: bundle())
        defer { session.close() }
        session.show(0)
        pump(0.5)

        var reopenInstructions: [UInt64] = []
        var reopenCPU: [UInt64] = []
        for run in 0..<5 {
            session.close()
            pump(0.3)
            let beforeInstructions = instructions()
            let beforeCPU = threadCPU()
            session.show(0)
            pump(0.3)
            let usedInstructions = instructions() &- beforeInstructions
            let usedCPU = threadCPU() &- beforeCPU
            reopenInstructions.append(usedInstructions)
            reopenCPU.append(usedCPU)
            print("COST-REOPEN run=\(run) instructions=\(usedInstructions) thread_cpu_us=\(Double(usedCPU) / 1_000)")
        }
        print("COST-REOPEN summary instructions \(summary(reopenInstructions, unit: "count")) thread_cpu \(summary(reopenCPU, unit: "us"))")

        session.selection.page = .assistant
        pump(0.3)
        session.selection.page = .general
        pump(0.3)
        var tabInstructions: [UInt64] = []
        var tabCPU: [UInt64] = []
        for run in 0..<5 {
            let beforeInstructions = instructions()
            let beforeCPU = threadCPU()
            session.selection.page = .assistant
            pump(0.3)
            let usedInstructions = instructions() &- beforeInstructions
            let usedCPU = threadCPU() &- beforeCPU
            tabInstructions.append(usedInstructions)
            tabCPU.append(usedCPU)
            print("COST-TABSWITCH run=\(run) instructions=\(usedInstructions) thread_cpu_us=\(Double(usedCPU) / 1_000)")
            session.selection.page = .general
            pump(0.3)
        }
        print("COST-TABSWITCH summary instructions \(summary(tabInstructions, unit: "count")) thread_cpu \(summary(tabCPU, unit: "us"))")
    }

    /// The cost of one revisit to General, Assistant and About, 20 each:
    /// main-thread CPU and retired instructions per revisit.
    func testPageRevisitCost() throws {
        try requireCostMeasurement()
        XCTAssertTrue(FontFixture.register())
        DotMotion.reducesMotionOverride = false
        defer { DotMotion.reducesMotionOverride = nil }
        let targets: [(String, SettingsView.Page, Int)] = [
            ("General", .general, 0),
            ("Assistant", .assistant, 5),
            ("About", .about, 4),
        ]
        for (name, target, tab) in targets {
            let session = Session(config: richConfig, bundle: bundle())
            defer { session.close() }
            session.show(tab)
            pump(0.5)
            // Warm the away page and one return before measuring.
            session.selection.page = .shortcuts
            pump(0.25)
            session.selection.page = target
            pump(0.3)
            session.selection.page = .shortcuts
            pump(0.2)

            var instructionSamples: [UInt64] = []
            var cpuSamples: [UInt64] = []
            for _ in 0..<20 {
                session.selection.page = .shortcuts
                pump(0.2)
                let beforeInstructions = instructions()
                let beforeCPU = threadCPU()
                session.selection.page = target
                pump(0.2)
                let usedInstructions = instructions() &- beforeInstructions
                let usedCPU = threadCPU() &- beforeCPU
                instructionSamples.append(usedInstructions)
                cpuSamples.append(usedCPU)
            }
            for (index, value) in instructionSamples.enumerated() {
                print("REVISIT page=\(name) sample=\(index) instructions=\(value) thread_cpu_us=\(Double(cpuSamples[index]) / 1_000)")
            }
            print("REVISIT-SUMMARY page=\(name) instructions \(summary(instructionSamples, unit: "count")) thread_cpu \(summary(cpuSamples, unit: "us"))")
        }
    }

    /// One click on General's first switch, from mouse down to the drawn
    /// switch, measured for Reduce motion both ways.
    func testSwitchClickCostOnGeneral() throws {
        try requireCostMeasurement()
        XCTAssertTrue(FontFixture.register())
        defer { DotMotion.reducesMotionOverride = nil }
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            let session = Session(config: DotConfig.default, bundle: bundle())
            defer { session.close() }
            session.show(0)
            let mounted = try mounted(session)
            let proxies = switchProxies(in: mounted)
            let target = try XCTUnwrap(proxies.first, "the General page drew no first switch")
            scrollIntoView(mounted, y: target.frame.midY)
            var instructionSamples: [UInt64] = []
            var cpuSamples: [UInt64] = []
            for run in 0..<5 {
                let beforeDrawn = renderedIsOn(mounted, target)
                let beforeInstructions = instructions()
                let beforeCPU = threadCPU()
                try click(mounted, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
                let usedInstructions = instructions() &- beforeInstructions
                let usedCPU = threadCPU() &- beforeCPU
                let afterDrawn = renderedIsOn(mounted, target)
                XCTAssertNotEqual(afterDrawn, beforeDrawn, "reduceMotion=\(motion) run=\(run): the click did not move the drawn switch")
                instructionSamples.append(usedInstructions)
                cpuSamples.append(usedCPU)
                print("CLICK-COST reduceMotion=\(motion) run=\(run) instructions=\(usedInstructions) thread_cpu_us=\(Double(usedCPU) / 1_000) drawn=\(beforeDrawn)->\(afterDrawn)")
            }
            print("CLICK-COST-SUMMARY reduceMotion=\(motion) instructions \(summary(instructionSamples, unit: "count")) thread_cpu \(summary(cpuSamples, unit: "us"))")
        }
    }
}
