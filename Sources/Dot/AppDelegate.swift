import AppKit
import AVFoundation
import Foundation
import DotCore
import SwiftUI

private final class NotificationObserverBox: @unchecked Sendable {
    let value: NSObjectProtocol

    init(_ value: NSObjectProtocol) {
        self.value = value
    }
}

/// The application's coordinator.
///
/// It owns the menu bar item, the HUD, the recorder, the hot keys, the key
/// watcher and the provider, and it makes sure the app never takes focus.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The one configuration this app reads and writes.
    ///
    /// It is a store rather than a plain property so the settings window can
    /// observe it: a write from any surface redraws the page that made it and
    /// schedules the save, instead of waiting for something else to redraw.
    private let configStore: ConfigStore
    private let injectedConfigurationLoader: ((CredentialProbe) -> Void)?

    init(
        hud: HUD = HUD(),
        recorder: Recorder = Recorder(),
        historyURL: URL = HistoryStore.defaultURL(),
        access: CredentialAccessEnvironment = .live,
        endpoints: CredentialEndpointEnvironment = .live,
        readsStoredConfiguration: Bool = true,
        configuration: DotConfig? = nil,
        configurationLoader: ((CredentialProbe) -> Void)? = nil
    ) {
        self.hud = hud
        self.recorder = recorder
        self.historyURL = historyURL
        self.access = access
        self.endpoints = endpoints
        self.configStore = configuration.map(ConfigStore.init(config:)) ?? ConfigStore()
        self.injectedConfigurationLoader = configurationLoader
        self.credentials = access.credentials
        self.readsStoredConfiguration = readsStoredConfiguration
        self.history = HistoryStore.loadEntries(from: historyURL)
        super.init()
        // Every write schedules the debounced save, whoever made it.
        configStore.onWrite = { [weak self] in
            self?.configurationWritten()
        }
    }

    deinit {
        if let credentialReadObserver {
            NotificationCenter.default.removeObserver(credentialReadObserver.value)
        }
    }

    /// The configuration, read and written through the store.
    ///
    /// The proxy keeps the rest of this type unchanged: every write here goes
    /// through the store, so it takes the same path a write from the settings
    /// window does.
    private var config: DotConfig {
        get { configStore.config }
        set { configStore.config = newValue }
    }
    /// The appearance that is already in force.
    ///
    /// Setting `NSApp.appearance` invalidates every view in the app, so it is
    /// only written when the choice really moved. It used to be written on
    /// every configuration change, which made a text field feel like it was
    /// dragging the whole app behind it.
    private var appliedAppearance: AppearanceMode?
    /// The material last shown as a preview, so a re-render cannot re-show it.
    private var previewedMaterial: HUDMaterial?
    /// The visualizer last shown as a preview, so a re-render cannot re-show it.
    private var previewedVisualizer: HUDVisualizer?
    /// The interaction last reported, so the log names a switch and not a redraw.
    private var appliedRecordingMode: RecordingMode?
    /// The microphone UID last calibrated in Settings, avoiding redundant lookups.
    private var appliedMicrophoneUID: String?
    /// Signature of configuration fields reflected in the status bar menu.
    private struct MenuConfigSignature: Equatable {
        var hotkey: Hotkey
        var pasteHotkey: Hotkey
        var paletteHotkey: Hotkey
        var provider: String
        var providers: [String: ProviderConfig]
        var microphoneDeviceUID: String?
        var fastRecord: Bool
        var recordingMode: RecordingMode
        var historyLimit: Int
        var autoPaste: Bool
        var launchAtLogin: Bool

        init(_ config: DotConfig, launchAtLogin: Bool = LaunchAtLogin.isEnabled) {
            self.hotkey = config.hotkey
            self.pasteHotkey = config.pasteHotkey
            self.paletteHotkey = config.paletteHotkey
            self.provider = config.provider
            self.providers = config.providers
            self.microphoneDeviceUID = config.microphoneDeviceUID
            self.fastRecord = config.fastRecord
            self.recordingMode = config.recordingMode
            self.historyLimit = config.historyLimit
            self.autoPaste = config.autoPaste
            self.launchAtLogin = launchAtLogin
        }
    }
    private var appliedMenuSignature: MenuConfigSignature?
    /// Coalesces Settings menu rebuilds off the immediate click frame.
    private var pendingMenuRefresh: DispatchWorkItem?
    /// Serial utility queue for non-blocking configuration writes while Settings is open.
    private let configSaveQueue = DispatchQueue(label: "com.anandlo.dot.config-save", qos: .utility)
    /// Keeps the app out of App Nap, which would delay the hotkey.
    private var activity: NSObjectProtocol?
    /// Times a press from the mouse to the moment this app hears about it.
    private let inputLatency = InputLatency()
    /// When the last configuration change left a control.
    ///
    /// It is the click, as far as the model can see it: the time between this
    /// and the forced draw below is what the person who pressed the tile
    /// actually waits for, and it is logged so that "switching takes ten
    /// seconds" can be a number instead of a memory.
    private var changeArrivedAt: CFTimeInterval?
    /// Watches the main thread for the gaps a person feels.
    private let heartbeat = MainThreadHeartbeat()
    /// A save that is waiting for the typing to stop.
    private var pendingSave: DispatchWorkItem?
    /// How Dot asks for microphone access.
    ///
    /// The system answer is the app's. A test replaces it with an answer it can
    /// hold, so the permission prompt's two outcomes can be observed after the
    /// quit gate closed.
    struct MicrophoneAccess: Sendable {
        var status: @Sendable () -> AVAuthorizationStatus
        var request: @Sendable () async -> Bool

        static let system = MicrophoneAccess(
            status: { AVCaptureDevice.authorizationStatus(for: .audio) },
            request: { await AVCaptureDevice.requestAccess(for: .audio) }
        )
    }

    /// The permission answer the recording path asks for.
    var microphoneAccess = MicrophoneAccess.system
    private(set) var hud: HUD
    private let recorder: Recorder
    private let keyWatcher = KeyWatcher()
    private let cancelWatcher = KeyWatcher()
    /// The API keys this session has resolved.
    ///
    /// Reading one decrypts a Keychain item, which blocks the calling thread
    /// for as long as the Keychain takes. It happens once per provider, here,
    /// and never on the path between a stop and a transcript.
    private let credentials: CredentialCache
    /// The explanation and its injected touchpoints.
    private let access: CredentialAccessEnvironment
    /// The endpoint confirmation and the Keychain item that holds the bindings.
    private let endpoints: CredentialEndpointEnvironment
    /// Whether this delegate reads the person's configuration at launch.
    private let readsStoredConfiguration: Bool
    /// Keeps the press callback and the Stop that follows it from both rebuilding.
    private let credentialRebuildGate = CredentialRebuildGate()
    private var credentialPressID: String?
    private var credentialPressSignature: ProviderSignature?
    private var statusItem: StatusItemController!
    private var hotkeys: GlobalHotkeyManager?
    private var provider: (any Provider)?
    /// What the cache held when `provider` was built. A key that appears later
    /// in Settings has to replace a provider built without it.
    private var providerBuiltWithoutKey = true
    private var providerBuildGeneration: UInt64 = 0
    private var lastTranscript: String?
    /// The file the history is read from and written to. Tests give a
    /// delegate a file of its own so they never touch the person's history.
    private let historyURL: URL
    private var history: [HistoryStore.Entry]
    /// The Markdown copy of the day's takes, when the person has turned it on.
    ///
    /// It is an actor, so a delivery hands it the words and returns: the disk
    /// work of reading a day file, changing it and replacing it never sits
    /// between the stop key and the paste.
    private let transcriptArchive = TranscriptArchive(now: { Date() })
    /// What the last archive write did, for the Settings row to read.
    private(set) var archiveStatus: TranscriptArchiveStatus = .idle
    /// The archive writes that are still in flight, so a quit can wait for them.
    ///
    /// A day file is replaced whole, so a write cut off by the process ending is
    /// a write that did not happen. Every write is registered here when it
    /// starts and removes itself on the main actor when it ends, which keeps the
    /// bookkeeping on one actor and the list no longer than the writes in
    /// flight.
    private var archiveTasks: [UUID: Task<Void, Never>] = [:]
    /// The archive's work, one change at a time and in the order it was made.
    private let archiveSequence = ArchiveSequence()
    /// Whether the quit is waiting for the archive.
    ///
    /// It makes a second termination request a no-op, and it tells
    /// ``applicationWillTerminate(_:)`` that the card's last versions have
    /// already been written by the quit.
    private var archiveShuttingDown = false
    private var providers: [MenuProvider] = []
    private var transcriptionTask: Task<Void, Never>?
    private var deliveryTask: Task<Void, Never>?
    private var deliveryGeneration: UInt64 = 0

    private func cancelPendingDelivery() {
        deliveryGeneration &+= 1
        deliveryTask?.cancel()
        deliveryTask = nil
    }
    /// Whether a quit has been accepted and nothing may record or publish.
    ///
    /// It is the first thing the quit sets, before the card's last versions are
    /// read and before anything waits: a press that arrives while the quit is
    /// pending must not open a microphone or claim a stop, and a take that fails
    /// must not publish a recovery. It is never cleared: an accepted quit ends
    /// the process.
    private var quitPending = false
    #if DEBUG
    /// How many times the menu state was written, in full or the glyph only,
    /// for the recovery quit test.
    private(set) var menuRefreshCount = 0
    /// How many times the whole menu state was rebuilt.
    private(set) var menuRebuildCount = 0
    #endif
    /// The claim that owns the card while a normal stop drains.
    ///
    /// The state alone is not the owner: a stop that lost the card to a newer
    /// one is still `.working`. The claim is the identity both sides share, so an
    /// answer that arrives late cannot finish, hide or paste over the card of the
    /// stop that replaced it.
    private var stopOwner: Recorder.StopClaim?
    /// Whether the app is inside `applicationWillTerminate`.
    ///
    /// Set before the transcription task is cancelled, so a task that resumes
    /// while the app is quitting cannot paste, show a card or write history.
    private var isTerminating = false
    /// The loop that asks the provider for a live partial while recording.
    private var liveTask: Task<Void, Never>?
    /// The Apple preview has its own task and token, apart from the stop handoff.
    private var applePreviewTask: Task<Void, Never>?
    private var applePreviewSession: (any AppleLiveSessionControlling)?
    private var applePreviewToken: UInt64 = 0
    private var applePreviewFlag: AppleLivePreviewFlag?
    private var applePreviewResultCount = 0
    private var applePreviewFirstTextLogged = false
    private var applePreviewEnded = false
    #if DEBUG
    /// The engine an AppDelegate-level test supplies instead of SpeechAnalyzer.
    private var applePreviewEngineFactory: (@Sendable () -> any AppleLiveSpeechEngine)?
    /// A locale a hosted test supplies without asking the installed assets.
    private var applePreviewLocaleForTesting: Locale?
    /// An asset owner a hosted test supplies without reserving a real model.
    private var applePreviewAssetsForTesting: AppleSpeechAssets?
    /// A hosted test has no status item to draw into.
    private var suppressMenuRefreshForTesting = false
    /// Whether a test opens Settings off screen so it never orders a window.
    static var settingsOffscreenForTesting = false
    /// Whether a test keeps the debounced configuration save off disk.
    static var configurationSavesSuppressedForTesting = false
    #endif
    /// What has already been transcribed for the recording that is running.
    ///
    /// Created when the microphone starts and dropped when the recording is
    /// delivered, cancelled or failed. It is what makes the stop send the tail
    /// instead of the whole take.
    private var ledger: TranscriptLedger?
    private var shortcutRecorder: ShortcutRecorder?
    private var secretPrompt: SecretPrompt?
    private lazy var settingsController: SettingsWindowController = {
        #if DEBUG
        SettingsWindowController(offscreen: Self.settingsOffscreenForTesting)
        #else
        SettingsWindowController()
        #endif
    }()
    private var pendingPreviewWorkItem: DispatchWorkItem?
    private var previewEscapeMonitor: Any?
    private var appHideObserver: NSObjectProtocol?
    private let welcomeController = WelcomeWindowController()
    private let historyController = HistoryWindowController()
    /// The dictation palette: the recent transcripts, one keystroke away.
    private let palette = PaletteController()
#if DEBUG
    private var triggerTimer: Timer?
    private var triggerURL: URL?
#endif
    private var providerRefreshTimer: Timer?
    /// The application the user was in when the recording started.
    ///
    /// The process and the bundle are both kept: the paste guard compares them
    /// with the frontmost app at delivery, so a transcript is only typed into
    /// the application the words were meant for.
    private var frontmostAtPress: FrontmostApp?
    /// The localized name of that application, for the card's header.
    private var frontmostNameAtPress: String?
    /// Whether the recording was asked for by the hot key.
    private var startedFromHotkey = false
    /// Whether the recording was asked for by the mouse button.
    private var startedFromMouse = false
    /// The mouse button trigger that consumes the assigned button's events.
    private let mouseTrigger = MouseButtonTrigger()
    /// The mouse button the tap is currently built for, so a change restarts it.
    private var appliedMouseButton: MouseTriggerButton = .off
    /// The rewrite that follows a dictation.
    ///
    /// It is built once and kept: the card it feeds is the transcript card, and
    /// a per-take runner would lose the stream of a rewrite the moment a second
    /// take started.
    private lazy var rewrite = RewriteRunner(
        factory: AssistantRewriteProviderFactory(
            credentials: credentials,
            configuration: { [weak self] in self?.config.assistant ?? .default },
            accessRequest: { [weak self] providerID, completion in
                guard let self else {
                    completion(false)
                    return true
                }
                return self.credentialAccessControl.request(providerID, completion)
            },
            endpointControl: endpoints.control,
            bundle: endpoints.bundle
        ),
        textFields: AccessibilityTextFieldAccess.shared,
        copy: { text in Paste.copy(text) }
    )
    /// The insertion the last paste made, kept for the rewrite that follows it.
    private var rewriteAnchor: InsertionAnchor?
    /// Whether Accessibility permission has already been prompted during this session.
    private var hasRequestedAccessibility = false
    /// How long the last recording was, in seconds.
    private var recordingElapsed: TimeInterval = 0
    /// The microphone the running recording is using, as the calibration book
    /// knows it. Resolved when the microphone starts, while the device is known
    /// to be the one producing the take.
    private var recordingDeviceUID: String?
    /// The room floor of that microphone, in dBFS, or `nil` when nothing has
    /// measured it yet.
    ///
    /// The key is the one the recorder starts on and the one ``learn(from:)``
    /// writes: the microphone the engine opened, looked up through the system's
    /// default-route aggregate (``RecordingInputIdentity``). It is read from the configuration at the moment it is
    /// used, so a take trimmed after a stop uses the floor that take just
    /// taught the book. A device with no entry has no floor, and a clip with no
    /// floor is sent exactly as it was recorded rather than trimmed on a guess.
    private var silenceFloorDBFS: Double? {
        MicrophoneCalibrationBook
            .calibration(for: recordingDeviceUID, in: config.microphoneCalibration)?
            .noiseFloorDBFS
    }
    /// The observer of the catalog's first load, which the menu redraws from.
    private var catalogLoadObserver: NSObjectProtocol?

    /// The part of the configuration a provider is built from.
    ///
    /// Appearance, dwell, the microphone and the shortcuts live outside this, so
    /// changing one of them must not tear down the provider: doing that also
    /// re-probes every other provider over the network, which is what made a
    /// settings click feel like it took ten seconds.
    internal struct ProviderSignature: Equatable {
        var provider: String
        var providers: [String: ProviderConfig]
    }

    /// What the live provider was built from, so a rebuild can be skipped when
    /// nothing it depends on has changed.
    private var providerSignature: ProviderSignature?
    /// The current build identity and last recorded read, warmed off the main
    /// actor so a press never reads the signature or the marker file itself.
    private var runningAccessSignature: String?
    private var recordedAccessSignature: String?
    /// The explanation and the read it started. A second keyed press is a no-op
    /// until this action has finished.
    private var credentialAccessBusy = false
    /// A press's endpoint confirmation, from the moment the press hands it to
    /// its task until the answer arrives. A press made while one waits is
    /// ignored, so no second alert stacks on the first.
    private var endpointPressBusy = false
    /// Whether an endpoint confirmation is on screen, or a press is about to
    /// put one there. The stop and cancel paths never read this.
    private var endpointConfirmationPending: Bool {
        endpointPressBusy || endpoints.control.hasPendingQuestion
    }
    private var credentialReadObserver: NotificationObserverBox?
    /// What the launch correction did, so a key that arrives later in the same
    /// launch can still move the app onto the service that key belongs to.
    private var launchCorrection: ProviderMigration.Correction?
    /// Whether the launch card is the visible card. Its hide is the point at
    /// which a first-use warm-up may start.
    private var launchCardShown = false
    private var firstUseWarmUpTask: Task<Void, Never>?
    private var firstUseWarmUpRan = false
    private var firstUseWarmUpObservers: [NotificationObserverBox] = []

#if DEBUG
    /// Lets one test enable launch scheduling inside XCTest, where the app's
    /// normal test isolation keeps every launch side effect off.
    static var firstUseWarmUpSchedulingOverride = false
    /// Lets a test supply window state without ordering a window on screen.
    static var firstUseWarmUpWindowStatesOverride: [HUDWarmUpGate.WindowState]?
#endif

    /// The state of the app.
    enum State {
        case idle
        /// The microphone is opening. Nothing is recorded yet and the card is
        /// not up, but a stop already means something: it takes the take back.
        case starting
        case recording
        case working
    }

    private(set) var state: State = .idle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The typeface first: every window built after this resolves its fonts,
        // and a face registered after a view was built would leave that view in
        // the system font for the life of the process. The packaged app is
        // already covered by `ATSApplicationFontsPath`, so this answers "already
        // registered" and carries on; it is here for a bundle launched in a way
        // that skipped the plist entry.
        if let resources = Bundle.main.resourceURL {
            DotType.registerFonts(at: resources.appendingPathComponent("Fonts"))
        }
        Log.shared.openFile(at: Self.launchLogURL())
        // The device list is enumerated once, on the catalog's own queue, so the
        // launch card, the menu and the press only ever read the answer.
        MicrophoneCatalog.warm()
        heartbeat.start()
        FrameDropMonitor.shared.start()
        // A dictation app is asked to do its one job by a key press that may
        // arrive hours after the last one. App Nap will happily put an idle,
        // invisible app to sleep and coalesce its timers, which shows up as a
        // hotkey that answers late and a menu bar mark that stops breathing.
        // The assertion is released by the system when the app quits.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Answer the record key without waiting to be woken"
        )
        inputLatency.start()
        Log.shared.info("app.started", [
            "version": .string(Self.version),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
        ])
        logIdentityMigration()
        warmCredentialAccessIdentity()
        credentialReadObserver = NotificationObserverBox(NotificationCenter.default.addObserver(
            forName: .credentialAccessDidRead,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let signature = note.object as? String else { return }
            MainActor.assumeIsolated {
                self?.recordedAccessSignature = signature
            }
        })
        if readsStoredConfiguration {
            if let loader = injectedConfigurationLoader {
                loader(injectedLaunchProbe)
            } else {
                loadConfiguration()
            }
        }
        applyAppearance()
        // The material the app already has is not a change: only a pick shows a
        // preview, or every unrelated setting would flash the island.
        previewedMaterial = config.hudMaterial
        previewedVisualizer = config.hudVisualizer
        appliedRecordingMode = config.recordingMode
        appliedMenuSignature = MenuConfigSignature(config)
        providerSignature = ProviderSignature(
            provider: config.provider,
            providers: config.providers
        )
        // A keyless provider needs no credential read, so a Keychain prompt
        // cannot be a reason to leave it unbuilt. The press callback must find
        // an instance ready, or the first take has no transcriber.
        if ProviderPreset.canBuildWithoutKey(config) {
            rebuildProvider()
        }

        hud.dwell = config.hudDwellSeconds
        hud.visualizer = config.hudVisualizer
        hud.material = config.hudMaterial
        applyMotionPreference()
        appliedMicrophoneUID = config.microphoneDeviceUID
        applyCalibration(for: MicrophoneCatalog.recordingDeviceUID(
            configured: config.microphoneDeviceUID
        ))
        hud.setLevelProvider { [weak self] in
            self?.recorder.level ?? 0
        }
        hud.setSpectrumProvider { [weak self] in
            self?.recorder.spectrum ?? .zero
        }
        hud.setVisualizerAudioReader(recorder.visualizerReader)
        FrameDropMonitor.shared.hudScreen = { [weak hud] in hud?.panelScreen }
        hud.onRenderActivityChange = { [weak self] active in
            self?.heartbeat.setHUDActive(active)
            FrameDropMonitor.shared.setHUDActive(active)
        }
        installHUDActions()

        installStatusItem()
        // The menu is built from a device list that is empty until the catalog's
        // first load finishes: this is the one line that puts the devices in it.
        catalogLoadObserver = NotificationCenter.default.addObserver(
            forName: MicrophoneCatalog.didLoadNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainThreadTick.run { [weak self] in
                self?.refreshMenu()
            }
        }

        recorder.onFailure = { [weak self] message in
            self?.failRecording(message)
        }
        // A route change that rebuilds the take onto another device is filed under
        // the device it is recording on now, the same way its start was: the
        // calibration of the take follows the engine, never the configuration.
        recorder.onDeviceChange = { [weak self] deviceUID in
            guard let self else { return }
            self.recordingDeviceUID = deviceUID
            self.hud.setCalibration(
                MicrophoneCalibrationBook.calibration(
                    for: deviceUID,
                    in: self.config.microphoneCalibration
                )
            )
        }
        // The live clock display is driven directly by HUD.tick; elapsed duration is
        // captured from recorder.elapsed on stop.

        keyWatcher.onRelease = { [weak self] in
            self?.recordReleased(from: .keyboard)
        }
        mouseTrigger.onPress = { [weak self] in
            self?.recordPressed(from: .mouse)
        }
        mouseTrigger.onRelease = { [weak self] in
            self?.recordReleased(from: .mouse)
        }
        keyWatcher.onBlocked = { [weak self] in
            self?.hotkeyBlocked()
        }

        // Escape cancels a recording without transcribing it. It is watched
        // the same way as the record key, so it works without accessibility
        // permission and without a focused window. No hot key announces it, so
        // the watcher has to trust the keyboard state on its own.
        cancelWatcher.onRelease = { [weak self] in
            self?.escapePressed()
        }

        // The watcher reads the keyboard state from the start: it is the only
        // way to see the release of the key, and the only way to say that
        // secure input swallowed the press.
        keyWatcher.watch(keyCode: config.hotkey.keyCode)
        registerHotkeys()
        applyMouseTrigger()
        #if DEBUG
        installTestTrigger()
        #endif
        appHideObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainThreadTick.run { [weak self] in
                self?.dismissSettingsPreview()
            }
        }
        startProviderRefresh()
        // A keyed provider is built only after its key has been resolved: a
        // re-signed build answers that read with a Keychain prompt, and waiting
        // for it on this path froze the whole launch until someone clicked
        // Allow. The keyless provider was built above without any such read.
        refreshMenu()
        logConfiguration()
        Log.shared.info("microphone.status", [
            "status": .string(Self.describe(AVCaptureDevice.authorizationStatus(for: .audio))),
        ])
        showLaunchIsland()
        scheduleFirstRunWelcome()
        // A hand-off is acknowledged only after this callback has run, so the
        // settings window and every launch dependency exist before a second
        // launch is told that the first instance is ready.
        SingleInstanceCoordinator.shared?.markReady { [weak self] in
            self?.handleReopen()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        SingleInstanceCoordinator.shared?.beginShutdown()
        // The flag comes first: a transcription task cancelled below may resume
        // on this actor before the app is gone, and it must not paste or draw.
        isTerminating = true
        if let credentialReadObserver {
            NotificationCenter.default.removeObserver(credentialReadObserver.value)
            self.credentialReadObserver = nil
        }
        // The quit already wrote the card's last versions and waited for that
        // write. This covers only a termination that never asked, where there
        // was no drain to wait for it.
        if !archiveShuttingDown {
            persistRewrite(rewrite.card)
        }
        saveConfiguration()
        endAppleLivePreview(reason: "quit")
        stopLiveTranscription()
        transcriptionTask?.cancel()
        cancelPendingDelivery()
        recorder.cancel()
        keyWatcher.stop()
        mouseTrigger.stop()
        cancelWatcher.stop()
        hotkeys?.uninstall()
        welcomeController.close()
        historyController.close()
        palette.dismiss(restoringFocus: false)
        dismissSettingsPreview()
        stopPreviewEscapeWatch()
        settingsController.close()
        if let appHideObserver {
            NotificationCenter.default.removeObserver(appHideObserver)
            self.appHideObserver = nil
        }
        hud.hide()
        hud.shutDownVisualizerPresenter()
        #if DEBUG
        triggerTimer?.invalidate()
        #endif
        providerRefreshTimer?.invalidate()
        statusItem.tearDown()
        heartbeat.stop()
        FrameDropMonitor.shared.stop()
        // A visit still open writes its line on the log's own queue, and
        // AppKit posts its termination notice only after this method returns,
        // when the flush below has already run.
        NotificationCenter.default.post(name: .dotWillTerminate, object: self)
        Log.shared.info("app.stopped")
        HistoryStore.flush()
        // The lines are written on a queue of their own, and this is the last
        // moment anything can wait for them.
        Log.shared.flush()
    }

    // MARK: - Reopen

    /// The one path a reopen takes, whether AppKit asked for it or a second
    /// launch handed off. The menu's Settings item opens the same window.
    func handleReopen() {
        openSettings()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleReopen()
        return true
    }

    /// The virtual key code of Escape.
    private static let escapeKeyCode = 53

    /// The name of a microphone permission state.
    private static func describe(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not-determined"
        @unknown default: "unknown"
        }
    }

    /// The only credential question the launch path may ask.
    ///
    /// The probe answers from attributes, never from the item's data. An
    /// injection point here lets a test pass a recording store and prove that
    /// launch cannot decrypt anything.
    nonisolated static func credentialLaunchProbe(store: CredentialBundleStore) -> CredentialProbe {
        CredentialProbe(hasKey: { store.hasKey(for: $0) }, readKey: { _ in nil })
    }

    /// The launch probe used by this delegate, with no decrypting answer.
    private var injectedLaunchProbe: CredentialProbe { access.launchProbe }

    /// The gate views use before a check and the same presenter a press uses.
    var credentialAccessControl: CredentialAccessControl {
        CredentialAccessControl(
            decision: { [weak self] providerID in
                guard let self else { return .readSilently }
                return self.access.gate.decide(
                    providerID: providerID,
                    storedProviderIDs: self.access.storedProviderIDs([providerID]),
                    cache: self.credentials,
                    runningSignature: self.resolvedRunningAccessSignature(),
                    recordedSignature: self.recordedAccessSignature
                )
            },
            request: { [weak self] providerID, completion in
                guard let self else { return false }
                return self.explainAccessIfNeeded(
                    providerID: providerID,
                    signature: nil,
                    onContinue: completion,
                    onDefer: { completion(false) }
                )
            }
        )
    }

    /// Warms the build identity and marker on launch without holding the main
    /// actor. A press that arrives first resolves the signature inline and
    /// caches it, so an unknown signature never forces an explanation.
    private func warmCredentialAccessIdentity() {
        let reader = access.runningSignature
        let marker = access.marker
        Task.detached(priority: .userInitiated) {
            let running = reader()
            let recorded = marker.read()?.signature
            await MainActor.run { [weak self] in
                self?.runningAccessSignature = running
                self?.recordedAccessSignature = recorded
            }
        }
    }

    /// The current build signature, warmed at launch or read inline once.
    private func resolvedRunningAccessSignature() -> String? {
        if let runningAccessSignature { return runningAccessSignature }
        let signature = access.runningSignature()
        runningAccessSignature = signature
        return signature
    }

    /// Says what the identity migration moved.
    ///
    /// The migration itself runs before this method exists, because the
    /// configuration and the log folders have to be in place before either of
    /// them is read. This only reports it, once the log has a file.
    private func logIdentityMigration() {
        guard let report = DotMain.pendingMigrationReport else { return }
        Log.shared.info("identity.migrated", [
            "configuration": .bool(report.movedConfigurationAndHistory),
            "log": .bool(report.movedLog),
            "welcome_flag": .bool(report.movedWelcomedFlag),
        ])
        DotMain.pendingMigrationReport = nil
    }

    /// Loads the configuration and retires a provider Dot cannot build, in that
    /// order and once per launch.
    ///
    /// Loading and correcting are one call (``ProviderMigration/loadConfiguration(from:probe:)``),
    /// so the configuration cannot be handed on before the correction. It runs
    /// here — after the log has a file, because the correction is reported, and
    /// before ``rebuildProvider()`` and before anything else reads the
    /// selection. The only Keychain question it asks is the attributes-only "is
    /// there a key?", which cannot raise a prompt, so a Keychain prompt can never
    /// leave the app on a provider that was deleted.
    private func loadConfiguration() {
        let loaded = ProviderMigration.loadConfiguration(
            from: DotConfig.defaultURL(),
            probe: injectedLaunchProbe
        )
        config = loaded.config
        // The history file is read against the limit this configuration asks
        // for, so the window, the palette and the menu open with the same list.
        history = HistoryStore.loadEntries(from: historyURL, limit: config.historyLimit)
        // The dwell of the card moved, and a file that never touched the slider
        // holds the old default. The migration rewrites it once and records the
        // revision, so a value the user chooses from now on is left alone.
        let migratedDwell = HUDDwellMigration.apply(to: &config)
        if migratedDwell {
            Log.shared.info("hud.dwell.migrated", [
                "seconds": .double(config.hudDwellSeconds),
                "revision": .int(config.hudDwellRevision),
            ])
        }
        if let correction = loaded.correction {
            launchCorrection = correction
            if !correction.filledEndpoints.isEmpty {
                // A service was named but its endpoint was missing, which builds
                // no provider at all: the app came up able to do nothing and
                // said so only as an error line.
                Log.shared.info("provider.endpoint.filled", [
                    "providers": .string(correction.filledEndpoints.joined(separator: ",")),
                ])
            }
            if !correction.retiredIDs.isEmpty {
                Log.shared.info("provider.retired", [
                    "old": .string(correction.retiredIDs.joined(separator: ",")),
                    "new": .string(correction.selectedID),
                    "key_available": .bool(!correction.awaitingKey),
                ])
            }
        }
        guard migratedDwell || loaded.correction != nil else { return }
        // Nothing can build a retired provider and nothing reads an unmigrated
        // dwell the same way twice, so the file has to hold what this launch
        // uses: the next launch reads it back.
        saveConfiguration()
    }

    // MARK: - HUD

    /// Wires the island's buttons once.
    ///
    /// `HUDView` draws no button without a closure, so every action the card
    /// offers is filled in here. Every closure is weak so the HUD, which the
    /// delegate owns, can never keep the delegate alive.
    func installHUDActions() {
        var actions = HUDActions()
        actions.stop = { [weak self] in self?.stopRecording() }
        actions.cancel = { [weak self] in self?.cancelRecording() }
        actions.copy = { [weak self] in self?.copyLastTranscript() }
        actions.paste = { [weak self] in self?.pasteLastTranscript() }
        // A card that holds versions delivers the one on screen, named at the
        // click, and never re-shows the transcript: that would clear the layer
        // and lose the other versions.
        actions.copyVersion = { [weak self] versionID, take, _ in
            guard let self else { return }
            self.hud.endInlineEditing()
            if self.rewrite.copySelected(versionID: versionID, take: take) {
                self.hud.showActionFeedback(for: .copy, outcome: .copied)
            }
        }
        actions.pasteVersion = { [weak self] versionID, take, _ in
            guard let self else { return }
            self.hud.endInlineEditing()
            switch self.rewrite.pasteSelectedOutcome(versionID: versionID, take: take) {
            case .pasted:
                self.hud.showActionFeedback(for: .paste, outcome: .pasted)
            case .fallbackCopied:
                self.hud.showActionFeedback(for: .paste, outcome: .fallbackCopied)
            case .ignored:
                break
            }
        }
        actions.selectOriginal = { [weak self] in
            guard let self else { return }
            self.hud.endInlineEditing()
            self.rewrite.select(versionID: 0)
        }
        actions.previousVersion = { [weak self] in
            guard let self else { return }
            self.hud.endInlineEditing()
            self.rewrite.selectPrevious()
        }
        actions.nextVersion = { [weak self] in
            guard let self else { return }
            self.hud.endInlineEditing()
            self.rewrite.selectNext()
        }
        actions.rerunRewrite = { [weak self] in
            guard let self else { return }
            self.hud.endInlineEditing()
            self.rerunRewriteWithAccess()
        }
        actions.beginInlineEdit = { [weak self] target in
            guard let self else { return false }
            switch target {
            case .original(let transcript):
                guard transcript == self.hud.transcriptIdentity,
                      self.hud.rewriteSelectedVersionID == nil
                          || self.hud.rewriteSelectedVersionID == 0
                else { return false }
                self.hud.beginInlineEditing(target)
                return true
            case .version(let take, let id):
                guard take == self.rewrite.currentTake,
                      self.rewrite.beginVersionEdit(take: take, versionID: id)
                else { return false }
                self.hud.beginInlineEditing(target)
                return true
            }
        }
        actions.canEditInline = { [weak self] target in
            guard let self, self.hud.inlineEditTarget == target else { return false }
            switch target {
            case .original(let transcript):
                return transcript == self.hud.transcriptIdentity
                    && (self.hud.rewriteSelectedVersionID == nil
                        || self.hud.rewriteSelectedVersionID == 0)
            case .version(let take, let id):
                return take == self.rewrite.currentTake
                    && self.hud.rewriteSelectedVersionID == id
            }
        }
        actions.endInlineEdit = { [weak self] target in
            self?.hud.endInlineEditing(target: target)
        }
        actions.updateTranscript = { [weak self] target, updated in
            guard let self, self.hud.inlineEditTarget == target else { return }
            switch target {
            case .original(let transcript):
                guard transcript == self.hud.transcriptIdentity,
                      self.hud.rewriteSelectedVersionID == nil
                          || self.hud.rewriteSelectedVersionID == 0
                else { return }
                self.applyInlineTranscriptEdit(updated)
            case .version(let take, let id):
                guard self.hud.rewriteSelectedVersionID == id else { return }
                self.rewrite.editVersion(take: take, versionID: id, text: updated)
            }
        }
        actions.rewriteTake = { [weak self] in self?.rewrite.currentTake ?? 0 }
        actions.history = { [weak self] in
            guard let self else { return }
            self.hud.showActionFeedback(for: .history, outcome: .triggered)
            self.openHistory()
        }
        actions.settings = { [weak self] in
            guard let self else { return }
            self.hud.showActionFeedback(for: .settings, outcome: .triggered)
            self.openSettings()
        }
        actions.close = { [weak self] in self?.hud.hide() }
        actions.rewrite = { [weak self] style in
            guard let self else { return }
            self.hud.endInlineEditing()
            self.chooseRewrite(style)
        }
        actions.cancelRewrite = { [weak self] in self?.rewrite.cancelStream() }
        actions.undoRewrite = { [weak self] in self?.rewrite.undo() }
        hud.actions = actions
        rewrite.onChange = { [weak self] card in
            guard let self else { return }
            self.hud.setRewrite(card)
            // Every change of the layer is also a chance to keep the versions
            // it holds. The write is skipped while a draft streams and when the
            // entry already carries this snapshot, so a streamed token never
            // reaches the disk.
            self.persistRewrite(card)
        }
        // A batch of version edits is written once, whether the delay or the
        // end of editing finished it. The runner logs the event without words.
        rewrite.onVersionEditFlush = { [weak self] card, _ in
            guard let self else { return }
            self.persistRewrite(card)
        }
        hud.onVersionEditEnded = { [weak self] in
            self?.rewrite.endVersionEdit()
        }
        // The layer belongs to the card. A card that is replaced or hidden
        // stops the stream and forgets the versions, so a late answer can never
        // attach to words nobody can see.
        hud.onTranscriptEnded = { [weak self] in self?.rewrite.reset() }
        hud.onHide = { [weak self] in
            guard let self else { return }
            self.rewrite.reset()
            if self.launchCardShown {
                self.launchCardShown = false
                self.scheduleFirstUseWarmUp()
            }
            if self.state == .idle {
                self.stopPreviewEscapeWatch()
            }
        }
    }

    /// The runner the island's version actions address.
    var rewriteRunner: RewriteRunner { rewrite }

    /// Keeps the versions and the selection the card is showing.
    ///
    /// The card names the transcript it was built from, and the versions are
    /// attached only to the entry with that text. A cleared or shortened
    /// history is therefore never brought back, an inline edit never inherits
    /// versions built on the old words, and a reset writes nothing at all.
    private func persistRewrite(_ card: RewriteCard?) {
        // A keystroke is not a history write. The runner calls this again once
        // the batch is quiet, and again at once when editing ends.
        guard !rewrite.isVersionEditPending else { return }
        guard let card, let snapshot = RewriteSnapshot(card: card) else { return }
        guard let updated = HistoryStore.storing(snapshot, for: card.original, in: history) else {
            return
        }
        history = updated
        HistoryStore.saveEntriesAsync(history, to: historyURL, limit: config.historyLimit)
        Log.shared.info("history.rewrite.saved", [
            "versions": .int(snapshot.versions.count),
            "selected": .int(snapshot.selectedVersionID),
        ])
        // The archive lists the versions under the take they were made from, so
        // the file a person reads holds the rewrites and not only the words.
        // The instant is the card's own, carried from the delivery: the history
        // keeps the first date it saw for a sentence, and looking the date up
        // there would file today's rewrite under the day the words first
        // arrived. The history above is written first and either way: a folder
        // Dot cannot reach is a line in the Settings row, never a lost
        // transcript.
        RewriteArchiveRequest.file(
            card,
            enabled: config.transcriptArchive.enabled,
            with: { record in
                archive(record.text, at: record.takenAt, versions: record.versions)
            }
        )
    }

    /// Writes one change to the archive, off the main actor.
    ///
    /// One path serves both hooks: a delivered take is a change with no
    /// versions, and a rewrite is the same take with its version list. The disk
    /// work belongs to the ``TranscriptArchive`` actor, so nothing here touches
    /// a day file on the thread that delivers a transcript, and setting
    /// ``archiveStatus`` is the only thing that comes back.
    ///
    /// - Parameters:
    ///   - text: the transcript the change is about.
    ///   - date: when that take was delivered.
    ///   - versions: the completed rewrites, when this change is a rewrite.
    private func archive(_ text: String, at date: Date, versions: [RewriteVersion]? = nil) {
        guard config.transcriptArchive.enabled else { return }
        let settings = config.transcriptArchive
        let archive = transcriptArchive
        let id = UUID()
        let task = archiveSequence.submit { [weak self] in
            let folder = TranscriptArchiveFolder.resolve(settings)
            if let refreshed = folder.refreshedBookmark {
                // The refresh may have taken a while, and the person may have
                // chosen another folder in the meantime. A bookmark for the old
                // folder would put the archive back where they moved it from.
                await MainActor.run {
                    guard let self else { return }
                    guard let stored = TranscriptArchiveFolder.refresh(
                        refreshed,
                        resolvedFrom: settings,
                        current: self.config.transcriptArchive
                    ) else { return }
                    self.config.transcriptArchive.folderBookmark = stored
                    self.saveConfiguration()
                }
            }
            let outcome: TranscriptArchiveStatus
            do {
                if let versions {
                    try await archive.recordVersions(
                        of: text,
                        takenAt: date,
                        versions: versions,
                        folder: folder.url
                    )
                } else {
                    try await archive.recordTake(text, at: date, folder: folder.url)
                }
                Log.shared.info("archive.write", [
                    "characters": .int(text.count),
                    "versions": .int(versions?.count ?? 0),
                ])
                outcome = .saved(Date())
            } catch {
                // The text is never in the log: the words are the one thing a
                // failed write must not put anywhere else. A refusal names its
                // own reason as one word, so the log can be counted; the row
                // gets the sentence.
                let reason = (error as? TranscriptArchiveError)?.logReason
                    ?? error.localizedDescription
                Log.shared.error("archive.write.failed", [
                    "folder": .string(folder.url.path),
                    "reason": .string(reason),
                ])
                outcome = .failed(error.localizedDescription)
            }
            await MainActor.run {
                guard let self else { return }
                self.archiveTasks[id] = nil
                self.archiveStatus = outcome
            }
        }
        archiveTasks[id] = task
    }

    /// Closes every recording entry point and releases what the quit found.
    ///
    /// It is the gate half of ``applicationShouldTerminate``: the live loop and
    /// the stop's task are taken back, the microphone is released without
    /// waiting for the audio queue, and the card's owner is cleared. The disk
    /// work of the quit stays with the termination request so this half can be
    /// run on its own.
    func beginQuit() {
        guard !quitPending else { return }
        quitPending = true
        // The two owners of the card are taken back before anything is written
        // or waited for. The live loop is the only writer of a partial and the
        // stop's task the only writer of a transcript, and neither may publish
        // over the card once the gate is closed.
        endAppleLivePreview(reason: "quit")
        stopLiveTranscription()
        transcriptionTask?.cancel()
        cancelPendingDelivery()
        // What the quit found is released here, on this turn. A start that is
        // still opening is taken back, a live take is claimed and its one drain
        // left on the audio queue, and a take that is already draining only
        // loses its delivery. Nothing in the call waits for the queue, so a
        // route reconciliation running ahead of the drain cannot hold the quit.
        recorder.shutDown()
        recorder.invalidateStopDelivery()
        cancelWatcher.stop()
        stopOwner = nil
    }

    /// Closes the recording entry points, then waits for the archive's writes and
    /// the audio queue's last stop before the log's last line.
    ///
    /// The gate and the recorder's release come first and touch nothing slow: a
    /// take that is opening, running or draining is taken back on this turn, so
    /// nothing starts, opens or publishes after the quit has begun. A day file is
    /// replaced whole, so a write cut off by the process ending is a write that
    /// did not happen. A microphone cut off by the process ending is released by
    /// the system anyway, but joining the drain that was already queued is what
    /// lets the quit finish it instead of leaving it behind the final log line.
    /// AppKit is asked to wait while the work in flight finishes, and answered as
    /// soon as it has, or when the limit ``Shutdown`` keeps runs out.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Stop answering hand-offs as soon as quitting starts. The lease itself
        // stays held until `application.run()` returns.
        SingleInstanceCoordinator.shared?.beginShutdown()
        // A second request while the first is still waiting changes nothing:
        // the drain that is running will answer, and it is already waiting for
        // everything registered.
        guard !archiveShuttingDown else { return .terminateLater }
        // The gate comes first: no state is captured, and nothing waits, until
        // every recording entry point knows the quit has begun.
        beginQuit()
        archiveShuttingDown = true
        // The last version edit is written before the drain is registered, and
        // before the card's own write below could be skipped as still pending.
        hud.endInlineEditing()
        rewrite.endVersionEdit()
        // The card's last versions are written here rather than in
        // `applicationWillTerminate`, so that write is one of the tasks the quit
        // waits for instead of one running underneath it as the process ends.
        persistRewrite(rewrite.card)
        Task { @MainActor in
            await Shutdown.drain(
                pending: { self.takePendingArchiveWrites() },
                reply: { answer in
                    Task { @MainActor in
                        await HistoryStore.drain()
                        NSApplication.shared.reply(toApplicationShouldTerminate: answer)
                    }
                }
            )
        }
        return .terminateLater
    }

    /// The work the quit has not waited for yet, handed over once.
    ///
    /// Taking them out of the list is what tells a later pass of the drain they
    /// were waited for. A write registered while the drain runs is still in the
    /// list and is picked up by the next pass, which is why a request that
    /// arrives after the quit began is drained rather than dropped.
    ///
    /// The archive's writes are not the only work here: a stop that was still
    /// waiting for the audio queue left one drain behind, and it is joined too,
    /// because it releases the microphone. Only that drain is joined, and only
    /// because of the microphone: the stop's delivery was taken back above
    /// before the wait began.
    private func takePendingArchiveWrites() -> [Task<Void, Never>] {
        var pending = Array(archiveTasks.values)
        if let cutoff = recorder.takePendingStopCutoff() {
            pending.append(cutoff)
        }
        archiveTasks = [:]
        return pending
    }

    /// Runs one chip's style against the transcript on the card.
    ///
    /// An existing style selects its latest version; a style that has never run
    /// starts a request. Running another version of a style is the explicit
    /// rerun control, so browsing the versions never silently regenerates.
    private func rerunRewriteWithAccess() {
        let providerID = config.assistant.chat.resolvedProviderID
        guard AssistantProviderCatalogue.row(for: providerID).requiresKey else {
            rewrite.rerun(configuration: config.assistant.rewrite)
            return
        }
        if explainAccessIfNeeded(
            providerID: providerID,
            signature: nil,
            onContinue: { [weak self] resolved in
                guard let self, resolved else { return }
                self.rewrite.rerun(configuration: self.config.assistant.rewrite)
            },
            onDefer: {}
        ) {
            return
        }
        rewrite.rerun(configuration: config.assistant.rewrite)
    }

    private func chooseRewrite(_ style: RewriteStyle) {
        let providerID = config.assistant.chat.resolvedProviderID
        guard AssistantProviderCatalogue.row(for: providerID).requiresKey else {
            rewrite.selectStyle(style, configuration: config.assistant.rewrite)
            return
        }
        if explainAccessIfNeeded(
            providerID: providerID,
            signature: nil,
            onContinue: { [weak self] resolved in
                guard let self, resolved else { return }
                self.rewrite.selectStyle(style, configuration: self.config.assistant.rewrite)
            },
            onDefer: {}
        ) {
            return
        }
        rewrite.selectStyle(style, configuration: config.assistant.rewrite)
    }

    /// Shows the launch card once, after the menu is ready.
    ///
    /// The short delay lets the menu bar item settle, so the greeting does not
    /// race the first menu refresh. A recording that started in the meantime
    /// wins: the card never covers the microphone state.
    private func showLaunchIsland() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, self.state == .idle else { return }
            self.refreshReadyCard()
            self.hud.showReady(shortcut: self.config.hotkey.label)
            self.launchCardShown = true
        }
    }

    /// After the launch card has gone and the app has been idle for a second,
    /// build the card shapes the first take will need. Test processes do not
    /// start one; their probe calls the warm-up directly when its arm asks for it.
    private static var warmUpWindowStatesAllowed: Bool {
        #if DEBUG
        if let override = firstUseWarmUpWindowStatesOverride {
            return HUDWarmUpGate.permitsStart(states: override)
        }
        #endif
        return HUDWarmUpGate.permitsStart(windows: NSApp.windows)
    }

    private func scheduleFirstUseWarmUp() {
        let schedulingAllowed: Bool
        #if DEBUG
        schedulingAllowed = Self.firstUseWarmUpSchedulingOverride || !SingleInstance.runsUnderXCTest()
        #else
        schedulingAllowed = !SingleInstance.runsUnderXCTest()
        #endif
        guard schedulingAllowed, !firstUseWarmUpRan else { return }
        installFirstUseWarmUpObservers()
        // HUD.hide() calls onHide before it clears model.isVisible. The delayed
        // task is the first point where visibility can be trusted, so only the
        // app state and the window gate are checked here.
        guard state == .idle, Self.warmUpWindowStatesAllowed else { return }
        firstUseWarmUpTask?.cancel()
        firstUseWarmUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            guard !Task.isCancelled else { return }
            guard self.state == .idle else {
                self.stopFirstUseWarmUpObservers()
                return
            }
            guard !self.hud.isVisible, Self.warmUpWindowStatesAllowed else { return }
            self.firstUseWarmUpRan = true
            self.stopFirstUseWarmUpObservers()
            self.hud.warmUpFirstUse()
        }
    }

    /// A blocked start is retried by window close and app resignation, never by
    /// polling. Both observers go away once the warm-up ran or a take started.
    private func installFirstUseWarmUpObservers() {
        guard firstUseWarmUpObservers.isEmpty else { return }
        let center = NotificationCenter.default
        firstUseWarmUpObservers.append(NotificationObserverBox(
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.scheduleFirstUseWarmUp() }
            }
        ))
        firstUseWarmUpObservers.append(NotificationObserverBox(
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.scheduleFirstUseWarmUp() }
            }
        ))
    }

    private func stopFirstUseWarmUpObservers() {
        let observers = firstUseWarmUpObservers
        firstUseWarmUpObservers.removeAll()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer.value)
        }
    }

    /// The take builds the same cards the warm-up would have built, and a
    /// take started over the launch card ends without that card's hide.
    private func endFirstUseWarmUpForTake() {
        stopFirstUseWarmUpObservers()
        firstUseWarmUpTask?.cancel()
        firstUseWarmUpRan = true
        launchCardShown = false
    }

#if DEBUG
    func debugMarkLaunchCardShown() {
        launchCardShown = true
    }

    var debugFirstUseWarmUpRan: Bool { firstUseWarmUpRan }

    /// Runs what `beginRecording()` runs for the warm-up when a take really
    /// starts, without opening the microphone in a test.
    func debugNoteTakeStarted() {
        endFirstUseWarmUpForTake()
    }

    /// The key the built provider carries, for the endpoint-binding tests.
    var debugBuiltProviderKey: String? {
        (provider as? OpenAICompatibleProvider)?.apiKey
    }

    /// How many endpoint confirmations have been answered, for the tests.
    private(set) var debugEndpointAnswers = 0
#endif

    /// Tells the ready card which service dictation goes to, and a masked hint
    /// of the key in use. The key is served from the credential cache, so this
    /// never pays a Keychain round trip.
    private func refreshReadyCard() {
        // The hint names the key the next request would carry: a key bound to
        // another address, or one a passive check may not send, is not shown.
        let requestEndpoints = ProviderRegistry.requestEndpoints(for: config.provider, config: config)
        let key: String?
        if !requestEndpoints.isEmpty,
           case .allowed(let allowed) = CredentialEndpointBinding.authorize(
            providerID: config.provider,
            endpoints: requestEndpoints,
            purpose: .passive,
            credentials: resolvedCredentialCache,
            bundle: endpoints.bundle
           ) {
            key = allowed
        } else {
            key = nil
        }
        hud.setActiveService(
            activeServiceLabel,
            keyHint: MaskedKey.describe(key) ?? ""
        )
    }

    /// The active service, named so a person can tell what they are connected to.
    ///
    /// A configured endpoint is named after its host rather than "Custom
    /// endpoint": the whole point of showing it is to answer "what is my speech
    /// going to", and the host is the answer. A service with a real name keeps
    /// that name.
    private var activeServiceLabel: String {
        let preset = ProviderPreset.presenting(config)
        guard preset.id == ProviderPreset.custom.id,
              let host = Self.host(of: config.providers[config.provider]?.baseURL),
              !host.isEmpty
        else {
            return preset.name
        }
        return host
    }

    /// The host of a base URL, without the scheme, path or a trailing slash.
    nonisolated static func host(of baseURL: String?) -> String? {
        guard let baseURL, let url = URL(string: baseURL), let host = url.host else { return nil }
        return host
    }

    /// The default that records whether the welcome has been finished.
    private static let welcomedKey = "dot.welcomed"

    /// Shows the welcome on the first launch after installation.
    ///
    /// The delay leaves the menu bar and the launch card time to settle. The
    /// flag is read again after the delay, so finishing the welcome quickly
    /// can never present it a second time.
    private func scheduleFirstRunWelcome() {
        guard !UserDefaults.standard.bool(forKey: Self.welcomedKey) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self,
                  !UserDefaults.standard.bool(forKey: Self.welcomedKey)
            else { return }
            self.openWelcome()
        }
    }

    // MARK: - Menu actions

    private func handle(_ action: MenuAction) {
        switch action {
        case .toggleRecording:
            toggleRecording()
        case .pasteLast:
            pasteLastTranscript()
        case .copyLast:
            copyLastTranscript()
        case .copyHistory(let text):
            copyHistory(text)
        case .clearHistory:
            confirmClearHistory()
        case .selectMicrophone(let id):
            selectMicrophone(id)
        case .selectLanguage(let id):
            selectLanguage(id)
        case .selectPreset(let id):
            selectPreset(id)
        case .setAPIKey(let id):
            setAPIKey(for: id)
        case .toggleAutoPaste:
            toggleAutoPaste()
        case .toggleFastRecord:
            toggleFastRecord()
        case .toggleLaunchAtLogin:
            toggleLaunchAtLogin()
        case .openHistory:
            openHistory()
        case .openWelcome:
            openWelcome()
        case .openSettings:
            openSettings()
        case .openLog:
            SystemAction.revealLog()
        case .checkForUpdates:
            UpdateController.shared.checkForUpdates(userInitiated: true)
        case .showAbout:
            openSettings(tab: 4)
        case .quit:
            NSApp.terminate(nil)
        }
    }

    /// Builds the state the menu shows.
    ///
    /// The microphones are read again here, so a headset that was plugged in
    /// after launch appears in the menu the next time it opens. The options
    /// carry the configured device even when Dot cannot offer it, so a refresh
    /// never changes the person's choice.
    private func scheduleMenuRefresh() {
        pendingMenuRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingMenuRefresh = nil
            self.refreshMenu()
        }
        pendingMenuRefresh = work
        DispatchQueue.main.async(execute: work)
    }

    private func installStatusItem() {
        statusItem = StatusItemController()
        statusItem.onAction = { [weak self] action in
            self?.handle(action)
        }
        // A menu that is about to be read re-reads the two facts that can have
        // changed without Dot being told: the login item, which the person can
        // switch in System Settings, and the device list, which the cache keeps
        // current from the system's own notifications. It is also the rebuild
        // that brings the history a take wrote into the menu.
        statusItem.onMenuOpen = { [weak self] in
            guard let self else { return }
            let cachedLogin = LaunchAtLogin.isEnabled
            self.refreshMenu()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                LaunchAtLogin.refresh()
                let updated = LaunchAtLogin.isEnabled
                guard updated != cachedLogin else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.refreshMenu()
                }
            }
        }
    }

    private func refreshMenu() {
        #if DEBUG
        menuRefreshCount += 1
        guard !suppressMenuRefreshForTesting else { return }
        menuRebuildCount += 1
        #endif
        var state = MenuState()
        state.isRecording = self.state == .recording
        state.recordShortcut = MenuShortcuts.shortcut(for: config.hotkey)
        state.pasteShortcut = MenuShortcuts.shortcut(for: config.pasteHotkey)
        state.history = history.map(\.text)
        state.microphones = MicrophoneDirectory.options(
            devices: MicrophoneCatalog.devices(),
            configuredUID: config.microphoneDeviceUID
        ).map { MenuMicrophone(id: $0.uid, name: $0.name) }
        state.selectedMicrophoneID = config.microphoneDeviceUID
        let currentModel = config.settings(for: config.provider).model
        state.languages = ProviderLanguageCatalog.menuLanguages(for: config.provider, model: currentModel)
        state.selectedLanguage = ProviderLanguageCatalog.validatedLanguage(
            config.settings(for: config.provider).language,
            for: config.provider,
            model: currentModel
        )
        state.providers = providers
        state.selectedPresetID = ProviderPreset.presenting(config).id
        state.autoPasteEnabled = config.autoPaste
        state.fastRecordEnabled = config.fastRecord
        state.launchAtLogin = LaunchAtLogin.isEnabled
        statusItem?.menuState = state
    }

    /// Writes only the two facts the closed menu bar item shows: whether a
    /// take is recording, which draws the glyph, and Fast Record, which
    /// decides what a click does.
    ///
    /// A take starts, stops and delivers on the frames the card animates, so
    /// it does not rebuild the menu there: reading the microphones, the
    /// login item and the language catalog is work nobody sees until the
    /// menu opens, and opening it rebuilds everything through `onMenuOpen`.
    private func refreshMenuGlyph() {
        #if DEBUG
        menuRefreshCount += 1
        guard !suppressMenuRefreshForTesting else { return }
        #endif
        guard let statusItem else { return }
        let isRecording = state == .recording
        if statusItem.menuState.isRecording != isRecording {
            statusItem.menuState.isRecording = isRecording
        }
        if statusItem.menuState.fastRecordEnabled != config.fastRecord {
            statusItem.menuState.fastRecordEnabled = config.fastRecord
        }
    }

    // MARK: - Recording

    private func toggleRecording() {
        switch state {
        case .starting, .recording:
            // A stop must always go through, even while a key explanation owns
            // the app. A take cannot be left holding a microphone behind a
            // prompt the person has not answered.
            stopRecording()
        case .idle:
            guard !credentialAccessBusy else {
                Log.shared.info("credential.access.busy")
                return
            }
            guard !endpointConfirmationPending else {
                Log.shared.info("credential.endpoint.busy", ["provider": .string(config.provider)])
                return
            }
            startRecording()
        case .working:
            startRecording()
        }
    }

    /// The record key was pressed.
    ///
    /// The press is answered in both modes: it starts a recording when there is
    /// none, and it stops one when there is. The mode only decides what a
    /// *release* means, which is ``recordKeyReleased()``'s question.
    func recordPressed(from trigger: RecordTrigger) {
        switch trigger {
        case .keyboard:
            Log.shared.info("hotkey.pressed", [
                "hotkey": .string(config.hotkey.label),
                "mode": .string(config.recordingMode.rawValue),
            ])
            keyWatcher.noteHotkeyFired()
        case .mouse:
            Log.shared.info("mouse.pressed", [
                "button": .string(config.mouseTriggerButton.rawValue),
            ])
        }
        switch RecordKeyInteraction.action(
            for: .press,
            trigger: trigger,
            configuredMode: config.recordingMode,
            phase: phase
        ) {
        case .start:
            guard !credentialAccessBusy else {
                Log.shared.info("credential.access.busy")
                return
            }
            guard !endpointConfirmationPending else {
                Log.shared.info("credential.endpoint.busy", ["provider": .string(config.provider)])
                return
            }
            if trigger == .keyboard {
                startRecording(fromHotkey: true)
            } else {
                startedFromMouse = true
                startRecording(fromHotkey: false)
            }
        case .stop:
            // The press stops the take in both modes. In hold mode this is the
            // fallback for a release the keyboard state could not read; in
            // toggle mode it is the normal way a recording ends.
            stopRecording()
        case .ignore:
            break
        }
    }

    /// Escape was released: drop the recording without transcribing it.
    private func escapePressed() {
        cancelRecording()
    }

    /// Takes back a take whose microphone is still opening.
    ///
    /// There is no card to close and no audio to drop: the take never became a
    /// recording, so the only trace it leaves is the line that says why it is
    /// gone.
    private func cancelStartingTake() {
        cancelWatcher.stop()
        recorder.cancel()
        state = .idle
        stopOwner = nil
        Log.shared.info("recording.cancelled", [
            "reason": .string("stopped before the microphone started"),
        ])
    }

    /// The phase, for a log line.
    /// The hot key came back up.
    ///
    /// Only ``RecordingMode/hold`` acts on this: the key is the gesture, and
    /// lifting it ends the take. In ``RecordingMode/toggle`` the release is not
    /// an instruction, so a recording started by a press keeps running until
    /// the next press, and the watcher is left running for the two things it
    /// still owes: the secure-input report and the release of the fallback.
    private func recordReleased(from trigger: RecordTrigger) {
        guard RecordKeyInteraction.action(
            for: .release,
            trigger: trigger,
            configuredMode: config.recordingMode,
            phase: phase
        ) == .stop else { return }
        stopRecording()
    }

    /// The state the record key is answered in.
    private var phase: RecordingPhase {
        Self.phase(for: state)
    }

    /// How a state answers the record key.
    ///
    /// A take that is starting is answered as a recording: the microphone is
    /// being opened for it, and the press or the release that ends it means the
    /// person changed their mind, not that they want a second take.
    nonisolated static func phase(for state: State) -> RecordingPhase {
        switch state {
        case .idle: .idle
        case .starting, .recording: .recording
        case .working: .working
        }
    }

    private func startRecording(fromHotkey: Bool = false) {
        // A take opened while the quit is pending would be torn down by the quit
        // a moment later, after asking the system for a microphone.
        guard !quitPending else { return }
        guard state == .idle else { return }
        // A press made while an endpoint confirmation waits is ignored: the
        // alert is the answer to the press that asked for it, and a second
        // press must not stack another alert on top.
        guard !endpointConfirmationPending else {
            Log.shared.info("credential.endpoint.busy", ["provider": .string(config.provider)])
            return
        }
        let selectedID = config.provider
        let signature = providerSignature
        if ProviderPreset.requiresKey(for: selectedID),
           explainAccessIfNeeded(
               providerID: selectedID,
               signature: signature,
               onContinue: { [weak self] resolved in
                   guard let self, resolved else { return }
                   self.applyFirstUseRebuild(
                       providerID: selectedID,
                       signature: signature,
                       askingEndpointConfirmation: true
                   )
                   self.refreshProviders()
                   self.refreshReadyCard()
               },
               onDefer: {}
           ) {
            return
        }
        // A stored key bound to another address, or never bound at a custom
        // one, is asked about before the press sends it. The alert is the
        // answer to this press, as the first-read explanation is.
        if confirmEndpointForPress(providerID: selectedID, signature: signature) {
            return
        }
        startedFromHotkey = fromHotkey
        credentialPressID = selectedID
        credentialPressSignature = signature
        resolveCredentialForFirstUse()

        // There is no point in recording when the transcript could never be
        // made.
        if let provider, !(providerIsAvailable(provider)) {
            hud.showMessage(
                text: "\(selectedProviderName) is not available right now.",
                action: nil
            )
            return
        }

        guard requestMicrophoneAccessIfNeeded() else { return }
        beginRecording()
    }

    /// Explains a first key read and owns the press that asked for it.
    ///
    /// Returns whether the action was consumed. A hold press consumed here is
    /// discarded: no recorder is opened and its release has nothing to stop.
    private func explainAccessIfNeeded(
        providerID: String,
        signature: ProviderSignature?,
        onContinue: @escaping @MainActor (Bool) -> Void,
        onDefer: @escaping @MainActor () -> Void
    ) -> Bool {
        guard !credentialAccessBusy else {
            Log.shared.info("credential.access.busy")
            onDefer()
            return true
        }
        let decision = access.gate.decide(
            providerID: providerID,
            storedProviderIDs: access.storedProviderIDs([providerID]),
            cache: credentials,
            runningSignature: resolvedRunningAccessSignature(),
            recordedSignature: recordedAccessSignature
        )
        guard decision == .explainFirst else { return false }
        credentialAccessBusy = true
        credentialPressID = providerID
        credentialPressSignature = signature
        if provider != nil { credentialRebuildGate.forget(providerID) }
        Log.shared.info("credential.access.explain", ["provider": .string(providerID)])
        access.focus.remember()
        access.focus.activate()
        guard access.presenter.present() else {
            credentialAccessBusy = false
            Log.shared.info("credential.access.deferred", ["provider": .string(providerID)])
            access.focus.restore()
            onDefer()
            return true
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.credentialAccessBusy = false }
            await self.finishExplainedRead(
                providerID: providerID,
                onContinue: onContinue
            )
        }
        return true
    }

    /// Reads once off the actor, records the build only for a real answer, and
    /// restores the application the person came from before the action resumes.
    private func finishExplainedRead(
        providerID: String,
        onContinue: @escaping @MainActor (Bool) -> Void
    ) async {
        let readsBefore = credentials.readCount
        credentials.retryDenied(for: providerID)
        let found = await credentials.resolveFound(providerID)
        let performedRead = credentials.readCount > readsBefore
        if performedRead, found {
            let signatureReader = access.runningSignature
            let signature = await Task.detached(
                priority: .utility,
                operation: { signatureReader() }
            ).value
            if let signature {
                _ = try? access.marker.write(signature: signature)
                recordedAccessSignature = signature
            }
            Log.shared.info("credential.access.resolved", ["provider": .string(providerID)])
        } else if !found {
            let reason = access.observation(providerID)?.failure ?? .failed
            Log.shared.info("credential.access.\(reason.rawValue)", [
                "provider": .string(providerID),
            ])
        }
        access.focus.restore()
        onContinue(found)
    }

    /// Asks for the microphone when the system has not answered yet.
    ///
    /// It is the permission half of the press, kept apart from the credential
    /// work so the answer's quit gate can be run on its own.
    ///
    /// - Returns: whether recording may begin now. A pending prompt answers on
    ///   its own task, which asks the quit gate again when it lands.
    func requestMicrophoneAccessIfNeeded() -> Bool {
        switch microphoneAccess.status() {
        case .authorized:
            return true
        case .notDetermined:
            Log.shared.info("microphone.requesting")
            Task { @MainActor in
                let granted = await self.microphoneAccess.request()
                Log.shared.info("microphone.answered", ["granted": .bool(granted)])
                if granted {
                    self.beginRecording()
                } else {
                    // The answer can arrive after the quit began: a card about
                    // a microphone Dot will not use must not be drawn then.
                    guard !self.quitPending else { return }
                    self.showMicrophoneDenied()
                }
            }
            return false
        default:
            showMicrophoneDenied()
            return false
        }
    }

    /// Starts a take whose mouse press has already ended, the branch a quick
    /// click takes while the microphone permission is being answered. It
    /// writes no setting, so a test can drive it without a configuration save.
    func beginRecordingAfterMousePressEnded() {
        startedFromMouse = true
        beginRecording()
    }

    private func beginRecording() {
        // The microphone prompt can be answered after the quit began, and the
        // answer arrives here rather than through the press.
        guard !quitPending else { return }
        // The microphone prompt is answered on a path of its own, and the
        // person may press the shortcut again while it is up. The second
        // answer must not open a second recording over the first.
        guard state == .idle else { return }
        cancelPendingDelivery()
        // In hold mode the press may already be over: the microphone prompt
        // takes long enough for a quick tap to end while it is up, and a
        // recording whose key was released can never be stopped by that key.
        // In toggle mode the press that started the take *has* ended by design,
        // so a tap that outruns the prompt is a recording like any other.
        if startedFromHotkey, config.recordingMode == .hold, !keyWatcher.isPressActive {
            Log.shared.info("recording.skipped", ["reason": .string("the press was over")])
            startedFromHotkey = false
            return
        }
        if startedFromMouse, !mouseTrigger.isPressActive {
            Log.shared.info("recording.skipped", ["reason": .string("the mouse press was over")])
            startedFromMouse = false
            return
        }
        startedFromHotkey = false
        startedFromMouse = false
        endFirstUseWarmUpForTake()
        // A take that actually starts clears the previous rewrite layer. A
        // press that ended early leaves the visible transcript and its edit
        // session alone.
        rewrite.reset()
        // The paste target is the app that was frontmost at the press. Opening
        // the microphone takes as long as the device takes, and by the time the
        // take ends a card of Dot's own may have been in front: asking now is
        // asking the right question.
        let frontmost = NSWorkspace.shared.frontmostApplication
        frontmostAtPress = FrontmostApp(
            processIdentifier: frontmost?.processIdentifier,
            bundleIdentifier: frontmost?.bundleIdentifier
        )
        frontmostNameAtPress = frontmost?.localizedName
        let pressedAt = CACurrentMediaTime()
        pendingPreviewWorkItem?.cancel()
        pendingPreviewWorkItem = nil
        if let monitor = previewEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            previewEscapeMonitor = nil
        }
        state = .starting
        cancelWatcher.watch(keyCode: Self.escapeKeyCode, reportsUnannouncedPresses: true)
        recorder.start(deviceUID: config.microphoneDeviceUID) { [weak self] report in
            guard let self else { return }
            // The answer can arrive after the quit began, and a microphone that
            // opened while the answer was in flight is one the quit could not
            // take back. Nothing is published then, and a success that won the
            // race is released here rather than left running until the process
            // ends.
            guard !self.quitPending else {
                if case .success = report.result {
                    self.recorder.shutDown()
                }
                return
            }
            // A start that a stop took back can still answer while the next take
            // is opening: only the newest start's answer is the app's to act on.
            guard report.generation == self.recorder.startGeneration else { return }
            switch report.result {
            case .success:
                self.microphoneOpened(
                    pressedAt: pressedAt,
                    openedDeviceUID: report.openedDeviceUID
                )
            case .failure(.permissionDenied):
                self.cancelWatcher.stop()
                self.state = .idle
                self.showMicrophoneDenied()
            case .failure(.cancelled):
                self.cancelWatcher.stop()
                // A stop or an Escape took the take back while the engine was
                // opening; that path has already said so in the log and set
                // the state. Nothing is left here to undo.
                break
            case .failure(let error):
                self.cancelWatcher.stop()
                self.state = .idle
                self.hud.showMessage(text: error.localizedDescription, action: nil)
                Log.shared.error("recorder.start.failed", [
                    "error": .string(error.localizedDescription),
                ])
            }
        }
    }

    /// Opens the card for a take whose microphone is running.
    ///
    /// Everything here used to run on the press, after a synchronous start. It
    /// runs in the start's completion now, so the press is answered as soon as
    /// the audio queue has been handed the work.
    ///
    /// - Parameters:
    ///   - pressedAt: when the record key was answered, for the timing line.
    ///   - openedDeviceUID: the microphone the take actually opened, which is the
    ///     device every calibration of this take belongs to.
    private func microphoneOpened(pressedAt: CFTimeInterval, openedDeviceUID: String?) {
        guard state == .starting else { return }
        // The card only appears once the microphone really runs: a live-looking
        // meter over a system dialog would be a lie. The device is the one the
        // take opened, not the one the configuration asks for: a take that fell
        // back to the system default input because the device list did not answer
        // must not be calibrated as the configured microphone. It is written
        // directly rather than through ``applyCalibration(for:)``, which refuses
        // to touch a take that is already running.
        recordingDeviceUID = openedDeviceUID
        hud.setCalibration(
            MicrophoneCalibrationBook.calibration(
                for: openedDeviceUID,
                in: config.microphoneCalibration
            )
        )
        state = .recording
        hud.showRecording(elapsed: "0:00")
        startLiveTranscription()
        keyWatcher.watch(keyCode: config.hotkey.keyCode)
        refreshMenuGlyph()
        Log.shared.info("recording.started", [
            "purpose": .string("dictation"),
        ])
        // One line with the three numbers that say where a take's first
        // instant went: the wait for the audio queue, the engine, and the whole
        // of it up to the card being on screen.
        if let timing = recorder.lastStartTiming {
            Log.shared.info("recording.start.timing", [
                "queue_wait": .int(timing.queueWaitMilliseconds),
                "engine": .int(timing.engineMilliseconds),
                "total": .int(Int(((CACurrentMediaTime() - pressedAt) * 1000).rounded())),
            ])
        }
    }

    private func stopRecording() {
        // A take whose microphone is still opening has nothing to stop yet: the
        // press takes it back before the card ever appears.
        if state == .starting {
            cancelStartingTake()
            return
        }
        if state == .idle, hud.isPreviewing {
            dismissSettingsPreview()
            return
        }
        guard !quitPending else { return }
        guard state == .recording else { return }
        endAppleLivePreview(reason: "stop")
        // The take is claimed before anything suspends. A route reconciliation
        // that is already on the audio queue holds it for as long as the device
        // takes to restart, and the card must not stay on recording for that:
        // the claim releases the clock and the observer here, and queues the one
        // drain behind whatever the queue was doing.
        let elapsedAtStop = recorder.elapsed
        guard let claim = recorder.claimStop() else { return }
        recordingElapsed = elapsedAtStop
        cancelWatcher.stop()
        let inFlightLiveTask = liveTask
        liveTask = nil
        let ledgerSnapshot = self.ledger
            ?? TranscriptLedger(commitSeconds: maxSegmentSeconds(self.provider))
        let capturedBook = config.microphoneCalibration

        // The guard reads the frontmost application when the words are ready,
        // not when the recording stops: the transcript can arrive seconds
        // later, and what is frontmost then is where a paste lands.
        stopOwner = claim
        transcriptionTask = StopResponse.perform(StopHandoff(
            hud: hud,
            ledger: ledgerSnapshot,
            liveTask: inFlightLiveTask,
            capturedBook: capturedBook,
            currentBook: { [weak self] in self?.config.microphoneCalibration ?? [:] },
            isTerminating: { [weak self] in self?.isTerminating ?? true },
            ownsCard: { [weak self] in
                guard let self else { return false }
                return Self.cardBelongsTo(claim, state: self.state, owner: self.stopOwner)
            },
            enterWorking: { [weak self] in self?.state = .working },
            markMenuNotRecording: { [weak self] in
                guard let self else { return }
                #if DEBUG
                guard !self.suppressMenuRefreshForTesting else { return }
                #endif
                self.statusItem?.menuState.isRecording = false
            },
            clearLedger: { [weak self] in self?.ledger = nil },
            finishEmpty: { [weak self] in
                guard let self else { return }
                self.ledger = nil
                self.finishWork()
            },
            applyCalibration: { [weak self] book, entry in
                guard let self else { return }
                // ConfigStore.onWrite schedules the debounced save.
                // applicationWillTerminate calls saveConfiguration before it
                // cancels this task, so a queued write is flushed on the way out.
                self.config.microphoneCalibration = book
                Log.shared.info("microphone.calibration.learned", [
                    "recordings": .int(entry.observedSamples),
                    "floor_dbfs": .double(entry.noiseFloorDBFS),
                    "peak_dbfs": .double(entry.peakDBFS),
                    "speech_dbfs": entry.speechDBFS.map(LogValue.double) ?? .null,
                ])
            },
            observe: { samples, peak, device, book, at in
                await Task.detached(priority: .userInitiated) {
                    stopCalibrationLearning(
                        samples: samples,
                        peakDBFS: peak,
                        deviceUID: device,
                        book: book,
                        at: at
                    )
                }.value
            },
            transcribe: { [weak self] request, prefix in
                guard let self else { return "" }
                // The floor and the segment cap are read once, here, and passed
                // through to the transcriber: they decide both the plan
                // announced below and the requests that are really made, so a
                // setting that changes while the tail is prepared cannot make
                // the two disagree.
                let floor = self.silenceFloorDBFS
                let segmentSeconds = self.maxSegmentSeconds(self.provider)
                // The copy of the tail, its trim and its segment count all
                // scale with the length of the take. They run off the main
                // actor so a long stop leaves the card, the menu and the paste
                // free, and only the copied tail and the plan come back.
                let tail = await StopTailWork.prepare(
                    request,
                    noiseFloorDBFS: floor,
                    maxSegmentSeconds: segmentSeconds
                )
                Log.shared.info("transcription.tail", [
                    "samples": .int(tail.samples.count),
                    "segments": .int(tail.segments),
                    "final_samples": .int(ledgerSnapshot.committedSamples),
                ])
                return try await self.transcribe(
                    samples: tail.samples,
                    prefix: prefix,
                    total: tail.segments,
                    noiseFloorDBFS: floor,
                    segmentSeconds: segmentSeconds
                )
            },
            drained: { [weak self] recording in
                self?.recordingElapsed = recording.duration
                // The take's numbers are final here, after the converter's tail
                // is in, which is why the line waits for the queue.
                Log.shared.info("recording.stopped", [
                    "duration_s": .double(recording.duration),
                    "samples": .int(recording.sampleCount),
                    "peak_dbfs": .double(recording.peakDBFS),
                    "final_samples": .int(ledgerSnapshot.committedSamples),
                    "final_chunks": .int(ledgerSnapshot.committedText.count),
                ])
            },
            deliver: { [weak self] text, source, samples in
                guard let self else { return }
                switch source {
                case .complete:
                    Log.shared.info("transcription.reused", [
                        "samples": .int(samples),
                        "characters": .int(text.count),
                    ])
                case .live:
                    Log.shared.info("transcription.fastpath.reusedProvisional", [
                        "samples": .int(samples),
                        "characters": .int(text.count),
                    ])
                case .tail:
                    break
                case .fallback:
                    Log.shared.info("transcription.tail.fallbackToPrefix", [
                        "characters": .int(text.count),
                    ])
                }
                self.handleTranscript(text)
            },
            abandon: { [weak self] in self?.abandonTranscription() },
            fail: { [weak self] error in self?.handleFailure(error) }
        ), claim: claim)
    }

    /// Drops the recording without sending it anywhere.
    private func cancelRecording() {
        if state == .starting {
            cancelStartingTake()
            return
        }
        if state == .idle, hud.isPreviewing {
            dismissSettingsPreview()
            return
        }
        guard state == .recording else { return }
        cancelWatcher.stop()
        endAppleLivePreview(reason: "cancel")
        stopLiveTranscription()
        cancelPendingDelivery()
        ledger = nil
        recorder.cancel()
        state = .idle
        stopOwner = nil
        refreshMenuGlyph()
        hud.cancel()
        hud.showMessage(text: "Recording cancelled.", symbol: "xmark.circle")
        Log.shared.info("recording.cancelled")
    }

    // MARK: - Microphone calibration

    /// Tells the card what is known about a microphone.
    ///
    /// A running take keeps the window of the device that is actually
    /// recording: changing the picker while it is open must not rescale the
    /// waveform halfway through. The next take picks the change up.
    private func applyCalibration(for device: String?) {
        guard state != .recording else { return }
        hud.setCalibration(
            MicrophoneCalibrationBook.calibration(for: device, in: config.microphoneCalibration)
        )
    }

    /// Folds a finished take into the book of what is known about the
    /// microphone that recorded it.
    ///
    /// Only measurements are folded: the room floor and the loudest moment. The
    /// samples are never scaled, filtered or gated, so the WAV a provider
    /// receives is byte for byte the WAV it would have received before the
    /// calibration existed.
    /// The device a finished take's calibration belongs to, if any.
    ///
    /// A take that ran on two devices has no single microphone to teach: its
    /// floor and its peak are a mixture, so nothing is folded for it. A take
    /// whose device was never named has nothing to file against. The decision is
    /// made from the take alone, which is what keeps a stale `recordingDeviceUID`
    /// out of the calibration book.
    nonisolated static func calibrationTarget(for recording: Recorder.Recording) -> String? {
        guard !recording.spannedDevices else { return nil }
        return recording.deviceUID
    }

    /// Whether a claimed stop still owns the card it took.
    ///
    /// The card is owned only while the app is working and this stop is the one
    /// that took it. A newer stop replaces the owner, so an answer that arrives
    /// after it cannot finish, hide or paste over the newer card.
    nonisolated static func cardBelongsTo(
        _ claim: Recorder.StopClaim,
        state: State,
        owner: Recorder.StopClaim?
    ) -> Bool {
        guard case .working = state else { return false }
        return owner === claim
    }

    private func learn(from recording: Recorder.Recording) {
        guard let device = Self.calibrationTarget(for: recording),
              let observation = MicrophoneCalibrationBook.observation(
                  samples: recording.samples,
                  peakDBFS: recording.peakDBFS
              )
        else { return }
        let book = MicrophoneCalibrationBook.folding(
            config.microphoneCalibration,
            observation: observation,
            device: device,
            now: Date()
        )
        guard book != config.microphoneCalibration else { return }
        config.microphoneCalibration = book
        saveConfiguration()
        let entry = MicrophoneCalibrationBook.calibration(for: device, in: book)
        Log.shared.info("microphone.calibration.learned", [
            "recordings": .int(entry?.observedSamples ?? 0),
            "floor_dbfs": .double(entry?.noiseFloorDBFS ?? 0),
            "peak_dbfs": .double(entry?.peakDBFS ?? 0),
            "speech_dbfs": entry?.speechDBFS.map(LogValue.double) ?? .null,
        ])
    }

    // MARK: - Live partial transcription

    /// The shape and the cadence of the live partial requests.
    private enum Live {
        /// The most audio one committed chunk may hold, in seconds, however
        /// long a request the provider accepts.
        ///
        /// A commit ends the open audio and starts a new request, so this
        /// bounds how long the card can go without final text. It is a cadence
        /// of the live loop, not a capability of a provider: the request itself
        /// never carries more than ``maxSegmentSeconds(_:)``.
        static let maximumCommitSeconds = 60
        /// How long a failed-take recovery waits for the live request it
        /// cancelled before sending the tail.
        ///
        /// A cancelled request can still be finishing on the wire; a tail sent
        /// over it would put two uploads of one take at the service. A request
        /// that ignores cancellation longer than that is left behind. A normal
        /// stop cancels the live request without this wait.
        static let partialWait: Duration = .milliseconds(1000)
        /// How many consecutive failures end the loop.
        static let failureLimit = 5
        /// The longest error text that reaches the log, in characters.
        ///
        /// A service that answers with an HTML error page would otherwise put
        /// kilobytes of markup on one line of a file a person has to read. The
        /// head of the message carries the diagnosis; the rest does not.
        static let errorCharacters = 160
    }

    /// Starts transcribing the recording while the user is still speaking.
    ///
    /// The loop does two things, in this order, one request at a time:
    ///
    /// 1. **Commit.** When a whole ``Live/maximumCommitSeconds`` chunk of new
    ///    audio is available it is sent once and its text becomes final.
    ///    Committed audio is never sent again, not by the next partial and not
    ///    by the stop.
    /// 2. **Preview.** Otherwise it sends the tail that is still open, so the
    ///    card can show what the user just said. The partial never reaches back
    ///    into committed audio.
    ///
    /// The provider is captured once, at the start of the recording: a
    /// recording is never transcribed by a provider the user switched to in the
    /// middle of it. The on-device provider streams its own preview from one
    /// analyzer, while the stop still sends the whole take through the one-shot
    /// path. Its ledger stays open so no preview text can become delivered text.
    ///
    /// The loop sends one request at a time: a slow answer delays the next
    /// attempt instead of overlapping it, and cancellation is checked after
    /// every await, so a late partial never reaches the card.
    private func startLiveTranscription() {
        endAppleLivePreview(reason: "restart")
        stopLiveTranscription()
        guard let provider else {
            ledger = TranscriptLedger(commitSeconds: maxSegmentSeconds(nil))
            return
        }
        if provider.id == ProviderIdentifier.apple {
            ledger = TranscriptLedger(commitSeconds: maxSegmentSeconds(provider))
            if #available(macOS 26.0, *) {
                startAppleLivePreview(provider: provider)
            }
            return
        }
        let commitSeconds = min(Live.maximumCommitSeconds, maxSegmentSeconds(provider))
        ledger = TranscriptLedger(commitSeconds: commitSeconds)
        let settings = config.settings(for: provider.id)
        liveTask = Task { @MainActor [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, self.state == .recording, !self.quitPending,
                      let currentLedger = self.ledger else { return }
                let sampleCount = self.recorder.sampleCount
                if sampleCount <= 0 {
                    try? await Task.sleep(for: LivePacing.delay(after: .nothingDue))
                    continue
                }
                let committed = currentLedger.committedSamples
                let prepared = await LiveTranscriptionAnalyzer.shared.prepare(
                    ledger: currentLedger,
                    sampleCount: sampleCount,
                    store: self.recorder.takeStore,
                    noiseFloorDBFS: self.silenceFloorDBFS
                )
                guard !Task.isCancelled, self.state == .recording, !self.quitPending else { return }
                let afterWait = CFAbsoluteTimeGetCurrent()
                guard prepared.plan != nil, let request = prepared.request else {
                    try? await Task.sleep(for: LivePacing.delay(after: .nothingDue))
                    continue
                }
                let reqRange = request.range
                let isCommit = request.isCommit
                let commitUpTo = request.commitUpTo
                let wav = request.wav
                self.hud.recordLiveTranscriptionMainActor(
                    ms: (CFAbsoluteTimeGetCurrent() - afterWait) * 1000
                )
                let step: LivePacing.Step
                do {
                    let text = try await provider.transcribe(
                        wav: wav,
                        model: settings.model,
                        language: settings.language
                    )
                    // The quit is asked on this turn as well as at the top of
                    // the loop: a partial that lands after the gate closed must
                    // not reach the ledger or the card.
                    guard !Task.isCancelled, self.state == .recording, !self.quitPending else { return }
                    let textReceived = CFAbsoluteTimeGetCurrent()
                    failures = 0
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    step = LivePacing.Step(isCommit: isCommit, text: trimmed)
                    if isCommit {
                        self.ledger?.commit(range: committed..<commitUpTo, text: trimmed)
                        Log.shared.info("live.committed", [
                            "characters": .int(trimmed.count),
                            "samples": .int(reqRange.count),
                            "committed_samples": .int(self.ledger?.committedSamples ?? 0),
                        ])
                    } else if !trimmed.isEmpty {
                        self.ledger?.recordProvisional(range: reqRange, text: trimmed)
                    }
                    self.hud.showLiveText(
                        WordReplacement.apply(self.config.wordReplacements, to: self.ledger?.displayText ?? "")
                    )
                    let afterCommit = CFAbsoluteTimeGetCurrent()
                    self.hud.recordLiveTranscriptionMainActor(ms: (afterCommit - textReceived) * 1000)
                } catch {
                    guard !Task.isCancelled, self.state == .recording, !self.quitPending else { return }
                    step = .stalled
                    switch LiveFailureOutcome(error: error) {
                    case .noText:
                        failures = 0
                        if isCommit {
                            Log.shared.info("live.no_text", [
                                "stage": .string("commit"),
                                "range_start": .int(reqRange.lowerBound),
                                "samples": .int(reqRange.count),
                            ])
                        }
                    case .count:
                        failures += 1
                        Log.shared.warn("live.failed", [
                            "error": .string(Self.shortDescription(of: error)),
                            "attempt": .int(failures),
                            "stage": .string(isCommit ? "commit" : "provisional"),
                            "range_start": .int(reqRange.lowerBound),
                            "samples": .int(reqRange.count),
                            "wav_bytes": .int(wav.count),
                        ])
                        if failures >= Live.failureLimit || Self.stopsLiveImmediately(error) {
                            return
                        }
                    }
                }
                let delay = LivePacing.delay(after: step)
                if delay > .zero {
                    try? await Task.sleep(for: delay)
                }
            }
        }
    }

    /// Starts a preview that is never allowed into the delivery ledger.
    ///
    /// The store is taken once because it survives converter rebuilds, and the
    /// feeder reads it from sample zero on a worker of its own. Every publish
    /// rechecks the take's token on the main actor, so a result that arrives
    /// after Stop, Escape, quit or a new take is dropped.
    @available(macOS 26.0, *)
    private func startAppleLivePreview(provider: any Provider) {
        guard let store = recorder.takeStore else {
            Log.shared.info("live.apple.ended", [
                "reason": .string("setup"),
                "results": .int(applePreviewResultCount),
            ])
            return
        }
        applePreviewToken &+= 1
        let token = applePreviewToken
        let flag = AppleLivePreviewFlag(token: token)
        applePreviewFlag = flag
        applePreviewResultCount = 0
        applePreviewFirstTextLogged = false
        applePreviewEnded = false
        let accumulator = AppleLivePreviewAccumulator()
        let startedAt = CACurrentMediaTime()
        let localeIdentifier = (provider as? AppleSpeechProvider)?.localeIdentifier ?? "en_US"
        Log.shared.info("live.apple.started", ["locale": .string(localeIdentifier)])
        applePreviewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.canPublishApplePreview(token: token, flag: flag) else { return }
            let engine: any AppleLiveSpeechEngine = {
                #if DEBUG
                if let factory = self.applePreviewEngineFactory { return factory() }
                #endif
                return AppleSpeechStreamingEngine()
            }()
            let session = AppleSpeechLiveSession(
                engine: engine,
                source: store,
                isCurrent: { flag.matches(token) },
                suppliedLocale: {
                    #if DEBUG
                    self.applePreviewLocaleForTesting
                    #else
                    nil
                    #endif
                }(),
                assets: {
                    #if DEBUG
                    self.applePreviewAssetsForTesting ?? .shared
                    #else
                    .shared
                    #endif
                }(),
                onResult: { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self, self.canPublishApplePreview(token: token, flag: flag) else { return }
                        let text = accumulator.apply(result)
                        self.applePreviewResultCount += 1
                        if !self.applePreviewFirstTextLogged, !text.isEmpty {
                            self.applePreviewFirstTextLogged = true
                            Log.shared.info("live.apple.first_text", [
                                "ms": .int(Int(((CACurrentMediaTime() - startedAt) * 1000).rounded())),
                            ])
                        }
                        self.hud.showLiveText(WordReplacement.apply(self.config.wordReplacements, to: text))
                    }
                },
                onTermination: { [weak self] reason in
                    Task { @MainActor [weak self] in
                        guard let self, self.canPublishApplePreview(token: token, flag: flag) else { return }
                        self.endAppleLivePreview(reason: reason.rawValue)
                    }
                }
            )
            guard self.canPublishApplePreview(token: token, flag: flag) else {
                self.cancelStaleApplePreviewSession(session)
                return
            }
            self.applePreviewSession = session
            do {
                try await session.start(localeIdentifier: localeIdentifier)
            } catch {
                self.endApplePreviewSession(session, token: token, reason: "setup")
                return
            }
            guard self.canPublishApplePreview(token: token, flag: flag) else {
                self.endApplePreviewSession(session, token: token, reason: "cancelled")
                return
            }
        }
    }

    /// The gate every main-actor preview publish goes through.
    private func canPublishApplePreview(token: UInt64, flag: AppleLivePreviewFlag) -> Bool {
        applePreviewToken == token
            && flag.matches(token)
            && state == .recording
            && !quitPending
            && !Task.isCancelled
    }

    /// Ends only the session a startup completion belongs to.
    ///
    /// A startup that resumed after the take ended must never reach the state a
    /// newer take owns. The token decides which session the main actor may
    /// change; a stale session is cleaned up on its own.
    private func endApplePreviewSession(
        _ session: any AppleLiveSessionControlling,
        token: UInt64,
        reason: String
    ) {
        guard applePreviewToken == token else {
            cancelStaleApplePreviewSession(session)
            return
        }
        endAppleLivePreview(reason: reason)
    }

    private func cancelStaleApplePreviewSession(_ session: any AppleLiveSessionControlling) {
        session.finishInputNow()
        Task.detached(priority: .utility) {
            await session.cancelAndFinishNow()
        }
    }

    /// Invalidates the preview on the caller's turn and leaves its cleanup behind.
    private func endAppleLivePreview(reason: String) {
        guard applePreviewFlag != nil || applePreviewTask != nil || applePreviewSession != nil else { return }
        applePreviewToken &+= 1
        applePreviewFlag?.invalidate()
        applePreviewFlag = nil
        if state == .recording, ["overflow", "stalled", "analyzer", "feed"].contains(reason) {
            hud.showLiveText("")
        }
        let session = applePreviewSession
        let task = applePreviewTask
        applePreviewSession = nil
        applePreviewTask = nil
        task?.cancel()
        session?.finishInputNow()
        if let session {
            Task.detached(priority: .utility) {
                await session.cancelAndFinishNow()
            }
        }
        if !applePreviewEnded {
            applePreviewEnded = true
            Log.shared.info("live.apple.ended", [
                "reason": .string(reason),
                "results": .int(applePreviewResultCount),
            ])
        }
    }

    /// Stops the live loop. Safe to call when there is none.
    private func stopLiveTranscription() {
        liveTask?.cancel()
        liveTask = nil
    }

    /// Whether the provider cannot serve partials at all.
    private nonisolated static func stopsLiveImmediately(_ error: Error) -> Bool {
        guard let error = error as? ProviderError else { return false }
        switch error {
        case .unavailable, .missingCredential, .unsupported:
            return true
        default:
            return false
        }
    }

    /// A short error for the log. It never contains the audio or a transcript.
    private nonisolated static func shortDescription(of error: Error) -> String {
        let text: String
        if let providerError = error as? ProviderError {
            text = providerError.errorDescription ?? providerError.localizedDescription
        } else {
            text = error.localizedDescription
        }
        return String(text.prefix(Live.errorCharacters))
    }

    /// Sends the audio that is still open, one segment at a time.
    ///
    /// The prefix is the text of the chunks the live loop already committed;
    /// this call only pays for the tail.
    ///
    /// The floor of the microphone is passed with the samples so the room tone
    /// the take opens on is cut before the model hears it. The transcriber
    /// writes the one event that describes the cut, because this is the call
    /// that closes a take and a take has one trim.
    ///
    /// The floor and the segment cap are the caller's, read once before the
    /// tail was prepared: the plan the caller announced and the segments made
    /// here are decided by the same two values, so a setting that changed in
    /// between cannot make the announced count differ from the requests sent.
    ///
    /// - Parameters:
    ///   - samples: the tail, in 16 kHz mono samples.
    ///   - prefix: the text that is already final.
    ///   - total: how many requests the tail needs, for the card's progress.
    ///   - noiseFloorDBFS: the room floor the tail was planned with, or `nil`.
    ///   - segmentSeconds: the segment cap the tail was planned with.
    private func transcribe(samples: [Int16], prefix: String, total: Int, noiseFloorDBFS: Double?, segmentSeconds: Int) async throws -> String {
        let selectedID = config.provider
        if CredentialFirstUse.takeNeedsRebuild(
            providerAvailable: provider != nil,
            providerID: selectedID,
            cache: credentials,
            providerBuiltWithoutKey: providerBuiltWithoutKey,
            buildGeneration: providerBuildGeneration
        ) {
            // The press that opened the take may still be waiting on a prompt,
            // or the prompt may have resolved while its rebuild callback was
            // queued behind this stop. A key that appeared in Settings is a new
            // answer even when the provider itself is still non-nil.
            if provider != nil { credentialRebuildGate.forget(selectedID) }
            if !ProviderPreset.canBuildWithoutKey(config), !credentials.hasResolvedKey(for: selectedID) {
                await CredentialFirstUse.resolve(selectedID, cache: credentials)
            }
            try Task.checkCancellation()
            applyFirstUseRebuild(
                providerID: selectedID,
                signature: credentialPressSignature ?? providerSignature
            )
        }
        guard let provider else {
            throw ProviderError.unavailable("There is no provider.")
        }
        let settings = config.settings(for: provider.id)
        let report = try await Transcriber.transcribe(
            samples: samples,
            provider: provider,
            model: settings.model,
            language: settings.language,
            noiseFloorDBFS: noiseFloorDBFS,
            maxSegmentSeconds: segmentSeconds,
            progress: nil
        )
        if !report.isComplete {
            Log.shared.warn("transcription.partial", [
                "succeeded": .int(report.succeeded),
                "failed": .int(report.failed),
                "total": .int(report.total),
            ])
        }
        if total != report.total {
            Log.shared.warn("transcription.replanned", [
                "announced": .int(total),
                "sent": .int(report.total),
            ])
        }
        return TranscriptLedger.join([prefix, report.text])
    }

    /// A WAV of one range of the take, with the room tone at its edges cut.
    ///
    /// The live loop sends from the start of the take on its first request, and
    /// a take begins with the tone of the room, not with the first word: that
    /// quiet lead-in is what the model answers with a list number. The same
    /// trimmer and the same floor as the stop are used here, so both paths hand
    /// the provider audio that starts on speech.
    ///
    /// The trim is not logged here. One take makes several live requests, and
    /// the one event that describes a take's trim is written by the stop.
    ///
    /// - Parameter range: the samples to send, as offsets from the start of the
    ///   recording.
    /// - Returns: `nil` when the range holds nothing that has arrived yet.
    private func uploadWAV(range: Range<Int>) -> Data? {
        let samples = recorder.samples(in: range)
        guard !samples.isEmpty else { return nil }
        guard let floor = silenceFloorDBFS else { return WAVWriter.encode(samples: samples) }
        let trim = SilenceTrim.trim(samples, noiseFloorDBFS: floor)
        guard trim.range != 0..<samples.count else { return WAVWriter.encode(samples: samples) }
        return WAVWriter.encode(samples: Array(samples[trim.range]))
    }

    /// The longest segment one request may carry, in seconds.
    ///
    /// The length is a capability of the provider: it is what the service
    /// accepts in one request, and it is declared there rather than here.
    /// `config.maxSegmentSeconds` can lower it for every provider at once, and
    /// a value of `0` leaves the provider's own capability in force.
    private func maxSegmentSeconds(_ provider: (any Provider)?) -> Int {
        guard let provider else { return Segmenter.defaultSegmentSeconds }
        let configured = config.maxSegmentSeconds
        guard configured > 0 else { return provider.maxSegmentSeconds }
        return min(provider.maxSegmentSeconds, configured)
    }

    /// Ends a take whose microphone failed and recovers the audio it captured.
    ///
    /// The take is stopped, not thrown away: the recorder keeps the samples of
    /// a failed capture and ``Recorder/stop()`` hands them over, the committed
    /// prefix of the transcript is reused, and only the audio that was never
    /// transcribed is sent. Exactly one ``handleTranscript(_:)`` runs on this
    /// path, so a recovered take is pasted once.
    ///
    /// - Parameter message: why the microphone stopped, from the recorder.
    private func failRecording(_ message: String) {
        // A failed take publishes a recovery through the same task the quit
        // cancels; a failure that arrives while the quit is pending publishes
        // nothing.
        guard !quitPending else { return }
        guard state == .recording else { return }
        rewrite.reset()
        endAppleLivePreview(reason: "failure")
        // Keep the live task instead of dropping it. Its request was
        // cancelled, not completed, and recovery has to wait for it to settle
        // before the tail is sent; two uploads on the same take must not
        // overlap at the service.
        let inFlightLiveTask = liveTask
        liveTask = nil
        inFlightLiveTask?.cancel()
        // The samples of the failed take are still in the recorder: stop()
        // drains them and clears its copy, exactly like the normal stop.
        let recording = recorder.stop()
        cancelWatcher.stop()
        state = .working
        recordingElapsed = recording.duration
        refreshMenuGlyph()
        Log.shared.error("recording.failed", [
            "error": .string(message),
            "samples": .int(recording.sampleCount),
        ])

        let samples = recording.sampleCount
        guard samples > 0 else {
            ledger = nil
            hud.showMessage(text: "\(message) Nothing was recorded.", symbol: "mic.slash")
            finishWork()
            return
        }

        learn(from: recording)
        let recoveredLedger = ledger
            ?? TranscriptLedger(commitSeconds: maxSegmentSeconds(provider))
        hud.showMessage(
            text: "\(message) Transcribing the audio Dot captured.",
            symbol: "mic.slash"
        )
        recover(
            recording,
            ledger: recoveredLedger,
            failure: message,
            liveTask: inFlightLiveTask
        )
    }

    /// Sends what a failed take still owes, using the ledger a normal stop uses.
    ///
    /// The live task has been cancelled by the caller but may still be
    /// finishing its request. It is awaited here, before the tail is planned or
    /// sent, so the two uploads cannot overlap. The wait is bounded by the same
    /// second the normal stop allows the last partial; a request that ignores
    /// cancellation for longer than that is left behind.
    ///
    /// The committed text is the fallback when the tail fails, exactly as in
    /// ``stopRecording()``; the failure that ended the take is never reported
    /// as if the take had simply stopped.
    ///
    /// - Parameters:
    ///   - recording: the samples the recorder kept for the failed take.
    ///   - initialLedger: the transcript the live loop had already committed.
    ///   - failure: why the microphone stopped, for the log and the card.
    ///   - inFlightLiveTask: the live request the failure cancelled, if any.
    private func recover(
        _ recording: Recorder.Recording,
        ledger initialLedger: TranscriptLedger,
        failure: String,
        liveTask inFlightLiveTask: Task<Void, Never>?
    ) {
        let samples = recording.sampleCount
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard TranscriptionLifecycle.end(
                isTerminating: self.isTerminating || self.quitPending,
                isCancelled: Task.isCancelled
            ) == .deliver else {
                self.abandonTranscription()
                return
            }
            if let inFlightLiveTask {
                // The request was cancelled, not completed. Let it settle so
                // the tail does not overlap it at the provider.
                _ = await TaskCompletion.wait(for: inFlightLiveTask, upTo: Live.partialWait)
            }
            // The await above is the gap a quit can land in. The task may not
            // have been cancelled yet when the gate closed, so the quit is
            // asked again before anything reaches the ledger or the card.
            guard !Task.isCancelled, !self.quitPending else {
                self.abandonTranscription()
                return
            }
            let currentLedger = self.ledger ?? initialLedger
            self.ledger = nil
            // The key was never released, so the tail may be speech cut
            // mid-word. Recovery keeps the strict speech tolerance instead of
            // the release-silence one a normal stop may use.
            switch FailedTakeRecovery.plan(ledger: currentLedger, sampleCount: samples) {
            case .alreadyFinal(let text):
                Log.shared.info("recording.failed.recovered", [
                    "source": .string("committed"),
                    "samples": .int(samples),
                    "characters": .int(text.count),
                ])
                self.handleTranscript(text)
            case .send(let range, let prefix):
                // The same off-main preparation the normal stop uses: the
                // recovery tail can be the whole take after a failure. The
                // floor and the segment cap are read once and passed through.
                let floor = self.silenceFloorDBFS
                let segmentSeconds = self.maxSegmentSeconds(self.provider)
                let tail = await StopTailWork.prepare(
                    StopTailRequest(samples: recording.samples, range: range),
                    noiseFloorDBFS: floor,
                    maxSegmentSeconds: segmentSeconds
                )
                Log.shared.info("recording.failed.tail", [
                    "samples": .int(tail.samples.count),
                    "segments": .int(tail.segments),
                    "final_samples": .int(currentLedger.committedSamples),
                ])
                do {
                    let transcript = try await self.transcribe(
                        samples: tail.samples,
                        prefix: prefix,
                        total: tail.segments,
                        noiseFloorDBFS: floor,
                        segmentSeconds: segmentSeconds
                    )
                    // The upload is the second await. A quit that arrived while
                    // it was on the wire owns the take: the answer is dropped
                    // without showing a card or refreshing the menu.
                    guard !Task.isCancelled, !self.quitPending else {
                        self.abandonTranscription()
                        return
                    }
                    self.handleTranscript(transcript)
                } catch is CancellationError {
                    self.abandonTranscription()
                } catch {
                    guard TranscriptionLifecycle.end(
                        isTerminating: self.isTerminating || self.quitPending,
                        isCancelled: Task.isCancelled
                    ) == .deliver else {
                        self.abandonTranscription()
                        return
                    }
                    let fallback = currentLedger.displayText
                    if !fallback.isEmpty {
                        Log.shared.info("recording.failed.fallbackToPrefix", [
                            "characters": .int(fallback.count),
                        ])
                        self.handleTranscript(fallback)
                    } else {
                        self.failRecoveredTake(failure, error: error)
                    }
                }
            }
        }
    }

    #if DEBUG
    /// Whether this delegate holds the global shortcuts or a mouse-button tap.
    var debugHoldsGlobalInput: (shortcuts: Bool, mouse: Bool) {
        (hotkeys != nil, mouseTrigger.debugIsListening)
    }

    /// Runs the failed-take recovery path for a test.
    ///
    /// The recovery is private because no production caller may start it; the
    /// test drives the same task through this seam to prove a quit that lands
    /// while it is in flight changes nothing on the card or in the menu.
    func recoverForTesting(
        _ recording: Recorder.Recording,
        ledger: TranscriptLedger,
        failure: String,
        liveTask: Task<Void, Never>?
    ) {
        recover(recording, ledger: ledger, failure: failure, liveTask: liveTask)
    }

    /// Waits for the recovery task a test started.
    func waitForRecoveryForTesting() async {
        await transcriptionTask?.value
    }
    #endif

    /// Reports a failed take whose captured audio could not be transcribed.
    private func failRecoveredTake(_ failure: String, error: Error) {
        guard TranscriptionLifecycle.end(
            isTerminating: isTerminating || quitPending,
            isCancelled: Task.isCancelled
        ) == .deliver else {
            abandonTranscription()
            return
        }
        let detail: String
        if let providerError = error as? ProviderError {
            detail = providerError.errorDescription ?? providerError.localizedDescription
        } else {
            detail = error.localizedDescription
        }
        Log.shared.error("recording.failed.lost", [
            "capture": .string(failure),
            "transcription": .string(detail),
        ])
        hud.showMessage(
            text: "\(failure) The audio Dot captured could not be transcribed: \(detail)",
            action: nil
        )
        finishWork()
    }

    private func handleTranscript(_ transcript: String) {
        // The last chokepoint before a paste: a transcript that finishes while
        // the app is quitting, or after its task was cancelled, is dropped.
        // Cancelling a task is not a delivery.
        guard TranscriptionLifecycle.end(
            isTerminating: isTerminating || quitPending,
            isCancelled: Task.isCancelled
        ) == .deliver else {
            abandonTranscription()
            return
        }
        // This is the one place every finished take passes, so the paste, the
        // history, the archive and the rewrite all get the corrected words.
        let transcript = WordReplacement.apply(config.wordReplacements, to: transcript)
        cancelPendingDelivery()
        lastTranscript = transcript
        let deliveredAt = Date()
        history = HistoryStore.adding(
            transcript,
            at: deliveredAt,
            to: history,
            limit: config.historyLimit
        )
        HistoryStore.saveEntriesAsync(history, to: historyURL, limit: config.historyLimit)
        // The date of this delivery, which is not always the date the history
        // holds for these words: a sentence dictated again keeps the first date
        // it was heard. The card is given the same instant, so its rewrites are
        // filed under the delivery that produced them. The call returns
        // immediately; the file is written behind it.
        archive(transcript, at: deliveredAt)
        refreshMenuGlyph()

        let atPress = frontmostAtPress
        let frontmostName = frontmostNameAtPress
        let configSnapshot = config
        let elapsedText = HUDClock.takeLength(recordingElapsed)
        let shouldCapture = rewrite.offersRewrite(
            for: transcript,
            delivery: .pasted,
            configuration: configSnapshot.assistant.rewrite
        )
        let ownBundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        deliveryGeneration &+= 1
        let generation = deliveryGeneration

        deliveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let dispatched = await dispatchTranscriptAsync(
                transcript: transcript,
                config: configSnapshot,
                atPress: atPress,
                atDelivery: { Paste.frontmostApp },
                accessibilityGranted: { Paste.accessibilityGranted },
                ownBundleIdentifier: ownBundleIdentifier,
                shouldCaptureAnchor: { shouldCapture },
                captureAnchor: { [weak self] text in
                    guard let self else { return nil }
                    return await self.rewrite.captureAnchorAsync(insertedText: text)
                },
                copy: { text in Paste.copy(text) },
                pasteCommand: { await Paste.pasteCommandAsync() },
                restore: { [weak self] text, insertion in
                    self?.restoreClipboard(text, after: insertion)
                }
            )
            guard self.deliveryGeneration == generation else { return }
            self.deliveryTask = nil
            guard TranscriptionLifecycle.end(
                isTerminating: self.isTerminating || self.quitPending,
                isCancelled: Task.isCancelled
            ) == .deliver else {
                self.abandonTranscription()
                return
            }

            let grammar = dispatched.grammar
            let decision = dispatched.decision
            let delivery = dispatched.delivery
            self.rewriteAnchor = dispatched.anchor
            switch decision {
            case .paste:
                break
            case .copy(let reason):
                if reason == .accessibilityMissing, !self.hasRequestedAccessibility {
                    self.hasRequestedAccessibility = true
                    Paste.requestAccessibility()
                }
                self.logSkippedPaste(reason)
            }
            self.hud.showTranscript(
                text: transcript,
                delivery: delivery,
                elapsed: elapsedText,
                destination: decision == .paste ? frontmostName : nil,
                grammar: grammar?.target,
                grammarWasLong: grammar?.wasLong ?? false
            )
            if let grammar {
                Log.shared.info("grammar.applied", [
                    "target": .string(grammar.target.rawValue),
                    "was_long": .bool(grammar.wasLong),
                    "characters": .int(grammar.text.count),
                ])
            }
            // The rewrite layer belongs to the card that was just shown. Its state
            // changes come back through `rewrite.onChange`, so the card is the only
            // one that knows what is on it. A sentence that was dictated before
            // starts from the versions its entry already kept, so dictating the same
            // words again cannot erase them; the next generation takes the id after
            // the last saved one.
            self.rewrite.begin(
                text: transcript,
                delivery: delivery,
                destination: decision == .paste ? frontmostName : nil,
                configuration: configSnapshot.assistant.rewrite,
                anchor: self.rewriteAnchor,
                saved: self.storedRewrite(for: transcript),
                at: deliveredAt
            )
            self.rewriteAnchor = nil
            if configSnapshot.logTranscripts {
                Log.shared.info("transcript", ["text": .string(transcript)])
            } else {
                Log.shared.info("transcript.received", ["characters": .int(transcript.count)])
            }
            if self.rewrite.card != nil {
                Log.shared.info("rewrite.offered", ["styles": .int(self.rewrite.card?.choices.count ?? 0)])
            }
            self.finishWork()
        }
    }

    /// Records why the transcript was copied instead of pasted.
    ///
    /// The two apps are logged with the reason: a guard that copies without
    /// saying what changed is indistinguishable from a guard that is broken.
    private func logSkippedPaste(_ reason: PasteDecision.CopyReason) {
        let fields: [String: LogValue] = [
            "press": .string(frontmostAtPress?.bundleIdentifier ?? "none"),
            "delivery": .string(Paste.frontmostApp?.bundleIdentifier ?? "none"),
        ]
        if reason.isWarning {
            Log.shared.warn(reason.logEvent, fields)
        } else {
            Log.shared.info(reason.logEvent, fields)
        }
    }

    /// Puts the original text back once the paste has been read.
    private func restoreClipboard(_ text: String, after insertion: String) {
        Task { @MainActor in
            // Long enough for the frontmost app to have read the pasteboard,
            // which happens as it handles the keystroke.
            try? await Task.sleep(for: .milliseconds(350))
            Paste.restore(text, ifStill: insertion)
        }
    }

    private func handleFailure(_ error: Error) {
        guard TranscriptionLifecycle.end(
            isTerminating: isTerminating || quitPending,
            isCancelled: Task.isCancelled
        ) == .deliver else {
            abandonTranscription()
            return
        }
        rewrite.reset()
        let message: String
        if let providerError = error as? ProviderError {
            message = providerError.errorDescription ?? providerError.localizedDescription
        } else {
            message = error.localizedDescription
        }
        Log.shared.error("transcription.failed", ["error": .string(message)])
        hud.showMessage(text: message, action: nil)
        finishWork()
    }

    /// Ends a transcription that will not produce a delivered result.
    ///
    /// A cancelled task is not a transcript. The card is hidden instead of
    /// being left on "transcribing", and nothing is pasted, copied or written
    /// to the history. The committed prefix is already final; it is kept in
    /// the transcript log when that logging policy is on, and only its length
    /// otherwise. Its words are not delivered: cancellation abandons the take,
    /// the same policy as the Escape key, and termination must never touch the
    /// clipboard or the screen.
    private func abandonTranscription() {
        let committed = ledger.map { TranscriptLedger.join($0.committedText) } ?? ""
        // The words of a cancelled take are only kept where the transcript
        // logging policy keeps them; otherwise the log gets their length.
        if config.logTranscripts, !committed.isEmpty {
            Log.shared.info("transcription.cancelled.text", [
                "terminating": .bool(isTerminating),
                "text": .string(committed),
            ])
        } else {
            Log.shared.info("transcription.cancelled", [
                "terminating": .bool(isTerminating),
                "committed_characters": .int(committed.count),
            ])
        }
        if isTerminating || quitPending {
            // The app hides the card on its way out; there is no menu left to
            // refresh, and device work during teardown would be wasted.
            ledger = nil
            return
        }
        // Nothing is coming to replace the card, so it is hidden rather than
        // left on a transcribing state nobody will finish.
        hud.hide()
        finishWork()
    }

    private func finishWork() {
        stopOwner = nil
        stopLiveTranscription()
        ledger = nil
        state = .idle
        refreshMenuGlyph()
    }

    private func showMicrophoneDenied() {
        hud.showMessage(
            text: "Dot needs the microphone.",
            action: "Open Settings"
        ) {
            SystemAction.openMicrophoneSettings()
        }
        Log.shared.warn("microphone.denied")
    }

    private func hotkeyBlocked() {
        guard state == .idle else { return }
        Log.shared.warn("hotkey.blocked")
        hud.showMessage(
            text: "HOTKEY BLOCKED",
            action: "Open Settings"
        ) {
            SystemAction.openAccessibilitySettings()
        }
    }

    // MARK: - Transcript delivery

    /// Applies an inline edit made directly on the HUD island.
    ///
    /// The edit is the person's own act, so the versions built on the old words
    /// are cleared rather than left to be fed stale text. The history keeps the
    /// transcript that was dictated: editing the card must not rewrite what the
    /// history says was recorded.
    private func applyInlineTranscriptEdit(_ newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        lastTranscript = trimmed.isEmpty ? nil : newText
        hud.updateTranscriptText(newText)
        rewrite.rebaseOriginal(newText)
        guard !trimmed.isEmpty else { return }
        Paste.copy(newText)
        Log.shared.info("transcript.edited", [
            "characters": .int(newText.count),
            "history_kept": .bool(!history.isEmpty),
        ])
    }

    private func pasteLastTranscript() {
        guard let transcript = lastTranscript ?? history.first?.text, !transcript.isEmpty else {
            hud.showMessage(text: "There is no transcript yet.", action: nil)
            return
        }
        lastTranscript = transcript
        Paste.copy(transcript)
        if Paste.accessibilityGranted {
            Task { @MainActor in
                let pasted = await Paste.pasteCommandAsync()
                guard !isTerminating else { return }
                showRememberedTranscript(transcript, delivery: pasted ? .pasted : .copied)
                hud.showActionFeedback(for: .paste, outcome: pasted ? .pasted : .fallbackCopied)
            }
        } else {
            showRememberedTranscript(transcript, delivery: .copied)
            hud.showActionFeedback(for: .paste, outcome: .fallbackCopied)
        }
        Log.shared.info("transcript.pasted.again")
    }

    private func copyLastTranscript() {
        guard let transcript = lastTranscript ?? history.first?.text, !transcript.isEmpty else {
            hud.showMessage(text: "There is no transcript yet.", action: nil)
            return
        }
        lastTranscript = transcript
        Paste.copy(transcript)
        showRememberedTranscript(transcript, delivery: .copied)
        hud.showActionFeedback(for: .copy, outcome: .copied)
        Log.shared.info("transcript.copied.again")
    }

    // MARK: - Dictation palette

    /// Shows the palette over the recent transcripts, or closes it.
    private func showPalette() {
        // The key that opens the palette also closes it: pressing it again is
        // how a person changes their mind without reaching for Escape.
        if palette.isVisible {
            palette.dismiss()
            return
        }
        // A recording owns the microphone and the card. The palette is about
        // words that already exist, so it waits for the take to finish.
        guard state == .idle else {
            hud.showMessage(text: "A recording is still running.", symbol: "waveform")
            return
        }
        palette.show(
            entries: history,
            insert: { [weak self] text in self?.insertFromPalette(text) },
            copy: { [weak self] text in self?.copyFromPalette(text) }
        )
    }

    /// Inserts a transcript the person picked in the palette, at the cursor.
    ///
    /// The same path a dictation takes: the text goes on the clipboard and the
    /// paste keystroke is posted. The palette has already closed itself, so the
    /// application that was frontmost is the one receiving the paste.
    private func insertFromPalette(_ text: String) {
        lastTranscript = text
        Paste.copy(text)
        guard Paste.accessibilityGranted else {
            if !hasRequestedAccessibility {
                hasRequestedAccessibility = true
                Paste.requestAccessibility()
            }
            showRememberedTranscript(text, delivery: .copied)
            Log.shared.warn("palette.inserted.copiedOnly")
            return
        }
        Task { @MainActor in
            // The palette closed itself before calling in, and the application
            // that was frontmost is being activated again: the keystroke has to
            // wait for it to be the one receiving keys.
            try? await Task.sleep(for: .milliseconds(140))
            let delivery: HUDDelivery = await Paste.pasteCommandAsync() ? .pasted : .copied
            guard !isTerminating else { return }
            showRememberedTranscript(text, delivery: delivery)
            Log.shared.info("palette.inserted", [
                "characters": .int(text.count),
                "delivery": .string(delivery == .pasted ? "pasted" : "copied"),
            ])
        }
    }

    /// Copies a transcript the person picked in the palette, without inserting
    /// it.
    private func copyFromPalette(_ text: String) {
        lastTranscript = text
        Paste.copy(text)
        showRememberedTranscript(text, delivery: .copied)
        Log.shared.info("palette.copied", ["characters": .int(text.count)])
    }

    /// Copies a remembered transcript and shows the versions it kept.
    ///
    /// A click on a history row still copies the transcript itself, never a
    /// rewrite: the clipboard keeps the words that were dictated, which is what
    /// the row says it copies. What follows is the card the take left behind,
    /// with the version that was selected and the arrows to reach the others.
    private func copyHistory(_ text: String) {
        // A recording owns the card and the clipboard. Copying history during
        // one would replace the take on screen with words from yesterday and
        // overwrite the clipboard the take is about to deliver.
        guard state == .idle else {
            Log.shared.warn("history.copy.ignored", ["reason": .string("recording")])
            return
        }
        lastTranscript = text
        Paste.copy(text)
        showRememberedTranscript(text, delivery: .copied)
        Log.shared.info("transcript.copied.history", [
            "versions": .int(history.first(where: { $0.text == text })?.rewrite?.versions.count ?? 0),
        ])
    }

    /// Shows a transcript that came back from the history, with its versions.
    ///
    /// Showing a card first is what invalidates the previous take's requests and
    /// clears its layer. If the entry kept versions they are restored, not
    /// regenerated; if it kept none and a rewrite could run right now, the card
    /// offers the same styles a fresh take would. Offering a chip is not asking
    /// the service: nothing is generated until one is clicked.
    func showRememberedTranscript(_ text: String, delivery: HUDDelivery) {
        // The history keeps the words, not how long they took to say.
        hud.showTranscript(text: text, delivery: delivery, elapsed: nil)
        // Words taken from the history were delivered on the day the entry
        // records, so a rewrite of them is filed there rather than today.
        let takenAt = history.first { $0.text == text }?.addedAt
        let plan = RewriteRestorePlan.of(
            saved: storedRewrite(for: text),
            eligible: rewrite.offersRewrite(
                for: text,
                delivery: delivery,
                configuration: config.assistant.rewrite
            )
        )
        switch plan {
        case .saved(let snapshot):
            rewrite.restore(
                original: text,
                saved: snapshot,
                configuration: config.assistant.rewrite,
                at: takenAt
            )
        case .choices:
            rewrite.begin(
                text: text,
                delivery: delivery,
                destination: nil,
                configuration: config.assistant.rewrite,
                anchor: nil,
                at: takenAt
            )
        case .none:
            break
        }
    }

    /// The versions the entry for this exact text keeps, when it has any.
    private func storedRewrite(for text: String) -> RewriteSnapshot? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = history.first(where: { $0.text == trimmed }) else { return nil }
        return entry.rewrite
    }

    private func confirmClearHistory(refreshingHistory: Bool = false) {
        guard !history.isEmpty else {
            hud.showMessage(text: "There is no history yet.", symbol: "clock")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Clear the transcript history?"
        alert.informativeText = "This removes the last transcripts from Dot. It cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        history = []
        HistoryStore.saveEntriesAsync(history, to: historyURL)
        lastTranscript = nil
        refreshMenu()
        // An open history window must not keep showing transcripts that no
        // longer exist. The clear can come from the window itself or from the
        // menu while the window is up; both refresh it in place.
        if refreshingHistory || isHistoryWindowVisible {
            presentHistory()
        }
        hud.showMessage(text: "The history is clear.", symbol: "checkmark.circle")
        Log.shared.info("history.cleared")
    }

    // MARK: - Devices and language

    private func selectMicrophone(_ id: String?) {
        if state == .recording || state == .starting {
            hud.showMessage(text: "The microphone cannot change during a recording.", symbol: "mic.slash")
            return
        }
        config.microphoneDeviceUID = id
        saveConfiguration()
        refreshMenu()
        let name = MicrophoneDirectory.options(
            devices: MicrophoneCatalog.devices(),
            configuredUID: id
        ).first { $0.uid == id }?.name ?? MicrophoneDirectory.systemDefaultName
        hud.showMessage(text: "Microphone: \(name)", symbol: "mic")
        Log.shared.info("microphone.changed", ["device": .string(id ?? "system")])
    }

    private func selectLanguage(_ id: String) {
        guard state != .recording else {
            hud.showMessage(text: "The language cannot change during a recording.", symbol: "globe")
            return
        }
        var settings = config.settings(for: config.provider)
        settings.language = id == "auto" ? nil : id
        config.providers[config.provider] = settings
        saveConfiguration()
        rebuildProvider()
        refreshMenu()
        let currentModel = config.settings(for: config.provider).model
        let name = ProviderLanguageCatalog.languages(for: config.provider, model: currentModel).first { $0.id == id }?.name ?? id
        hud.showMessage(text: "Language: \(name)", symbol: "globe")
        Log.shared.info("language.changed", ["language": .string(id)])
    }

    // MARK: - Providers

    /// Builds the provider the configuration selects.
    private func rebuildProvider() {
        providerSignature = ProviderSignature(provider: config.provider, providers: config.providers)
        providerBuildGeneration = credentials.generation(for: config.provider)
        providerBuiltWithoutKey = !credentials.hasResolvedKey(for: config.provider)
        refreshReadyCard()
        do {
            provider = try ProviderRegistry.selectedProvider(
                config: config,
                credentials: resolvedCredentialCache,
                purpose: .active,
                bundle: endpoints.bundle
            )
            Log.shared.info("provider.selected", ["provider": .string(provider?.id ?? "")])
        } catch {
            provider = nil
            Log.shared.error("provider.failed", ["error": .string(error.localizedDescription)])
        }
    }

    /// Whether a provider can be used right now.
    ///
    /// The answer is cached: it is refreshed every few seconds and whenever
    /// the provider changes, so a press never waits for a network round trip.
    private var availability: [String: Bool] = [:]

    private func providerIsAvailable(_ provider: any Provider) -> Bool {
        availability[provider.id] ?? true
    }

    /// Asks every provider whether it can be used, and fills the menu.
    private func startProviderRefresh() {
        refreshProviders()
        providerRefreshTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // A probe never competes with a recording or a transcription:
                // it is a network round trip to every provider, and the user
                // is waiting for words, not for a menu.
                guard self.state == .idle, !self.hud.isVisible else { return }
                self.refreshProviders()
            }
        }
    }

    /// A cache view that only answers from keys already in memory.
    ///
    /// Building a provider is synchronous and often happens on the main actor.
    /// It must never be the call that reads the Keychain: the first read is made
    /// by an explicit action, off the main actor and awaited to its answer.
    private var resolvedCredentialCache: CredentialCache {
        CredentialCache.memoryOnly(of: credentials)
    }

    /// Reads the bundle on the first recording that needs this provider.
    ///
    /// Nothing at launch decrypts an item. The read runs off the main actor and
    /// is awaited to its real answer: a SecurityAgent prompt can stay up longer
    /// than any deadline, and the provider must be rebuilt when it is answered.
    private func resolveCredentialForFirstUse() {
        let id = config.provider
        let signature = providerSignature
        let needsRebuild = CredentialFirstUse.takeNeedsRebuild(
            providerAvailable: provider != nil,
            providerID: id,
            cache: credentials,
            providerBuiltWithoutKey: providerBuiltWithoutKey,
            buildGeneration: providerBuildGeneration
        )
        guard needsRebuild else { return }
        // The key can arrive in Settings while a provider built without it is
        // still running. An old gate decision must not suppress that rebuild.
        if provider != nil { credentialRebuildGate.forget(id) }
        if ProviderPreset.canBuildWithoutKey(config) || credentials.hasResolvedKey(for: id) {
            applyFirstUseRebuild(providerID: id, signature: signature, askingEndpointConfirmation: true)
            return
        }
        let credentials = self.credentials
        guard !credentials.readFailed(id) else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            await CredentialFirstUse.resolve(id, cache: credentials) {
                await MainActor.run {
                    guard let self else { return }
                    self.applyFirstUseRebuild(
                        providerID: id,
                        signature: signature,
                        askingEndpointConfirmation: true
                    )
                }
            }
        }
    }

    /// Asks before a press sends a stored key to a new address.
    ///
    /// The origin a key is bound to lives beside the key in the Keychain item.
    /// When the configuration now names another origin, or names a custom one
    /// and the key has never been bound, the press is the active use that
    /// asks. Continue binds the new origin and rebuilds the provider with the
    /// key; Not Now leaves the binding alone and rebuilds without the key, the
    /// same state as a provider that has none. Either way the press is
    /// consumed: the alert is the answer to it, as the first-read explanation
    /// is.
    ///
    /// - Parameters:
    ///   - providerID: the provider the press selected.
    ///   - signature: the configuration the press was made under.
    /// - Returns: whether the confirmation took the press.
    private func confirmEndpointForPress(providerID: String, signature: ProviderSignature?) -> Bool {
        guard !endpointConfirmationPending else {
            Log.shared.info("credential.endpoint.busy", ["provider": .string(providerID)])
            return true
        }
        guard ProviderPreset.requiresKey(for: providerID),
              config.provider == providerID
        else { return false }
        let requestEndpoints = ProviderRegistry.requestEndpoints(for: providerID, config: config)
        guard !requestEndpoints.isEmpty else { return false }
        let decision = CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoints: requestEndpoints,
            purpose: .active,
            credentials: resolvedCredentialCache,
            bundle: endpoints.bundle
        )
        guard case .needsConfirmation = decision else { return false }
        credentialPressID = providerID
        credentialPressSignature = signature
        if provider != nil { credentialRebuildGate.forget(providerID) }
        Log.shared.info("credential.endpoint.explain", ["provider": .string(providerID)])
        endpointPressBusy = true
        let control = endpoints.control
        let bundle = endpoints.bundle
        let cache = resolvedCredentialCache
        Task { @MainActor [weak self] in
            let answer = await CredentialEndpointFlow.continuing(
                decision,
                providerID: providerID,
                endpoints: requestEndpoints,
                purpose: .active,
                control: control,
                credentials: cache,
                bundle: bundle
            )
            guard let self else { return }
            self.endpointPressBusy = false
            switch answer {
            case .allowed:
                Log.shared.info("credential.endpoint.bound", ["provider": .string(providerID)])
            default:
                Log.shared.info("credential.endpoint.deferred", ["provider": .string(providerID)])
            }
            #if DEBUG
            self.debugEndpointAnswers += 1
            #endif
            self.rebuildProvider()
            self.refreshProviders()
            self.refreshReadyCard()
        }
        return true
    }

    /// The one main-actor decision shared by the press callback and a Stop.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key was resolved.
    ///   - signature: the configuration the press was made under.
    ///   - askingEndpointConfirmation: whether this rebuild answers a press, so
    ///     a stored key bound to another address is asked about before the
    ///     provider carries it. A Stop never puts that alert on screen: it
    ///     rebuilds without the key instead.
    private func applyFirstUseRebuild(
        providerID: String,
        signature: ProviderSignature?,
        askingEndpointConfirmation: Bool = false
    ) {
        guard credentialPressID == providerID, credentialPressSignature == signature else { return }
        let ready = ProviderPreset.canBuildWithoutKey(config)
            || credentials.hasResolvedKey(for: providerID)
        credentialRebuildGate.perform(
            providerID: providerID,
            selectedProviderID: config.provider,
            signatureMatches: providerSignature == signature,
            ready: ready,
            generation: credentials.generation(for: providerID)
        ) {
            if askingEndpointConfirmation,
               self.confirmEndpointForPress(providerID: providerID, signature: signature) {
                return
            }
            self.rebuildProvider()
            self.refreshProviders()
            self.refreshReadyCard()
        }
    }

    /// Fills the menu's provider rows and asks every provider whether it can be
    /// used, off the main actor.
    ///
    /// The rows come from ``MenuBuilder/providerRows(config:hasKey:)``, so the
    /// menu offers exactly what the Settings picker offers. Nothing here
    /// decrypts a key: the probe that answers "is a key stored" asks the
    /// Keychain for attributes only.
    ///
    /// That probe is cheap, until the Keychain is waiting for its own
    /// authorization prompt after a re-signed build. Then the item's lock is
    /// held by that prompt and even an attribute read waits on it, so running
    /// this from the main actor froze the launch, island and all.
    private func refreshProviders() {
        let current = config
        let resolved = resolvedCredentialCache
        let storedProviderIDs = access.storedProviderIDs
        let bundle = endpoints.bundle
        Task.detached(priority: .userInitiated) { [weak self] in
            let storedIDs = storedProviderIDs(ProviderRegistry.builtInIDs)
            let entries = MenuBuilder.providerRows(config: current) { storedIDs.contains($0) }

            let available = await ProviderRegistry.availableProviders(
                config: current,
                credentials: resolved,
                bundle: bundle
            )

            var map: [String: Bool] = [:]
            for provider in available {
                map[provider.id] = true
            }

            await MainActor.run {
                guard let self else { return }
                self.providers = entries
                self.availability = map
                self.refreshMenu()
            }
        }
    }

    private func selectPreset(_ id: String) {
        guard let preset = ProviderPreset.preset(id: id) else { return }
        guard id != ProviderPreset.presenting(config).id else { return }
        guard state != .recording else {
            hud.showMessage(text: "The service cannot change during a recording.", symbol: "waveform")
            return
        }
        preset.apply(to: &config)
        saveConfiguration()
        rebuildProvider()
        refreshProviders()
        // The row that is in use afterwards is the one that is named: a row
        // that carries no endpoint of its own leaves the stored one in place,
        // so the row that was picked is not always the row that results.
        hud.showMessage(
            text: "Provider: \(ProviderPreset.presenting(config).name)",
            symbol: "checkmark.circle"
        )
        Log.shared.info("provider.changed", ["provider": .string(config.provider)])
    }

    /// Writes an API key into the Keychain and reads it back.
    private func setAPIKey(for providerID: String) {
        let name = providerName(for: providerID)
        let prompt = SecretPrompt()
        prompt.title = "Set API key"
        prompt.explanation = "The key for \(name) is kept in the Keychain, never in the configuration file."
        prompt.completion = { [weak self] secret in
            guard let self, let secret else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                    // A key typed from the menu is for the service the
                    // configuration selects now: it is bound to that address in
                    // the same Keychain write.
                    if let endpoint = ProviderRegistry.requestEndpoint(for: providerID, config: self.config) {
                        try await CredentialStore.write(trimmed, providerID: providerID, endpoint: endpoint)
                    } else {
                        try await CredentialStore.write(trimmed, providerID: providerID)
                    }
                    self.credentials.invalidate(providerID)
                    self.credentials.store(trimmed, for: providerID)
                    AssistantStoredKeysCache.invalidate()
                    // Defense in depth: if the key ever reached a log line by
                    // mistake, the logger would write stars instead.
                    Log.shared.registerSecret(secret)
                    Log.shared.info("credential.stored", ["provider": .string(providerID)])
                    self.rebuildProvider()
                    self.refreshProviders()
                    self.hud.showMessage(
                        text: "Key saved. Using \(self.selectedProviderName).",
                        symbol: "key"
                    )
                } catch {
                    Log.shared.error("credential.failed", ["provider": .string(providerID)])
                    self.hud.showMessage(text: error.localizedDescription, action: nil)
                }
            }
        }
        secretPrompt = prompt
        prompt.begin()
    }

    /// Selects the service the user picked in Welcome and stores its key.
    ///
    /// The choice arrives whole: the row says which provider to select and
    /// which endpoint and model it carries, so nothing here reads the key to
    /// guess where it belongs. The key is only ever passed to
    /// ``CredentialStore`` and the logger's redaction list. It is never
    /// printed, logged or written into the configuration. A Keychain failure
    /// leaves the configuration untouched.
    ///
    /// - Parameters:
    ///   - preset: the row the user picked.
    ///   - secret: the key, empty when the row needs none.
    /// - Returns: what the view shows.
    private func connect(_ preset: ProviderPreset, key secret: String) async -> ProviderConnectionResult {
        let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.key == .none {
            preset.apply(to: &config)
            saveConfiguration()
            rebuildProvider()
            refreshProviders()
            refreshMenu()
            Log.shared.info("provider.changed", ["provider": .string(config.provider)])
            return ProviderConnectionResult.make(preset, keyStored: false, config: config)
        }
        guard !key.isEmpty else {
            return .failure("Paste a key first.", providerName: preset.name)
        }
        do {
            // The row the person picked names the address: the key is bound to
            // its origin in the same Keychain write, and the configuration is
            // still untouched if the Keychain refuses.
            var trial = config
            preset.apply(to: &trial)
            if let endpoint = ProviderRegistry.requestEndpoint(for: preset.providerID, config: trial) {
                try await CredentialStore.write(key, providerID: preset.providerID, endpoint: endpoint)
            } else {
                try await CredentialStore.write(key, providerID: preset.providerID)
            }
            credentials.invalidate(preset.providerID)
            credentials.store(key, for: preset.providerID)
            AssistantStoredKeysCache.invalidate()
            // Defense in depth: if the key ever reached a log line by mistake,
            // the logger writes stars instead.
            Log.shared.registerSecret(key)
            preset.apply(to: &config)
            saveConfiguration()
            // The provider built before the save does not carry the new key.
            rebuildProvider()
            refreshProviders()
            refreshMenu()
            Log.shared.info("credential.stored", [
                "provider": .string(preset.providerID),
                "preset": .string(preset.id),
            ])
            return ProviderConnectionResult.make(preset, keyStored: true, config: config)
        } catch {
            Log.shared.error("credential.failed", ["provider": .string(preset.providerID)])
            return .failure(error.localizedDescription, providerName: preset.name)
        }
    }

    // MARK: - Windows

    private func openHistory() {
        presentHistory()
    }

    /// Shows the current history, replacing the content of an open window.
    private func presentHistory() {
        historyController.show(
            history: history.map(\.text),
            recordHotkey: config.hotkey,
            onCopy: { [weak self] text in self?.copyHistory(text) },
            onClear: { [weak self] in self?.confirmClearHistory(refreshingHistory: true) }
        )
    }

    /// Whether the history window is on screen.
    ///
    /// `DotWindowHost` does not report its visibility, but the window keeps
    /// the title it was created with, so the window list is enough to know
    /// whether a clear has to refresh a window the user can see.
    private var isHistoryWindowVisible: Bool {
        NSApp.windows.contains { $0.title == "History" && $0.isVisible }
    }

    private func openWelcome() {
        // Closing the window counts as having seen the welcome, whichever way it
        // was closed. The explicit finish action also writes the flag.
        welcomeController.onDismiss = { [weak self] in self?.markWelcomeSeen() }
        welcomeController.show(
            presets: ProviderPreset.rows(for: config),
            selectedPresetID: ProviderPreset.presenting(config).id,
            providerReady: selectedProviderIsReady,
            microphoneStatus: Self.describe(AVCaptureDevice.authorizationStatus(for: .audio)),
            accessibilityGranted: Paste.accessibilityGranted,
            shortcutLabel: config.hotkey.keycapLabel,
            recordingMode: config.recordingMode,
            onEnableMicrophone: { [weak self] in
                guard let self else { return "unknown" }
                return await self.requestMicrophoneAccess()
            },
            onChangeShortcut: { [weak self] in
                self?.chooseShortcut()
            },
            onOpenSettings: { [weak self] in
                self?.openSettings()
            },
            onConnect: { [weak self] preset, key in
                guard let self else {
                    return .failure("Dot is not running.", providerName: preset.name)
                }
                return await self.connect(preset, key: key)
            },
            onFinish: { [weak self] in
                self?.markWelcomeSeen()
            }
        )
    }

    /// Asks macOS for the microphone without starting a recording.
    private func requestMicrophoneAccess() async -> String {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            Log.shared.info("microphone.answered", ["granted": .bool(granted)])
        }
        let status = Self.describe(AVCaptureDevice.authorizationStatus(for: .audio))
        Log.shared.info("microphone.status", ["status": .string(status)])
        return status
    }

    /// Records that the welcome will not open by itself again.
    ///
    /// Closing the window with the traffic lights deliberately does not call
    /// this: only the window's own finish action writes the flag.
    private func markWelcomeSeen() {
        UserDefaults.standard.set(true, forKey: Self.welcomedKey)
        Log.shared.info("welcome.finished")
    }

    /// The name of the selected provider, even when it cannot be built yet.
    ///
    /// A selection is named after the row that presents it, not after the
    /// implementation type: the menu says what the person picked. A provider id
    /// with no offered row, one an earlier build wrote, is named the custom
    /// endpoint the picker shows it as.
    private var selectedProviderName: String {
        ProviderPreset.presenting(config).name
    }

    /// The name of the service a key belongs to.
    ///
    /// The menu offers the key action for the row in use, so that row names it.
    /// Falling back to the first row with the provider id would name the
    /// service by whichever row happens to be listed first: every
    /// OpenAI-compatible row shares one provider id.
    private func providerName(for providerID: String) -> String {
        if providerID == config.provider { return selectedProviderName }
        return ProviderPreset.declared.first { $0.providerID == providerID }?.name ?? providerID
    }

    /// Whether the selected provider has everything it needs right now.
    private var selectedProviderIsReady: Bool {
        guard let entry = providers.first(where: {
            $0.presetID == ProviderPreset.presenting(config).id
        }),
              !entry.needsKey || entry.hasKey,
              let provider
        else { return false }
        return providerIsAvailable(provider)
    }

    /// The version this build reports, read from the bundle.
    private static var version: String { ProductVersion.current }

    // MARK: - Settings

    private func dismissSettingsPreview() {
        pendingPreviewWorkItem?.cancel()
        pendingPreviewWorkItem = nil
        stopPreviewEscapeWatch()
        hud.dismissPreview()
    }

    private func startPreviewEscapeWatch() {
        cancelWatcher.watch(keyCode: Self.escapeKeyCode, reportsUnannouncedPresses: true)
        guard previewEscapeMonitor == nil else { return }
        previewEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.keyCode == Self.escapeKeyCode,
                  self.state == .idle,
                  self.hud.isPreviewing else {
                return event
            }
            self.dismissSettingsPreview()
            return nil
        }
    }

    private func stopPreviewEscapeWatch() {
        if let monitor = previewEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            previewEscapeMonitor = nil
        }
        if state == .idle {
            cancelWatcher.stop()
        }
    }

    private func openSettings(tab: Int = 0) {
        let currentProviders = providers
        settingsController.show(
            store: configStore,
            providers: currentProviders,
            tab: tab,
            onChange: { [weak self] in
                guard let self else { return }
                let started = CACurrentMediaTime()
                self.hud.dwell = self.config.hudDwellSeconds
                self.hud.visualizer = self.config.hudVisualizer
                self.hud.material = self.config.hudMaterial
                self.applyMotionPreference()
                // A shorter history takes effect now rather than on the next
                // dictation: the window is open on the list being shortened.
                if self.history.count > self.config.historyLimit {
                    self.history = Array(self.history.prefix(self.config.historyLimit))
                    HistoryStore.saveEntriesAsync(self.history, to: self.historyURL, limit: self.config.historyLimit)
                    self.refreshMenu()
                }
                // The mode is read again on every press and release, so a switch
                // needs no wiring to take effect; the line exists so a log can
                // say which interaction was in force when a recording ran.
                if self.appliedRecordingMode != self.config.recordingMode {
                    self.appliedRecordingMode = self.config.recordingMode
                    Log.shared.info("recording.mode.changed", [
                        "mode": .string(self.config.recordingMode.rawValue),
                    ])
                }
                if self.appliedMouseButton != self.config.mouseTriggerButton {
                    self.applyMouseTrigger()
                }
                if self.appliedMicrophoneUID != self.config.microphoneDeviceUID {
                    self.appliedMicrophoneUID = self.config.microphoneDeviceUID
                    self.applyCalibration(for: MicrophoneCatalog.recordingDeviceUID(
                        configured: self.config.microphoneDeviceUID
                    ))
                }
                // Asking for a material or visualizer is asking to see it; defer by
                // one runloop turn so the Settings click completes before HUD creation.
                if self.config.hudMaterial != self.previewedMaterial {
                    let targetMaterial = self.config.hudMaterial
                    self.previewedMaterial = targetMaterial
                    self.pendingPreviewWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self,
                              self.state == .idle,
                              self.settingsController.isVisible,
                              self.config.hudMaterial == targetMaterial else { return }
                        self.hud.previewMaterial(targetMaterial)
                        self.startPreviewEscapeWatch()
                    }
                    self.pendingPreviewWorkItem = work
                    DispatchQueue.main.async(execute: work)
                }
                if self.config.hudVisualizer != self.previewedVisualizer {
                    let targetVisualizer = self.config.hudVisualizer
                    self.previewedVisualizer = targetVisualizer
                    self.pendingPreviewWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self,
                              self.state == .idle,
                              self.settingsController.isVisible,
                              self.config.hudVisualizer == targetVisualizer else { return }
                        self.hud.previewVisualizer(targetVisualizer)
                        self.startPreviewEscapeWatch()
                    }
                    self.pendingPreviewWorkItem = work
                    DispatchQueue.main.async(execute: work)
                }
                self.applyAppearance()
                let nextMenuSignature = MenuConfigSignature(self.config)
                if nextMenuSignature != self.appliedMenuSignature {
                    self.appliedMenuSignature = nextMenuSignature
                    self.scheduleMenuRefresh()
                }
                // Only a change the provider is built from justifies rebuilding
                // it. A colour, a dwell or a microphone does not, and rebuilding
                // costs a probe of every provider.
                let signature = ProviderSignature(
                    provider: self.config.provider,
                    providers: self.config.providers
                )
                let providerRebuilt = signature != self.providerSignature
                if providerRebuilt {
                    self.rebuildProvider()
                    self.refreshProviders()
                }
                // One line, no audio and no transcript: a settings change that
                // ever costs real time shows up in the log as a number instead
                // of as a feeling. The clock stops after the provider work,
                // because a change that rebuilds it is the slow one and a
                // measurement that ends before it is the wrong number.
                let milliseconds = (CACurrentMediaTime() - started) * 1000
                if milliseconds > 40 {
                    Log.shared.warn("settings.slow", [
                        "ms": .double(milliseconds),
                        "provider_rebuilt": .bool(providerRebuilt),
                    ])
                }
            },
            onSetAPIKey: { [weak self] secret, providerID, endpoints in
                guard let self else { return "Dot is not running." }
                do {
                    let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                    // The page that holds the key knows every address it will be
                    // used at: the key is bound to those origins in the same
                    // Keychain write.
                    if let endpoints, !endpoints.isEmpty {
                        try await CredentialStore.write(
                            trimmed,
                            providerID: providerID,
                            endpoints: endpoints
                        )
                    } else {
                        try await CredentialStore.write(trimmed, providerID: providerID)
                    }
                    credentials.invalidate(providerID)
                    credentials.store(trimmed, for: providerID)
                    AssistantStoredKeysCache.invalidate()
                    Log.shared.registerSecret(secret)
                    // The endpoint may be rewritten by the view from the same
                    // key; rebuilding here makes the new key usable even when
                    // the view keeps an explicit custom endpoint.
                    self.rebuildProvider()
                    self.refreshProviders()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            onDeleteAPIKey: { [weak self] providerID in
                guard let self else { return "Dot is not running." }
                do {
                    try await CredentialStore.delete(providerID: providerID)
                    self.credentials.invalidate(providerID)
                    AssistantStoredKeysCache.invalidate()
                    self.rebuildProvider()
                    self.refreshProviders()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            onDeleteAllAPIKeys: { [weak self] in
                guard let self else { return "Dot is not running." }
                do {
                    for preset in ProviderPreset.all {
                        try await CredentialStore.delete(providerID: preset.providerID)
                    }
                    self.credentials.invalidateAll()
                    AssistantStoredKeysCache.invalidate()
                    self.rebuildProvider()
                    self.refreshProviders()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            onChangeShortcut: { [weak self] in
                self?.chooseShortcut()
            },
            onChangePasteShortcut: { [weak self] in
                self?.choosePasteShortcut()
            },
            onChangePaletteShortcut: { [weak self] in
                self?.choosePaletteShortcut()
            },
            onOpenWelcome: { [weak self] in
                self?.openWelcome()
            },
            onClose: { [weak self] in
                self?.dismissSettingsPreview()
            },
            credentialAccess: credentialAccessControl,
            credentialEndpoint: endpoints.control,
            credentialBundle: endpoints.bundle
        )
    }

    private func toggleAutoPaste() {
        config.autoPaste.toggle()
        if config.autoPaste && !Paste.accessibilityGranted {
            Paste.requestAccessibility()
        }
        saveConfiguration()
        refreshMenu()
        hud.showMessage(
            text: config.autoPaste ? "Auto-paste on" : "Auto-paste off",
            symbol: config.autoPaste ? "doc.on.clipboard" : "doc.on.clipboard.fill"
        )
    }

    private func toggleFastRecord() {
        config.fastRecord.toggle()
        saveConfiguration()
        refreshMenu()
        hud.showMessage(
            text: config.fastRecord ? "Menu bar recording on" : "Menu bar recording off",
            symbol: config.fastRecord ? "cursorarrow.click.2" : "cursorarrow.click"
        )
    }

    private func toggleLaunchAtLogin() {
        do {
            try LaunchAtLogin.set(!LaunchAtLogin.isEnabled)
            refreshMenu()
            hud.showMessage(
                text: LaunchAtLogin.isEnabled ? "Dot starts at login." : "Dot no longer starts at login.",
                symbol: "power"
            )
        } catch {
            refreshMenu()
            hud.showMessage(text: error.localizedDescription, action: nil)
            Log.shared.error("loginitem.failed", ["error": .string(error.localizedDescription)])
        }
    }

    // MARK: - Shortcuts

    private func applyMotionPreference() {
        hud.reducesMotionPreference = config.reduceMotion
        DotMotion.reducesMotionOverride = config.reduceMotion ? true : nil
    }

    private func applyMouseTrigger() {
        // A tap that cannot be built yet (no Accessibility) retries on its own.
        appliedMouseButton = config.mouseTriggerButton
        guard Self.claimsGlobalInput() else { return }
        mouseTrigger.start(button: config.mouseTriggerButton)
    }

    /// The file a launch logs to.
    ///
    /// A test process that drives the launch gets a file of its own. It shares
    /// the Mac with the person running it, and lines it wrote into their log
    /// would read as their own app's frames, takes and stalls.
    static func launchLogURL(underTest: Bool = SingleInstance.runsUnderXCTest()) -> URL {
        guard underTest else { return Log.defaultURL() }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("DotTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            .appendingPathComponent(Log.fileName)
    }

    /// Whether this process may claim the global shortcuts and the mouse
    /// button that records.
    ///
    /// A test process must not: a shortcut or button it claimed would answer
    /// the person's own press with a test's recorder.
    static func claimsGlobalInput(underTest: Bool = SingleInstance.runsUnderXCTest()) -> Bool {
        !underTest
    }

    private func registerHotkeys() {
        guard Self.claimsGlobalInput() else { return }
        hotkeys?.uninstall()
        let manager = GlobalHotkeyManager { [weak self] identifier in
            Task { @MainActor in
                guard let self else { return }
                switch identifier {
                case GlobalHotkeyManager.recordIdentifier,
                     GlobalHotkeyManager.aliasIdentifier:
                    self.recordPressed(from: .keyboard)
                case GlobalHotkeyManager.pasteIdentifier:
                    self.pasteLastTranscript()
                case GlobalHotkeyManager.paletteIdentifier:
                    self.showPalette()
                default:
                    break
                }
            }
        }
        guard manager.install() else {
            Log.shared.error("hotkey.install.failed")
            return
        }
        if manager.register(config.hotkey, identifier: GlobalHotkeyManager.recordIdentifier) {
            Log.shared.info("hotkey.registered", ["hotkey": .string(config.hotkey.label), "role": .string("record")])
        } else {
            Log.shared.error("hotkey.register.failed", ["hotkey": .string(config.hotkey.label)])
            hud.showMessage(text: "macOS refused \(config.hotkey.label). Another app owns it.", action: nil)
        }
        if manager.registerAlias(config.hotkey, identifier: GlobalHotkeyManager.aliasIdentifier) {
            Log.shared.info("hotkey.alias.registered", ["hotkey": .string(config.hotkey.label)])
        }
        if manager.register(config.pasteHotkey, identifier: GlobalHotkeyManager.pasteIdentifier) {
            Log.shared.info("hotkey.registered", ["hotkey": .string(config.pasteHotkey.label), "role": .string("paste")])
        } else {
            Log.shared.error("hotkey.register.failed", ["hotkey": .string(config.pasteHotkey.label)])
        }
        if manager.register(config.paletteHotkey, identifier: GlobalHotkeyManager.paletteIdentifier) {
            Log.shared.info("hotkey.registered", ["hotkey": .string(config.paletteHotkey.label), "role": .string("palette")])
        } else {
            Log.shared.error("hotkey.register.failed", ["hotkey": .string(config.paletteHotkey.label)])
            Log.shared.warn("hotkey.role.unavailable", ["role": .string("palette")])
        }
        hotkeys = manager
        // The watcher reads the keyboard state of the key that was just bound.
        // A rebind moves the key, so the watcher moves with it: otherwise the
        // release of hold mode — and the secure-input report — would keep
        // reading the combination the person no longer uses.
        if state != .recording {
            keyWatcher.watch(keyCode: config.hotkey.keyCode)
        }
        refreshMenu()
    }

    /// Which global shortcut the recorder is setting.
    enum ShortcutRole: Equatable {
        case record
        case paste
        case palette

        var title: String {
            switch self {
            case .record: "Set Record Shortcut"
            case .paste: "Set Paste Shortcut"
            case .palette: "Set Palette Shortcut"
            }
        }

        var logName: String {
            switch self {
            case .record: "record"
            case .paste: "paste"
            case .palette: "palette"
            }
        }

        var messageName: String {
            switch self {
            case .record: "Shortcut"
            case .paste: "Paste shortcut"
            case .palette: "Palette shortcut"
            }
        }
    }

    private func chooseShortcut() {
        chooseShortcut(for: .record)
    }

    private func choosePasteShortcut() {
        chooseShortcut(for: .paste)
    }

    private func choosePaletteShortcut() {
        chooseShortcut(for: .palette)
    }

    /// Opens the shortcut recorder for one of the global shortcuts.
    ///
    /// The other shortcuts are refused while one is typed, so shortcuts can
    /// never end up on the same combination.
    private func chooseShortcut(for role: ShortcutRole) {
        guard shortcutRecorder == nil else { return }
        // Dot's own shortcuts must not answer while a new one is typed.
        hotkeys?.unregisterAll()
        let recorder = ShortcutRecorder()
        recorder.title = role.title
        recorder.inUse = Self.otherHotkeys(than: role, config: config)
        shortcutRecorder = recorder
        recorder.completion = { [weak self] result in
            guard let self else { return }
            self.shortcutRecorder = nil
            switch result {
            case .success(let hotkey):
                switch role {
                case .record: self.config.hotkey = hotkey
                case .paste: self.config.pasteHotkey = hotkey
                case .palette: self.config.paletteHotkey = hotkey
                }
                self.saveConfiguration()
                self.registerHotkeys()
                self.hud.showMessage(
                    text: "\(role.messageName) set to \(hotkey.label)",
                    action: nil
                )
                Log.shared.info("hotkey.changed", [
                    "hotkey": .string(hotkey.label),
                    "role": .string(role.logName),
                ])
            case .failure(let rejection):
                if case .unsupportedKey = rejection {
                    self.registerHotkeys()
                    return
                }
                self.registerHotkeys()
                self.hud.showMessage(text: rejection.localizedDescription, action: nil)
                Log.shared.warn("hotkey.rejected", ["reason": .string(rejection.localizedDescription)])
            }
        }
        recorder.begin()
    }

    /// The shortcuts a new one must not collide with.
    ///
    /// Only the three active shortcuts are in the set. The assistant's saved
    /// chord is no longer registered, so it must not refuse a dictation
    /// shortcut: a person who recorded it once would otherwise be unable to use
    /// that combination for anything. The chord stays in the configuration and
    /// in the Keychain-adjacent settings untouched.
    static func otherHotkeys(
        than role: ShortcutRole,
        config: DotConfig
    ) -> [Hotkey] {
        let all: [(ShortcutRole, Hotkey)] = [
            (.record, config.hotkey),
            (.paste, config.pasteHotkey),
            (.palette, config.paletteHotkey),
        ]
        return all.filter { $0.0 != role }.map(\.1)
    }

    // MARK: - Configuration

    /// Applies the window appearance the configuration selects.
    ///
    /// The HUD is deliberately left alone: its ink surface is part of its
    /// identity and never follows the windows.
    private func applyAppearance() {
        guard appliedAppearance != config.appearance else { return }
        appliedAppearance = config.appearance
        let appearance: NSAppearance? = switch config.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = appearance
        // Every open window is given the appearance and told to draw now. The
        // app-wide value alone waits for the next event to reach a window that
        // is already on screen, which is why a theme change looked like it took
        // seconds to arrive: it arrived on the next mouse move.
        for window in NSApp.windows where !(window is HUDPanel) {
            window.appearance = appearance
            window.contentView?.needsDisplay = true
            window.invalidateShadow()
            window.displayIfNeeded()
        }
        if let arrived = changeArrivedAt {
            changeArrivedAt = nil
            let now = CACurrentMediaTime()
            var fields: [String: LogValue] = [
                "mode": .string(config.appearance.rawValue),
                "ms": .double((now - arrived) * 1000)
            ]
            if let pick = AppearanceTrace.pickAt {
                fields["click_ms"] = .double((now - pick) * 1000)
            }
            AppearanceTrace.pickAt = nil
            Log.shared.info("appearance.applied", fields)
        }
    }

#if DEBUG
    /// Watches a file that toggles the recording.
    ///
    /// `DOT_TEST_TRIGGER` (or the spelling under the old prefix) points at a
    /// file; when the file appears the
    /// recording starts, when it appears again the recording stops. It is how
    /// the end-to-end test drives the app when the machine's keyboard cannot
    /// be used — a locked screen swallows synthetic key events. The trigger is
    /// off unless the variable is set.
    ///
    /// The trigger is a developer tool and is compiled into debug builds only:
    /// it can start a recording without the user asking, so a release build
    /// carries neither the installer nor the timer.
    private func installTestTrigger() {
        guard let path = DotMigration.environment("TEST_TRIGGER") else { return }
        // It is only honoured when the binary was started with the explicit
        // flag, so a stale variable in a debug launch can never open the
        // microphone.
        guard CommandLine.arguments.contains("--allow-test-trigger") else {
            Log.shared.warn("test.trigger.refused", ["path": .string(path)])
            return
        }
        triggerURL = URL(fileURLWithPath: path)
        // A trigger left over from the previous run must not fire at launch.
        try? FileManager.default.removeItem(at: triggerURL!)
        triggerTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let url = self.triggerURL else { return }
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try? FileManager.default.removeItem(at: url)
                Log.shared.info("test.trigger.toggled")
                self.toggleRecording()
            }
        }
        Log.shared.info("test.trigger.enabled", ["path": .string(path)])
    }
#endif

    /// Records a write and schedules the save that follows it.
    ///
    /// It hangs off the store, not off one binding, so no write can skip it:
    /// the settings window and this type write the same value through the same
    /// setter.
    private func configurationWritten() {
        changeArrivedAt = CACurrentMediaTime()
        scheduleConfigurationSave()
    }

    private func saveConfiguration() {
        #if DEBUG
        if Self.configurationSavesSuppressedForTesting { return }
        #endif
        // A queued save is superseded: flush background writes before writing final quit state.
        pendingSave?.cancel()
        pendingSave = nil
        let snapshot = config
        configSaveQueue.sync {
            do {
                try snapshot.save()
            } catch {
                Log.shared.error("config.save.failed", ["error": .string(error.localizedDescription)])
            }
        }
    }

    private func saveConfigurationAsync() {
        #if DEBUG
        if Self.configurationSavesSuppressedForTesting { return }
        #endif
        let snapshot = config
        configSaveQueue.async {
            do {
                try snapshot.save()
            } catch {
                Task { @MainActor in
                    Log.shared.error("config.save.failed", ["error": .string(error.localizedDescription)])
                }
            }
        }
    }

    /// Writes the configuration once the typing has stopped.
    ///
    /// A text field writes its value on every keystroke. Saving on each one
    /// touched the disk dozens of times for one word, so a settings field
    /// waited on the file it was editing. Everything that changes behaviour
    /// rather than text still saves off the main thread.
    private func scheduleConfigurationSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSave = nil
            self.saveConfigurationAsync()
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func logConfiguration() {
        Log.shared.info("config.loaded", [
            "hotkey": .string(config.hotkey.label),
            "paste_hotkey": .string(config.pasteHotkey.label),
            "provider": .string(config.provider),
            "auto_paste": .bool(config.autoPaste),
            "hud_dwell_s": .double(config.hudDwellSeconds),
            "hud_dwell_revision": .int(config.hudDwellRevision),
            "max_segment_s": .int(config.maxSegmentSeconds),
            "material": .string(config.hudMaterial.rawValue),
            "recording_mode": .string(config.recordingMode.rawValue),
            "accessibility": .bool(Paste.accessibilityGranted),
            "history": .int(history.count),
        ])
    }
}

#if DEBUG
extension AppDelegate {
    /// Installs the provider a test wants the take to use, without a save.
    func setProviderForTesting(_ provider: (any Provider)?) {
        self.provider = provider
    }

    /// Sets a take's configuration in memory, with no debounced disk write.
    func setConfigurationForTesting(provider: String) {
        updateConfigurationForTesting {
            $0.provider = provider
            $0.autoPaste = false
        }
    }

    /// Changes the live configuration in memory, with no debounced disk write.
    func updateConfigurationForTesting(_ change: (inout DotConfig) -> Void) {
        let onWrite = configStore.onWrite
        configStore.onWrite = nil
        var value = configStore.config
        change(&value)
        configStore.config = value
        configStore.onWrite = onWrite
    }

    /// The transcript the last delivery stored after corrections.
    var lastTranscriptForTesting: String? { lastTranscript }

    /// The raw words the service left in the live ledger.
    var ledgerTextForTesting: String? { ledger?.displayText }

    var applePreviewEngineFactoryForTesting: (@Sendable () -> any AppleLiveSpeechEngine)? {
        get { applePreviewEngineFactory }
        set { applePreviewEngineFactory = newValue }
    }

    func suppressMenuRefreshForTesting(_ suppressed: Bool) {
        suppressMenuRefreshForTesting = suppressed
    }

    func setApplePreviewLocaleForTesting(_ locale: Locale?) {
        applePreviewLocaleForTesting = locale
    }

    func setApplePreviewAssetsForTesting(_ assets: AppleSpeechAssets?) {
        applePreviewAssetsForTesting = assets
    }

    func applePreviewFlagForTesting() -> AppleLivePreviewFlag? {
        applePreviewFlag
    }

    func staleApplePreviewTokenForTesting() -> UInt64 {
        applePreviewToken &+ 1
    }

    func canPublishApplePreviewForTesting(token: UInt64, flag: AppleLivePreviewFlag) -> Bool {
        canPublishApplePreview(token: token, flag: flag)
    }

    func setRecordingStateForTesting(_ state: State) {
        self.state = state
    }

    func setQuitPendingForTesting(_ value: Bool) {
        quitPending = value
    }

    func beginRecordingForTesting() {
        beginRecording()
    }

    func stopRecordingForTesting() {
        stopRecording()
    }

    func cancelRecordingForTesting() {
        cancelRecording()
    }

    /// Puts the menu bar item up the way launch does, menu wiring included.
    func installStatusItemForTesting() {
        installStatusItem()
        refreshMenu()
    }

    /// The menu as it reads when it opens: the same `menuNeedsUpdate` AppKit
    /// calls, run on a menu the test owns.
    func openedStatusMenuForTesting() -> NSMenu? {
        guard let statusItem else { return nil }
        let menu = NSMenu()
        statusItem.menuNeedsUpdate(menu)
        return menu
    }

    var statusMenuStateForTesting: MenuState? {
        statusItem?.menuState
    }

    func refreshMenuForTesting() {
        refreshMenu()
    }

    func refreshMenuGlyphForTesting() {
        refreshMenuGlyph()
    }

    func removeStatusItemForTesting() {
        statusItem?.tearDown()
        statusItem = nil
    }
}
#endif
