import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// Every switch on every Settings page, clicked the way the window server
/// delivers a click: a mouse-down and a mouse-up at the switch's centre, sent
/// through the real window `SettingsWindowController` builds.
///
/// The window is off screen (`offscreen: true`), never ordered onto a display
/// and never made key: the test process cannot activate, so this is the case of
/// a click into an inactive Dot. For each click the harness records four things
/// separately:
///
/// - `store`: the `DotConfig` the page's binding wrote into `ConfigStore`.
/// - `save`: whether `ConfigStore.onWrite` fired, which is what the app wires
///   to the debounced `config.json` save.
/// - `flippedBack`: a second click at the same point restored the store.
/// - `renderedFlipped`: the switch actually drew the other state. The track is
///   green when it is on (`DotTheme.switchOn`, about 25% of the 40 x 23 rect
///   in the dark theme, 0% when off), so the page's hosting view is rendered
///   into a bitmap and the green pixels inside the switch's rect are counted.
///
/// The retained page host used to call `setRootView` only when the show
/// revision changed, so the store path passed while the drawn switch stayed at
/// its first render. `SettingsCachedTab.updateNSView` now installs the new
/// root for a visible page on every update; these assertions pin the drawn
/// state to the store and fail if the skip returns.
@MainActor
final class SettingsToggleClickTests: XCTestCase {
    // MARK: - Fixtures

    @MainActor
    private final class WriteSpy {
        var count = 0
    }

    private struct Mounted {
        let controller: SettingsWindowController
        let store: ConfigStore
        let writes: WriteSpy
        let window: NSWindow
        let container: DotPageScrollHostView
        let hosting: NSHostingView<AnyView>
        let clip: NSClipView
    }

    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            XCTAssertTrue(FontFixture.register())
            AssistantStoredKeysCache.keys = []
            AboutEntranceGate.lastStartedAt = 1_000_000
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            DotMotion.reducesMotionOverride = nil
            AssistantStoredKeysCache.keys = nil
            AboutEntranceGate.lastStartedAt = nil
        }
        super.tearDown()
    }

    private func bundle() -> CredentialBundleStore {
        MemoryCredentialKeychain().store(account: "com.andlo.dot.toggle-harness")
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// The configuration a fresh install has.
    private var defaults: DotConfig { DotConfig.default }

    /// The default configuration plus the values that reveal the controls the
    /// page hides until they are set: the assistant on a keyless local service
    /// (so the styles card and Standing rules draw without reading a Keychain)
    /// and ElevenLabs Speakers on (so Detect speaker roles and Speaker library
    /// draw).
    private var reveal: DotConfig {
        var config = DotConfig.default
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        return config
    }

    /// The owner's configuration at the time of the reports: the boolean and
    /// enum choices that differ from a fresh configuration, with Reduce motion
    /// on, the state the three reports were made in.
    ///
    /// No prompt, vocabulary, app name or address is copied here and no file
    /// from the machine is read.
    private func ownerAtReport() -> DotConfig {
        var config = DotConfig()
        config.provider = ProviderIdentifier.apple
        config.autoPaste = false
        config.fastRecord = true
        config.outputGrammarEnabled = true
        config.hudMaterial = .black
        config.hudVisualizer = .matrix
        config.assistant.isSetUp = true
        config.assistant.serviceChosen = true
        config.assistant.rewrite.styles = [.concise, .formal, .casual, .genZ]
        config.providers[ProviderIdentifier.openAI]?.authStyle = .apiKey
        config.providers[ProviderIdentifier.xiaomi]?.zeroDataRetention = true
        config.reduceMotion = true
        return config
    }

    /// The owner's configuration with the assistant pointed at a local service
    /// so the Styles card draws in a test bundle that holds no Keychain key.
    private func ownerKeyless() -> DotConfig {
        var config = ownerAtReport()
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        return config
    }

    private struct PageCase {
        let page: String
        let tab: Int
        let config: DotConfig
        let loginIndex: Int?
        let motion: Bool

        var name: String { "\(page) rm=\(motion ? "on" : "off")" }
    }

    /// Every page and configuration the matrix clicks, each with Reduce motion
    /// both off and on. The owner cases are built in code, so they run on every
    /// machine including CI.
    private func makeCases() -> [PageCase] {
        var base: [PageCase] = [
            PageCase(page: "General", tab: 0, config: defaults, loginIndex: 2, motion: false),
            PageCase(page: "Shortcuts", tab: 2, config: defaults, loginIndex: nil, motion: false),
            PageCase(page: "Appearance", tab: 3, config: defaults, loginIndex: nil, motion: false),
            PageCase(page: "About", tab: 4, config: defaults, loginIndex: nil, motion: false),
            PageCase(page: "AI rewrite", tab: 5, config: defaults, loginIndex: nil, motion: false),
        ]
        for provider in [ProviderIdentifier.openAI, ProviderIdentifier.apple, ProviderIdentifier.xiaomi, ProviderIdentifier.deepgram, ProviderIdentifier.azure, ProviderIdentifier.elevenLabs] {
            var config = defaults
            config.provider = provider
            base.append(PageCase(page: "Speech to text (\(provider))", tab: 1, config: config, loginIndex: nil, motion: false))
        }
        var elevenLabsSpeakers = defaults
        elevenLabsSpeakers.provider = ProviderIdentifier.elevenLabs
        var settings = elevenLabsSpeakers.settings(for: ProviderIdentifier.elevenLabs)
        settings.diarize = true
        elevenLabsSpeakers.providers[ProviderIdentifier.elevenLabs] = settings
        base.append(PageCase(page: "Speech to text (elevenlabs, Speakers on)", tab: 1, config: elevenLabsSpeakers, loginIndex: nil, motion: false))
        base.append(PageCase(page: "AI rewrite (all controls)", tab: 5, config: reveal, loginIndex: nil, motion: false))
        let owner = ownerAtReport()
        base.append(PageCase(page: "General (owner config)", tab: 0, config: owner, loginIndex: 2, motion: false))
        base.append(PageCase(page: "Appearance (owner config)", tab: 3, config: owner, loginIndex: nil, motion: false))
        base.append(PageCase(page: "AI rewrite (owner config)", tab: 5, config: owner, loginIndex: nil, motion: false))
        base.append(PageCase(page: "AI rewrite (owner config, keyless service)", tab: 5, config: ownerKeyless(), loginIndex: nil, motion: false))
        var cases: [PageCase] = []
        for entry in base {
            for motion in [false, true] {
                var config = entry.config
                config.reduceMotion = motion
                cases.append(PageCase(
                    page: entry.page,
                    tab: entry.tab,
                    config: config,
                    loginIndex: entry.loginIndex,
                    motion: motion
                ))
            }
        }
        return cases
    }

    // MARK: - The real Settings window

    @MainActor
    private final class Session {
        let controller = SettingsWindowController(offscreen: true, headless: true)
        let store: ConfigStore
        let writes = WriteSpy()
        let providers: [MenuProvider]
        let credentialBundle: CredentialBundleStore
        let selection = SettingsReplaySelection()
        private(set) var window: NSWindow?

        init(config: DotConfig, bundle: CredentialBundleStore) {
            store = ConfigStore(config: config)
            providers = MenuBuilder.providerRows(config: config) { _ in false }
            credentialBundle = bundle
            let spy = writes
            store.onWrite = { spy.count += 1 }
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

    private func visibleContainer(in view: NSView?) -> DotPageScrollHostView? {
        guard let view else { return nil }
        if let host = view as? DotPageScrollHostView, !host.isHidden { return host }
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
            writes: session.writes,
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

    /// One press and release at a point in the hosting view's coordinates.
    private func sendClick(_ mounted: Mounted, at viewPoint: CGPoint) throws {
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
    }

    private struct Settle {
        let drawn: Bool
        let elapsed: TimeInterval
        let samples: Int
    }

    /// Samples the drawn switch every ~16 ms until it matches the store on two
    /// consecutive samples, or `deadline` seconds pass.
    @discardableResult
    private func settleDrawn(
        _ mounted: Mounted,
        _ proxy: NSView,
        untilMatches expected: Bool,
        deadline: TimeInterval = 2.0
    ) -> Settle {
        let start = CACurrentMediaTime()
        var matches = 0
        var samples = 0
        while true {
            let drawn = renderedIsOn(mounted, proxy)
            samples += 1
            if drawn == expected { matches += 1 } else { matches = 0 }
            let elapsed = CACurrentMediaTime() - start
            if matches >= 2 || elapsed >= deadline {
                return Settle(drawn: drawn, elapsed: elapsed, samples: samples)
            }
            pump(0.016)
        }
    }

    private struct ResidualSettle {
        let pixels: Data
        let residual: Int
        let elapsed: TimeInterval
        let polls: Int
    }

    /// Polls the open page's bitmap against a page mounted fresh at the same
    /// store value until the pixels match, the page host's root installations
    /// stop rising, or `deadline` seconds pass.
    private func settleResidual(
        _ mounted: Mounted,
        freshPixels: Data,
        deadline: TimeInterval = 2.0
    ) -> ResidualSettle {
        let start = CACurrentMediaTime()
        let initialRoots = mounted.container.debugRootViewUpdateCount
        var lastRoots = initialRoots
        var stableAfterRise = 0
        var sawRise = false
        var pixels = Data()
        var residual = Int.max
        var polls = 0
        while true {
            polls += 1
            pixels = rawPixels(mounted) ?? Data()
            residual = differingPixels(pixels, freshPixels).pixels
            let roots = mounted.container.debugRootViewUpdateCount
            if roots > lastRoots {
                sawRise = true
                stableAfterRise = 0
            } else if roots == lastRoots && sawRise {
                stableAfterRise += 1
            }
            lastRoots = roots
            let elapsed = CACurrentMediaTime() - start
            if residual == 0 || (sawRise && stableAfterRise >= 3) || elapsed >= deadline {
                return ResidualSettle(pixels: pixels, residual: residual, elapsed: elapsed, polls: polls)
            }
            pump(0.016)
        }
    }

    /// Whether the switch's track is drawn green (on) in the page's hosting
    /// view. The 40 x 23 track is filled with `DotTheme.switchOn` at full
    /// opacity when on and is the paper-grey `DotTheme.switchOff` when off.
    ///
    /// Only the track's own rect is rendered, so the state can be sampled
    /// every ~16 ms while a click settles without redrawing the whole page.
    private func renderedIsOn(_ mounted: Mounted, _ proxy: NSView) -> Bool {
        let view = mounted.hosting
        let rect = proxy.frame.insetBy(dx: 1, dy: 1)
        guard rect.width > 0, rect.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: rect)
        else { return false }
        view.cacheDisplay(in: rect, to: rep)
        var green = 0
        var total = 0
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                guard let colour = rep.colorAt(x: x, y: y) else { continue }
                total += 1
                if colour.greenComponent - max(colour.redComponent, colour.blueComponent) > 0.12 {
                    green += 1
                }
            }
        }
        return total > 0 && Double(green) / Double(total) > 0.1
    }

    // MARK: - Reading what a click changed

    private func flat(_ value: Any, prefix: String = "") -> [String: String] {
        var out: [String: String] = [:]
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                if let nested = child as? [String: Any] {
                    out.merge(flat(nested, prefix: path)) { _, new in new }
                } else {
                    out[path] = "\(child)"
                }
            }
        }
        return out
    }

    private func changedKeys(from before: DotConfig, to after: DotConfig) -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let a = try? encoder.encode(before), let b = try? encoder.encode(after),
              let ja = try? JSONSerialization.jsonObject(with: a),
              let jb = try? JSONSerialization.jsonObject(with: b)
        else { return ["<undecodable>"] }
        let fa = flat(ja), fb = flat(jb)
        return Set(fa.keys).union(fb.keys).filter { fa[$0] != fb[$0] }.sorted()
    }

    /// The row title for a configuration key, from the page source.
    private func label(for key: String) -> String {
        switch key {
        case "autoPaste": return "Paste into the active app"
        case "fastRecord": return "Record from the menu bar icon"
        case "logTranscripts": return "Include transcripts in the log"
        case "outputGrammarEnabled": return "Format for each app"
        case "reduceMotion": return "Reduce motion"
        case "assistant.rewrite.enabled": return "Offer rewrites after dictation"
        case "assistant.rewrite.standingRulesEnabled": return "Standing rules"
        case "assistant.rewrite.styles": return "Agent prompt"
        default: break
        }
        if key.hasSuffix(".smartFormat") { return "Smart formatting" }
        if key.hasSuffix(".punctuate") { return "Punctuation and casing" }
        if key.hasSuffix(".paragraphs") { return "Paragraph breaks" }
        if key.hasSuffix(".numerals") { return "Numbers as digits" }
        if key.hasSuffix(".fillerWords") { return "Filler words" }
        if key.hasSuffix(".profanityFilter") { return "Profanity filter" }
        if key.hasSuffix(".diarize") { return "Speakers" }
        if key.hasSuffix(".azureStoreAudio") { return "Store audio in Azure" }
        if key.hasSuffix(".noVerbatim") { return "Clean verbatim" }
        if key.hasSuffix(".tagAudioEvents") { return "Audio events" }
        if key.hasSuffix(".detectSpeakerRoles") { return "Detect speaker roles" }
        if key.hasSuffix(".useSpeakerLibrary") { return "Speaker library" }
        if key.hasSuffix(".zeroDataRetention") {
            return key.hasPrefix("providers.elevenlabs") ? "No server-side logging" : "Opt out of model training"
        }
        return key
    }

    // MARK: - The table

    private struct Row {
        let variant: String
        let page: String
        let label: String
        let clicked: Bool
        let renderedFlipped: Bool
        let storeChanged: Bool
        let saveScheduled: Bool
        let flippedBack: Bool
        let saveAfterSecondClick: Bool
        let renderedMatchesStore: Bool
        let renderedBackMatchesStore: Bool
        let key: String
        let settleFirstMs: Int
        let settleSecondMs: Int
        let note: String

        var storeLine: String {
            "TOGGLE variant=\(variant) page=\(page) label=\(label) clicked=\(clicked) store=\(storeChanged) save=\(saveScheduled) flippedBack=\(flippedBack) save2=\(saveAfterSecondClick) key=\(key) settle1_ms=\(settleFirstMs) settle2_ms=\(settleSecondMs)\(note.isEmpty ? "" : " note=\(note)")"
        }

        var renderLine: String {
            "RENDER variant=\(variant) page=\(page) label=\(label) clicked=\(clicked) renderedFlipped=\(renderedFlipped) renderedMatchesStore=\(renderedMatchesStore) renderedBackMatchesStore=\(renderedBackMatchesStore) store=\(storeChanged) key=\(key)"
        }
    }

    /// Clicks every switch on one page and records what happened.
    ///
    /// The third switch on General is the system login item, not a
    /// configuration value (`SettingsView.swift:2673-2690` calls
    /// `LaunchAtLogin.set`, which writes an `SMAppService` registration and a
    /// LaunchAgent plist). The harness reads its drawn state and does not click
    /// it, so a test never registers a login item or writes the owner's
    /// `~/Library/LaunchAgents`.
    private func exercise(
        variant: String,
        page: String,
        tab: Int,
        mounted: Mounted,
        session: Session,
        loginIndex: Int?,
        reopenBetweenClicks: Bool = false
    ) throws -> [Row] {
        var rows: [Row] = []
        let found = switchProxies(in: mounted)
        if let loginIndex {
            _ = try XCTUnwrap(
                found.indices.contains(loginIndex) ? found[loginIndex] : nil,
                "\(variant)/\(page): the login switch at index \(loginIndex) was not drawn; found \(found.count) switches, so the page was left unclicked"
            )
        }
        for (index, proxy) in found.enumerated() {
            if let loginIndex, index == loginIndex {
                let drawn = renderedIsOn(mounted, proxy)
                rows.append(Row(
                    variant: variant, page: page, label: "Open at login", clicked: false,
                    renderedFlipped: false, storeChanged: false, saveScheduled: false,
                    flippedBack: false, saveAfterSecondClick: false, renderedMatchesStore: true,
                    renderedBackMatchesStore: true, key: "", settleFirstMs: 0, settleSecondMs: 0,
                    note: "not clicked: login item; drawn=\(drawn ? "on" : "off")"
                ))
                continue
            }
            var current = mounted
            var target = proxy
            let centre = CGPoint(x: target.frame.midX, y: target.frame.midY)
            scrollIntoView(current, y: centre.y)
            let before = current.store.config
            let writesBefore = current.writes.count
            let renderedBefore = renderedIsOn(current, target)
            try sendClick(current, at: centre)
            let firstSettle = settleDrawn(current, target, untilMatches: !renderedBefore)
            let after = current.store.config
            let changed = changedKeys(from: before, to: after)
            let storeChanged = after != before
            let renderedAfter = firstSettle.drawn
            let saveScheduled = current.writes.count == writesBefore + 1
            var name = "?"
            if let key = changed.first {
                name = label(for: key)
            }
            var flippedBack = false
            var saveAfterSecond = false
            var renderedBackMatches = true
            var secondSettleMs = 0
            if storeChanged {
                if reopenBetweenClicks {
                    session.close()
                    pump(0.25)
                    session.show(tab)
                    let reopened = try self.mounted(session)
                    let reopenedProxies = switchProxies(in: reopened)
                    target = try XCTUnwrap(
                        reopenedProxies.indices.contains(index) ? reopenedProxies[index] : nil,
                        "\(variant)/\(page): the reopened page did not draw the switch at index \(index)"
                    )
                    scrollIntoView(reopened, y: target.frame.midY)
                    current = reopened
                }
                try sendClick(current, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
                let secondSettle = settleDrawn(current, target, untilMatches: renderedBefore)
                renderedBackMatches = secondSettle.drawn == renderedBefore
                secondSettleMs = Int((secondSettle.elapsed * 1000).rounded())
                // A provider switch is a `Bool?` whose default is stored as
                // nil, so the flip back writes the explicit value: the store
                // differs from `before` while the same one key flipped back.
                let restored = current.store.config
                flippedBack = restored != after && changedKeys(from: after, to: restored) == changed
                saveAfterSecond = current.writes.count == writesBefore + 2
            }
            let renderedFlipped = renderedAfter != renderedBefore
            let renderedMatches: Bool
            if storeChanged {
                renderedMatches = renderedAfter == !renderedBefore
            } else {
                renderedMatches = renderedAfter == renderedBefore
            }
            rows.append(Row(
                variant: variant, page: page, label: name, clicked: true,
                renderedFlipped: renderedFlipped, storeChanged: storeChanged,
                saveScheduled: saveScheduled, flippedBack: flippedBack,
                saveAfterSecondClick: saveAfterSecond, renderedMatchesStore: renderedMatches,
                renderedBackMatchesStore: renderedBackMatches,
                key: changed.joined(separator: ","),
                settleFirstMs: Int((firstSettle.elapsed * 1000).rounded()),
                settleSecondMs: secondSettleMs,
                note: ""
            ))
        }
        return rows
    }

    private func report(_ rows: [Row]) {
        for row in rows { print(row.storeLine) }
        for row in rows { print(row.renderLine) }
    }

    // MARK: - Variants

    private enum Variant: String, CaseIterable {
        case notKey = "notkey-inactive"
        case reopened = "closed-and-reopened"
        case afterAbout = "after-visiting-about"
        case reloaded = "after-config-replaced"
        case ownerSequence = "owner-sequence"

        /// Whether the first click is followed by closing and reopening the
        /// retained window before the second click. This is the order the
        /// owner used: About, the page, a click, close and reopen, a click.
        var reopensBetweenClicks: Bool { self == .ownerSequence }
    }

    private struct PageCount: Equatable {
        let switches: Int
        let login: Int
    }

    /// The clicked switches and login rows each page draws in each variant.
    ///
    /// The counts are pinned per page so a page that gains or loses a control
    /// fails even when the matrix total stays the same. When a Settings switch
    /// is added or removed, update the count for that page here.
    private static let expectedPageCounts: [Variant: [String: PageCount]] = {
        let pages: [String: PageCount] = [
            "General": PageCount(switches: 4, login: 1),
            "Shortcuts": PageCount(switches: 0, login: 0),
            "Appearance": PageCount(switches: 1, login: 0),
            "About": PageCount(switches: 0, login: 0),
            "AI rewrite": PageCount(switches: 1, login: 0),
            "Speech to text (openai)": PageCount(switches: 0, login: 0),
            "Speech to text (apple)": PageCount(switches: 0, login: 0),
            "Speech to text (xiaomi)": PageCount(switches: 0, login: 0),
            "Speech to text (deepgram)": PageCount(switches: 8, login: 0),
            "Speech to text (azure)": PageCount(switches: 1, login: 0),
            "Speech to text (elevenlabs)": PageCount(switches: 4, login: 0),
            "Speech to text (elevenlabs, Speakers on)": PageCount(switches: 6, login: 0),
            "AI rewrite (all controls)": PageCount(switches: 3, login: 0),
            "General (owner config)": PageCount(switches: 4, login: 1),
            "Appearance (owner config)": PageCount(switches: 1, login: 0),
            "AI rewrite (owner config)": PageCount(switches: 1, login: 0),
            "AI rewrite (owner config, keyless service)": PageCount(switches: 3, login: 0),
        ]
        return Dictionary(uniqueKeysWithValues: Variant.allCases.map { ($0, pages) })
    }()

    private func run(
        _ variant: Variant,
        cases: [PageCase],
        motion: Bool? = nil,
        onlyPages: Set<String>? = nil
    ) throws -> [Row] {
        var rows: [Row] = []
        for testCase in cases {
            if let motion, testCase.motion != motion { continue }
            if let onlyPages, !onlyPages.contains(testCase.page) { continue }
            DotMotion.reducesMotionOverride = testCase.config.reduceMotion ? true : false
            let session = Session(config: testCase.config, bundle: bundle())
            defer { session.close() }
            switch variant {
            case .notKey:
                session.show(testCase.tab)
            case .reopened:
                session.show(0)
                session.close()
                pump(0.25)
                session.show(testCase.tab)
            case .afterAbout:
                session.show(4)
                session.show(testCase.tab)
            case .ownerSequence:
                session.show(4)
                session.show(testCase.tab)
            case .reloaded:
                session.show(testCase.tab)
                var replacement = testCase.config
                replacement.historyLimit = replacement.historyLimit == 25 ? 24 : 25
                session.store.config = replacement
                pump(0.3)
            }
            let mounted = try mounted(session)
            let caseRows = try exercise(
                variant: variant.rawValue,
                page: testCase.name,
                tab: testCase.tab,
                mounted: mounted,
                session: session,
                loginIndex: testCase.loginIndex,
                reopenBetweenClicks: variant.reopensBetweenClicks
            )
            let expected = Self.expectedPageCounts[variant]?[testCase.page]
            if let expected {
                let clicked = caseRows.filter(\.clicked).count
                let login = caseRows.filter { !$0.clicked }.count
                XCTAssertEqual(
                    clicked,
                    expected.switches,
                    "\(variant.rawValue)/\(testCase.name): clicked \(clicked) switches, expected \(expected.switches). A Settings switch was added or removed: update expectedPageCounts in SettingsToggleClickTests.swift for \(testCase.page)."
                )
                XCTAssertEqual(
                    login,
                    expected.login,
                    "\(variant.rawValue)/\(testCase.name): recorded \(login) login rows, expected \(expected.login). The General page login switch moved or was added or removed: update expectedPageCounts in SettingsToggleClickTests.swift for \(testCase.page)."
                )
            } else {
                XCTFail("\(variant.rawValue)/\(testCase.name): no expectedPageCounts entry for \(testCase.page). Add its switches and login count to expectedPageCounts in SettingsToggleClickTests.swift.")
            }
            rows += caseRows
        }
        return rows
    }

    // MARK: - Tests

    /// The Settings matrix on the default CI path: `notkey-inactive` with
    /// Reduce Motion both off and on, and `after-visiting-about` with Reduce
    /// Motion off.
    ///
    /// The full page matrix has five variants: `notkey-inactive`,
    /// `closed-and-reopened`, `after-visiting-about`, `after-config-replaced`
    /// and `owner-sequence`. This method runs the first variant both ways and
    /// the third variant with Reduce Motion off; the remaining runs live in
    /// `testEverySwitchOnEveryPageAcrossTheOtherVariants`, which runs when
    /// `DOT_SETTINGS_FULL_MATRIX=1` is set.
    ///
    /// Both the store columns and the drawn columns are asserted here: a
    /// switch whose click did not reach the store fails, and a switch whose
    /// drawn state did not follow the store fails with the row named.
    func testEverySwitchOnEveryPageAcrossVariants() throws {
        try runMatrix([
            (Variant.notKey, nil),
            (Variant.afterAbout, false),
        ])
    }

    /// The rest of the Settings matrix: `after-visiting-about` with Reduce
    /// Motion on, and `closed-and-reopened`, `after-config-replaced` and
    /// `owner-sequence` with Reduce Motion both off and on.
    ///
    /// Skips itself unless `DOT_SETTINGS_FULL_MATRIX=1`, keeping the default
    /// CI run bounded; with the variable set, this method and
    /// `testEverySwitchOnEveryPageAcrossVariants` cover all five variants.
    func testEverySwitchOnEveryPageAcrossTheOtherVariants() throws {
        guard ProcessInfo.processInfo.environment["DOT_SETTINGS_FULL_MATRIX"] == "1" else {
            throw XCTSkip("Set DOT_SETTINGS_FULL_MATRIX=1 to run the other three Settings matrix variants and after-visiting-about with Reduce Motion on.")
        }
        try runMatrix([
            (Variant.afterAbout, true),
            (Variant.reopened, nil),
            (Variant.reloaded, nil),
            (Variant.ownerSequence, nil),
        ])
    }

    private func runMatrix(_ runs: [(variant: Variant, motion: Bool?)]) throws {
        let app = NSApplication.shared
        print("ENV active=\(app.isActive) policy=\(app.activationPolicy().rawValue)")
        XCTAssertFalse(app.isActive, "the test process became active; the offscreen assumption changed")
        let cases = makeCases()
        let casePages = Set(cases.map(\.page))
        for variant in Set(runs.map(\.variant)) {
            guard let table = Self.expectedPageCounts[variant] else {
                XCTFail("\(variant.rawValue): expectedPageCounts has no entry for this variant; add its page table in SettingsToggleClickTests.swift")
                continue
            }
            XCTAssertEqual(
                Set(table.keys),
                casePages,
                "\(variant.rawValue): expectedPageCounts names different pages than makeCases(); update the table in SettingsToggleClickTests.swift when a page is added or removed."
            )
        }
        var rows: [Row] = []
        for (variant, motion) in runs {
            let variantRows = try run(variant, cases: cases, motion: motion)
            let motionName = motion.map { $0 ? "on" : "off" } ?? "both"
            print("VARIANT \(variant.rawValue) motion=\(motionName) switches=\(variantRows.filter(\.clicked).count) login=\(variantRows.filter { !$0.clicked }.count)")
            report(variantRows)
            rows += variantRows
        }
        let storeFailures = rows.filter { row in
            row.clicked && !(row.storeChanged && row.saveScheduled && row.flippedBack && row.saveAfterSecondClick)
        }
        XCTAssertTrue(
            storeFailures.isEmpty,
            "switches whose click did not reach the store, schedule a save and flip back: \(storeFailures.map { "\($0.variant)/\($0.page)/\($0.label)" })"
        )
        // A visible page installs every new store value into its hosted root,
        // so every clicked switch drew the other state.
        let renderFailures = rows.filter { $0.clicked && !($0.renderedMatchesStore && $0.renderedBackMatchesStore) }
        let clicked = rows.filter(\.clicked)
        if !clicked.isEmpty {
            let first = clicked.map(\.settleFirstMs)
            let second = clicked.map(\.settleSecondMs)
            let firstAvg = Double(first.reduce(0, +)) / Double(first.count)
            let secondAvg = Double(second.reduce(0, +)) / Double(second.count)
            print(
                String(
                    format: "SETTLE-STATS clicked=%d first_avg_ms=%.1f first_max_ms=%d second_avg_ms=%.1f second_max_ms=%d",
                    clicked.count, firstAvg, first.max() ?? 0, secondAvg, second.max() ?? 0
                )
            )
        }
        print("RENDER-SUMMARY clicked=\(clicked.count) mismatches=\(renderFailures.count)")
        XCTAssertTrue(
            renderFailures.isEmpty,
            "the drawn switch did not follow the store: \(renderFailures.map { "\($0.variant)/\($0.page)/\($0.label) first=\($0.renderedMatchesStore) second=\($0.renderedBackMatchesStore)" })"
        )
    }

    /// The focused check with Reduce Motion both ways.
    ///
    /// The retained page host used to call `setRootView` only when the show
    /// revision changed, so a click wrote the store while the drawn switch
    /// kept its first render. The visible page now installs every new store
    /// value; this pins the drawn state and the root installation with Reduce
    /// Motion on and off, sampling the drawn switch until it settles.
    func testTheDrawnSwitchFollowsTheStoreAcrossAVariant() throws {
        let cases: [(String, DotConfig)] = [
            ("reduce-motion-on", ownerAtReport()),
            ("reduce-motion-off", defaults),
        ]
        for (name, config) in cases {
            DotMotion.reducesMotionOverride = config.reduceMotion ? true : false
            let session = Session(config: config, bundle: bundle())
            defer { session.close() }
            session.show(3)
            let first = try mounted(session)
            let proxy = try XCTUnwrap(switchProxies(in: first).first, "\(name): the Reduce motion switch was not drawn")
            let drawnBefore = renderedIsOn(first, proxy)
            let rootsBefore = first.container.debugRootViewUpdateCount
            XCTAssertEqual(drawnBefore, config.reduceMotion, "\(name): the switch drew \(drawnBefore) for reduceMotion \(config.reduceMotion)")
            try sendClick(first, at: CGPoint(x: proxy.frame.midX, y: proxy.frame.midY))
            let settle = settleDrawn(first, proxy, untilMatches: !drawnBefore)
            let drawnAfter = settle.drawn
            let rootsAfter = first.container.debugRootViewUpdateCount
            let storeAfter = first.store.config.reduceMotion
            print("DRAWN variant=fresh-config=\(name) reduceMotionBefore=\(config.reduceMotion) storeAfter=\(storeAfter) writes=\(first.writes.count) drawnBefore=\(drawnBefore) drawnAfter=\(drawnAfter) rootsBefore=\(rootsBefore) rootsAfter=\(rootsAfter) settle_ms=\(Int((settle.elapsed * 1000).rounded())) samples=\(settle.samples)")
            XCTAssertEqual(storeAfter, !config.reduceMotion, "\(name): the click did not reach the store")
            XCTAssertEqual(first.writes.count, 1, "\(name): the click did not schedule a save")
            XCTAssertGreaterThan(rootsAfter, rootsBefore, "\(name): the visible page root was not given the new store value")
            XCTAssertEqual(
                drawnAfter, !drawnBefore,
                "\(name): the DRAWN switch did not move after a click. Store reduceMotion is \(storeAfter), the page root was given the new value, and the drawn state is \(drawnAfter) where the store says \(storeAfter)."
            )
            // A reopen keeps the page drawn from the same store after its root
            // is installed again on the show.
            session.show(3)
            let second = try mounted(session)
            let secondProxy = try XCTUnwrap(switchProxies(in: second).first)
            let drawnReopened = renderedIsOn(second, secondProxy)
            let rootsReopened = second.container.debugRootViewUpdateCount
            print("DRAWN variant=reopened-config=\(name) store=\(second.store.config.reduceMotion) drawn=\(drawnReopened) roots=\(rootsReopened) sameHost=\(second.container === first.container)")
            if second.container === first.container {
                XCTAssertGreaterThanOrEqual(rootsReopened, rootsAfter, "\(name): a reopen lost the root installation on the retained page host")
            } else {
                XCTAssertGreaterThanOrEqual(rootsReopened, 1, "\(name): a reopen replaced the page host without installing its root")
            }
            XCTAssertEqual(drawnReopened, second.store.config.reduceMotion, "\(name): the reopened page did not draw the store")
        }
    }

    /// The login switch is the one control on General that is not a
    /// configuration value; the harness reports it without clicking it, and
    /// the switch still draws.
    func testTheLoginSwitchIsNotAConfigurationValue() throws {
        let config = defaults
        DotMotion.reducesMotionOverride = false
        let session = Session(config: config, bundle: bundle())
        defer { session.close() }
        session.show(0)
        let first = try mounted(session)
        let found = switchProxies(in: first)
        XCTAssertGreaterThanOrEqual(found.count, 3, "the General page drew \(found.count) switches")
        let login = found[2]
        let drawn = renderedIsOn(first, login)
        print("LOGIN-SWITCH drawn=\(drawn ? "on" : "off") storeBefore=\(first.store.config == config) writes=\(first.writes.count)")
        XCTAssertTrue(first.store.config == config, "mounting the page already changed the store")
        XCTAssertEqual(first.writes.count, 0, "mounting the page already scheduled a save")
    }

    // MARK: - Rendered state beyond switches

    /// Turning Standing rules on draws its six-line editor under the Agent
    /// prompt's field. A click on the switch writes the store and the visible
    /// page installs the new root, so the editor appears in the same pass.
    func testTheStandingRulesSwitchRevealsItsEditor() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = reveal
            config.reduceMotion = motion
            let session = Session(config: config, bundle: bundle())
            defer { session.close() }
            session.show(5)
            let before = try mounted(session)
            XCTAssertNil(
                textView(label: AssistantPage.standingRulesTitle, in: before.hosting),
                "reduceMotion=\(motion): the Standing rules editor drew before its switch was on"
            )
            XCTAssertEqual(
                textViews(in: before.hosting).count,
                1,
                "reduceMotion=\(motion): the AI rewrite page did not start with the Agent prompt editor alone"
            )
            let switches = switchProxies(in: before)
            XCTAssertGreaterThanOrEqual(switches.count, 3, "reduceMotion=\(motion): the AI rewrite page drew \(switches.count) switches")
            let target = try XCTUnwrap(switches.last, "the Standing rules switch was not drawn")
            scrollIntoView(before, y: target.frame.midY)
            let writesBefore = before.writes.count
            try sendClick(before, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
            let settle = settleDrawn(before, target, untilMatches: true)
            let after = try mounted(session)
            let editor = textView(label: AssistantPage.standingRulesTitle, in: after.hosting)
            let editorCount = textViews(in: after.hosting).count
            print("STANDING-RULES-EDITOR reduceMotion=\(motion) store=\(session.store.config.assistant.rewrite.standingRulesEnabled) writes=\(after.writes.count - writesBefore) drawn=\(settle.drawn) settle_ms=\(Int((settle.elapsed * 1000).rounded())) editorBefore=false editorAfter=\(editor != nil) editors=\(editorCount)")
            XCTAssertTrue(
                session.store.config.assistant.rewrite.standingRulesEnabled,
                "reduceMotion=\(motion): the click on the Standing rules switch did not reach the store"
            )
            XCTAssertEqual(after.writes.count - writesBefore, 1, "reduceMotion=\(motion): the click did not schedule one save")
            XCTAssertTrue(settle.drawn, "reduceMotion=\(motion): the Standing rules switch did not draw on after the click")
            XCTAssertNotNil(editor, "reduceMotion=\(motion): the Standing rules switch turned on without drawing its editor")
            XCTAssertEqual(editorCount, 2, "reduceMotion=\(motion): the page drew \(editorCount) editors after the switch was on")
        }
    }

    /// A click on a built-in style's own switch, with Concise selected in the
    /// Styles card, removes and restores the style in the store and the drawn
    /// switch follows the store both ways.
    func testAClickOnABuiltInStyleSwitchFlipsItsStyle() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = reveal
            config.reduceMotion = motion
            let session = Session(config: config, bundle: bundle())
            session.selection.assistantStyleSelection = .builtIn(.concise)
            defer { session.close() }
            session.show(5)
            let mounted = try mounted(session)
            let beforeConfig = session.store.config
            let stylesBefore = beforeConfig.assistant.rewrite.styles
            XCTAssertTrue(stylesBefore.contains(.concise), "reduceMotion=\(motion): a fresh configuration does not offer Concise")
            let switches = switchProxies(in: mounted)
            XCTAssertGreaterThanOrEqual(switches.count, 2, "reduceMotion=\(motion): the Assistant page with Concise selected drew \(switches.count) switches")
            let target = try XCTUnwrap(switches.last, "reduceMotion=\(motion): the Concise style switch was not drawn")
            scrollIntoView(mounted, y: target.frame.midY)
            let drawnBefore = renderedIsOn(mounted, target)
            XCTAssertTrue(drawnBefore, "reduceMotion=\(motion): the Concise style switch drew off while the store held Concise")
            let writesBefore = mounted.writes.count
            try sendClick(mounted, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
            let first = settleDrawn(mounted, target, untilMatches: false)
            let firstConfig = session.store.config
            let stylesAfter = firstConfig.assistant.rewrite.styles
            let changed = changedKeys(from: beforeConfig, to: firstConfig)
            XCTAssertFalse(stylesAfter.contains(.concise), "reduceMotion=\(motion): clicking the Concise style switch left Concise in the store")
            XCTAssertEqual(changed, ["assistant.rewrite.styles"], "reduceMotion=\(motion): the style click changed \(changed)")
            XCTAssertEqual(first.drawn, false, "reduceMotion=\(motion): the drawn Concise style switch did not follow the store off")
            XCTAssertEqual(session.writes.count - writesBefore, 1, "reduceMotion=\(motion): the first style click did not schedule one save")

            try sendClick(mounted, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
            let second = settleDrawn(mounted, target, untilMatches: true)
            let restored = session.store.config.assistant.rewrite.styles
            XCTAssertEqual(restored, stylesBefore, "reduceMotion=\(motion): the second click did not restore the styles")
            XCTAssertEqual(second.drawn, true, "reduceMotion=\(motion): the drawn Concise style switch did not follow the store back on")
            XCTAssertEqual(session.writes.count - writesBefore, 2, "reduceMotion=\(motion): the second style click did not schedule a second save")
            print("STYLE-CLICK reduceMotion=\(motion) style=concise storeHasBefore=\(stylesBefore.contains(.concise)) storeHasAfter=\(stylesAfter.contains(.concise)) changedKeys=\(changed.joined(separator: ",")) drawnBefore=\(drawnBefore) drawnAfter=\(first.drawn) drawnRestored=\(second.drawn) writes=\(session.writes.count) settle1_ms=\(Int((first.elapsed * 1000).rounded())) settle2_ms=\(Int((second.elapsed * 1000).rounded()))")
        }
    }

    /// A store change to the dwell is drawn while the page stays open: the
    /// readout and slider match a page mounted fresh with the new value, pixel
    /// for pixel, polled until the residual is zero or the root stops rising.
    func testTheDwellReadoutFollowsTheStoreWhileOpen() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var freshConfig = defaults
            freshConfig.reduceMotion = motion
            freshConfig.hudDwellSeconds = 6.5
            var pixelsFresh = Data()
            do {
                let fresh = Session(config: freshConfig, bundle: bundle())
                defer {
                    fresh.close()
                    pump(0.1)
                }
                fresh.show(0)
                let freshMounted = try mounted(fresh)
                pixelsFresh = try XCTUnwrap(rawPixels(freshMounted), "reduceMotion=\(motion): the fresh page drew no bitmap")
            }
            var config = defaults
            config.reduceMotion = motion
            let session = Session(config: config, bundle: bundle())
            defer { session.close() }
            session.show(0)
            let before = try mounted(session)
            let pixelsBefore = try XCTUnwrap(rawPixels(before), "reduceMotion=\(motion): the General page drew no bitmap")
            let old = session.store.config.hudDwellSeconds
            session.store.config.hudDwellSeconds = 6.5
            let settle = settleResidual(before, freshPixels: pixelsFresh)
            let changed = differingPixels(pixelsBefore, settle.pixels).pixels
            print("DWELL reduceMotion=\(motion) storeBefore=\(old) storeAfter=\(session.store.config.hudDwellSeconds) changedPixels=\(changed) afterVsFreshDifferingPixels=\(settle.residual) polls=\(settle.polls) settle_ms=\(Int((settle.elapsed * 1000).rounded()))")
            XCTAssertEqual(session.store.config.hudDwellSeconds, 6.5, "reduceMotion=\(motion): the dwell write did not reach the store")
            XCTAssertGreaterThan(changed, 0, "reduceMotion=\(motion): the dwell slider and readout did not redraw")
            XCTAssertEqual(
                settle.residual,
                0,
                "reduceMotion=\(motion): the open page's dwell row differs from a fresh page at the same store value by \(settle.residual) pixels"
            )
        }
    }

    /// A picker draws the value written to the store: the Service picker on
    /// Speech to text and the Recording mode picker on General both match a
    /// fresh page at the new value, pixel for pixel, polled until the residual
    /// is zero or the root stops rising.
    func testThePickersShowTheValueWrittenToTheStore() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = defaults
            config.reduceMotion = motion

            var freshProviderPixels = Data()
            do {
                var freshProviderConfig = config
                freshProviderConfig.provider = ProviderIdentifier.apple
                let freshProvider = Session(config: freshProviderConfig, bundle: bundle())
                defer {
                    freshProvider.close()
                    pump(0.1)
                }
                freshProvider.show(1)
                let freshProviderMounted = try mounted(freshProvider)
                freshProviderPixels = try XCTUnwrap(rawPixels(freshProviderMounted))
            }

            do {
                let providerSession = Session(config: config, bundle: bundle())
                defer {
                    providerSession.close()
                    pump(0.1)
                }
                providerSession.show(1)
                let providerBefore = try mounted(providerSession)
                let providerSelectBefore = try XCTUnwrap(
                    select(label: "Service", in: providerBefore.hosting),
                    "reduceMotion=\(motion): the Speech to text page drew no Service picker"
                )
                let providerTitleBefore = providerSelectBefore.accessibilityValue() as? String ?? ""
                let providerPixelsBefore = try XCTUnwrap(rawPixels(providerBefore))
                providerSession.store.config.provider = ProviderIdentifier.apple
                let settle = settleResidual(providerBefore, freshPixels: freshProviderPixels)
                let providerSelectAfter = try XCTUnwrap(select(label: "Service", in: providerBefore.hosting))
                let providerTitleAfter = providerSelectAfter.accessibilityValue() as? String ?? ""
                let providerPixelsAfter = settle.pixels
                XCTAssertEqual(providerTitleAfter, "Apple Speech", "reduceMotion=\(motion): the Service picker kept \(providerTitleAfter)")
                XCTAssertNotEqual(providerTitleBefore, providerTitleAfter, "reduceMotion=\(motion): the Service picker never changed")
                XCTAssertGreaterThan(differingPixels(providerPixelsBefore, providerPixelsAfter).pixels, 0, "reduceMotion=\(motion): the Service picker redrew nothing")
                print("PICKER kind=provider reduceMotion=\(motion) before=\(providerTitleBefore) after=\(providerTitleAfter) changedPixels=\(differingPixels(providerPixelsBefore, providerPixelsAfter).pixels) afterVsFreshDifferingPixels=\(settle.residual) polls=\(settle.polls) settle_ms=\(Int((settle.elapsed * 1000).rounded()))")
                XCTAssertEqual(settle.residual, 0, "reduceMotion=\(motion): the open Service picker differs from a fresh page by \(settle.residual) pixels")
            }

            var freshRecordingPixels = Data()
            do {
                var freshRecordingConfig = config
                freshRecordingConfig.recordingMode = .hold
                let freshGeneral = Session(config: freshRecordingConfig, bundle: bundle())
                defer {
                    freshGeneral.close()
                    pump(0.1)
                }
                freshGeneral.show(0)
                let freshGeneralMounted = try mounted(freshGeneral)
                freshRecordingPixels = try XCTUnwrap(rawPixels(freshGeneralMounted))
            }

            do {
                let generalSession = Session(config: config, bundle: bundle())
                defer {
                    generalSession.close()
                    pump(0.1)
                }
                generalSession.show(0)
                let generalBefore = try mounted(generalSession)
                let modeBefore = try XCTUnwrap(select(label: "Recording mode", in: generalBefore.hosting))
                let modeTitleBefore = modeBefore.accessibilityValue() as? String ?? ""
                let generalPixelsBefore = try XCTUnwrap(rawPixels(generalBefore))
                generalSession.store.config.recordingMode = .hold
                let settle = settleResidual(generalBefore, freshPixels: freshRecordingPixels)
                let modeAfter = try XCTUnwrap(select(label: "Recording mode", in: generalBefore.hosting))
                let modeTitleAfter = modeAfter.accessibilityValue() as? String ?? ""
                let generalPixelsAfter = settle.pixels
                XCTAssertEqual(modeTitleAfter, RecordingMode.hold.title, "reduceMotion=\(motion): the Recording mode picker kept \(modeTitleAfter)")
                XCTAssertNotEqual(modeTitleBefore, modeTitleAfter, "reduceMotion=\(motion): the Recording mode picker never changed")
                XCTAssertGreaterThan(differingPixels(generalPixelsBefore, generalPixelsAfter).pixels, 0, "reduceMotion=\(motion): the Recording mode picker redrew nothing")
                print("PICKER kind=recording-mode reduceMotion=\(motion) before=\(modeTitleBefore) after=\(modeTitleAfter) changedPixels=\(differingPixels(generalPixelsBefore, generalPixelsAfter).pixels) afterVsFreshDifferingPixels=\(settle.residual) polls=\(settle.polls) settle_ms=\(Int((settle.elapsed * 1000).rounded()))")
                XCTAssertEqual(settle.residual, 0, "reduceMotion=\(motion): the open Recording mode picker differs from a fresh page by \(settle.residual) pixels")
            }
        }
    }

    /// A store change made while the page is hidden, the way the menu bar
    /// writes one, is drawn when the page is revealed.
    func testAStoreChangeOnAHiddenPageIsDrawnWhenRevealed() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = defaults
            config.reduceMotion = motion
            config.autoPaste = false
            let session = Session(config: config, bundle: bundle())
            defer { session.close() }
            session.show(0)
            let first = try mounted(session)
            let proxy = try XCTUnwrap(switchProxies(in: first).first, "reduceMotion=\(motion): the General page drew no first switch")
            XCTAssertFalse(renderedIsOn(first, proxy), "reduceMotion=\(motion): Paste into the active app drew on before the change")
            session.selection.page = .appearance
            pump(0.3)
            XCTAssertTrue(first.container.isHidden, "reduceMotion=\(motion): General stayed visible after switching to Appearance")
            session.store.config.autoPaste = true
            pump(0.3)
            XCTAssertTrue(first.container.isHidden, "reduceMotion=\(motion): the hidden General page became visible on a store write")
            session.selection.page = .general
            pump(0.4)
            let shown = try mounted(session)
            let shownProxy = try XCTUnwrap(switchProxies(in: shown).first)
            let settle = settleDrawn(shown, shownProxy, untilMatches: true)
            let drawnOn = settle.drawn
            print("HIDDEN-CHANGE reduceMotion=\(motion) store=\(session.store.config.autoPaste) drawnOn=\(drawnOn) settle_ms=\(Int((settle.elapsed * 1000).rounded())) sameContainer=\(shown.container === first.container)")
            XCTAssertTrue(shown.container === first.container, "reduceMotion=\(motion): revealing General lost its retained container")
            XCTAssertTrue(drawnOn, "reduceMotion=\(motion): a store change made while General was hidden was not drawn when revealed")
        }
    }

    /// A fresh configuration draws Standing rules off, with no editor, in the
    /// rendered Assistant page. The configuration-level paths are pinned in
    /// `StandingRulesDefaultPathsTests`.
    func testAFreshConfigurationDrawsStandingRulesOff() throws {
        XCTAssertFalse(DotConfig.default.assistant.rewrite.standingRulesEnabled, "a fresh configuration has Standing rules on")
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = reveal
            config.reduceMotion = motion
            XCTAssertFalse(config.assistant.rewrite.standingRulesEnabled)
            let session = Session(config: config, bundle: bundle())
            defer { session.close() }
            session.show(5)
            let mounted = try mounted(session)
            let switches = switchProxies(in: mounted)
            let target = try XCTUnwrap(switches.last, "reduceMotion=\(motion): the Standing rules switch was not drawn")
            scrollIntoView(mounted, y: target.frame.midY)
            let drawn = renderedIsOn(mounted, target)
            let editor = textView(label: AssistantPage.standingRulesTitle, in: mounted.hosting)
            print("STANDING-RULES-FRESH reduceMotion=\(motion) store=\(session.store.config.assistant.rewrite.standingRulesEnabled) drawn=\(drawn) editor=\(editor != nil) writes=\(mounted.writes.count)")
            XCTAssertFalse(drawn, "reduceMotion=\(motion): a fresh configuration drew Standing rules on")
            XCTAssertNil(editor, "reduceMotion=\(motion): a fresh configuration drew the Standing rules editor")
            XCTAssertEqual(mounted.writes.count, 0, "reduceMotion=\(motion): mounting the AI rewrite page wrote the store")
        }
    }

    // MARK: - View readers

    private func dotSelects(in view: NSView) -> [DotSelectAccessibilityView] {
        var found: [DotSelectAccessibilityView] = []
        if let select = view as? DotSelectAccessibilityView { found.append(select) }
        for sub in view.subviews { found += dotSelects(in: sub) }
        return found
    }

    private func select(label: String, in view: NSView) -> DotSelectAccessibilityView? {
        dotSelects(in: view).first { $0.accessibilityLabel() == label }
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        if let scrollView = view as? DotTextEditorScrollView,
           let textView = scrollView.documentView as? NSTextView {
            return [textView]
        }
        return view.subviews.flatMap(textViews(in:))
    }

    private func textView(label: String, in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView, textView.accessibilityLabel() == label {
            return textView
        }
        for sub in view.subviews {
            if let found = textView(label: label, in: sub) { return found }
        }
        return nil
    }

    /// The page's hosting view rendered into its own bitmap.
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

    private func differingPixels(_ a: Data, _ b: Data) -> (pixels: Int, first: [Int]) {
        guard a.count == b.count else { return (abs(a.count - b.count), [-1]) }
        var differing = 0
        var coords: [Int] = []
        let da = [UInt8](a), db = [UInt8](b)
        for i in stride(from: 0, to: da.count, by: 4) {
            if da[i] != db[i] || da[i + 1] != db[i + 1] || da[i + 2] != db[i + 2] {
                differing += 1
                if coords.count < 6 { coords.append(i / 4) }
            }
        }
        return (differing, coords)
    }

}
