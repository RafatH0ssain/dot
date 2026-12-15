import AppKit
import DotCore
import Foundation
import Observation
import QuartzCore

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
    // The anchors below are not observed: a move, a click or a wake sample
    // writes them without invalidating any view. The shared tick redraws the
    // plate at the next frame; while the clock is parked, `revision` does.
    @ObservationIgnored private(set) var pointer: AboutPointerTimeline? { didSet { inputVersion &+= 1 } }
    @ObservationIgnored private(set) var update: AboutUpdateTimeline = .idle { didSet { inputVersion &+= 1 } }
    @ObservationIgnored private(set) var focus: AboutFocusTarget? { didSet { inputVersion &+= 1 } }
    @ObservationIgnored private(set) var ripples: [AboutRippleAnchor] = [] { didSet { inputVersion &+= 1 } }
    /// The pointer's wake rings that are still spreading.
    @ObservationIgnored private(set) var wake: [AboutWakeAnchor] = [] { didSet { inputVersion &+= 1 } }
    /// Reduce Motion click tints that are still fading.
    @ObservationIgnored private(set) var tints: [AboutTintAnchor] = [] { didSet { inputVersion &+= 1 } }
    /// The corner disc while it keeps the pointer company or returns home.
    /// It is dropped once the return has parked the disc in its corner.
    @ObservationIgnored private(set) var companion: AboutCompanionTimeline? {
        didSet {
            inputVersion &+= 1
            let away = companion != nil
            if companionAway != away { companionAway = away }
        }
    }
    /// Bumped on every anchor write, so the frame snapshot is rebuilt only
    /// when something it reads has changed.
    @ObservationIgnored private var inputVersion = 0
    @ObservationIgnored private var snapshot: (time: Double, version: Int, input: AboutMotionInput)?

    // MARK: The shared tick

    /// Advanced once per display frame while the plate is presented and
    /// something is moving. Every drawing leaf of the plate reads it, so one
    /// write redraws the matrix, the companion and the checking rim together.
    private(set) var tick = 0
    /// Whether the plate is on screen: its view is in a window that is
    /// visible and not occluded, and neither the view nor an ancestor is
    /// hidden. Reported by the plate's own view.
    @ObservationIgnored private(set) var presented = false
    /// The ticker that owns the frame demand callback, so the release of an
    /// older ticker cannot clear a newer ticker's callback.
    @ObservationIgnored private(set) var tickDemandOwner: ObjectIdentifier?
    /// Called when the clock starts or stops needing frames, by the ticker
    /// that claimed the demand.
    @ObservationIgnored private(set) var onTickDemand: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var demanding = false
    /// The current visit's frame statistics.
    @ObservationIgnored private(set) var visit = AboutVisitStatistics()
    /// The display's refresh rate, reported by the plate's view or its
    /// ticker: the screen's rate on a display link and 120 Hz for the timer
    /// fallback.
    @ObservationIgnored var displayHz: Double = 60 {
        didSet { visit.displayHz = displayHz }
    }
    /// Receives each finished visit's log fields. Production writes them to
    /// the log; a test reads them.
    @ObservationIgnored var onVisitEnded: (@MainActor ([String: LogValue]) -> Void)? = { fields in
        Log.shared.info("about.motion", fields)
    }

    /// Whether a row icon's story is playing or settling. The icons draw from
    /// the shared tick rather than a clock of their own, so a story holds the
    /// frame demand while its parts move and gives it back the moment the
    /// last icon is home.
    @ObservationIgnored private(set) var iconDemand = false

    /// Whether the plate needs display frames now: the plate's own clock is
    /// running, or an icon story is moving.
    var wantsTicks: Bool { attached && presented && (!paused || iconDemand) }

    /// An icon's phase changed. The stories hold the frame demand through the
    /// ticker's owner token below, so a story keeps the ticker running even
    /// while the plate's own clock is parked, and lets it stop when it ends.
    func setIconDemand(_ wants: Bool) {
        guard iconDemand != wants else { return }
        iconDemand = wants
        syncTickDemand()
    }

    /// `owner` takes the frame demand callback, replacing any earlier
    /// owner's. The ticker starts itself when the store already wants ticks.
    func claimTickDemand(_ owner: ObjectIdentifier, _ callback: @escaping @MainActor (Bool) -> Void) {
        tickDemandOwner = owner
        onTickDemand = callback
    }

    /// `owner` gives the frame demand callback back. A release from a ticker
    /// that no longer owns the demand changes nothing, so a page rebuilt in
    /// the make-before-dismantle order keeps its new ticker working.
    func releaseTickDemand(_ owner: ObjectIdentifier) {
        guard tickDemandOwner == owner else { return }
        tickDemandOwner = nil
        onTickDemand = nil
    }

    /// The plate's view reports whether it is on screen. `reason` names why a
    /// presented stretch ended and is what the visit's log line carries.
    ///
    /// A plate nobody can see draws nothing: every row icon stops and goes to
    /// rest with it, and its story is not resumed when the page is shown
    /// again. A plate bound again after a dismantle draws its first frame from
    /// the rest timelines the dismantle wrote, which no leaf observes; the
    /// drawing flags the leaves do observe are written on the next main-actor
    /// turn, so nothing observed changes inside the view update that binds
    /// the page. See `dismantleIcons`.
    func setPresented(_ value: Bool, reason: AboutVisitEnd = .detached) {
        guard presented != value else { return }
        presented = value
        if !value {
            stopAllIcons()
            endVisit(reason: reason)
        }
        syncTickDemand()
    }

    /// The plate's view was dismantled with the view graph.
    ///
    /// The presentation ends in this call, through the store's own state, so
    /// the ticker stops with it. The icons go back to rest after the
    /// dismantle returns: see `dismantleIcons`.
    func dismantlePresentation() {
        guard presented else { return }
        presented = false
        dismantleIcons()
        endVisit(reason: .detached)
        syncTickDemand()
    }

    /// One display frame. The statistics read the frame's own time.
    func frameTick() {
        guard wantsTicks else {
            syncTickDemand()
            return
        }
        visit.tick(at: now())
        tick &+= 1
    }

    /// The frame input for this frame, built once and shared by every leaf
    /// drawn in the same frame.
    func frameInput() -> AboutMotionInput {
        let time = frameNow()
        if let snapshot, snapshot.time == time, snapshot.version == inputVersion {
            return snapshot.input
        }
        let input = clock.input(at: time)
        snapshot = (time, inputVersion, input)
        return input
    }

    private func syncTickDemand() {
        let wants = wantsTicks
        if !wants { visit.breakStretch() }
        guard demanding != wants else { return }
        demanding = wants
        onTickDemand?(wants)
    }

    private func endVisit(reason: AboutVisitEnd = .detached) {
        visit.breakStretch()
        if visit.frames > 0 { onVisitEnded?(visit.fields(endReason: reason)) }
        visit = AboutVisitStatistics(displayHz: displayHz)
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
    /// The last raw pointer point and its time, for the deadband, the wake's
    /// path and the velocity the dot leads by.
    @ObservationIgnored private var rawPoint: (point: CGPoint, time: Double)?
    /// The pointer velocity through an 18 ms low-pass, in points per second.
    @ObservationIgnored private var filteredVelocity = CGVector.zero
    /// Path length travelled since the last wake footprint.
    @ObservationIgnored private var wakeTravel: Double = 0
    @ObservationIgnored private var lastWakeAt: Double?
    /// Wakes after the pointer stops to drop the lead, so the dot comes to
    /// rest on the pointer and not ahead of it.
    @ObservationIgnored private var leadToken: AboutWakeToken?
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
    /// The rest a dismantle left the icons, written to their drawing flags on
    /// the next main-actor turn. The timelines were already put back to rest
    /// by the dismantle; the flags, which the icon leaves observe, wait for
    /// the turn, so no observed state changes inside the view update that
    /// dismantles or rebuilds the page. An icon that hears from the pointer
    /// applies the rest first and clears it, so the turn's write finds nothing
    /// of its own to land: it can neither put a hover entered since back to
    /// rest nor draw a rebuilt page at a stale story pose.
    @ObservationIgnored var pendingIconRest: AboutIconRest?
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
            wake: wake,
            tints: tints,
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
    /// an entrance that already ran. A store attached again before a
    /// dismantle's rest has landed draws its icons from rest, whose timelines
    /// the dismantle wrote, and leaves the observed drawing flags to the
    /// dismantle's turn: nothing observed changes inside the view update that
    /// attaches the page.
    func attach() {
        guard !attached else {
            syncLoop()
            return
        }
        attached = true
        defer { syncTickDemand() }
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
        endVisit()
        defer { syncTickDemand() }
        if let scrollObserver {
            DotScrollInteraction.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        dismantleIcons()
        loop?.cancel()
        loop = nil
        cancelEntranceToken()
        entranceEpoch = nil
        entranceRunning = false
        entranceFinished = true
        pointer = nil
        companion = nil
        ripples.removeAll()
        wake.removeAll()
        tints.removeAll()
        resetPointerPath()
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
        syncTickDemand()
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
            wake.removeAll()
            resetPointerPath()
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

    /// Pointer movement smaller than this is noise: it re-anchors nothing.
    static let pointerDeadband: Double = 0.6
    /// The time constant of the pointer velocity's low-pass, in ms.
    static let velocityFilter: Double = 18
    /// How far ahead the dot aims along the filtered velocity, in ms, and the
    /// most that lead may be, in points.
    static let leadTime: Double = 60
    static let leadLimit: Double = 40
    /// A gap this long between moves means the pointer had stopped.
    static let restGap: Double = 100

    func movePointer(_ point: CGPoint, at time: Double) {
        guard !reduceMotion else { return }
        if let raw = rawPoint {
            let distance = hypot(Double(point.x - raw.point.x), Double(point.y - raw.point.y))
            guard distance >= Self.pointerDeadband else { return }
            let dt = time - raw.time
            if dt > 0, dt < Self.restGap {
                let gain = 1 - exp(-dt / Self.velocityFilter)
                let vx = Double(point.x - raw.point.x) / dt * 1000
                let vy = Double(point.y - raw.point.y) / dt * 1000
                filteredVelocity = CGVector(
                    dx: filteredVelocity.dx + (vx - filteredVelocity.dx) * gain,
                    dy: filteredVelocity.dy + (vy - filteredVelocity.dy) * gain
                )
                emitWake(from: raw.point, to: point, from: raw.time, to: time)
            } else {
                filteredVelocity = .zero
                wakeTravel = 0
            }
        }
        rawPoint = (point, time)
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
        moveCompanion(to: ledTarget(point, at: time), at: time)
        scheduleLeadDrop()
        // While the shared tick runs it draws this move at the next frame;
        // only a parked clock needs the revision to redraw.
        if !demanding { bump() }
        syncLoop()
    }

    /// The point the dot aims for: the pointer plus 60 ms of its filtered
    /// velocity, at most 40 points, grown in with the same departure ramp as
    /// the pour so a disc still in its corner is not thrown forward.
    private func ledTarget(_ point: CGPoint, at time: Double) -> CGPoint {
        let lead = CGVector(
            dx: filteredVelocity.dx * Self.leadTime / 1000,
            dy: filteredVelocity.dy * Self.leadTime / 1000
        )
        let length = hypot(Double(lead.dx), Double(lead.dy))
        guard length > 0 else { return point }
        var scale = min(1, Self.leadLimit / length)
        let presented = companion?.sprung(at: time).position ?? companionHome
        let away = hypot(Double(presented.x - companionHome.x), Double(presented.y - companionHome.y))
        scale *= AboutEasing.smoothstep(0, AboutMotion.Companion.shrinkDistance, away)
        return CGPoint(x: point.x + lead.dx * scale, y: point.y + lead.dy * scale)
    }

    /// After the velocity filter has had time to fall, the dot is retargeted
    /// to the raw pointer, so it rests under the pointer.
    private func scheduleLeadDrop() {
        if let leadToken {
            scheduler.cancel(leadToken)
            self.leadToken = nil
        }
        guard companion != nil, filteredVelocity != .zero, let raw = rawPoint else { return }
        let due = raw.time + 3 * Self.velocityFilter
        leadToken = scheduler.wake(afterMilliseconds: max(0, due - now())) { [weak self] in
            self?.dropLead(at: due)
        }
    }

    /// Anchored at the wake's due time rather than whenever the wake ran, so
    /// a late timer cannot hold the lead longer; the timeline is a function of
    /// time and no event has anchored since the last move.
    private func dropLead(at due: Double) {
        leadToken = nil
        guard let raw = rawPoint, var current = companion, current.phase != .returning,
              current.target != raw.point
        else { return }
        filteredVelocity = .zero
        let time = min(now(), max(due, current.anchorTime))
        current.home = companionHome
        current.follow(raw.point, at: time)
        companion = current
        bump()
        syncLoop()
    }

    /// Lays footprints along the segment the pointer just travelled: one every
    /// 18 points of path, no more than 30 a second, and only while it moves
    /// faster than 70 points a second. Each is stamped with the time the
    /// pointer passed that spot, so a slow event rate still leaves an even
    /// trail.
    private func emitWake(from start: CGPoint, to end: CGPoint, from startTime: Double, to endTime: Double) {
        let dx = Double(end.x - start.x)
        let dy = Double(end.y - start.y)
        let length = hypot(dx, dy)
        let dt = endTime - startTime
        guard length > 0, dt > 0 else { return }
        let speed = length / dt * 1000
        guard speed >= AboutMotion.Matrix.wakeMinimumSpeed else {
            wakeTravel = 0
            return
        }
        let direction = CGVector(dx: dx / length, dy: dy / length)
        var along = AboutMotion.Matrix.wakeSpacing - wakeTravel
        while along <= length {
            let fraction = along / length
            let born = startTime + dt * fraction
            if lastWakeAt.map({ born - $0 >= AboutMotion.Matrix.wakeInterval }) ?? true {
                visit.wakeRings += 1
                wake.append(AboutWakeAnchor(
                    centre: CGPoint(x: Double(start.x) + dx * fraction, y: Double(start.y) + dy * fraction),
                    direction: direction,
                    bornAt: born,
                    speed: speed
                ))
                lastWakeAt = born
            }
            along += AboutMotion.Matrix.wakeSpacing
        }
        wakeTravel = length - (along - AboutMotion.Matrix.wakeSpacing)
        wake.removeAll { endTime - $0.bornAt >= AboutMotion.Matrix.wakeLifetime }
        if wake.count > AboutMotion.Matrix.maxWakeSamples {
            wake.removeFirst(wake.count - AboutMotion.Matrix.maxWakeSamples)
        }
    }

    private func resetPointerPath() {
        rawPoint = nil
        filteredVelocity = .zero
        wakeTravel = 0
        lastWakeAt = nil
        if let leadToken {
            scheduler.cancel(leadToken)
            self.leadToken = nil
        }
    }

    func exitPointer(at time: Double) {
        resetPointerPath()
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
        guard !reduceMotion else {
            // Under Reduce Motion a click answers with a still tint that
            // fades where it landed: no ring and no travel.
            tints.removeAll { time - $0.startedAt >= AboutMotion.Matrix.tintDuration || time < $0.startedAt }
            tints.append(AboutTintAnchor(origin: point, startedAt: time))
            if tints.count > AboutMotion.Matrix.maxRipples {
                tints.removeFirst(tints.count - AboutMotion.Matrix.maxRipples)
            }
            bump()
            syncLoop()
            return
        }
        ripples.removeAll { time - $0.startedAt >= AboutMotion.Matrix.rippleDuration || time < $0.startedAt }
        ripples.append(AboutRippleAnchor(origin: point, startedAt: time))
        visit.clicks += 1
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

/// Why a presented stretch of the About plate ended.
enum AboutVisitEnd: String, Sendable {
    /// The page's view or one of its ancestors was hidden.
    case hidden
    /// The window was ordered out.
    case orderedOut = "ordered_out"
    /// The window was occluded by another window.
    case occluded
    /// The window was miniaturized.
    case miniaturized
    /// The window closed, or the app terminated while the page was presented.
    case closed
    /// The page or its store was detached.
    case detached
}

/// Frame statistics for one visit to the About page, from the shared clock's
/// own frame times. Each running stretch is measured on its own: the time the
/// clock spends stopped, hidden or parked is not a gap.
///
/// The expected frame count and the one-and-a-half-frame stall threshold come
/// from the median interval the clock actually delivered, not from the
/// reported refresh rate, so the 120 Hz timer fallback, a display link that
/// refreshes slowly and a link that dropped frames all read plainly. The
/// reported rate is still logged beside it as `display_hz`.
///
/// The intervals are counted in a fixed histogram rather than kept as a list,
/// so a visit of any length costs the same memory. The median is the centre
/// of the bin that holds it, within half a bin of the delivered interval.
/// The stalls are counted exactly against that median's threshold: an
/// interval is compared with the threshold itself, not with a bin that may
/// hold intervals on either side of it, and no interval is dropped however
/// slow the clock.
struct AboutVisitStatistics: Equatable, Sendable {
    /// The width of one histogram bin, in milliseconds.
    static let intervalBinWidthMS = 0.5
    /// The number of bins. An interval longer than
    /// `intervalBinWidthMS * intervalBinCount` is counted in the last bin.
    static let intervalBinCount = 400
    /// The step the median interval is reported in, in milliseconds.
    ///
    /// The median is the centre of the bin that holds the middle interval, or
    /// the mean of the centres of the two bins that hold the two middle
    /// intervals, so it is always a whole number of these steps: the centre of
    /// bin `i` is step `2i + 1`, and the mean of the centres of bins `i` and
    /// `j` is step `i + j + 1`.
    static let medianStepMS = intervalBinWidthMS / 2
    /// The largest median the histogram can report, in steps of
    /// `medianStepMS`: the centre of the last bin, which holds every interval
    /// longer than the bins below it.
    static let maxMedianStep = intervalBinCount * 2 - 1

    /// The refresh rate the plate's view reported to the store, in hertz.
    var displayHz: Double = 60
    /// Time covered by consecutive frames, in milliseconds.
    var durationMS: Double = 0
    /// Frame-to-frame intervals counted.
    var frames = 0
    var clicks = 0
    var wakeRings = 0
    /// The longest interval the visit delivered, in milliseconds.
    private(set) var longestGapMS: Double = 0
    /// How many intervals fall in each bin.
    private var intervalBins = [Int](
        repeating: 0, count: AboutVisitStatistics.intervalBinCount
    )
    /// The stalls counted against the median the visit finally delivers, as a
    /// difference array over the median's step.
    ///
    /// The median is not known until the visit ends, and a stall is an interval
    /// longer than `1.5 * median`, so an interval is compared at record time
    /// with the threshold of every median the histogram can report: it stalls
    /// every step up to the last one it exceeds. `stallDelta[0]` adds the
    /// interval for every median and `stallDelta[step + 1]` takes it away
    /// again above the last median it stalls, so a running sum up to the
    /// delivered median's step is the exact number of intervals over that
    /// median's threshold. The count costs a fixed `maxMedianStep + 2` counters
    /// and never drops an interval, whatever the refresh rate and however slow
    /// the clock.
    private var stallDelta = [Int](
        repeating: 0, count: AboutVisitStatistics.maxMedianStep + 2
    )
    private var lastTick: Double?

    init(displayHz: Double = 60) {
        self.displayHz = displayHz
    }

    mutating func tick(at time: Double) {
        defer { lastTick = time }
        guard let lastTick, time > lastTick else { return }
        let gap = time - lastTick
        durationMS += gap
        frames += 1
        longestGapMS = max(longestGapMS, gap)
        intervalBins[Self.intervalBin(for: gap)] += 1
        // The last median this interval stalls; a gap of no length stalls
        // none, and its two writes cancel.
        let stalled = Self.lastMedianStep(stalledBy: gap)
        stallDelta[0] += 1
        stallDelta[stalled + 1] -= 1
    }

    /// The bin an interval falls in; the last bin also holds every longer one.
    private static func intervalBin(for interval: Double) -> Int {
        min(intervalBinCount - 1, max(0, Int(interval / intervalBinWidthMS)))
    }

    /// The threshold, in milliseconds, of a clock whose median interval is
    /// `step` steps of `medianStepMS` long.
    private static func stallThreshold(forMedianStep step: Int) -> Double {
        1.5 * Double(step) * medianStepMS
    }

    /// The last median step whose stall threshold `gap` exceeds, or `-1` when
    /// the gap exceeds none of them.
    ///
    /// The thresholds rise with the step, so one binary search finds the
    /// largest step the interval is over.
    private static func lastMedianStep(stalledBy gap: Double) -> Int {
        var below = -1
        var above = maxMedianStep + 1
        while above - below > 1 {
            let middle = (below + above) / 2
            if gap > stallThreshold(forMedianStep: middle) {
                below = middle
            } else {
                above = middle
            }
        }
        return below
    }

    /// The clock stopped; the next frame starts a new stretch.
    mutating func breakStretch() {
        lastTick = nil
    }

    /// The bin holding the interval of rank `rank`. A rank past every count
    /// lands in the last bin.
    private func intervalBinIndex(atRank rank: Int) -> Int {
        var seen = 0
        for (index, count) in intervalBins.enumerated() {
            seen += count
            if rank < seen { return index }
        }
        return Self.intervalBinCount - 1
    }

    /// The median's step: the bin holding the middle interval for an odd
    /// count, and the mean of the two middle bins for an even one.
    private var medianStep: Int {
        let lower = intervalBinIndex(atRank: (frames - 1) / 2)
        let upper = intervalBinIndex(atRank: frames / 2)
        return lower + upper + 1
    }

    /// The median interval the clock delivered, in milliseconds: the middle
    /// of an even count is the mean of the two middle bins. With no interval
    /// observed it falls back to the reported refresh rate's frame.
    var frameIntervalMS: Double {
        guard frames > 0 else { return 1000 / max(displayHz, 1) }
        return Double(medianStep) * Self.medianStepMS
    }

    /// How many intervals ran longer than `1.5 * interval` milliseconds.
    ///
    /// `interval` is a median the histogram reported, so it is a whole number
    /// of `medianStepMS` steps and the count is exact: every interval was
    /// compared with that threshold itself when it arrived, not with a bin
    /// that holds intervals on both sides of it.
    private func gaps(overFramesOf interval: Double) -> Int {
        let step = min(
            Self.maxMedianStep,
            max(0, Int((interval / Self.medianStepMS).rounded()))
        )
        return stallDelta[0...step].reduce(0, +)
    }

    /// How many delivered intervals ran longer than one and a half frames of
    /// the median interval.
    var gapsOverOneAndAHalfFrames: Int {
        gaps(overFramesOf: frameIntervalMS)
    }

    var expectedFrames: Int {
        expectedFrames(overFramesOf: frameIntervalMS)
    }

    private func expectedFrames(overFramesOf interval: Double) -> Int {
        guard interval > 0 else { return 0 }
        return Int((durationMS / interval).rounded())
    }

    func fields(endReason: AboutVisitEnd) -> [String: LogValue] {
        // Read the median once: it is the same interval for the line, the
        // expected frame count and the stall threshold.
        let interval = frameIntervalMS
        return [
            "duration_ms": .double((durationMS * 10).rounded() / 10),
            "display_hz": .double(displayHz),
            "frame_interval_ms": .double((interval * 100).rounded() / 100),
            "frames": .int(frames),
            "expected_frames": .int(expectedFrames(overFramesOf: interval)),
            "longest_gap_ms": .double((longestGapMS * 10).rounded() / 10),
            "gaps_over_1_5_frames": .int(gaps(overFramesOf: interval)),
            "clicks": .int(clicks),
            "wake_rings": .int(wakeRings),
            "end_reason": .string(endReason.rawValue),
        ]
    }
}

/// Drives the shared tick from the plate's own view: a display link on the
/// view's screen, or a 120 Hz common-mode timer when the window has no
/// screen. It runs only while the store asks for frames, and checks on every
/// frame that the plate is still on screen, so a hide the notifications miss
/// stops it within one frame.
///
/// The ticker claims the store's frame demand with its own identity. A page
/// rebuilt in the make-before-dismantle order binds the new ticker before the
/// old one is dismantled, so the old one's release must not clear the new
/// one's callback.
@MainActor
final class AboutPlateTicker: NSObject {
    /// The rate of the timer fallback, in hertz: what a window on no screen
    /// reports as its display rate.
    static let timerHz: Double = 120
    private weak var view: NSView?
    private weak var store: AboutMotionStore?
    private var link: CADisplayLink?
    private var timer: Timer?
    /// The screen the running link belongs to, or `nil` while the timer
    /// fallback runs.
    private weak var linkedScreen: NSScreen?
    /// Frames delivered, for the hidden-clock test.
    private(set) var deliveredFrames = 0

    init(view: NSView) {
        self.view = view
    }

    /// The identity the ticker claims the store's frame demand with. A page
    /// that shares its store with the view replacing it reads who holds the
    /// demand through this.
    var demandOwner: ObjectIdentifier { ObjectIdentifier(self) }

    func bind(_ store: AboutMotionStore?) {
        guard self.store !== store else { return }
        stop()
        self.store?.releaseTickDemand(demandOwner)
        self.store = store
        guard let store else { return }
        store.claimTickDemand(demandOwner) { [weak self] wants in
            wants ? self?.start() : self?.stop()
        }
        if store.wantsTicks { start() }
    }

    var isRunning: Bool { link != nil || timer != nil }

    /// Whether the running ticker already follows the view's current screen:
    /// a link belongs to one screen, and a timer fallback belongs to a window
    /// that is on no screen at all.
    var usesCurrentScreen: Bool {
        guard isRunning else { return true }
        guard let screen = view?.window?.screen else { return timer != nil }
        return link != nil && linkedScreen === screen
    }

    /// Restarts a running ticker when its window has moved to another screen
    /// or has only now gained one, so a link replaces the timer and a link
    /// for the old screen is never kept.
    func restartForScreenIfNeeded() {
        guard isRunning, !usesCurrentScreen else { return }
        stop()
        start()
    }

    func start() {
        guard !isRunning, let view else { return }
        if let screen = view.window?.screen {
            let link = view.displayLink(target: self, selector: #selector(frame))
            link.add(to: .main, forMode: .common)
            self.link = link
            linkedScreen = screen
            store?.displayHz = Double(screen.maximumFramesPerSecond)
        } else {
            let timer = Timer(timeInterval: 1.0 / Self.timerHz, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.frame() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            linkedScreen = nil
            store?.displayHz = Self.timerHz
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
        linkedScreen = nil
    }

    /// Answers whether the plate is still on screen; the ticker asks on
    /// every frame. `nil` means it can be seen; otherwise the reason names
    /// why not.
    var presence: (() -> AboutVisitEnd?)?

    @objc private func frame() {
        deliveredFrames += 1
        guard let store else {
            // The page that owned this ticker is gone: nothing left to drive,
            // so the link or timer must not keep firing.
            stop()
            return
        }
        // One ticker owns the store's frame demand: the one that claimed it
        // last. A page rebuilt in the make-before-dismantle order leaves its
        // old ticker running until SwiftUI dismantles it, and that ticker's
        // view is already on its way out. The same check the view makes when
        // it is dismantled keeps the ticker that no longer owns the demand
        // from withdrawing the new page's presentation and stopping its
        // ticker.
        let owner = store.tickDemandOwner
        let ownsDemand = owner == nil || owner == demandOwner
        if let presence, let reason = presence() {
            if ownsDemand { store.setPresented(false, reason: reason) }
            // The per-frame backstop: a hide the notifications missed stops
            // the ticker here, even when the store already reads as not
            // presented, so a window nobody can see never keeps it firing.
            stop()
            return
        }
        guard ownsDemand else {
            // A newer ticker drives the shared clock now, so neither this
            // ticker's frame nor its next one belongs to the visit.
            stop()
            return
        }
        store.frameTick()
    }
}
