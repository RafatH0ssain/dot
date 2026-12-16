import AppKit
import DotCore
import SwiftUI

/// The words of the confirmation shown before a key goes to a new address.
///
/// The title names the provider and the hosts the key would go to. The body
/// says what changed, or that Dot has never sent this key to those hosts, and
/// asks only when the person made the change. Both are here so the alert and
/// the test that pins them read the same text.
///
/// Every host here came from a parsed ``EndpointOrigin``: a stored binding
/// value that did not parse was never an origin and is never rendered.
enum CredentialEndpointNotice {
    static let continueTitle = "Continue"
    static let deferTitle = "Not Now"

    /// The name of a provider as a person knows it.
    ///
    /// The row that declares the endpoint is the one named: the custom
    /// endpoint shares the OpenAI provider id for its OpenAI shape, and a
    /// keyed alert for `openai` is about OpenAI's key.
    static func providerName(_ providerID: String) -> String {
        let row = ProviderPreset.endpoint(forProviderID: providerID)
            ?? ProviderPreset.row(forProviderID: providerID)
        return row?.name ?? providerID
    }

    /// The hosts as a person reads them in a sentence.
    ///
    /// An empty list names no host at all; it is shown as a different address
    /// rather than as a raw value, so a stored spelling that never parsed
    /// cannot reach the screen.
    static func hostList(_ hosts: [String]) -> String {
        switch hosts.count {
        case 0:
            return "a different address"
        case 1:
            return hosts[0]
        case 2:
            return "\(hosts[0]) and \(hosts[1])"
        default:
            return hosts.dropLast().joined(separator: ", ") + " and " + (hosts.last ?? "")
        }
    }

    /// The title of the alert.
    static func messageText(providerID: String, newHosts: [String]) -> String {
        "Send your \(providerName(providerID)) key to \(hostList(newHosts))?"
    }

    /// The sentence under the title.
    ///
    /// - Parameters:
    ///   - oldHosts: the hosts the key is bound to, when it is bound to any.
    ///   - newHosts: the hosts the configuration now names.
    static func informativeText(oldHosts: [String], newHosts: [String]) -> String {
        let newText = hostList(newHosts)
        if !oldHosts.isEmpty {
            return "This provider's address changed from \(hostList(oldHosts)) to \(newText). Only continue if you made this change."
        }
        if newHosts.count > 1 {
            return "Dot has not sent this key to \(newText) before. Only continue if those are the addresses you set."
        }
        return "Dot has not sent this key to \(newText) before. Only continue if that is the address you set."
    }
}

/// One confirmation a person is asked: the provider, the origins its key is
/// bound to now, and the origins the request would send it to.
///
/// Both origin lists are parsed values from DotCore. A binding that did not
/// parse is carried as no binding, so this value cannot hold a raw stored
/// spelling.
struct CredentialEndpointQuestion: Equatable, Sendable {
    let providerID: String
    let oldOrigins: EndpointOriginSet?
    let newOrigins: EndpointOriginSet

    /// The hosts the key is bound to now, as a person reads them.
    var oldHosts: [String] { displayNames.old }

    /// The hosts the configuration now names, as a person reads them.
    var newHosts: [String] { displayNames.new }

    /// The names both sets are read with.
    ///
    /// The two sets are read together: a host name alone cannot say that an
    /// address changed from `http://127.0.0.1` to `https://127.0.0.1`, so
    /// when two origins of the question would share a host name, every host
    /// is named with its scheme.
    private var displayNames: (old: [String], new: [String]) {
        EndpointOriginSet.sentenceHosts(old: oldOrigins, new: newOrigins)
    }
}

/// Builds the endpoint confirmation alert, with the app icon NSAlert supplies.
@MainActor
enum CredentialEndpointAlertFactory {
    static func make(providerID: String, oldHosts: [String], newHosts: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = CredentialEndpointNotice.messageText(providerID: providerID, newHosts: newHosts)
        alert.informativeText = CredentialEndpointNotice.informativeText(oldHosts: oldHosts, newHosts: newHosts)
        alert.addButton(withTitle: CredentialEndpointNotice.continueTitle)
        alert.addButton(withTitle: CredentialEndpointNotice.deferTitle)
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = "\u{1b}"
        return alert
    }
}

/// The gate the app asks before a key goes to new addresses.
///
/// One control is shared by every surface: a press, a Settings Check, an
/// assistant Check and a rewrite. It holds at most one alert at a time. While
/// an alert is up, a request for the same question waits for its answer, and a
/// request for another question is refused and logged, so a second alert can
/// never stack on the first. The stop and cancel paths never ask this control.
@MainActor
final class CredentialEndpointControl {
    /// Presents a question. The completion is called once with whether the
    /// person chose Continue. `false` means the alert could not be shown and
    /// the request is refused.
    private var presenter: @MainActor (CredentialEndpointQuestion, @escaping @MainActor (Bool) -> Void) -> Bool
    private var pending: (question: CredentialEndpointQuestion, waiters: [CheckedContinuation<Bool, Never>])?

    init(
        presenter: @escaping @MainActor (
            CredentialEndpointQuestion,
            @escaping @MainActor (Bool) -> Void
        ) -> Bool
    ) {
        self.presenter = presenter
    }

    /// Whether a question is on screen waiting for its answer.
    var hasPendingQuestion: Bool { pending != nil }

    /// Asks whether the key of the question's provider may go to its new
    /// addresses.
    ///
    /// - Parameter question: the provider, its bound origins and the origins
    ///   the request would send the key to.
    /// - Returns: whether the person chose Continue. An identical question
    ///   already on screen shares its answer; a different one is refused and
    ///   logged, and no second alert is shown.
    func ask(_ question: CredentialEndpointQuestion) async -> Bool {
        if let pending {
            guard pending.question == question else {
                Log.shared.warn("credential.endpoint.busy", [
                    "provider": .string(question.providerID),
                ])
                return false
            }
            return await withCheckedContinuation { continuation in
                guard self.pending?.question == question else {
                    continuation.resume(returning: false)
                    return
                }
                self.pending?.waiters.append(continuation)
            }
        }
        return await withCheckedContinuation { continuation in
            pending = (question, [continuation])
            let took = presenter(question) { [weak self] answer in
                self?.finish(question: question, answer: answer)
            }
            if !took {
                finish(question: question, answer: false)
            }
        }
    }

    /// Hands the answer to every waiter of the question and clears the gate.
    private func finish(question: CredentialEndpointQuestion, answer: Bool) {
        guard let pending, pending.question == question else { return }
        self.pending = nil
        for waiter in pending.waiters {
            waiter.resume(returning: answer)
        }
    }
}

private struct CredentialEndpointControlKey: EnvironmentKey {
    static let defaultValue: CredentialEndpointControl? = nil
}

extension EnvironmentValues {
    var credentialEndpoint: CredentialEndpointControl? {
        get { self[CredentialEndpointControlKey.self] }
        set { self[CredentialEndpointControlKey.self] = newValue }
    }
}

/// Remembers the application Dot interrupted and brings it back when the
/// confirmation closes.
struct CredentialEndpointFocus: Sendable {
    var remember: @MainActor () -> Void
    var activate: @MainActor () -> Void
    var restore: @MainActor () -> Void

    static let live = CredentialEndpointFocus(
        remember: { CredentialEndpointFocusState.previous = NSWorkspace.shared.frontmostApplication },
        activate: { NSApp.activate(ignoringOtherApps: true) },
        restore: {
            if let previous = CredentialEndpointFocusState.previous,
               previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                _ = previous.activate()
            }
            CredentialEndpointFocusState.previous = nil
        }
    )
}

@MainActor
enum CredentialEndpointFocusState {
    static var previous: NSRunningApplication?
}

/// The native confirmation.
///
/// The alert and the focus handover are injected separately so a test can
/// check that the previously active application comes back without putting a
/// window on screen.
@MainActor
final class NativeCredentialEndpointPresenter {
    private let offer: @MainActor (CredentialEndpointQuestion) -> Bool
    private let focus: CredentialEndpointFocus

    init(
        offer: @escaping @MainActor (CredentialEndpointQuestion) -> Bool,
        focus: CredentialEndpointFocus = .live
    ) {
        self.offer = offer
        self.focus = focus
    }

    func present(question: CredentialEndpointQuestion) -> Bool {
        focus.remember()
        focus.activate()
        let answer = offer(question)
        focus.restore()
        return answer
    }

    /// Shows the alert and waits for its answer.
    static func runAlert(_ question: CredentialEndpointQuestion) -> Bool {
        let alert = CredentialEndpointAlertFactory.make(
            providerID: question.providerID,
            oldHosts: question.oldHosts,
            newHosts: question.newHosts
        )
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension CredentialEndpointControl {
    /// The control the app uses: a real NSAlert, answered on the main actor.
    @MainActor
    static func live() -> CredentialEndpointControl {
        let presenter = NativeCredentialEndpointPresenter(offer: NativeCredentialEndpointPresenter.runAlert)
        return CredentialEndpointControl { question, completion in
            completion(presenter.present(question: question))
            return true
        }
    }

    /// A control whose answer a test decides, with no dialog.
    @MainActor
    static func answering(
        _ allow: Bool,
        onAsk: @escaping @MainActor (CredentialEndpointQuestion) -> Void = { _ in }
    ) -> CredentialEndpointControl {
        CredentialEndpointControl { question, completion in
            onAsk(question)
            completion(allow)
            return true
        }
    }
}

/// The confirmation and the binding store the app uses.
///
/// Injected as one value, the way ``CredentialAccessEnvironment`` is, so a test
/// drives the endpoint confirmation without a dialog and seeds the bindings
/// without the login Keychain.
@MainActor
struct CredentialEndpointEnvironment {
    var control: CredentialEndpointControl
    var bundle: CredentialBundleStore

    static var live: CredentialEndpointEnvironment {
        CredentialEndpointEnvironment(control: .live(), bundle: .shared)
    }
}

/// The decision a keyed request takes before it is sent.
///
/// The binding rules live in DotCore (``CredentialEndpointBinding``); what an
/// alert answer means lives here, because only the app can ask. A person who
/// chooses Continue binds the key to the new origins and the request goes on;
/// a person who chooses Not Now leaves the key where it was, and the caller
/// gets ``CredentialEndpointBinding/Authorization/notChecked``, which is the
/// same answer as a provider with no key: the existing needs-key path, with
/// no retry.
@MainActor
enum CredentialEndpointFlow {
    /// Asks DotCore whether the key may be sent, and a person when it may not.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is about to be sent.
    ///   - endpoints: every address the request can be sent to.
    ///   - purpose: whether a person asked for this request. A passive request
    ///     never shows the alert.
    ///   - control: the confirmation, when the app has one. Without it a
    ///     mismatch is treated as not checked.
    ///   - credentials: the cache that holds the resolved key.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key.
    static func authorize(
        providerID: String,
        endpoints: [URL],
        purpose: CredentialEndpointBinding.Purpose,
        control: CredentialEndpointControl?,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) async -> CredentialEndpointBinding.Authorization {
        let first = CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoints: endpoints,
            purpose: purpose,
            credentials: credentials,
            bundle: bundle
        )
        return await continuing(
            first,
            providerID: providerID,
            endpoints: endpoints,
            purpose: purpose,
            control: control,
            credentials: credentials,
            bundle: bundle
        )
    }

    /// Asks DotCore whether the key may be sent to one address.
    ///
    /// The one-address form of ``authorize(providerID:endpoints:purpose:control:credentials:bundle:)``
    /// for providers whose requests reach one origin.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is about to be sent.
    ///   - endpoint: the address the request will be sent to.
    ///   - purpose: whether a person asked for this request.
    ///   - control: the confirmation, when the app has one.
    ///   - credentials: the cache that holds the resolved key.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key.
    static func authorize(
        providerID: String,
        endpoint: URL,
        purpose: CredentialEndpointBinding.Purpose,
        control: CredentialEndpointControl?,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) async -> CredentialEndpointBinding.Authorization {
        await authorize(
            providerID: providerID,
            endpoints: [endpoint],
            purpose: purpose,
            control: control,
            credentials: credentials,
            bundle: bundle
        )
    }

    /// Carries on from a decision that is already made.
    ///
    /// A caller that had to look at the decision synchronously (the press
    /// flow decides whether the alert takes the press before it starts a task)
    /// hands it here rather than asking DotCore a second time and logging the
    /// mismatch twice. Every other answer is returned unchanged.
    ///
    /// - Parameters:
    ///   - decision: what ``CredentialEndpointBinding/authorize(providerID:endpoints:purpose:credentials:bundle:)``
    ///     answered.
    ///   - providerID: the provider whose key is about to be sent.
    ///   - endpoints: every address the request can be sent to.
    ///   - purpose: whether a person asked for this request.
    ///   - control: the confirmation, when the app has one.
    ///   - credentials: the cache that holds the resolved key.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key.
    static func continuing(
        _ decision: CredentialEndpointBinding.Authorization,
        providerID: String,
        endpoints: [URL],
        purpose: CredentialEndpointBinding.Purpose,
        control: CredentialEndpointControl?,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) async -> CredentialEndpointBinding.Authorization {
        guard case .needsConfirmation(let oldOrigins, let newOrigins) = decision,
              let control
        else { return decision }

        let question = CredentialEndpointQuestion(
            providerID: providerID,
            oldOrigins: oldOrigins,
            newOrigins: newOrigins
        )
        let allowed = await control.ask(question)
        guard allowed,
              await CredentialEndpointBinding.bindAsync(
                  providerID: providerID,
                  endpoints: endpoints,
                  bundle: bundle
              )
        else { return .notChecked }
        return CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoints: endpoints,
            purpose: purpose,
            credentials: credentials,
            bundle: bundle
        )
    }

    /// Carries on from a decision about one address.
    ///
    /// The one-address form of ``continuing(_:providerID:endpoints:purpose:control:credentials:bundle:)``
    /// for providers whose requests reach one origin.
    ///
    /// - Parameters:
    ///   - decision: what ``CredentialEndpointBinding/authorize(providerID:endpoint:purpose:credentials:bundle:)``
    ///     answered.
    ///   - providerID: the provider whose key is about to be sent.
    ///   - endpoint: the address the request will be sent to.
    ///   - purpose: whether a person asked for this request.
    ///   - control: the confirmation, when the app has one.
    ///   - credentials: the cache that holds the resolved key.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key.
    static func continuing(
        _ decision: CredentialEndpointBinding.Authorization,
        providerID: String,
        endpoint: URL,
        purpose: CredentialEndpointBinding.Purpose,
        control: CredentialEndpointControl?,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) async -> CredentialEndpointBinding.Authorization {
        await continuing(
            decision,
            providerID: providerID,
            endpoints: [endpoint],
            purpose: purpose,
            control: control,
            credentials: credentials,
            bundle: bundle
        )
    }
}
