import AppKit
import DotCore
import Darwin
import Observation
import SwiftUI
import XCTest
@testable import Dot

/// Main-thread cost of opening Settings and visiting every sidebar page.
///
/// Evidence only: it runs when `DOT_SETTINGS_REPLAY_DIR` names a directory for
/// its report and skips otherwise. The window uses the real settings
/// presentation path; the only substitutions are a configuration and history
/// inside the report directory and a log file there too.
///
/// A run opens on General, visits every sidebar page, revisits them, closes the
/// window, then opens again and visits them again. Each step is timed from a
/// wake of the main run loop to its next sleep, so a page switch's SwiftUI and
/// AppKit work and the Core Animation commit at the end are measured together.
@MainActor
final class SettingsPageReplayProbeTests: XCTestCase {
    private nonisolated static var reportDirectory: String? {
        ProcessInfo.processInfo.environment["DOT_SETTINGS_REPLAY_DIR"]
    }

    fileprivate nonisolated static var runIndex: Int {
        Int(ProcessInfo.processInfo.environment["DOT_SETTINGS_RUN"] ?? "") ?? 0
    }

    private static let dwell: TimeInterval = 1.5
    private var previousLogURL: URL?

    override func setUp() async throws {
        try XCTSkipIf(Self.reportDirectory == nil, "DOT_SETTINGS_REPLAY_DIR is not set")
        try await super.setUp()
        let registered = FontFixture.register()
        XCTAssertTrue(registered, "Satoshi must be registered for Settings layout cost to be real")
        let root = URL(fileURLWithPath: Self.reportDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(DotConfig.default).write(to: root.appendingPathComponent("config.json"))
        if !FileManager.default.fileExists(atPath: root.appendingPathComponent("history.json").path) {
            try Data("[]\n".utf8).write(to: root.appendingPathComponent("history.json"))
        }
        previousLogURL = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: root.appendingPathComponent("replay-log.jsonl")))
    }

    override func tearDown() async throws {
        if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
        previousLogURL = nil
        try await super.tearDown()
    }

    func testOpenVisitRevisitCloseReopenReplay() throws {
        let root = URL(fileURLWithPath: Self.reportDirectory!, isDirectory: true)
        let onScreen = ProcessInfo.processInfo.environment["DOT_REPLAY_ONSCREEN"] != nil
        let controller = SettingsWindowController(offscreen: !onScreen)
        let store = ConfigStore(config: .default)
        let pages = SettingsView.Page.sidebarPages
        let selection = SettingsReplaySelection()

        if ProcessInfo.processInfo.environment["DOT_BINDING_CHECK"] != nil {
            controller.show(
                store: store,
                providers: MenuBuilder.providerRows(config: store.config) { _ in false },
                tab: 0,
                onChange: {},
                onSetAPIKey: { _, _, _ in nil },
                onChangeShortcut: {},
                selectionBinding: selection
            )
            runMainLoop(seconds: 0.5)
            let window = NSApplication.shared.windows.first { $0.title == "Dot Settings" }
            print("BINDING before=\(Self.settingsPage(in: window) ?? "?") swatches=\(Self.swatchCount(in: window?.contentView))")
            selection.page = .appearance
            runMainLoop(seconds: 0.5)
            print("BINDING after=\(Self.settingsPage(in: window) ?? "?") swatches=\(Self.swatchCount(in: window?.contentView))")
            controller.close()
            return
        }

        FrameDropMonitor.shared.debugReset()
        FrameDropMonitor.shared.start()
        defer { FrameDropMonitor.shared.stop() }

        let recorder = MainThreadRecorder()
        recorder.start()
        defer { recorder.stop() }

        var steps: [StepReport] = []
        defer {
            let report = ReplayReport(
                run: Self.runIndex,
                onScreen: onScreen,
                optimized: Self.optimized,
                steps: steps
            )
            if let data = try? JSONEncoder().encode(report) {
                try? data.write(to: root.appendingPathComponent("settings-replay-run\(Self.runIndex).json"))
            }
            for step in steps { print(step.line) }
        }

        func step(_ pass: String, _ page: SettingsView.Page, _ action: @escaping @MainActor () -> Void) {
            steps.append(measure(pass: pass, page: page, onScreen: onScreen, recorder: recorder, action: action))
        }

        func open(_ pass: String) {
            step(pass, .general) {
                controller.show(
                    store: store,
                    providers: MenuBuilder.providerRows(config: store.config) { _ in false },
                    tab: 0,
                    onChange: {},
                    onSetAPIKey: { _, _, _ in nil },
                    onChangeShortcut: {},
                    selectionBinding: selection
                )
            }
        }

        func visit(_ pass: String, includeGeneral: Bool) {
            for page in pages where includeGeneral || page != .general {
                step(pass, page) { selection.page = page }
            }
        }

        // Opening on General is the first visit to that page.
        open("open")
        visit("first", includeGeneral: false)
        visit("revisit", includeGeneral: true)
        step("close", .general) { controller.close() }
        open("reopen")
        visit("reopen-first", includeGeneral: false)
        controller.close()

        XCTAssertEqual(steps.count, 1 + (pages.count - 1) + pages.count + 1 + 1 + (pages.count - 1))
        XCTAssertTrue(steps.allSatisfy { $0.seconds > 0 })
    }

    private func measure(
        pass: String,
        page: SettingsView.Page,
        onScreen: Bool,
        recorder: MainThreadRecorder,
        action: @escaping @MainActor () -> Void
    ) -> StepReport {
        let name = "\(pass)-\(page.title)"
        let startExecution = ExecutionSample.read()
        let dropsBefore = FrameDropMonitor.shared.totalDroppedFrames
        let hitchesBefore = FrameDropMonitor.shared.debugHitches.count
        recorder.begin()
        let started = CACurrentMediaTime()
        let startMach = probeMachNanos()
        Self.writeMark(["kind": "step_begin", "run": Self.runIndex, "step": name,
                        "ca": started, "mach_ns": startMach, "on_screen": onScreen])
        let timer = Timer(timeInterval: 0.001, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        runMainLoop(seconds: Self.dwell)
        timer.invalidate()
        let wall = CACurrentMediaTime() - started
        let endMach = probeMachNanos()
        let endExecution = ExecutionSample.read()
        let stretches = recorder.stretches
        let endMark = started + wall
        Self.writeMark(["kind": "step_end", "run": Self.runIndex, "step": name,
                        "ca": endMark, "mach_ns": endMach, "on_screen": onScreen])
        for (index, stretch) in stretches.enumerated() {
            Self.writeMark([
                "kind": "stretch", "run": Self.runIndex, "step": name, "index": index,
                "ca_start": started + stretch.start,
                "ca_end": started + stretch.start + stretch.wallMS / 1000,
                "mach_start_ns": startMach + UInt64(max(0, stretch.start) * 1e9),
                "mach_end_ns": startMach + UInt64(max(0, stretch.start) * 1e9) + UInt64(max(0, stretch.wallMS) * 1e6),
                "wall_ms": stretch.wallMS, "cpu_ms": stretch.cpuMS,
            ])
        }
        let hitches = Array(FrameDropMonitor.shared.debugHitches[hitchesBefore...])
        return StepReport(
            pass: pass,
            page: page.title,
            seconds: wall,
            longestCPUMS: stretches.map(\.cpuMS).max() ?? 0,
            longestWallMS: stretches.map(\.wallMS).max() ?? 0,
            over16: stretches.filter { $0.wallMS > 1000.0 / 60 }.count,
            over33: stretches.filter { $0.wallMS > 2000.0 / 60 }.count,
            busyMS: stretches.map(\.wallMS).reduce(0, +),
            stretches: stretches.count,
            process: startExecution.flatMap { first in endExecution.map { ProcessCost(from: first, to: $0) } },
            droppedFrames: FrameDropMonitor.shared.totalDroppedFrames - dropsBefore,
            worstGapMS: hitches.map(\.gapMS).max() ?? 0,
            onScreen: onScreen
        )
    }

    private static func swatchCount(in view: NSView?) -> Int {
        guard let view else { return 0 }
        var count = String(describing: type(of: view)).contains("VisualizerStillSwatchNSView") ? 1 : 0
        for sub in view.subviews { count += swatchCount(in: sub) }
        return count
    }

    private static func settingsPage(in window: NSWindow?) -> String? {
        func hosting(in view: NSView?) -> NSHostingView<AnyView>? {
            guard let view else { return nil }
            if let match = view as? NSHostingView<AnyView> { return match }
            for sub in view.subviews {
                if let match = hosting(in: sub) { return match }
            }
            return nil
        }
        func find(_ mirror: Mirror, _ depth: Int) -> String? {
            guard depth < 7 else { return nil }
            for child in mirror.children {
                if child.label == "_selected" {
                    for stateChild in Mirror(reflecting: child.value).children {
                        if stateChild.label == "_value" { return String(describing: stateChild.value) }
                    }
                }
                if let found = find(Mirror(reflecting: child.value), depth + 1) { return found }
            }
            return nil
        }
        guard let host = hosting(in: window?.contentView) else { return nil }
        return find(Mirror(reflecting: host.rootView), 0)
    }

    private static func writeMark(_ fields: [String: Any]) {
        guard let directory = reportDirectory else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("probe-marks-run\(runIndex).jsonl")
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((line + "\n").utf8))
            _ = try? handle.close()
        } else {
            try? Data((line + "\n").utf8).write(to: url)
        }
    }

    private func runMainLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private static var optimized: Bool { !_isDebugAssertConfiguration() }
}

@inline(__always)
private func probeMachNanos() -> UInt64 {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return mach_absolute_time() * UInt64(info.numer) / UInt64(info.denom)
}

/// One wake of the main run loop to its next sleep.
@MainActor
private final class MainThreadRecorder {
    private(set) var stretches: [Stretch] = []
    private var observer: CFRunLoopObserver?
    private var origin = CACurrentMediaTime()
    private var wake: (time: CFTimeInterval, cpu: UInt64)?

    func start() {
        let activities: CFRunLoopActivity = [.entry, .afterWaiting, .beforeWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities.rawValue,
            true,
            CFIndex.max
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
    }

    func begin() {
        origin = CACurrentMediaTime()
        stretches.removeAll(keepingCapacity: true)
        wake = nil
    }

    private func observe(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        if activity.contains(.afterWaiting) || activity.contains(.entry) {
            wake = (now, cpu)
        } else if activity.contains(.beforeWaiting) || activity.contains(.exit), let wake {
            stretches.append(Stretch(
                start: wake.time - origin,
                wallMS: (now - wake.time) * 1000,
                cpuMS: Double(cpu - wake.cpu) / 1e6
            ))
            self.wake = nil
        }
    }
}

private struct Stretch: Encodable {
    let start: Double
    let wallMS: Double
    let cpuMS: Double
}

private struct ProcessCost: Encodable {
    let mainCPUMS: Double
    let mainSystemMS: Double
    let faults: Int
    let pageins: Int
    let cpuWaitMS: Double

    init(from start: ExecutionSample, to end: ExecutionSample) {
        let delta = ExecutionDelta(from: start, to: end)
        mainCPUMS = delta.mainCPUMS
        mainSystemMS = delta.mainSystemMS
        faults = delta.faults
        pageins = delta.pageins
        cpuWaitMS = delta.cpuWaitMS
    }
}

private struct StepReport: Encodable {
    let pass: String
    let page: String
    let seconds: Double
    let longestCPUMS: Double
    let longestWallMS: Double
    let over16: Int
    let over33: Int
    let busyMS: Double
    let stretches: Int
    let process: ProcessCost?
    let droppedFrames: Int
    let worstGapMS: Double
    let onScreen: Bool

    var line: String {
        String(
            format: "SETTINGS run=%d pass=%@ page=%@ longest=%.2fms cpu=%.2fms over16=%d over33=%d busy=%.1fms faults=%d pageins=%d drops=%d gap=%.2fms",
            SettingsPageReplayProbeTests.runIndex, pass, page, longestWallMS, longestCPUMS,
            over16, over33, busyMS, process?.faults ?? -1, process?.pageins ?? -1,
            droppedFrames, worstGapMS
        )
    }
}

private struct ReplayReport: Encodable {
    let run: Int
    let onScreen: Bool
    let optimized: Bool
    let steps: [StepReport]
}
