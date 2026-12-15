import AppKit
import DotCore
import Darwin
import os
import QuartzCore
import XCTest

@inline(__always)
private func probeFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integerPointer in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integerPointer, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

@inline(__always)
private func probeMachNanos() -> UInt64 {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return mach_absolute_time() * UInt64(info.numer) / UInt64(info.denom)
}

/// The process's retired instructions and cycles, every thread together.
private func probeInstructions() -> (instructions: UInt64, cycles: UInt64)? {
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0 else { return nil }
    return (usage.ri_instructions, usage.ri_cycles)
}

@testable import Dot

/// Main-thread busy time of the island during a replayed take.
///
/// Evidence only: it runs when `DOT_MAIN_REPLAY_DIR` names a directory for its
/// report, and it asserts nothing about timing. The island runs offscreen on
/// its timer clock while the main run loop runs on its own, so Core Animation
/// commits where it always does. Every stretch from a wake of the main run loop
/// to its next sleep is timed, with the main thread's CPU time over it, which
/// separates work from waiting.
///
/// Each run varies three things: the visualizer; whether the live text grows
/// every second, as Apple's partial results replace it with a longer string,
/// or stays one sentence; and whether the visualizer layer redraws every frame
/// or holds its last bitmap.
///
/// The take replay reads three more switches. `DOT_REPLAY_ONE_HUD=1` keeps one
/// island for every take, as the app does. `DOT_REPLAY_CHIPS=1` offers the
/// rewrite styles with the transcript, as the app does when a chat service is
/// set. `DOT_REPLAY_ONSCREEN=1` places the island at the real notch and counts
/// the frames the field detector reports dropped in each phase.
@MainActor
final class HUDMainThreadReplayProbeTests: XCTestCase {
    /// Marks each phase's begin in a trace, so a profile can be cut at the
    /// probe's own stretches.
    private static let signposter = OSSignposter(subsystem: "com.dot.replay", category: .pointsOfInterest)

    private nonisolated static var reportDirectory: String? {
        ProcessInfo.processInfo.environment["DOT_MAIN_REPLAY_DIR"]
    }

    private static func writeMark(_ fields: [String: Any]) {
        guard let directory = reportDirectory else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("probe-marks-run\(fields["run"] as? Int ?? 0).jsonl")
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

    private static let steadySeconds = 15.0
    private static let expansionSeconds = 1.0
    private static let rounds = 3

    override func setUp() async throws {
        try XCTSkipIf(Self.reportDirectory == nil, "DOT_MAIN_REPLAY_DIR is not set")
        try await super.setUp()
        let faceRegistered = FontFixture.register()
        print("PROBE_FONT available=\(faceRegistered)")
        XCTAssertTrue(faceRegistered, "Satoshi must be registered for layout cost to be real")
        let directory = URL(fileURLWithPath: Self.reportDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The island logs as it opens and closes; those lines belong in the
        // report's directory, never in the log of the app on this Mac.
        previousLogURL = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent("replay-log.jsonl")))
        redirectedLog = true
    }

    override func tearDown() async throws {
        // Later tests in this process must not write into the report.
        if redirectedLog {
            Log.shared.flush()
            _ = Log.shared.openFile(at: previousLogURL ?? AppDelegate.launchLogURL(underTest: true))
            redirectedLog = false
        }
        try await super.tearDown()
    }

    private var redirectedLog = false
    private var previousLogURL: URL?

    func testMainThreadStretchesAcrossVisualizerTextAndRaster() throws {
        let cells: [Cell] = [
            Cell(visualizer: .matrix, growingText: false, heldRaster: false),
            Cell(visualizer: .matrix, growingText: true, heldRaster: false),
            Cell(visualizer: .matrix, growingText: false, heldRaster: true),
            Cell(visualizer: .matrix, growingText: true, heldRaster: true),
            Cell(visualizer: .silk, growingText: false, heldRaster: false),
            Cell(visualizer: .silk, growingText: true, heldRaster: false),
            Cell(visualizer: .silk, growingText: false, heldRaster: true),
            Cell(visualizer: .silk, growingText: true, heldRaster: true),
        ]
        var runs: [RunReport] = []
        for round in 0 ..< Self.rounds {
            let order = Array(cells[round...] + cells[..<round])
            for (index, cell) in order.enumerated() {
                let seed = UInt64(round * cells.count + index + 1)
                let report = run(cell, round: round, seed: seed)
                runs.append(report)
                print(report.line)
                runMainLoop(seconds: 0.3)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Report(
            steadySeconds: Self.steadySeconds,
            expansionSeconds: Self.expansionSeconds,
            rounds: Self.rounds,
            build: Self.buildConfiguration,
            debugFlag: Self.debugFlag,
            optimized: Self.optimized,
            runs: runs
        ))
        let url = URL(fileURLWithPath: Self.reportDirectory!, isDirectory: true)
            .appendingPathComponent("main-thread-replay.json")
        try data.write(to: url)
        XCTAssertEqual(runs.count, cells.count * Self.rounds)
    }

    // MARK: - Cold and warm takes

    /// Four takes in one process, the first on code and views the process has
    /// never shown. Every action is fired from a timer inside the run loop, as
    /// the app's main-queue work is, so its own cost lands in a timed stretch.
    func testColdAndWarmTakeTransitions() throws {
        let environment = ProcessInfo.processInfo.environment
        let runIndex = Int(environment["DOT_TAKE_RUN"] ?? "") ?? 0
        let warmOnly = environment["DOT_WARM_ONLY"] != nil
        let finalTake = warmOnly ? 2 : 4
        let arm = environment["DOT_WARMUP_ARM"] ?? "A"
        var warmUpReport: [String: Any] = ["arm": arm, "run": runIndex, "called": false]
        if arm == "B" {
            let warmHUD = HUD(offscreen: true)
            warmHUD.visualizer = .matrix
            warmHUD.material = .black
            let before = probeFootprintBytes()
            let session = warmHUD.warmUpFirstUse()
            runMainLoop(seconds: 1.5)
            let after = probeFootprintBytes()
            warmUpReport = [
                "arm": arm,
                "run": runIndex,
                "called": true,
                "modes_done": session.modesDone,
                "total_ms": session.totalMS,
                "longest_step_ms": session.longestStepMS,
                "aborted": session.aborted,
                "finished": session.isFinished,
                "footprint_before_bytes": before,
                "footprint_after_bytes": after,
                "footprint_delta_bytes": after >= before ? after - before : 0,
            ]
            warmHUD.hide()
        }
        let onscreen = environment["DOT_REPLAY_ONSCREEN"] == "1"
        let sharedHUD = environment["DOT_REPLAY_ONE_HUD"] == "1" ? makeTakeHUD(onscreen: onscreen) : nil
        if onscreen {
            FrameDropMonitor.shared.start()
        }
        defer {
            sharedHUD?.hide()
            if onscreen {
                FrameDropMonitor.shared.setHUDActive(false)
                FrameDropMonitor.shared.stop()
            }
        }
        var phases: [PhaseReport] = []
        for take in 1 ... finalTake {
            let hud = sharedHUD ?? makeTakeHUD(onscreen: onscreen)
            phases += takePhases(take: take, seed: UInt64(runIndex * 10 + take), hud: hud, onscreen: onscreen)
            runMainLoop(seconds: 0.5)
        }
        for phase in phases {
            print(phase.line(run: runIndex))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = URL(fileURLWithPath: Self.reportDirectory!, isDirectory: true)
            .appendingPathComponent("take-transitions-run\(runIndex).json")
        try encoder.encode(TakeReport(
            run: runIndex,
            build: Self.buildConfiguration,
            debugFlag: Self.debugFlag,
            optimized: Self.optimized,
            phases: phases
        )).write(to: url)
        if let data = try? JSONSerialization.data(withJSONObject: warmUpReport, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: Self.reportDirectory!, isDirectory: true)
                .appendingPathComponent("warmup-run\(runIndex).json"))
        }
        XCTAssertEqual(phases.count, finalTake * 6)
    }

    private typealias Step = (delay: TimeInterval, action: @MainActor @Sendable () -> Void)

    /// An island for the take replay, off the screens unless the run asks for
    /// the real notch, with the field detector following its render activity.
    private func makeTakeHUD(onscreen: Bool) -> HUD {
        let hud = HUD(offscreen: !onscreen)
        hud.visualizer = .matrix
        hud.material = .black
        hud.debugSetReduceMotion(false)
        if onscreen {
            FrameDropMonitor.shared.hudScreen = { [weak hud] in hud?.panelScreen }
            hud.onRenderActivityChange = { active in
                FrameDropMonitor.shared.setHUDActive(active)
            }
        }
        return hud
    }

    private func takePhases(take: Int, seed: UInt64, hud: HUD, onscreen: Bool) -> [PhaseReport] {
        let runIndex = Int(ProcessInfo.processInfo.environment["DOT_TAKE_RUN"] ?? "") ?? 0
        let offersChips = ProcessInfo.processInfo.environment["DOT_REPLAY_CHIPS"] == "1"
        var speechPhase = Double(seed)
        hud.setLevelProvider {
            speechPhase += 0.09
            let syllable = max(0, sin(speechPhase * 1.7))
            return 0.12 + 0.8 * syllable * (0.6 + 0.4 * sin(speechPhase * 0.23))
        }
        hud.setSpectrumProvider {
            let wave = 0.5 + 0.5 * sin(speechPhase * 1.1)
            return AudioSpectrumFrame(bands: (
                0.18 + 0.72 * wave,
                0.16 + 0.65 * (0.5 + 0.5 * cos(speechPhase * 0.8)),
                0.15 + 0.58 * wave,
                0.14 + 0.62 * (0.5 + 0.5 * sin(speechPhase * 1.4)),
                0.12 + 0.45 * wave
            ))
        }
        let recorder = MainThreadRecorder()
        recorder.start()
        defer { recorder.stop() }
        let state = RunState(script: WordScript(seed: seed))
        var reports: [PhaseReport] = []

        func phase(_ name: String, seconds: TimeInterval, _ steps: [Step]) {
            let before = hud.debugFrameStatistics.current()
            let start = ExecutionSample.read()
            let startCounters = probeInstructions()
            let droppedBefore = FrameDropMonitor.shared.totalDroppedFrames
            let hitchesBefore = FrameDropMonitor.shared.totalHitches
            let mountsBefore = HUDDebugMounts.recordingHeader
            recorder.begin()
            let started = CACurrentMediaTime()
            let beginMach = probeMachNanos()
            Self.signposter.emitEvent("phase", "run \(runIndex) take \(take) \(name, privacy: .public) mach \(beginMach)")
            print("PROBE_MARK run=\(runIndex) take=\(take) phase=\(name) kind=begin ca=\(started) mach_ns=\(beginMach)")
            Self.writeMark(["kind": "phase_begin", "run": runIndex, "take": take, "phase": name,
                            "ca": started, "mach_ns": beginMach])
            let timers = steps.map { step in
                let action = step.action
                let timer = Timer(timeInterval: step.delay, repeats: false) { _ in
                    MainActor.assumeIsolated { action() }
                }
                RunLoop.main.add(timer, forMode: .common)
                return timer
            }
            runMainLoop(seconds: seconds)
            timers.forEach { $0.invalidate() }
            let wall = CACurrentMediaTime() - started
            let endMach = probeMachNanos()
            let end = ExecutionSample.read()
            let endCounters = probeInstructions()
            let after = hud.debugFrameStatistics.current()
            print("PROBE_MARK run=\(runIndex) take=\(take) phase=\(name) kind=end ca=\(started + wall) mach_ns=\(endMach)")
            Self.writeMark(["kind": "phase_end", "run": runIndex, "take": take, "phase": name,
                            "ca": started + wall, "mach_ns": endMach])
            for (index, stretch) in recorder.stretches.enumerated() {
                let startNS = beginMach + UInt64(max(0, stretch.start) * 1e9)
                let endNS = startNS + UInt64(max(0, stretch.wallMS) * 1e6)
                print(String(format: "PROBE_STRETCH run=%d take=%d phase=%@ index=%d start_mach_ns=%llu end_mach_ns=%llu wall=%.3f cpu=%.3f",
                             runIndex, take, name, index, startNS, endNS, stretch.wallMS, stretch.cpuMS))
                Self.writeMark(["kind": "stretch", "run": runIndex, "take": take, "phase": name,
                                "index": index, "ca_start": started + stretch.start,
                                "ca_end": started + stretch.start + stretch.wallMS / 1000,
                                "mach_start_ns": startNS, "mach_end_ns": endNS,
                                "wall_ms": stretch.wallMS, "cpu_ms": stretch.cpuMS,
                                "text_updates": stretch.textUpdates])
            }
            var report = PhaseReport(
                take: take,
                phase: name,
                seconds: wall,
                stretches: recorder.stretches,
                execution: start.flatMap { first in end.map { ExecutionDelta(from: first, to: $0) } },
                tickOver33: after.over33ms - before.over33ms
            )
            if let first = startCounters, let last = endCounters {
                report.instructions = last.instructions &- first.instructions
                report.cycles = last.cycles &- first.cycles
            }
            report.recordingHeaderMounts = HUDDebugMounts.recordingHeader - mountsBefore
            if onscreen {
                report.droppedFrames = FrameDropMonitor.shared.totalDroppedFrames - droppedBefore
                report.hitches = FrameDropMonitor.shared.totalHitches - hitchesBefore
            }
            reports.append(report)
        }

        phase("record", seconds: 0.5, [(0, { hud.showRecording(elapsed: "0:00") })])
        phase("expand", seconds: 1.0, [(0, { hud.showLiveText(state.script.next()) })])
        phase("grow", seconds: 2.0, [
            (0, { hud.showLiveText(state.script.next()) }),
            (1.0, { hud.showLiveText(state.script.next()) }),
        ])
        phase("transcribing", seconds: 0.5, [(0, { hud.showTranscribing() })])
        phase("transcript", seconds: 1.0, [(0, {
            let words = state.script.next()
            hud.showTranscript(
                text: words,
                delivery: .pasted,
                elapsed: "0:04",
                destination: "Notes"
            )
            // The app offers the styles in the same turn as the card, through
            // the runner's change callback.
            if offersChips {
                hud.setRewrite(RewriteCard(
                    original: words,
                    choices: RewriteStyle.builtIns,
                    destination: "Notes"
                ))
            }
        })])
        phase("hide", seconds: 0.5, [(0, { hud.hide() })])
        return reports
    }

    // MARK: - One run

    private func run(_ cell: Cell, round: Int, seed: UInt64) -> RunReport {
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.visualizer = cell.visualizer
        hud.material = .black
        hud.debugSetReduceMotion(false)

        var speechPhase = Double(seed)
        hud.setLevelProvider {
            speechPhase += 0.09
            let syllable = max(0, sin(speechPhase * 1.7))
            return 0.12 + 0.8 * syllable * (0.6 + 0.4 * sin(speechPhase * 0.23))
        }
        hud.setSpectrumProvider {
            let wave = 0.5 + 0.5 * sin(speechPhase * 1.1)
            return AudioSpectrumFrame(bands: (
                0.18 + 0.72 * wave,
                0.16 + 0.65 * (0.5 + 0.5 * cos(speechPhase * 0.8)),
                0.15 + 0.58 * wave,
                0.14 + 0.62 * (0.5 + 0.5 * sin(speechPhase * 1.4)),
                0.12 + 0.45 * wave
            ))
        }

        let recorder = MainThreadRecorder()
        hud.debugFrameModel.visualizerSink.onLayerDraw = { [draws = recorder.draws] _, durationMS in
            draws.record(durationMS)
        }
        recorder.start()
        defer { recorder.stop() }

        hud.showRecording(elapsed: "0:00")
        runMainLoop(seconds: 0.5)
        waitForRest(hud)

        let state = RunState(script: WordScript(seed: seed))
        recorder.begin()
        let expansionStarted = CACurrentMediaTime()
        recorder.noteLiveText { hud.showLiveText(state.script.next()) }
        runMainLoop(seconds: Self.expansionSeconds)
        let expansion = recorder.stretches
        let expansionWall = CACurrentMediaTime() - expansionStarted
        waitForRest(hud)

        if cell.heldRaster {
            state.heldLayer = Self.visualizerLayer(in: hud)
            if let heldLayer = state.heldLayer {
                hud.debugFrameModel.visualizerSink.detach(heldLayer)
            }
        }
        // The same quarter-second check runs in every condition, so each pays
        // for it; it only acts when a held layer was attached again.
        let holdCheck = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let heldLayer = state.heldLayer,
                      hud.debugFrameModel.visualizerSink.isAttached(to: heldLayer) else { return }
                hud.debugFrameModel.visualizerSink.detach(heldLayer)
                state.reattached += 1
            }
        }
        RunLoop.main.add(holdCheck, forMode: .common)
        defer { holdCheck.invalidate() }

        let growingText = cell.growingText
        let textTimer = Timer(timeInterval: 1.0, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard growingText else { return }
                state.textUpdates += 1
                recorder.noteLiveText { hud.showLiveText(state.script.next()) }
            }
        }
        RunLoop.main.add(textTimer, forMode: .common)
        defer { textTimer.invalidate() }

        let before = hud.debugFrameStatistics.current()
        recorder.begin()
        let steadyStarted = CACurrentMediaTime()
        runMainLoop(seconds: Self.steadySeconds)
        let steadyWall = CACurrentMediaTime() - steadyStarted
        let steady = recorder.stretches
        let after = hud.debugFrameStatistics.current()

        return RunReport(
            cell: cell,
            round: round,
            seed: seed,
            expansion: Summary(expansion, seconds: expansionWall),
            steady: Summary(steady, seconds: steadyWall),
            steadyLongStretches: steady.filter { $0.wallMS > Self.frameMS },
            steadyTextUpdates: state.textUpdates,
            steadyFrames: after.frames - before.frames,
            steadyTickOver33: after.over33ms - before.over33ms,
            heldLayerFound: cell.heldRaster ? state.heldLayer != nil : nil,
            heldLayerReattached: state.reattached,
            liveTextCharacters: hud.debugFrameModel.liveText.count
        )
    }

    private static let frameMS = 1000.0 / 60.0

    private func runMainLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func waitForRest(_ hud: HUD) {
        let deadline = CACurrentMediaTime() + 3
        while CACurrentMediaTime() < deadline, !hud.debugAppearanceAtRest {
            runMainLoop(seconds: 1.0 / 60.0)
        }
        runMainLoop(seconds: 0.1)
    }

    private static func visualizerLayer(in hud: HUD) -> LiveVisualizerLayer? {
        func find(_ view: NSView) -> LiveVisualizerNSView? {
            if let match = view as? LiveVisualizerNSView { return match }
            for subview in view.subviews {
                if let match = find(subview) { return match }
            }
            return nil
        }
        guard let content = hud.debugPanel.contentView else { return nil }
        return find(content)?.layer as? LiveVisualizerLayer
    }

    private static var debugFlag: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    private static var optimized: Bool { !_isDebugAssertConfiguration() }

    private static var buildConfiguration: String {
        optimized ? "optimized" : "onone"
    }
}

// MARK: - Recording

/// What the timers of one run change while the run loop runs.
@MainActor
private final class RunState {
    var script: WordScript
    var heldLayer: LiveVisualizerLayer?
    var reattached = 0
    var textUpdates = 0

    init(script: WordScript) {
        self.script = script
    }
}

/// A stretch of main-thread work, from a wake of the run loop to its next sleep.
private struct Stretch: Encodable {
    /// Seconds from the start of the phase to the wake.
    let start: Double
    let wallMS: Double
    let cpuMS: Double
    let textUpdates: Int
    let draws: Int
    let drawMS: Double
}

/// Layer draws, counted from Core Animation's commit.
private final class DrawTally: Sendable {
    private let state = OSAllocatedUnfairLock<(count: Int, ms: Double)>(initialState: (0, 0))

    func record(_ ms: Double) {
        state.withLock {
            $0.count += 1
            $0.ms += ms
        }
    }

    func take() -> (count: Int, ms: Double) {
        state.withLock {
            let value = $0
            $0 = (0, 0)
            return value
        }
    }
}

/// Times the main run loop from each wake to the next sleep.
///
/// The observer runs after every other observer of the sleep, so the stretch
/// includes Core Animation's commit and the layer draws it causes. Entering
/// and leaving the loop count as a wake and a sleep: `RunLoop.run(until:)`
/// leaves after each source it handles, and Core Animation commits on the way
/// out as well.
@MainActor
private final class MainThreadRecorder {
    private(set) var stretches: [Stretch] = []
    let draws = DrawTally()
    private var observer: CFRunLoopObserver?
    private var origin = CACurrentMediaTime()
    private var wake: (time: CFTimeInterval, cpu: UInt64)?
    private var pendingTextUpdates = 0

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
        if let observer {
            CFRunLoopObserverInvalidate(observer)
        }
        observer = nil
    }

    func begin() {
        origin = CACurrentMediaTime()
        stretches.removeAll(keepingCapacity: true)
        wake = nil
        pendingTextUpdates = 0
        _ = draws.take()
    }

    func noteLiveText(_ update: () -> Void) {
        pendingTextUpdates += 1
        update()
    }

    private func observe(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        if activity.contains(.afterWaiting) || activity.contains(.entry) {
            wake = (now, cpu)
        } else if activity.contains(.beforeWaiting) || activity.contains(.exit), let wake {
            let tally = draws.take()
            stretches.append(Stretch(
                start: wake.time - origin,
                wallMS: (now - wake.time) * 1000,
                cpuMS: Double(cpu - wake.cpu) / 1e6,
                textUpdates: pendingTextUpdates,
                draws: tally.count,
                drawMS: tally.ms
            ))
            pendingTextUpdates = 0
            self.wake = nil
        }
    }
}

// MARK: - Live text

/// Dictated words, revealed three to five at a time as partial results grow.
private struct WordScript {
    private static let words = """
    I wanted to go over the plan for next week before we send it to the rest of the team \
    so the first thing is the schedule for the workshop on Tuesday which now starts at ten \
    instead of nine because the room is booked until then and the second thing is the budget \
    for the new microphones which came in a little higher than we expected so I would like \
    to compare two or three options before we order anything and the third thing is the \
    write up from the last session which still needs a short summary at the top and a list \
    of the open questions at the end so that people who missed it can catch up quickly and \
    finally I think we should move the review to Friday afternoon so everyone has time to \
    read the notes properly and come with their comments ready rather than reading them in \
    the meeting itself which never works very well for anyone involved in the project
    """.split(separator: " ").map(String.init)

    private var state: UInt64
    private var shown = 0

    init(seed: UInt64) {
        state = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    }

    mutating func next() -> String {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        shown = min(Self.words.count, shown + 3 + Int((state >> 33) % 3))
        return Self.words.prefix(shown).joined(separator: " ")
    }
}

// MARK: - Report

private struct Cell: Encodable {
    let visualizer: HUDVisualizer
    let growingText: Bool
    let heldRaster: Bool

    enum CodingKeys: String, CodingKey {
        case visualizer, growingText, heldRaster
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(visualizer.rawValue, forKey: .visualizer)
        try container.encode(growingText, forKey: .growingText)
        try container.encode(heldRaster, forKey: .heldRaster)
    }
}

private struct Summary: Encodable {
    let seconds: Double
    let stretches: Int
    let over16: Int
    let over33: Int
    let wallP50MS: Double
    let wallP95MS: Double
    let wallP99MS: Double
    let wallMaxMS: Double
    let busyFraction: Double
    let cpuFraction: Double
    let draws: Int
    let drawP95MS: Double
    let textStretchWallMaxMS: Double
    let otherStretchWallMaxMS: Double

    init(_ stretches: [Stretch], seconds: Double) {
        let walls = stretches.map(\.wallMS).sorted()
        func percentile(_ p: Double) -> Double {
            guard !walls.isEmpty else { return 0 }
            return walls[min(walls.count - 1, Int((Double(walls.count - 1) * p).rounded(.up)))]
        }
        let frameMS = 1000.0 / 60.0
        self.seconds = seconds
        self.stretches = stretches.count
        over16 = walls.filter { $0 > frameMS }.count
        over33 = walls.filter { $0 > 2 * frameMS }.count
        wallP50MS = percentile(0.5)
        wallP95MS = percentile(0.95)
        wallP99MS = percentile(0.99)
        wallMaxMS = walls.last ?? 0
        busyFraction = walls.reduce(0, +) / (seconds * 1000)
        cpuFraction = stretches.map(\.cpuMS).reduce(0, +) / (seconds * 1000)
        draws = stretches.map(\.draws).reduce(0, +)
        let drawMeans = stretches.filter { $0.draws > 0 }.map { $0.drawMS / Double($0.draws) }.sorted()
        drawP95MS = drawMeans.isEmpty ? 0 : drawMeans[min(drawMeans.count - 1, Int((Double(drawMeans.count - 1) * 0.95).rounded(.up)))]
        textStretchWallMaxMS = stretches.filter { $0.textUpdates > 0 }.map(\.wallMS).max() ?? 0
        otherStretchWallMaxMS = stretches.filter { $0.textUpdates == 0 }.map(\.wallMS).max() ?? 0
    }
}

private struct RunReport: Encodable {
    let cell: Cell
    let round: Int
    let seed: UInt64
    let expansion: Summary
    let steady: Summary
    let steadyLongStretches: [Stretch]
    let steadyTextUpdates: Int
    let steadyFrames: Int
    let steadyTickOver33: Int
    let heldLayerFound: Bool?
    let heldLayerReattached: Int
    let liveTextCharacters: Int

    var line: String {
        String(
            format: "REPLAY %@ text=%@ raster=%@ round=%d over16=%d over33=%d p99=%.2fms max=%.2fms busy=%.3f cpu=%.3f draws=%d text_max=%.2fms other_max=%.2fms expansion_max=%.2fms frames=%d tick_over33=%d",
            cell.visualizer.rawValue,
            cell.growingText ? "growing" : "frozen",
            cell.heldRaster ? "held" : "live",
            round,
            steady.over16,
            steady.over33,
            steady.wallP99MS,
            steady.wallMaxMS,
            steady.busyFraction,
            steady.cpuFraction,
            steady.draws,
            steady.textStretchWallMaxMS,
            steady.otherStretchWallMaxMS,
            expansion.wallMaxMS,
            steadyFrames,
            steadyTickOver33
        )
    }
}

private struct PhaseReport: Encodable {
    let take: Int
    let phase: String
    let seconds: Double
    let stretches: Int
    /// The largest main-thread CPU time of any stretch in the phase.
    let maxCPUMS: Double
    /// The largest wall time of any stretch in the phase.
    let maxWallMS: Double
    /// The CPU time of the stretch with the largest wall time.
    let cpuOfLongestWallMS: Double
    let over16: Int
    let over33: Int
    let busyMS: Double
    let procFaults: Int?
    let procPageins: Int?
    let mainSystemMS: Double?
    let tickOver33: Int
    /// Retired instructions and cycles of the whole process over the phase.
    var instructions: UInt64?
    var cycles: UInt64?
    /// Frames and hitches the field detector counted, on screen only.
    var droppedFrames: Int?
    var hitches: Int?
    /// How many times the recording header row was put on screen.
    var recordingHeaderMounts: Int?

    init(take: Int, phase: String, seconds: Double, stretches: [Stretch], execution: ExecutionDelta?, tickOver33: Int) {
        self.take = take
        self.phase = phase
        self.seconds = seconds
        self.stretches = stretches.count
        let longest = stretches.max { $0.wallMS < $1.wallMS }
        maxWallMS = longest?.wallMS ?? 0
        cpuOfLongestWallMS = longest?.cpuMS ?? 0
        maxCPUMS = stretches.map(\.cpuMS).max() ?? 0
        over16 = stretches.filter { $0.wallMS > 1000.0 / 60 }.count
        over33 = stretches.filter { $0.wallMS > 2000.0 / 60 }.count
        busyMS = stretches.map(\.wallMS).reduce(0, +)
        procFaults = execution?.faults
        procPageins = execution?.pageins
        mainSystemMS = execution?.mainSystemMS
        self.tickOver33 = tickOver33
    }

    func line(run: Int) -> String {
        String(
            format: "TAKE run=%d take=%d phase=%@ max_wall=%.2fms max_cpu=%.2fms cpu_of_longest_wall=%.2fms over16=%d over33=%d busy=%.1fms faults=%d pageins=%d sys=%.2fms tick_over33=%d",
            run, take, phase, maxWallMS, maxCPUMS, cpuOfLongestWallMS, over16, over33, busyMS,
            procFaults ?? -1, procPageins ?? -1, mainSystemMS ?? -1, tickOver33
        )
    }
}

private struct TakeReport: Encodable {
    let run: Int
    let build: String
    let debugFlag: Bool
    let optimized: Bool
    let phases: [PhaseReport]
}

private struct Report: Encodable {
    let steadySeconds: Double
    let expansionSeconds: Double
    let rounds: Int
    let build: String
    let debugFlag: Bool
    let optimized: Bool
    let runs: [RunReport]
}
