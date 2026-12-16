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

    /// The owner's configuration, as copied from the support folder.
    private func ownerConfig() throws -> DotConfig {
        let url = URL(fileURLWithPath: "/Users/anandlo/Developer/dot-r17/notes/settings-redraw/owner-config.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("no owner config copy at \(url.path)")
        }
        return try JSONDecoder().decode(DotConfig.self, from: Data(contentsOf: url))
    }

    /// The owner's configuration with Reduce motion on, the state the three
    /// reports were made in. The copy on disk may since have been changed.
    private func ownerAtReport() throws -> DotConfig {
        var config = try ownerConfig()
        config.reduceMotion = true
        return config
    }

    /// The owner's configuration with the assistant pointed at a local service
    /// so the Styles card draws in a test bundle that holds no Keychain key.
    private func ownerKeyless() throws -> DotConfig {
        var config = try ownerAtReport()
        config.assistant.isSetUp = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        return config
    }

    private struct PageCase {
        let page: String
        let tab: Int
        let config: DotConfig
        let loginIndex: Int?
    }

    /// Every page and configuration the matrix clicks, each with Reduce motion
    /// both off and on. The owner's snapshot cases join only when the copy in
    /// `notes/settings-redraw` is present, so the matrix runs on a machine that
    /// has no owner configuration.
    private func makeCases() -> [PageCase] {
        var base: [PageCase] = [
            PageCase(page: "General", tab: 0, config: defaults, loginIndex: 2),
            PageCase(page: "Shortcuts", tab: 2, config: defaults, loginIndex: nil),
            PageCase(page: "Appearance", tab: 3, config: defaults, loginIndex: nil),
            PageCase(page: "About", tab: 4, config: defaults, loginIndex: nil),
            PageCase(page: "AI rewrite", tab: 5, config: defaults, loginIndex: nil),
        ]
        for provider in [ProviderIdentifier.openAI, ProviderIdentifier.apple, ProviderIdentifier.xiaomi, ProviderIdentifier.deepgram, ProviderIdentifier.azure, ProviderIdentifier.elevenLabs] {
            var config = defaults
            config.provider = provider
            base.append(PageCase(page: "Speech to text (\(provider))", tab: 1, config: config, loginIndex: nil))
        }
        var elevenLabsSpeakers = defaults
        elevenLabsSpeakers.provider = ProviderIdentifier.elevenLabs
        var settings = elevenLabsSpeakers.settings(for: ProviderIdentifier.elevenLabs)
        settings.diarize = true
        elevenLabsSpeakers.providers[ProviderIdentifier.elevenLabs] = settings
        base.append(PageCase(page: "Speech to text (elevenlabs, Speakers on)", tab: 1, config: elevenLabsSpeakers, loginIndex: nil))
        base.append(PageCase(page: "AI rewrite (all controls)", tab: 5, config: reveal, loginIndex: nil))
        if let owner = try? ownerAtReport() {
            base.append(PageCase(page: "General (owner config)", tab: 0, config: owner, loginIndex: 2))
            base.append(PageCase(page: "Appearance (owner config)", tab: 3, config: owner, loginIndex: nil))
            base.append(PageCase(page: "AI rewrite (owner config)", tab: 5, config: owner, loginIndex: nil))
            if let keyless = try? ownerKeyless() {
                base.append(PageCase(page: "AI rewrite (owner config, keyless service)", tab: 5, config: keyless, loginIndex: nil))
            }
        } else {
            print("OWNER-CONFIG absent: matrix runs the synthetic cases only")
        }
        var cases: [PageCase] = []
        for entry in base {
            for motion in [false, true] {
                var config = entry.config
                config.reduceMotion = motion
                cases.append(PageCase(
                    page: "\(entry.page) rm=\(motion ? "on" : "off")",
                    tab: entry.tab,
                    config: config,
                    loginIndex: entry.loginIndex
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

        init(config: DotConfig, bundle: CredentialBundleStore) {
            store = ConfigStore(config: config)
            providers = MenuBuilder.providerRows(config: config) { _ in false }
            credentialBundle = bundle
            let spy = writes
            store.onWrite = { spy.count += 1 }
        }

        func show(_ tab: Int) {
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
        }

        func close() {
            controller.close()
        }
    }

    private func visibleSettingsWindow() throws -> NSWindow {
        let visible = NSApplication.shared.windows.filter { $0.title == "Dot Settings" && $0.isVisible }
        return try XCTUnwrap(visible.last, "no visible Dot Settings window")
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
        let window = try visibleSettingsWindow()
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

    /// Whether the switch's track is drawn green (on) in the page's hosting
    /// view. The 40 x 23 track is filled with `DotTheme.switchOn` at full
    /// opacity when on and is the paper-grey `DotTheme.switchOff` when off.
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
        let note: String

        var storeLine: String {
            "TOGGLE variant=\(variant) page=\(page) label=\(label) clicked=\(clicked) store=\(storeChanged) save=\(saveScheduled) flippedBack=\(flippedBack) save2=\(saveAfterSecondClick) key=\(key)\(note.isEmpty ? "" : " note=\(note)")"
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
        for (index, proxy) in found.enumerated() {
            if let loginIndex, index == loginIndex {
                let drawn = renderedIsOn(mounted, proxy)
                rows.append(Row(
                    variant: variant, page: page, label: "Open at login", clicked: false,
                    renderedFlipped: false, storeChanged: false, saveScheduled: false,
                    flippedBack: false, saveAfterSecondClick: false, renderedMatchesStore: true,
                    renderedBackMatchesStore: true,
                    key: "", note: "not clicked: login item; drawn=\(drawn ? "on" : "off")"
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
            try click(current, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
            let after = current.store.config
            let renderedAfter = renderedIsOn(current, target)
            let changed = changedKeys(from: before, to: after)
            let storeChanged = after != before
            let saveScheduled = current.writes.count == writesBefore + 1
            var name = "?"
            if let key = changed.first {
                name = label(for: key)
            }
            var flippedBack = false
            var saveAfterSecond = false
            var renderedBackMatches = true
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
                try click(current, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
                // A provider switch is a `Bool?` whose default is stored as
                // nil, so the flip back writes the explicit value: the store
                // differs from `before` while the same one key flipped back.
                let restored = current.store.config
                flippedBack = restored != after && changedKeys(from: after, to: restored) == changed
                saveAfterSecond = current.writes.count == writesBefore + 2
                let renderedAfterSecond = renderedIsOn(current, target)
                renderedBackMatches = renderedAfterSecond == renderedBefore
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
                key: changed.joined(separator: ","), note: ""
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

    private func run(_ variant: Variant, cases: [PageCase], onlyPages: Set<String>? = nil) throws -> [Row] {
        var rows: [Row] = []
        for testCase in cases {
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
            rows += try exercise(
                variant: variant.rawValue,
                page: testCase.page,
                tab: testCase.tab,
                mounted: mounted,
                session: session,
                loginIndex: testCase.loginIndex,
                reopenBetweenClicks: variant.reopensBetweenClicks
            )
        }
        return rows
    }

    // MARK: - Tests

    /// The full matrix: every page and every switch, in four windows states.
    ///
    /// The store columns are asserted here. The drawn columns are printed so
    /// the table is one artifact; the assertion on them lives in
    /// `testTheDrawnSwitchFollowsTheStoreAcrossAVariant`, which names the
    /// failing rows.
    func testEverySwitchOnEveryPageAcrossVariants() throws {
        let app = NSApplication.shared
        print("ENV active=\(app.isActive) policy=\(app.activationPolicy().rawValue)")
        XCTAssertFalse(app.isActive, "the test process became active; the offscreen assumption changed")
        let cases = makeCases()
        var rows: [Row] = []
        for variant in Variant.allCases {
            let variantRows = try run(variant, cases: cases)
            print("VARIANT \(variant.rawValue) switches=\(variantRows.filter(\.clicked).count) login=\(variantRows.filter { !$0.clicked }.count)")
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
        print("RENDER-SUMMARY clicked=\(rows.filter(\.clicked).count) mismatches=\(renderFailures.count)")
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
    /// Motion on and off.
    func testTheDrawnSwitchFollowsTheStoreAcrossAVariant() throws {
        var syntheticOn = defaults
        syntheticOn.reduceMotion = true
        let ownerOn = (try? ownerAtReport()) ?? syntheticOn
        let cases: [(String, DotConfig)] = [
            ("reduce-motion-on", ownerOn),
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
            let rootsBefore = DotPageScrollHostView.debugRootViewUpdateCount
            XCTAssertEqual(drawnBefore, config.reduceMotion, "\(name): the switch drew \(drawnBefore) for reduceMotion \(config.reduceMotion)")
            try click(first, at: CGPoint(x: proxy.frame.midX, y: proxy.frame.midY))
            let drawnAfter = renderedIsOn(first, proxy)
            let rootsAfter = DotPageScrollHostView.debugRootViewUpdateCount
            print("DRAWN variant=fresh-config=\(name) reduceMotionBefore=\(config.reduceMotion) storeAfter=\(first.store.config.reduceMotion) writes=\(first.writes.count) drawnBefore=\(drawnBefore) drawnAfter=\(drawnAfter) rootsBefore=\(rootsBefore) rootsAfter=\(rootsAfter)")
            XCTAssertEqual(first.store.config.reduceMotion, !config.reduceMotion, "\(name): the click did not reach the store")
            XCTAssertEqual(first.writes.count, 1, "\(name): the click did not schedule a save")
            XCTAssertGreaterThan(rootsAfter, rootsBefore, "\(name): the visible page root was not given the new store value")
            XCTAssertEqual(
                drawnAfter, !drawnBefore,
                "\(name): the DRAWN switch did not move after a click. Store reduceMotion is \(first.store.config.reduceMotion), the page root was given the new value, and the drawn state is \(drawnAfter) where the store says \(first.store.config.reduceMotion)."
            )
            // A reopen keeps the page drawn from the same store after its root
            // is installed again on the show.
            session.show(3)
            let second = try mounted(session)
            let secondProxy = try XCTUnwrap(switchProxies(in: second).first)
            let drawnReopened = renderedIsOn(second, secondProxy)
            print("DRAWN variant=reopened-config=\(name) store=\(second.store.config.reduceMotion) drawn=\(drawnReopened) roots=\(DotPageScrollHostView.debugRootViewUpdateCount)")
            XCTAssertGreaterThanOrEqual(DotPageScrollHostView.debugRootViewUpdateCount, rootsAfter, "\(name): a reopen lost the root installation")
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
            try click(before, at: CGPoint(x: target.frame.midX, y: target.frame.midY))
            let after = try mounted(session)
            let editor = textView(label: AssistantPage.standingRulesTitle, in: after.hosting)
            let editorCount = textViews(in: after.hosting).count
            print("STANDING-RULES-EDITOR reduceMotion=\(motion) store=\(session.store.config.assistant.rewrite.standingRulesEnabled) writes=\(after.writes.count - writesBefore) editorBefore=false editorAfter=\(editor != nil) editors=\(editorCount)")
            XCTAssertTrue(
                session.store.config.assistant.rewrite.standingRulesEnabled,
                "reduceMotion=\(motion): the click on the Standing rules switch did not reach the store"
            )
            XCTAssertEqual(after.writes.count - writesBefore, 1, "reduceMotion=\(motion): the click did not schedule one save")
            XCTAssertNotNil(editor, "reduceMotion=\(motion): the Standing rules switch turned on without drawing its editor")
            XCTAssertEqual(editorCount, 2, "reduceMotion=\(motion): the page drew \(editorCount) editors after the switch was on")
        }
    }

    /// A store change to the dwell is drawn while the page stays open: the
    /// readout and slider match a page mounted fresh with the new value, pixel
    /// for pixel.
    func testTheDwellReadoutFollowsTheStoreWhileOpen() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = defaults
            config.reduceMotion = motion
            let session = Session(config: config, bundle: bundle())
            defer { session.close() }
            session.show(0)
            let before = try mounted(session)
            let pixelsBefore = try XCTUnwrap(rawPixels(before), "reduceMotion=\(motion): the General page drew no bitmap")
            let old = session.store.config.hudDwellSeconds
            session.store.config.hudDwellSeconds = 6.5
            pump(0.4)
            let after = try mounted(session)
            let pixelsAfter = try XCTUnwrap(rawPixels(after), "reduceMotion=\(motion): the General page drew no bitmap after the change")
            let changed = differingPixels(pixelsBefore, pixelsAfter).pixels
            XCTAssertEqual(session.store.config.hudDwellSeconds, 6.5, "reduceMotion=\(motion): the dwell write did not reach the store")
            XCTAssertGreaterThan(changed, 0, "reduceMotion=\(motion): the dwell slider and readout did not redraw")
            var freshConfig = config
            freshConfig.hudDwellSeconds = 6.5
            let fresh = Session(config: freshConfig, bundle: bundle())
            defer { fresh.close() }
            fresh.show(0)
            let freshMounted = try mounted(fresh)
            let pixelsFresh = try XCTUnwrap(rawPixels(freshMounted), "reduceMotion=\(motion): the fresh page drew no bitmap")
            let residual = differingPixels(pixelsAfter, pixelsFresh).pixels
            print("DWELL reduceMotion=\(motion) storeBefore=\(old) storeAfter=\(session.store.config.hudDwellSeconds) changedPixels=\(changed) afterVsFreshDifferingPixels=\(residual)")
            XCTAssertEqual(
                residual,
                0,
                "reduceMotion=\(motion): the open page's dwell row differs from a fresh page at the same store value by \(residual) pixels"
            )
        }
    }

    /// A picker draws the value written to the store: the Service picker on
    /// Speech to text and the Recording mode picker on General both match a
    /// fresh page at the new value, pixel for pixel.
    func testThePickersShowTheValueWrittenToTheStore() throws {
        for motion in [false, true] {
            DotMotion.reducesMotionOverride = motion
            var config = defaults
            config.reduceMotion = motion

            let providerSession = Session(config: config, bundle: bundle())
            defer { providerSession.close() }
            providerSession.show(1)
            let providerBefore = try mounted(providerSession)
            let providerSelectBefore = try XCTUnwrap(
                select(label: "Service", in: providerBefore.hosting),
                "reduceMotion=\(motion): the Speech to text page drew no Service picker"
            )
            let providerTitleBefore = providerSelectBefore.accessibilityValue() as? String ?? ""
            let providerPixelsBefore = try XCTUnwrap(rawPixels(providerBefore))
            providerSession.store.config.provider = ProviderIdentifier.apple
            pump(0.4)
            let providerAfter = try mounted(providerSession)
            let providerSelectAfter = try XCTUnwrap(select(label: "Service", in: providerAfter.hosting))
            let providerTitleAfter = providerSelectAfter.accessibilityValue() as? String ?? ""
            let providerPixelsAfter = try XCTUnwrap(rawPixels(providerAfter))
            XCTAssertEqual(providerTitleAfter, "Apple Speech", "reduceMotion=\(motion): the Service picker kept \(providerTitleAfter)")
            XCTAssertNotEqual(providerTitleBefore, providerTitleAfter, "reduceMotion=\(motion): the Service picker never changed")
            XCTAssertGreaterThan(differingPixels(providerPixelsBefore, providerPixelsAfter).pixels, 0, "reduceMotion=\(motion): the Service picker redrew nothing")

            var freshProviderConfig = config
            freshProviderConfig.provider = ProviderIdentifier.apple
            let freshProvider = Session(config: freshProviderConfig, bundle: bundle())
            defer { freshProvider.close() }
            freshProvider.show(1)
            let freshProviderMounted = try mounted(freshProvider)
            let freshProviderPixels = try XCTUnwrap(rawPixels(freshProviderMounted))
            let providerResidual = differingPixels(providerPixelsAfter, freshProviderPixels).pixels
            print("PICKER kind=provider reduceMotion=\(motion) before=\(providerTitleBefore) after=\(providerTitleAfter) changedPixels=\(differingPixels(providerPixelsBefore, providerPixelsAfter).pixels) afterVsFreshDifferingPixels=\(providerResidual)")
            XCTAssertEqual(providerResidual, 0, "reduceMotion=\(motion): the open Service picker differs from a fresh page by \(providerResidual) pixels")

            let generalSession = Session(config: config, bundle: bundle())
            defer { generalSession.close() }
            generalSession.show(0)
            let generalBefore = try mounted(generalSession)
            let modeBefore = try XCTUnwrap(select(label: "Recording mode", in: generalBefore.hosting))
            let modeTitleBefore = modeBefore.accessibilityValue() as? String ?? ""
            let generalPixelsBefore = try XCTUnwrap(rawPixels(generalBefore))
            generalSession.store.config.recordingMode = .hold
            pump(0.4)
            let generalAfter = try mounted(generalSession)
            let modeAfter = try XCTUnwrap(select(label: "Recording mode", in: generalAfter.hosting))
            let modeTitleAfter = modeAfter.accessibilityValue() as? String ?? ""
            let generalPixelsAfter = try XCTUnwrap(rawPixels(generalAfter))
            XCTAssertEqual(modeTitleAfter, RecordingMode.hold.title, "reduceMotion=\(motion): the Recording mode picker kept \(modeTitleAfter)")
            XCTAssertNotEqual(modeTitleBefore, modeTitleAfter, "reduceMotion=\(motion): the Recording mode picker never changed")
            XCTAssertGreaterThan(differingPixels(generalPixelsBefore, generalPixelsAfter).pixels, 0, "reduceMotion=\(motion): the Recording mode picker redrew nothing")
            print("PICKER kind=recording-mode reduceMotion=\(motion) before=\(modeTitleBefore) after=\(modeTitleAfter) changedPixels=\(differingPixels(generalPixelsBefore, generalPixelsAfter).pixels)")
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
            let drawnOn = renderedIsOn(shown, shownProxy)
            print("HIDDEN-CHANGE reduceMotion=\(motion) store=\(session.store.config.autoPaste) drawnOn=\(drawnOn) sameContainer=\(shown.container === first.container)")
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
