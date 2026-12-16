import DotCore
import SwiftUI

/// What the Speech to text page says about the chosen service's key.
///
/// The seven results a check can produce, the state before it has answered, the
/// state a gated check left untouched, and the state a key that is not in the
/// Keychain produces, whatever the check said about it. The word and the full
/// sentence both live here, so the label, its inline detail line and its
/// accessibility value cannot describe the same check differently.
enum SpeechCredentialStatus: Equatable {
    /// The request is on its way, or has not been made yet.
    case checking
    /// A check was left for the person to start: the access explanation
    /// stopped it, or the saved key could not be read.
    case notChecked
    /// The service was asked and answered, at a moment the row remembers.
    case settled(CredentialCheck, checkedAt: Date)
    /// The key in the field is not stored: the Keychain refused it, or it is
    /// text that has been checked but not saved. The words say which.
    case notSaved(String)

    /// The word centred beside the dot.
    var title: String {
        switch self {
        case .checking: "Checking"
        case .notChecked: "Not checked"
        case .settled(let check, _): check.title
        case .notSaved: "Key not saved"
        }
    }

    /// The full sentence for the inline detail line and accessibility value.
    var message: String {
        switch self {
        case .checking: "Asking the service whether it accepts the key."
        case .notChecked: "Check the key to confirm it works."
        case .settled(let check, let at):
            switch check {
            case .verified, .verifiedWithRestriction, .rejected, .serviceError:
                check.message + "\nChecked at " + SpeechCredentialStatus.clock(at)
            case .unreachable, .needsSetup, .unavailable:
                check.message
            }
        case .notSaved(let detail): detail
        }
    }

    /// The single accessible name of the Speech to text Status row.
    var statusAccessibilityLabel: String { "Status, \(title)" }

    /// The accessible value behind that name: the whole reason for the state.
    var statusAccessibilityValue: String { message }

    /// The line under a Status row: the reason, when the check needs one.
    ///
    /// Checking is still in flight and Verified needs no explanation, so neither
    /// repeats the message under the row. This is the rule the AI rewrite page
    /// uses for its own detail line.
    var statusDetail: String? {
        switch self {
        case .checking, .settled(.verified, _):
            nil
        case .notChecked:
            message
        default:
            message
        }
    }

    /// The time a check is stamped with, as a person reads a clock.
    static func clock(_ date: Date) -> String {
        clockFormat.string(from: date)
    }

    private static let clockFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// The colour of the dot and the word.
    ///
    /// The tokens are the page's own: the success green a switch uses, the
    /// warning coral, the amber the product reserves for a setup that is not
    /// finished, and the quiet ink of a state that is not a fault.
    var tone: Color {
        switch self {
        case .checking, .notChecked:
            DotTheme.ink3
        case .notSaved:
            DotTheme.coral
        case .settled(let check, _):
            switch check {
            case .verified, .verifiedWithRestriction: DotTheme.switchOn
            case .rejected, .serviceError, .unreachable: DotTheme.coral
            case .needsSetup: DotTheme.amber
            case .unavailable: DotTheme.ink3
            }
        }
    }

    /// Whether the check is still in flight.
    var isChecking: Bool { self == .checking }
}

/// The automatic check behind the status label of the Speech to text page.
///
/// A check is one request to the chosen service, made when the page appears,
/// shortly after a key or address is edited, when a key is saved or deleted,
/// when the service or the address changes, and when the window comes back to
/// the front. A new check cancels the one in flight, a fresh answer is reused
/// for ten minutes, and the key is read through the credential cache off the
/// main thread: a page that redraws must never wait on the Keychain.
@MainActor
final class SpeechCredentialChecks: ObservableObject {
    /// The state the label draws.
    @Published private(set) var status: SpeechCredentialStatus = .checking

    /// Where a stored key comes from.
    private let cache: CredentialCache
    /// Where a fresh answer is kept.
    private let checkCache: any CredentialCheckCaching
    /// Where the bindings of stored keys live.
    private let bundle: CredentialBundleStore
    /// The confirmation a Check the person pressed may owe before a stored key
    /// goes to a new address. The page sets it from the environment; a check
    /// without one treats the mismatch as not checked.
    var endpointControl: CredentialEndpointControl?
    /// The clock a result is stamped with.
    private let now: () -> Date
    /// Which check is the current one.
    ///
    /// Every check takes a number; a result whose number is no longer the current
    /// one is dropped, however long its request took. A provider switch while a
    /// check is in flight is exactly that case.
    private var generation = 0

    /// How long an edit rests before the service is asked.
    ///
    /// The same pause the AI rewrite page gives a typed address: long enough to
    /// swallow a word, short enough that a pasted key is checked while the
    /// person is still on the page.
    static let editDelay: Duration = .milliseconds(600)

    /// How long a stored key may take to come back from the Keychain.
    let keyDeadline: Duration

    /// The question the settled answer belongs to: the service, its address,
    /// the header the key travels in and the language.
    ///
    /// A key edit asks the same question again, so the answer stays on screen
    /// through the edit pause. A new service or address is a different
    /// question, and the old answer must not be shown as if it were its own.
    private var answeredQuestion: String?

    private var task: Task<Void, Never>?

    /// Creates the checks.
    ///
    /// - Parameters:
    ///   - cache: where stored keys are read.
    ///   - checkCache: where answered questions are kept.
    ///   - now: the clock a result is stamped with.
    ///   - keyDeadline: how long a stored-key read may take.
    ///   - bundle: the Keychain item that holds the key bindings. Tests pass an
    ///     in-memory store so they never read the login Keychain.
    init(
        cache: CredentialCache = .shared,
        checkCache: any CredentialCheckCaching = CredentialCheckCache.shared,
        now: @escaping () -> Date = Date.init,
        keyDeadline: Duration = .seconds(5),
        bundle: CredentialBundleStore = .shared
    ) {
        self.cache = cache
        self.checkCache = checkCache
        self.now = now
        self.keyDeadline = keyDeadline
        self.bundle = bundle
    }

    /// Starts a check, replacing whatever was running.
    ///
    /// - Parameters:
    ///   - providerID: the service the page is showing.
    ///   - config: the configuration the provider is built from.
    ///   - typedKey: the key in the field, when the person has typed one. It is
    ///     the key a check uses while it is still being set up.
    ///   - serviceName: the name of the row the page is showing, which is the
    ///     only name a page may put in a sentence.
    ///   - requiresKey: whether the row cannot be used without a key, in which
    ///     case a missing one is answered here instead of with a request.
    ///   - immediate: whether the check is the answer to an action rather than
    ///     the end of an edit, in which case it does not wait.
    ///   - userInitiated: whether the person pressed Check. Only that request
    ///     is active: it may bind a stored key to the provider's own address or
    ///     ask before a custom one. Every other check is passive and never
    ///     binds, and never sends a key that is unbound or bound elsewhere.
    func check(
        providerID: String,
        config: DotConfig,
        typedKey: String?,
        serviceName: String,
        requiresKey: Bool,
        allowsKey: Bool = true,
        immediate: Bool,
        userInitiated: Bool = false
    ) {
        task?.cancel()
        generation += 1
        let generation = generation
        let purpose: CredentialEndpointBinding.Purpose = userInitiated ? .active : .passive
        let settings = config.settings(for: providerID)
        let baseURL = settings.baseURL
        let authStyle = settings.authStyle?.rawValue
        let language = settings.language
        let question = Self.question(providerID: providerID, config: config)
        // A row with no answer shows Checking as soon as a check starts, so a
        // read event from the page's own reads cannot look like a later outside
        // read. A row whose answer is to this same question keeps it through the
        // edit pause and the cache lookup; an answer to another service or
        // address is replaced at once.
        clearNotSaved()
        switch status {
        case .notChecked:
            status = .checking
        case .settled where answeredQuestion != question:
            status = .checking
        default:
            break
        }
        task = Task { [weak self] in
            guard let self else { return }
            if !immediate {
                try? await Task.sleep(for: Self.editDelay)
                guard self.isCurrent(generation) else { return }
            }
            let extra = await Self.providerState(providerID: providerID, language: language)
            guard self.isCurrent(generation) else { return }
            let key: String?
            let unsaved: Bool
            let undecided: Bool
            if allowsKey {
                (key, unsaved, undecided) = await credentials(
                    for: providerID,
                    typed: typedKey,
                    config: config,
                    purpose: purpose
                )
                guard self.isCurrent(generation) else { return }
            } else {
                key = nil
                unsaved = false
                undecided = false
            }
            if requiresKey, key == nil {
                // A saved key that could not be read, or that may not go to
                // this address without an answer, is not a missing key: the
                // row offers Check, which is the explicit action that reads
                // again or asks.
                if undecided {
                    status = .notChecked
                    return
                }
                publish(
                    .needsSetup("Add an API key for \(serviceName)."),
                    at: now(),
                    generation: generation,
                    question: question,
                    unsaved: false
                )
                return
            }
            let entry = CredentialCheckCache.entry(
                providerID: providerID,
                baseURL: baseURL,
                authStyle: authStyle,
                credential: key,
                extra: extra
            )
            if let fresh = await checkCache.result(for: entry, now: now()) {
                guard self.isCurrent(generation) else { return }
                publish(
                    fresh.check,
                    at: fresh.checkedAt,
                    generation: generation,
                    question: question,
                    unsaved: unsaved
                )
                return
            }
            status = .checking
            let check = await ProviderRegistry.verifyCredentials(
                id: providerID,
                config: config,
                apiKey: key
            )
            guard self.isCurrent(generation) else { return }
            await checkCache.store(check, for: entry, at: now())
            // Storing is not publishing, and a question that was replaced while
            // its answer was being written down is still replaced. Its answer
            // is removed again: a later check of that question must ask the
            // service, not trust an answer the page abandoned.
            guard self.isCurrent(generation) else {
                await checkCache.remove(entry)
                return
            }
            publish(check, at: now(), generation: generation, question: question, unsaved: unsaved)
        }
    }

    /// Every input, apart from the key, that changes the request a check makes.
    ///
    /// The address, the header the key travels in and the on-device language
    /// all change what should be asked, so two checks with different values
    /// are different questions.
    ///
    /// - Parameters:
    ///   - providerID: the service being checked.
    ///   - config: the configuration the provider is built from.
    /// - Returns: one string naming the question.
    static func question(providerID: String, config: DotConfig) -> String {
        let settings = config.settings(for: providerID)
        return [
            providerID,
            settings.baseURL ?? "",
            settings.authStyle?.rawValue ?? "",
            settings.language ?? "",
        ].joined(separator: " ")
    }

    /// Reports that the person allowed a read and the saved key still could
    /// not be read.
    ///
    /// Check would only show the same explanation again, so the row says what
    /// will work instead: saving the key again replaces the item that cannot
    /// be read.
    ///
    /// - Parameter serviceName: the name of the row the page is showing.
    func markSavedKeyUnreadable(serviceName: String) {
        task?.cancel()
        generation += 1
        answeredQuestion = nil
        status = .settled(
            .needsSetup("Dot could not read the saved key for \(serviceName). Save the key again."),
            checkedAt: now()
        )
    }

    /// Whether a check is still the question the page is asking.
    ///
    /// Every await in a check is followed by this test: the page may have
    /// switched service, edited the key or been closed while the request was in
    /// flight, and the answer to the old question must not land on the new one.
    ///
    /// - Parameter generation: the number the check took when it started.
    /// - Returns: whether this check is the current one and has not been
    ///   cancelled.
    private func isCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == self.generation
    }

    /// Publishes a settled answer, when the check that produced it is still the
    /// current one.
    ///
    /// A key that is only typed is never reported as saved, whatever the
    /// service said about it: dictation cannot use a key the Keychain does not
    /// hold, so the row says "Key not saved" and the sentence carries the
    /// answer, which is either that the key works or why it was refused.
    ///
    /// - Parameters:
    ///   - check: what the service said.
    ///   - date: the moment the answer arrived, whether now or before.
    ///   - generation: the check that produced it.
    ///   - question: the service, address, header and language it answers.
    ///   - unsaved: whether the checked key is text in the field rather than
    ///     the key the Keychain holds.
    private func publish(
        _ check: CredentialCheck,
        at date: Date,
        generation: Int,
        question: String,
        unsaved: Bool
    ) {
        guard generation == self.generation else { return }
        guard !unsaved else {
            status = .notSaved(Self.unsavedMessage(for: check))
            return
        }
        answeredQuestion = question
        status = .settled(check, checkedAt: date)
    }

    /// The sentence a checked-but-unsaved key shows.
    ///
    /// - Parameter check: what the service said about the typed key.
    /// - Returns: the acceptance sentence for a key that works, otherwise the
    ///   service's own refusal or failure sentence.
    static func unsavedMessage(for check: CredentialCheck) -> String {
        switch check {
        case .verified, .verifiedWithRestriction:
            "The key works. Save it to use it."
        default:
            check.message
        }
    }

    /// The provider's own state that changes its answer, for the cache name.
    ///
    /// Only the on-device provider has any: its locale and the state of the
    /// language's asset decide what it will say, and both can change while the
    /// app runs.
    /// - Parameters:
    ///   - providerID: the provider about to be asked.
    ///   - language: the stored language, when there is one.
    /// - Returns: the extra part of the cache name, or `nil`.
    private static func providerState(providerID: String, language: String?) async -> String? {
        guard providerID == ProviderIdentifier.apple else { return nil }
        let provider = AppleSpeechProvider(localeIdentifier: language ?? "en_US")
        return "locale:\(language ?? "en_US") " + (await provider.assetFingerprint())
    }

    /// Drops the check that is running.
    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Reports that the Keychain refused to store a key.
    ///
    /// Nothing was sent to the service, so this is not a credential check: it is
    /// never cached in ``CredentialCheckCache`` and never logged. The words are
    /// the writer's own, and the status detail shows them under the row.
    ///
    /// - Parameter message: what the writer said, verbatim.
    func markNotSaved(_ message: String) {
        task?.cancel()
        generation += 1
        status = .notSaved(message)
    }

    /// Leaves the row unchecked when a gated automatic check asked no question.
    func markAccessDeferred() {
        markNotChecked()
    }

    /// Leaves the row unchecked after an access explanation stopped a check.
    func markNotChecked() {
        task?.cancel()
        generation += 1
        status = .notChecked
    }

    /// Drops a refusal the page was showing, because a key was saved or a new
    /// question about the key is being asked.
    func clearNotSaved() {
        if case .notSaved = status {
            status = .checking
        }
    }

    /// The key to check with, whether it is unsaved text in the field, and
    /// whether the stored key is undecided.
    ///
    /// The stored key is read even when the field holds a key: the two are
    /// compared, because text that happens to be the stored key is not an
    /// unsaved change. The comparison is three-valued: an answer that did not
    /// arrive is not a difference, so an unknown stored key leaves the row
    /// with the plain check answer instead of "Key not saved".
    ///
    /// A stored key is used only when
    /// ``CredentialEndpointBinding/authorize(providerID:endpoint:purpose:credentials:bundle:)``
    /// allows it for the address the configuration names. The check the person
    /// pressed is active: it binds the provider's built-in address silently and
    /// asks before a custom one. An automatic check is passive and never binds,
    /// nor sends a key that is unbound or bound elsewhere. A key the binding
    /// stops leaves the row with no key to send and `undecided` set, so the
    /// page offers Check rather than saying the key is missing.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is checked.
    ///   - typed: the text in the field, when there is any.
    ///   - config: the configuration the provider's settings come from.
    ///   - purpose: whether the person pressed Check.
    /// - Returns: the key the request should carry, whether that key is text
    ///   the Keychain definitely does not hold, and whether the stored key is
    ///   undecided for this check.
    private func credentials(
        for providerID: String,
        typed: String?,
        config: DotConfig,
        purpose: CredentialEndpointBinding.Purpose
    ) async -> (key: String?, unsaved: Bool, undecided: Bool) {
        let typed = CredentialVerifier.credential(typed)
        if cache.readFailed(providerID) { return (typed, false, true) }
        _ = await cache.resolveFound(providerID)
        guard cache.isResolved(providerID) else { return (typed, false, true) }
        if let typed {
            let matches = cache.resolvedKeyMatches(typed, for: providerID) ?? false
            return (typed, !matches, false)
        }
        guard cache.hasResolvedKey(for: providerID) else { return (nil, false, false) }
        guard let key = await authorizedStoredKey(for: providerID, config: config, purpose: purpose) else {
            return (nil, false, true)
        }
        return (key, false, false)
    }

    /// The stored key, when it may go to the address the configuration names.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is checked.
    ///   - config: the configuration the provider's settings come from.
    ///   - purpose: whether the person pressed Check.
    /// - Returns: the key, or `nil` when the binding does not allow it here.
    private func authorizedStoredKey(
        for providerID: String,
        config: DotConfig,
        purpose: CredentialEndpointBinding.Purpose
    ) async -> String? {
        let endpoints = ProviderRegistry.requestEndpoints(for: providerID, config: config)
        guard !endpoints.isEmpty else {
            return nil
        }
        let decision = await CredentialEndpointFlow.authorize(
            providerID: providerID,
            endpoints: endpoints,
            purpose: purpose,
            control: purpose == .active ? endpointControl : nil,
            credentials: cache,
            bundle: bundle
        )
        guard case .allowed(let key) = decision else { return nil }
        return key
    }
}

/// The state a render draws in place of a live check.
private struct SettingsCredentialPreviewKey: EnvironmentKey {
    static let defaultValue: SpeechCredentialStatus? = nil
}

extension EnvironmentValues {
    /// The credential state a render was handed, or `nil` for the live one.
    var settingsCredentialPreview: SpeechCredentialStatus? {
        get { self[SettingsCredentialPreviewKey.self] }
        set { self[SettingsCredentialPreviewKey.self] = newValue }
    }
}
