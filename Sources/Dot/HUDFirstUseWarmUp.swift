import AppKit
import CoreGraphics
import DotCore
import QuartzCore
import SwiftUI

/// Whether the app is quiet enough to spend a frame budget on first-use work.
enum HUDWarmUpGate {
    /// The two window facts the gate needs. Tests supply visibility without
    /// ordering a window on screen.
    struct WindowState {
        let isVisible: Bool
        let canBecomeMain: Bool
        let isKey: Bool

        init(isVisible: Bool, canBecomeMain: Bool, isKey: Bool = false) {
            self.isVisible = isVisible
            self.canBecomeMain = canBecomeMain
            self.isKey = isKey
        }
    }

    /// A visible window that can become main owns the person's attention, and
    /// so does a visible panel that is key, such as the palette being typed in.
    @MainActor static func permitsStart(windows: [NSWindow]) -> Bool {
        permitsStart(states: windows.map {
            WindowState(isVisible: $0.isVisible, canBecomeMain: $0.canBecomeMain, isKey: $0.isKeyWindow)
        })
    }

    /// The same predicate over values, so a test can use real window objects
    /// while supplying visibility without ordering them front.
    static func permitsStart(states: [WindowState]) -> Bool {
        !states.contains { $0.isVisible && ($0.canBecomeMain || $0.isKey) }
    }
}

/// Builds and draws the card shapes the first take needs, without showing a
/// window or touching the live HUD's state. The work is split across run-loop
/// turns so a take can stop it before it spends a frame budget.
@MainActor
final class HUDWarmUpSession {
    private enum Step: Int, CaseIterable {
        case recording
        case liveText
        case working
        case transcript
        case renderers
    }

    private(set) var modesDone = 0
    private(set) var totalMS = 0.0
    private(set) var longestStepMS = 0.0
    private(set) var aborted = false
    private(set) var isFinished = false
    weak var debugLastHostingView: NSView?

    private weak var hud: HUD?
    private let visualizer: HUDVisualizer
    private let material: HUDMaterial
    private let started = CACurrentMediaTime()
    private var stepIndex = 0
    private var currentHostingView: NSView?
    private var logged = false

    init(hud: HUD, visualizer: HUDVisualizer, material: HUDMaterial) {
        self.hud = hud
        self.visualizer = visualizer
        self.material = material
    }

    func start() {
        scheduleNext()
    }

    func abort() {
        guard !aborted, !isFinished else { return }
        aborted = true
        debugLastHostingView = nil
        finish()
    }

    private func scheduleNext() {
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated { self?.runNextStep() }
        }
    }

    private func runNextStep() {
        guard let hud, !aborted else { return }
        guard !hud.isVisible else {
            aborted = true
            finish()
            return
        }
        guard let step = Step(rawValue: stepIndex) else {
            finish()
            return
        }

        let stepStart = CACurrentMediaTime()
        autoreleasepool {
            switch step {
            case .renderers:
                currentHostingView = nil
                drawRenderers()
            default:
                drawCard(step)
                modesDone += 1
            }
        }
        let stepMS = (CACurrentMediaTime() - stepStart) * 1000
        if stepMS > longestStepMS { longestStepMS = stepMS }

        stepIndex += 1
        if stepIndex < Step.allCases.count {
            scheduleNext()
        } else {
            finish()
        }
    }

    private func drawCard(_ step: Step) {
        let model = HUDModel()
        let frame = HUDFrameModel()
        model.visualizer = visualizer
        model.material = material
        model.isVisible = true
        model.presence = 1
        model.reveal = 1
        model.content = 1
        model.emergence = 1
        frame.reveal = 1
        frame.presence = 1
        frame.content = 1
        frame.emergence = 1
        frame.history = Self.sampleHistory
        frame.spectrumHistory = Self.sampleSpectrum
        frame.level = 0.45
        frame.ceiling = 0.8
        frame.elapsedLabel = "0:04"

        let sampleText = "I wanted to go over the plan for next week before we send it to the rest of the team"
        switch step {
        case .recording:
            model.mode = .recording(elapsed: "0:00")
            model.cardSize = HUDState.recordingCard.size
        case .liveText:
            model.mode = .recording(elapsed: "0:04")
            model.liveText = sampleText
            frame.liveText = sampleText
            model.cardSize = HUDState.liveCard.size
        case .working:
            model.mode = .working
            model.cardSize = HUDState.recordingCard.size
        case .transcript:
            let transcript = Self.sampleTranscript
            model.mode = .transcript(
                text: transcript,
                delivery: .pasted,
                elapsed: "0:04",
                destination: "Notes"
            )
            model.rewrite = RewriteCard(
                original: transcript,
                choices: RewriteStyle.builtIns,
                phase: .offered
            )
            let contentHeight = HUD.transcriptContentHeight(text: transcript)
            model.cardSize = HUDState.transcriptCard(
                bodyHeight: HUDTranscript.bodyHeight(contentHeight: contentHeight)
            ).size
        case .renderers:
            return
        }

        frame.visualizerSink.push(
            frame.currentVisualizerFrame(
                visualizer: visualizer,
                material: material,
                reduceMotion: true
            )
        )

        var actions = HUDActions()
        actions.stop = {}
        actions.cancel = {}
        actions.copy = {}
        actions.paste = {}
        actions.history = {}
        actions.settings = {}
        actions.close = {}
        actions.rewrite = { _ in }
        actions.copyVersion = { _, _, _ in }
        actions.pasteVersion = { _, _, _ in }
        actions.selectOriginal = {}
        actions.previousVersion = {}
        actions.nextVersion = {}
        actions.rerunRewrite = {}
        actions.cancelRewrite = {}
        actions.undoRewrite = {}

        let root = HUD.rootView(
            model: model,
            frame: frame,
            actions: actions,
            animated: false,
            reduceMotionOverride: true,
            placement: nil,
            size: HUD.panelSize
        )
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: HUD.panelSize)
        hosting.wantsLayer = true
        hosting.layout()
        hosting.display()
        if let layer = hosting.layer,
           let context = Self.bitmapContext(
               width: Int(HUD.panelSize.width),
               height: Int(HUD.panelSize.height)
           ) {
            layer.render(in: context)
        }
        currentHostingView = hosting
        debugLastHostingView = hosting
    }

    private func drawRenderers() {
        let size = HUDState.liveCard.size
        let scratch = VisualizerRenderScratch()
        for style in HUDVisualizer.allCases {
            for scale in [1, 2] {
                guard let context = Self.bitmapContext(
                    width: Int(size.width) * scale,
                    height: Int(size.height) * scale
                ) else { continue }
                var frame = VisualizerFrame(
                    visualizer: style,
                    material: material,
                    history: Self.sampleHistory,
                    spectrumHistory: Self.sampleSpectrum,
                    time: 1.2,
                    level: 0.45,
                    phase: 0.2,
                    ceiling: 0.8,
                    writtenSamples: Self.sampleHistory.count,
                    reveal: 1
                )
                frame.reduceMotion = true
                VisualizerCGRenderer.draw(frame, in: context, size: size, scratch: scratch)
            }
        }
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        totalMS = (CACurrentMediaTime() - started) * 1000
        currentHostingView = nil
        debugLastHostingView = nil
        if !logged {
            logged = true
            Log.shared.info("hud.warmup", [
                "modes": .int(modesDone),
                "total_ms": .double(totalMS),
                "longest_step_ms": .double(longestStepMS),
                "aborted": .bool(aborted),
            ])
        }
        if hud?.warmUp === self { hud?.warmUp = nil }
    }

    private static func bitmapContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static let sampleHistory: [Double] = (0 ..< 90).map { index in
        0.18 + 0.57 * abs(sin(Double(index) * 0.21))
    }

    private static var sampleSpectrum: [AudioSpectrumFrame] {
        (0 ..< 30).map { index in
            let wave = 0.5 + 0.5 * sin(Double(index) * 0.17)
            return AudioSpectrumFrame(bands: (
                0.18 + 0.65 * wave,
                0.16 + 0.58 * wave,
                0.15 + 0.52 * wave,
                0.14 + 0.61 * wave,
                0.12 + 0.44 * wave
            ))
        }
    }

    private static let sampleTranscript = """
    I wanted to go over the plan for next week before we send it to the rest of the team. The first thing is the workshop schedule, which now starts at ten instead of nine because the room is booked until then.

    The second thing is the budget for the new microphones, which came in a little higher than we expected. I would like to compare two or three options before we order anything, and then move the review to Friday afternoon.
    """
}

extension HUD {
    /// Warms the card shapes the first take will show. Safe to call more than
    /// once; a second call returns the session already running.
    @discardableResult
    func warmUpFirstUse() -> HUDWarmUpSession {
        if let warmUp { return warmUp }
        let session = HUDWarmUpSession(
            hud: self,
            visualizer: warmUpModel.visualizer,
            material: warmUpModel.material
        )
        warmUp = session
        session.start()
        return session
    }

    /// Stops an in-flight warm-up when a take or a visible card takes over.
    func cancelWarmUpFirstUse() {
        warmUp?.abort()
    }

    var debugWarmUpSession: HUDWarmUpSession? { warmUp }
}
