import AppKit
import DotCore

/// When a change was asked for, as opposed to when it happened.
///
/// The appearance tile is pressed in the settings view and the appearance is
/// applied by the delegate; the only way to say how long a person waited is to
/// carry the instant of the press across to the place that draws.
@MainActor
enum AppearanceTrace {
    /// When the appearance tile was last pressed.
    static var pickAt: CFTimeInterval?
}

/// Watches the main thread for the gaps a person feels.
///
/// Every measurement of the theme change so far has been taken on the work
/// itself - the handler, the forced draw - and all of them are fast. A gap
/// between them is invisible from inside a handler, because a handler cannot
/// run while the thread is blocked. A timer that expects to run five times a
/// second can see it: it records the difference between when it was due and
/// when it was allowed to run.
///
/// It costs one timer and one comparison per tick, and it writes a line only
/// when a frame was actually late.
@MainActor
final class MainThreadHeartbeat {
    private var timer: DispatchSourceTimer?
    private var last = CACurrentMediaTime()
    private var isStarted = false
    private var isAppActive = false
    private var isHUDActive = false
    private var isSleeping = false
    nonisolated(unsafe) private var sleepObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var appObservers: [NSObjectProtocol] = []
    /// The interval the timer asks for, in seconds.
    private let interval: TimeInterval
    /// The gap at which a person notices the app stopped answering, in
    /// milliseconds.
    private let threshold: Double

    init(interval: TimeInterval = 0.05, threshold: Double = 150) {
        self.interval = interval
        self.threshold = threshold
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        isSleeping = false
        isAppActive = NSApp.isActive
        let sleepCenter = NSWorkspace.shared.notificationCenter
        let sleepNames: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
        ]
        for name in sleepNames {
            sleepObservers.append(sleepCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSleeping = true
                    self?.reconcileTimer()
                }
            })
        }
        let wakeNames: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification,
        ]
        for name in wakeNames {
            sleepObservers.append(sleepCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSleeping = false
                    self?.reconcileTimer()
                }
            })
        }
        let appCenter = NotificationCenter.default
        appObservers.append(appCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAppActive = true
                self?.reconcileTimer()
            }
        })
        appObservers.append(appCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAppActive = false
                self?.reconcileTimer()
            }
        })
        reconcileTimer()
    }

    func setHUDActive(_ active: Bool) {
        guard isHUDActive != active else { return }
        isHUDActive = active
        reconcileTimer()
    }

    private func reconcileTimer() {
        let shouldRun = isStarted && !isSleeping && (isAppActive || isHUDActive)
        if shouldRun {
            guard timer == nil else { return }
            last = CACurrentMediaTime()
            // The timer starts with each take, where a stall matters most, so
            // the first stall needs a reading to measure from.
            lastExecution = ExecutionSample.read()
            lastVisualizerPresented = VisualizerPresenterStatistics.presentedFrames
            lastVisualizerDriving = VisualizerPresenterStatistics.isDrivingTake
            let source = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            let nanos = max(1_000_000, Int((interval * 1_000_000_000).rounded()))
            source.schedule(
                deadline: .now() + .nanoseconds(nanos),
                repeating: .nanoseconds(nanos),
                leeway: .milliseconds(0)
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.tick()
                }
            }
            source.resume()
            self.timer = source
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    deinit {
        timer?.cancel()
        let sleepCenter = NSWorkspace.shared.notificationCenter
        for observer in sleepObservers {
            sleepCenter.removeObserver(observer)
        }
        let appCenter = NotificationCenter.default
        for observer in appObservers {
            appCenter.removeObserver(observer)
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        let sleepCenter = NSWorkspace.shared.notificationCenter
        for observer in sleepObservers {
            sleepCenter.removeObserver(observer)
        }
        sleepObservers.removeAll()
        let appCenter = NotificationCenter.default
        for observer in appObservers {
            appCenter.removeObserver(observer)
        }
        appObservers.removeAll()
        isStarted = false
        isAppActive = false
        isHUDActive = false
        isSleeping = false
    }

    private func tick() {
        tick(at: CACurrentMediaTime())
    }

    /// Measures the gap since the previous tick and writes a line when it was
    /// long enough to notice.
    ///
    /// While the visualizer's own thread draws the take, the line also says
    /// how many of its frames reached the screen while this thread was away,
    /// from the process's count at both ends of the gap.
    ///
    /// - Parameter now: the tick's time, on the media clock.
    private func tick(at now: CFTimeInterval) {
        let visualizerPresented = VisualizerPresenterStatistics.presentedFrames
        let driving = VisualizerPresenterStatistics.isDrivingTake
        let milliseconds = (now - last) * 1000
        last = now
        let execution = ExecutionSample.read()
        let presentedAtStart = lastVisualizerPresented
        let drivingAtStart = lastVisualizerDriving
        defer {
            lastExecution = execution
            lastVisualizerPresented = visualizerPresented
            lastVisualizerDriving = driving
        }
        guard !isSleeping, milliseconds > threshold else { return }
        var fields: [String: LogValue] = ["ms": .double(milliseconds)]
        if driving || drivingAtStart {
            fields["visualizer_presented"] = .int(max(0, visualizerPresented - presentedAtStart))
        }
        if let start = lastExecution, let execution {
            fields.merge(ExecutionDelta(from: start, to: execution).fields) { $1 }
        }
        Log.shared.warn("thread.stall", fields)
    }

    #if DEBUG
    /// Runs one tick at a time of the test's choosing.
    func debugTick(at now: CFTimeInterval) {
        tick(at: now)
    }
    #endif

    /// The reading taken at the previous tick, so a stall carries what the main
    /// thread and the process did while it lasted.
    private var lastExecution: ExecutionSample?
    /// The visualizer frames on screen at the previous tick.
    private var lastVisualizerPresented = VisualizerPresenterStatistics.presentedFrames
    /// Whether the visualizer's thread drew the take at the previous tick.
    private var lastVisualizerDriving = false
}

/// How long a press waited before this app was told about it.
///
/// Every measurement of the theme change starts when the press reaches a view,
/// and all of them say sixty milliseconds. If the app were asleep, or its event
/// loop busy, the waiting would happen *before* that, where no handler can see
/// it. An event carries the instant it happened, so the age of the event at
/// delivery is the number that has been missing.
@MainActor
final class InputLatency {
    private var monitor: Any?
    /// The last gap written, so a stream of events cannot fill the log.
    private var lastReport = 0.0
    /// The gap worth a line, in milliseconds.
    private let threshold: Double

    init(threshold: Double = 60) {
        self.threshold = threshold
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
            MainActor.assumeIsolated {
                self.record(event)
            }
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }

    private func record(_ event: NSEvent) {
        let age = (CACurrentMediaTime() - event.timestamp) * 1000
        guard age > threshold, event.timestamp > lastReport else { return }
        lastReport = event.timestamp
        Log.shared.warn("input.delay", [
            "ms": .double(age),
            "kind": .string(event.type == .keyDown ? "key" : "click"),
        ])
    }
}

/// Logs every display frame Dot's main thread missed while Dot was on screen.
///
/// Every animation Dot draws (the HUD, the Settings swatches, About, the
/// welcome tour, scrolling on the legacy path) is driven from the main thread,
/// so a display link on the main run loop is late by exactly the frames those
/// animations missed. The link runs in the common modes, so it keeps firing
/// while a scroll gesture is tracking, and only while Dot is frontmost or the
/// HUD is rendering. Each late callback writes one `frame.drop` line with the
/// frames missed and the animation sources that were active. A frame the
/// render server drops after the main thread delivered it on time is not seen.
///
/// The line also says what filled the gap: the main thread's CPU time over it,
/// the process's page faults, page-ins and wait for a core (see
/// ``ExecutionSample``), and which changes of the island landed in it, so a
/// drop Dot caused can be told from one the machine caused. A long block can
/// also write a `thread.stall`, measured between heartbeat ticks instead of
/// frames: the two lines describe overlapping time and are not to be added.
@MainActor
final class FrameDropMonitor: NSObject {
    static let shared = FrameDropMonitor()

    struct Hitch: Equatable {
        let dropped: Int
        let gapMS: Double
        let frameMS: Double
    }

    /// The frames missed between two display link callbacks, or nil when the
    /// second callback came on the next frame.
    ///
    /// A gap up to one and a half frames is jitter in callback delivery, not a
    /// missed frame.
    nonisolated static func hitch(
        previous: CFTimeInterval,
        current: CFTimeInterval,
        frameDuration: CFTimeInterval
    ) -> Hitch? {
        guard frameDuration > 0, current > previous else { return nil }
        let gap = current - previous
        guard gap > frameDuration * 1.5 else { return nil }
        let dropped = max(1, Int((gap / frameDuration).rounded()) - 1)
        return Hitch(dropped: dropped, gapMS: gap * 1000, frameMS: frameDuration * 1000)
    }

    /// Lines written per minute before further hitches are only counted, so a
    /// machine that is overloaded for an hour cannot fill the log.
    static let linesPerMinute = 240

    private(set) var totalDroppedFrames = 0
    private(set) var totalHitches = 0
    private var sources: [String: Int] = [:]
    private var link: CADisplayLink?
    private weak var linkScreen: NSScreen?
    private var linkFollowsHUD = false
    /// The display the HUD panel is on; while the HUD renders, its own
    /// display's clock decides what counts as a missed frame.
    var hudScreen: @MainActor () -> NSScreen? = { nil }
    private var lastTimestamp: CFTimeInterval?
    private var lastExecution: ExecutionSample?
    /// The visualizer frames on screen at the previous callback.
    private var lastVisualizerPresented: Int?
    private var lastVisualizerDriving = false
    /// The changes of the island since the previous callback.
    private var gapEvents: Set<String> = []
    private var isStarted = false
    private var isAppActive = false
    private var isHUDActive = false
    private var isSleeping = false
    private var budgetWindowStart: CFTimeInterval = 0
    private var linesInWindow = 0
    private var suppressedHitches = 0
    private var suppressedFrames = 0
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// Marks an animation as running, for the `sources` field of a drop.
    func begin(_ source: String) {
        sources[source, default: 0] += 1
    }

    func end(_ source: String) {
        guard let count = sources[source] else { return }
        sources[source] = count > 1 ? count - 1 : nil
    }

    /// Notes a change that lands between two frames, for the `events` field of
    /// a drop: new live text, a new card size, a new mode, a placement.
    func mark(_ event: String) {
        gapEvents.insert(event)
    }

    var sourceLabel: String {
        var names = Set(sources.keys)
        if isHUDActive { names.insert("hud") }
        if DotScrollInteraction.isLiveScrolling { names.insert("scroll") }
        return names.isEmpty ? "idle" : names.sorted().joined(separator: ",")
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        isAppActive = NSApplication.shared.isActive
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            observe(workspace, name) { $0.isSleeping = true }
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            observe(workspace, name) { $0.isSleeping = false }
        }
        let app = NotificationCenter.default
        observe(app, NSApplication.didBecomeActiveNotification) { $0.isAppActive = true }
        observe(app, NSApplication.didResignActiveNotification) { $0.isAppActive = false }
        observe(app, NSWindow.didBecomeKeyNotification) { _ in }
        observe(app, NSWindow.didChangeScreenNotification) { _ in }
        observe(app, NSApplication.didChangeScreenParametersNotification) { $0.restartLink() }
        reconcile()
    }

    func setHUDActive(_ active: Bool) {
        guard isHUDActive != active else { return }
        isHUDActive = active
        reconcile()
    }

    func stop() {
        for (center, token) in observers {
            center.removeObserver(token)
        }
        observers.removeAll()
        isStarted = false
        reconcile()
    }

    /// Counts a hitch and writes its line, within the per-minute budget.
    ///
    /// - Parameters:
    ///   - now: the frame's timestamp, on the media clock.
    ///   - execution: what the main thread and the process did over the gap.
    ///   - events: the changes of the island that landed in the gap.
    ///   - visualizerPresented: how many visualizer frames reached the screen
    ///     over the gap, drawn on the visualizer's own thread, or `nil` when
    ///     that thread was not drawing the take.
    func record(
        _ hitch: Hitch,
        at now: CFTimeInterval,
        execution: ExecutionDelta? = nil,
        events: Set<String> = [],
        visualizerPresented: Int? = nil
    ) {
        totalHitches += 1
        totalDroppedFrames += hitch.dropped
        #if DEBUG
        if debugHitches.count >= 512 { debugHitches.removeFirst() }
        debugHitches.append(DebugHitch(gapMS: hitch.gapMS, execution: execution, events: events))
        #endif
        if now - budgetWindowStart >= 60 {
            if suppressedHitches > 0 {
                Log.shared.warn("frame.drop.suppressed", [
                    "hitches": .int(suppressedHitches),
                    "dropped": .int(suppressedFrames),
                ])
            }
            budgetWindowStart = now
            linesInWindow = 0
            suppressedHitches = 0
            suppressedFrames = 0
        }
        guard linesInWindow < Self.linesPerMinute else {
            suppressedHitches += 1
            suppressedFrames += hitch.dropped
            return
        }
        linesInWindow += 1
        var fields: [String: LogValue] = [
            "dropped": .int(hitch.dropped),
            "gap_ms": .double((hitch.gapMS * 10).rounded() / 10),
            "frame_ms": .double((hitch.frameMS * 10).rounded() / 10),
            "display_hz": .int(hitch.frameMS > 0 ? Int((1000 / hitch.frameMS).rounded()) : 0),
            "sources": .string(sourceLabel),
            "window": .string(Self.windowLabel(NSApplication.shared.keyWindow)),
            "clock": .string(linkFollowsHUD ? "hud-display" : "key-display"),
        ]
        if let visualizerPresented {
            fields["visualizer_presented"] = .int(visualizerPresented)
        }
        if let execution {
            fields.merge(execution.fields) { $1 }
        }
        if !events.isEmpty {
            fields["events"] = .string(events.sorted().joined(separator: ","))
        }
        Log.shared.warn("frame.drop", fields)
    }

    private static func windowLabel(_ window: NSWindow?) -> String {
        guard let window else { return "none" }
        let title = window.title
        return title.isEmpty ? String(describing: type(of: window)) : title
    }

    private func observe(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        _ change: @escaping @MainActor (FrameDropMonitor) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                change(self)
                self.reconcile()
            }
        }
        observers.append((center, token))
    }

    private func restartLink() {
        link?.invalidate()
        link = nil
        lastTimestamp = nil
        lastExecution = nil
        lastVisualizerPresented = nil
        lastVisualizerDriving = false
        gapEvents.removeAll()
    }

    private func reconcile() {
        let shouldRun = isStarted && !isSleeping && (isAppActive || isHUDActive)
        let hud = isHUDActive ? hudScreen() : nil
        let screen = hud ?? NSApplication.shared.keyWindow?.screen ?? NSScreen.main
        guard shouldRun, let screen else {
            restartLink()
            return
        }
        linkFollowsHUD = hud != nil
        if link != nil, linkScreen === screen { return }
        restartLink()
        let next = screen.displayLink(target: self, selector: #selector(linkFired(_:)))
        next.add(to: .main, forMode: .common)
        link = next
        linkScreen = screen
    }

    @objc private func linkFired(_ link: CADisplayLink) {
        #if DEBUG
        debugCallbacks += 1
        #endif
        frameFired(timestamp: link.timestamp, frameDuration: link.duration)
    }

    private func frameFired(timestamp: CFTimeInterval, frameDuration: CFTimeInterval) {
        let execution = ExecutionSample.read()
        let presented = VisualizerPresenterStatistics.presentedFrames
        let driving = VisualizerPresenterStatistics.isDrivingTake
        let presentedAtStart = lastVisualizerPresented
        let drivingAtStart = lastVisualizerDriving
        let events = gapEvents
        gapEvents = []
        defer {
            lastTimestamp = timestamp
            lastExecution = execution
            lastVisualizerPresented = presented
            lastVisualizerDriving = driving
        }
        guard let previous = lastTimestamp,
              let hitch = Self.hitch(previous: previous, current: timestamp, frameDuration: frameDuration)
        else { return }
        let delta = lastExecution.flatMap { start in
            execution.map { ExecutionDelta(from: start, to: $0) }
        }
        record(
            hitch,
            at: timestamp,
            execution: delta,
            events: events,
            visualizerPresented: driving || drivingAtStart
                ? presentedAtStart.map { max(0, presented - $0) } ?? 0
                : nil
        )
    }

    #if DEBUG
    struct DebugHitch {
        let gapMS: Double
        let execution: ExecutionDelta?
        let events: Set<String>
    }

    private(set) var debugCallbacks = 0
    /// Every hitch counted since the last reset, with what filled its gap.
    private(set) var debugHitches: [DebugHitch] = []
    var debugIsLinked: Bool { link != nil }
    var debugLinesInWindow: Int { linesInWindow }
    var debugSuppressedHitches: Int { suppressedHitches }
    var debugPendingEvents: Set<String> { gapEvents }

    /// Runs the display link's callback at a time of the test's choosing.
    func debugFrameFired(timestamp: CFTimeInterval, frameDuration: CFTimeInterval) {
        frameFired(timestamp: timestamp, frameDuration: frameDuration)
    }

    func debugReset() {
        stop()
        sources.removeAll()
        gapEvents.removeAll()
        debugHitches.removeAll()
        totalDroppedFrames = 0
        totalHitches = 0
        debugCallbacks = 0
        budgetWindowStart = 0
        linesInWindow = 0
        suppressedHitches = 0
        suppressedFrames = 0
        isAppActive = false
        isHUDActive = false
        isSleeping = false
    }
    #endif
}
