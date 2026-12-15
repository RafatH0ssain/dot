import Foundation
import Observation

/// The one monotonic timebase the About plate uses.
///
/// Seconds since boot, in milliseconds. Every anchor, deadline and frame time
/// is on this scale; a wall-clock adjustment or a daylight-saving change cannot
/// move the entrance or a spring. A hosted test injects its own reader.
enum AboutTimebase {
    /// The production reading, in milliseconds.
    nonisolated static func now() -> Double {
        ProcessInfo.processInfo.systemUptime * 1000
    }
}

/// Cancels one scheduled wake.
///
/// The scheduler owns the timer; the token is only a handle the pause loop can
/// drop when the deadline it was waiting for has moved.
@MainActor
final class AboutWakeToken {
    var onCancel: (() -> Void)?
}

/// Schedules one wake after a delay.
///
/// The production scheduler is a main-run-loop timer; a test supplies a manual
/// one so the pause loop can be driven without sleeping or a display link.
@MainActor
protocol AboutWakeScheduling: AnyObject {
    func wake(
        afterMilliseconds milliseconds: Double,
        _ fire: @escaping @MainActor () -> Void
    ) -> AboutWakeToken

    func cancel(_ token: AboutWakeToken)
}

/// The main-run-loop timer the page uses outside tests.
@MainActor
final class AboutTimerWakeScheduler: AboutWakeScheduling {
    func wake(
        afterMilliseconds milliseconds: Double,
        _ fire: @escaping @MainActor () -> Void
    ) -> AboutWakeToken {
        let token = AboutWakeToken()
        let interval = max(0, milliseconds / 1000)
        let timer = Timer(timeInterval: interval, repeats: false) { _ in
            MainActor.assumeIsolated { fire() }
        }
        // Common mode keeps the wake on time while a scroll or a tracking
        // drag holds the run loop in its event-tracking mode.
        RunLoop.main.add(timer, forMode: .common)
        token.onCancel = { timer.invalidate() }
        return token
    }

    func cancel(_ token: AboutWakeToken) {
        token.onCancel?()
        token.onCancel = nil
    }
}

/// The one task that pauses the matrix leaf.
///
/// It sleeps until the clock's current deadline, wakes, re-reads the clock and
/// only pauses when `AboutMotionClock.isSettled` agrees. Events replace the
/// stored clock and deadline; a later deadline leaves the sleep alone, an
/// earlier one wakes the same task, and a pointer move never creates a task.
@MainActor
final class AboutPauseLoop {
    private let now: @MainActor @Sendable () -> Double
    private let scheduler: AboutWakeScheduling
    private var clock = AboutMotionClock()
    private var deadline: Double?
    private var task: Task<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?
    private var token: AboutWakeToken?
    private var scheduledAt: Double?
    private var pendingWake = false

    private(set) var taskCount = 0
    private(set) var paused = true
    var onPaused: (@MainActor (Bool) -> Void)?

    init(
        now: @escaping @MainActor @Sendable () -> Double,
        scheduler: AboutWakeScheduling
    ) {
        self.now = now
        self.scheduler = scheduler
    }

    /// Replaces the clock and deadline, waking the loop only for an earlier
    /// deadline or when it is parked.
    func update(clock: AboutMotionClock, deadline: Double?) {
        self.clock = clock
        self.deadline = deadline
        guard task != nil else {
            start()
            return
        }
        if paused {
            wake()
            return
        }
        guard let deadline else {
            wake()
            return
        }
        if let scheduledAt, deadline >= scheduledAt { return }
        wake()
    }

    /// Stops the loop. A later `update` starts a new one.
    func cancel() {
        task?.cancel()
        wake()
        task = nil
    }

    private func start() {
        guard task == nil else { return }
        taskCount += 1
        task = Task { @MainActor [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        while !Task.isCancelled {
            let time = now()
            if clock.isSettled(at: time) {
                setPaused(true)
                await park()
            } else {
                setPaused(false)
                let next = clock.settleDeadline() ?? (time + 1)
                await sleep(until: max(next, time + 0.001))
            }
        }
    }

    private func sleep(until time: Double) async {
        await withCheckedContinuation { continuation in
            if pendingWake {
                pendingWake = false
                continuation.resume()
                return
            }
            self.continuation = continuation
            scheduledAt = time
            let delay = max(0, time - now())
            let newToken = scheduler.wake(afterMilliseconds: delay) { [weak self] in
                self?.wake()
            }
            if self.continuation == nil {
                // A scheduler that fired synchronously already consumed the
                // continuation; do not leave a second wake behind.
                scheduler.cancel(newToken)
            } else {
                token = newToken
            }
        }
        scheduledAt = nil
    }

    private func park() async {
        await withCheckedContinuation { continuation in
            if pendingWake {
                pendingWake = false
                continuation.resume()
                return
            }
            self.continuation = continuation
            scheduledAt = nil
        }
    }

    private func wake() {
        pendingWake = true
        if let token {
            scheduler.cancel(token)
            self.token = nil
        }
        guard let continuation else { return }
        self.continuation = nil
        pendingWake = false
        continuation.resume()
    }

    private func setPaused(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        onPaused?(value)
    }
}

/// The one store the About plate's motion state lives in.
///
/// Every event writes here and nowhere else: a tracking move, an exit, a
/// focus change, the update check's start and result, the entrance and the
/// Reduce Motion answer. The page's body never reads these values; only the
/// leaves that draw them observe the store. A page body therefore stays put
/// while the pointer moves, and a pointer move runs no SwiftUI layout for the
/// page.
///
/// The store owns the pause loop and the entrance's end. Both wait on the
/// injected scheduler, so a hosted test drives them by moving its clock and
/// firing the scheduler rather than by sleeping.
@Observable
@MainActor
final class AboutMotionStore {
    let now: @MainActor @Sendable () -> Double
    private let scheduler: AboutWakeScheduling

    /// The millisecond the entrance's first sampled frame stamped, or `nil`
    /// while the entrance is pending or settled.
    ///
    /// The epoch is not observed. The root stamps it inside the first frame it
    /// evaluates and reads it back in the same evaluation; no view needs to be
    /// invalidated by the write. `entranceRunning` is the observed start and
    /// end signal.
    @ObservationIgnored private var entranceEpoch: Double?
    var entranceStartedAt: Double? { entranceEpoch }
    /// Whether the entrance is still drawing.
    private(set) var entranceRunning = false
    private(set) var pointer: AboutPointerTimeline?
    private(set) var update: AboutUpdateTimeline = .idle
    private(set) var focus: AboutFocusTarget?
    private(set) var ripples: [AboutRippleAnchor] = []
    /// The corner disc while it keeps the pointer company or returns home.
    /// It is dropped once the return has parked the disc in its corner.
    private(set) var companion: AboutCompanionTimeline? {
        didSet {
            let away = companion != nil
            if companionAway != away { companionAway = away }
        }
    }
    /// Whether the disc is out of its corner or on its way back. It changes
    /// only when the disc leaves and when it parks, so a view that needs to
    /// know whether the disc is parked is not invalidated by every move.
    private(set) var companionAway = false
    /// Whether the person asked for stillness. Writing it settles the entrance
    /// and drops the pointer.
    private(set) var reduceMotion = false
    /// Whether the person asked the system for more contrast. The disc then
    /// stays in its corner, as it does with Reduce Motion.
    private(set) var increaseContrast = false
    /// The plate's size, reported by the tracking view with each event. The
    /// disc's corner is measured from it; a resize while the disc is out
    /// moves its home, and a returning disc retargets to the new corner.
    @ObservationIgnored var plateSize = AboutMotion.Plate.referenceSize {
        didSet {
            if plateSize != oldValue { rehomeCompanion() }
        }
    }
    @ObservationIgnored private var companionToken: AboutWakeToken?
    /// Whether the pause loop has found every effect still.
    private(set) var paused = true
    /// Bumped on every event. The matrix leaf observes it so a move, a result
    /// or a focus change redraws the leaf even when a `TimelineView` is not
    /// re-evaluating its content.
    private(set) var revision = 0
    /// The pause loop, exposed so a probe can read its task count.
    private(set) var loop: AboutPauseLoop?

    /// Reports a pause-state change to a probe.
    var onPaused: (@MainActor (Bool) -> Void)?
    /// Reports an entrance change to a probe.
    var onEntranceChanged: (@MainActor (Double?, Bool) -> Void)?

    /// A row-hover point, kept off the page's state so a move within a row
    /// does not invalidate the page.
    @ObservationIgnored var lastHoverPoint: CGPoint?

    @ObservationIgnored private var attached = false
    @ObservationIgnored private var entranceFinished = false
    @ObservationIgnored private var entranceToken: AboutWakeToken?
    /// The last frame reading, shared by every leaf drawn in the same frame.
    @ObservationIgnored private var frameReading: Double?
    /// Each About row's icon, in row order. Every icon is observed only by
    /// its own leaf.
    @ObservationIgnored let iconStates: [AboutIconState] = AboutRowIcon.allCases.map { AboutIconState(icon: $0) }
    @ObservationIgnored private var scrollObserver: UUID?
    /// The scheduler the icons' dwell and end wait on.
    var iconScheduler: AboutWakeScheduling { scheduler }

    init(
        now: @escaping @MainActor @Sendable () -> Double,
        scheduler: AboutWakeScheduling
    ) {
        self.now = now
        self.scheduler = scheduler
    }

    /// The frame input at `time`, built from the one set of anchors.
    func input(at time: Double) -> AboutMotionInput {
        clock.input(at: time)
    }

    /// How close two readings must be to belong to the same frame, in ms.
    ///
    /// Half a 120 Hz frame: every leaf a frame redraws is evaluated within
    /// microseconds of the first, and two frames are at least 8.3 ms apart.
    static let frameWindow: Double = 4

    /// One reading of the monotonic clock per frame.
    ///
    /// Every drawing leaf that ticks asks here: the matrix, the disc, the
    /// ripples, the checking rim and the row icons. The first leaf drawn in
    /// a frame takes the reading and the others are handed the same value, so
    /// the disc and the hole the matrix cuts for it can never be drawn at two
    /// different instants. The clock itself is always read, so a hosted
    /// test's observable clock still subscribes the leaf that asks.
    func frameNow() -> Double {
        let reading = now()
        if let frameReading, abs(reading - frameReading) < Self.frameWindow {
            return frameReading
        }
        frameReading = reading
        return reading
    }

    /// The entrance-only frame at `time`.
    ///
    /// It reads the entrance anchors and the Reduce Motion answer and nothing
    /// else, so a content group or a row that consumes it cannot be
    /// invalidated by a pointer move, an update result or a focus change.
    func entranceInput(at time: Double) -> AboutMotionInput {
        AboutMotionInput(
            entranceElapsed: entranceRunning
                ? entranceEpoch.map { max(0, time - $0) }
                : nil,
            reduceMotion: reduceMotion
        )
    }

    /// Stamps the entrance epoch at the first frame the root actually samples.
    ///
    /// Attaching only marks the entrance as requested. The first root
    /// evaluation supplies its frame time, so that frame is exactly t = 0 and
    /// paints the start pose even if the window took time to present. The
    /// write is outside observation; the frame that stamps also reads the
    /// epoch immediately. The pause loop stays parked while the root clock
    /// drives the entrance and is updated when the entrance settles.
    func stampEntrance(at time: Double) {
        guard entranceRunning, entranceEpoch == nil else { return }
        entranceEpoch = time
        cancelEntranceToken()
        entranceToken = scheduler.wake(
            afterMilliseconds: AboutMotion.Matrix.settleAfter
        ) { [weak self] in
            self?.settleEntrance()
        }
        onEntranceChanged?(time, true)
    }

    /// The event-anchored clock the model reads.
    var clock: AboutMotionClock {
        AboutMotionClock(
            entranceStartedAt: entranceRunning ? entranceEpoch : nil,
            pointer: pointer,
            update: update,
            focus: focus,
            ripples: ripples,
            reduceMotion: reduceMotion,
            companion: companion
        )
    }

    /// Whether the pointer currently has a patch to draw. An exit reports
    /// false at once; the fade itself is still on the clock until it ends.
    var pointerIsActive: Bool {
        pointer.map { $0.amplitudeTo > 0 } ?? false
    }

    // MARK: Attach and detach

    /// Starts the loop if it is not running and, on a first attach, the
    /// entrance. Reattaching the same page reuses the store and never replays
    /// an entrance that already ran.
    func attach() {
        guard !attached else {
            syncLoop()
            return
        }
        attached = true
        scrollObserver = DotScrollInteraction.addObserver { [weak self] scrolling in
            guard scrolling else { return }
            MainActor.assumeIsolated { self?.leaveAllIcons() }
        }
        startLoop()
        beginEntranceIfNeeded()
        syncLoop()
    }

    /// Stops the loop and drops everything a detached host must not keep.
    func detach() {
        guard attached else { return }
        attached = false
        if let scrollObserver {
            DotScrollInteraction.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        stopAllIcons()
        loop?.cancel()
        loop = nil
        cancelEntranceToken()
        entranceEpoch = nil
        entranceRunning = false
        entranceFinished = true
        pointer = nil
        companion = nil
        ripples.removeAll()
        bump()
        onEntranceChanged?(nil, false)
        setPaused(true)
    }

    private func startLoop() {
        guard loop == nil else { return }
        let loop = AboutPauseLoop(now: now, scheduler: scheduler)
        loop.onPaused = { [weak self] value in self?.setPaused(value) }
        self.loop = loop
        loop.update(clock: clock, deadline: clock.settleDeadline())
    }

    private func syncLoop() {
        guard attached, let loop else { return }
        loop.update(clock: clock, deadline: clock.settleDeadline())
    }

    private func setPaused(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        onPaused?(value)
    }

    // MARK: Entrance

    private func beginEntranceIfNeeded() {
        guard !reduceMotion, !entranceFinished else { return }
        let time = now()
        if let last = AboutEntranceGate.lastStartedAt,
           time - last < AboutEntranceGate.minimumGap {
            entranceFinished = true
            return
        }
        entranceEpoch = nil
        entranceRunning = true
        AboutEntranceGate.lastStartedAt = time
        bump()
        onEntranceChanged?(nil, true)
    }

    private func cancelEntranceToken() {
        if let entranceToken {
            scheduler.cancel(entranceToken)
            self.entranceToken = nil
        }
    }

    /// Settles the entrance now: no offset, no dim, no clock. Used by its own
    /// end, by a press or a key, and by Reduce Motion.
    func settleEntrance() {
        cancelEntranceToken()
        guard entranceRunning || entranceEpoch != nil else {
            entranceFinished = true
            return
        }
        entranceEpoch = nil
        entranceRunning = false
        entranceFinished = true
        bump()
        onEntranceChanged?(nil, false)
        syncLoop()
    }

    /// The page's press, key and action path.
    func finishEntrance() {
        guard !entranceFinished || entranceRunning else { return }
        settleEntrance()
    }

    // MARK: Events

    func setReduceMotion(_ value: Bool) {
        guard reduceMotion != value else { return }
        reduceMotion = value
        if value {
            pointer = nil
            companion = nil
            ripples.removeAll()
            settleEntrance()
            stopAllIcons()
        }
        bump()
        syncLoop()
    }

    /// Increase Contrast keeps the disc in its corner: a disc away from home
    /// is parked at once, and later moves leave it there.
    func setIncreaseContrast(_ value: Bool) {
        guard increaseContrast != value else { return }
        increaseContrast = value
        if value { companion = nil }
        bump()
        syncLoop()
    }

    /// Whether the disc may leave its corner.
    var companionAllowed: Bool { !reduceMotion && !increaseContrast }

    func setFocus(_ target: AboutFocusTarget?) {
        guard focus != target else { return }
        focus = target
        if target != nil { pointer = nil }
        bump()
        syncLoop()
    }

    func movePointer(_ point: CGPoint, at time: Double) {
        guard !reduceMotion else { return }
        if let current = pointer {
            if current.amplitudeTo == 0,
               time >= current.amplitudeTime + AboutPointerTimeline.fadeDuration {
                pointer = AboutPointerTimeline(point: point, at: time)
            } else {
                var next = current
                next.retarget(to: point, at: time)
                pointer = next
            }
        } else {
            pointer = AboutPointerTimeline(point: point, at: time)
        }
        moveCompanion(to: point, at: time)
        bump()
        syncLoop()
    }

    func exitPointer(at time: Double) {
        let homeward = sendCompanionHome(at: time)
        guard var current = pointer, current.amplitudeTo > 0 else {
            if homeward {
                bump()
                syncLoop()
            }
            return
        }
        current.exit(at: time)
        pointer = current
        bump()
        syncLoop()
    }

    /// The disc's corner centre on the plate the tracking view last reported.
    var companionHome: CGPoint {
        AboutMotion.Plate.discCentre(plateSize: plateSize)
    }

    /// Departs from the corner, or retargets from the presented state.
    private func moveCompanion(to point: CGPoint, at time: Double) {
        guard companionAllowed else { return }
        if var current = companion {
            current.home = companionHome
            current.follow(point, at: time)
            companion = current
        } else {
            companion = AboutCompanionTimeline(home: companionHome, toward: point, at: time)
        }
        scheduleCompanionPark()
    }

    /// Starts the return home. Answers whether anything changed.
    private func sendCompanionHome(at time: Double) -> Bool {
        guard var current = companion, current.phase != .returning else { return false }
        current.home = companionHome
        current.returnHome(at: time)
        companion = current
        scheduleCompanionPark()
        return true
    }

    /// Moves a disc that is out to the current corner. A returning disc
    /// retargets from its presented position and velocity, so it bends
    /// toward the new corner instead of jumping there once parked.
    private func rehomeCompanion() {
        guard var current = companion else { return }
        let home = companionHome
        guard current.home != home else { return }
        current.home = home
        if current.phase == .returning {
            current.returnHome(at: now())
        }
        companion = current
        scheduleCompanionPark()
        bump()
        syncLoop()
    }

    /// Wakes at the return's deadline to drop the parked disc, so the
    /// companion leaf leaves the tree and nothing ticks for it.
    private func scheduleCompanionPark() {
        if let companionToken {
            scheduler.cancel(companionToken)
            self.companionToken = nil
        }
        guard let current = companion, current.phase == .returning else { return }
        let delay = max(0, current.settleDeadline() - now())
        companionToken = scheduler.wake(afterMilliseconds: delay) { [weak self] in
            self?.parkCompanion()
        }
    }

    private func parkCompanion() {
        companionToken = nil
        guard let current = companion, current.phase == .returning else { return }
        guard current.isParked(at: now()) else {
            scheduleCompanionPark()
            return
        }
        companion = nil
        bump()
        syncLoop()
    }

    func beginCheck(at time: Double) {
        update = .checking(startedAt: time)
        bump()
        syncLoop()
    }

    /// The checking elapsed at `time`, if a check is in flight.
    func checkingElapsed(at time: Double) -> Double? {
        guard case .checking(let startedAt) = update else { return nil }
        return max(0, time - startedAt)
    }

    func finishCheck(_ timeline: AboutUpdateTimeline) {
        update = timeline
        bump()
        syncLoop()
    }

    /// Launches a click ripple from `point` at `time`. The oldest of more
    /// than ``AboutMotion/Matrix/maxRipples`` live ripples is dropped.
    func emitRipple(at point: CGPoint, at time: Double) {
        guard !reduceMotion else { return }
        ripples.removeAll { time - $0.startedAt >= AboutMotion.Matrix.rippleDuration || time < $0.startedAt }
        ripples.append(AboutRippleAnchor(origin: point, startedAt: time))
        if ripples.count > AboutMotion.Matrix.maxRipples {
            ripples.removeFirst(ripples.count - AboutMotion.Matrix.maxRipples)
        }
        bump()
        syncLoop()
    }

    private func bump() {
        revision &+= 1
    }
}
