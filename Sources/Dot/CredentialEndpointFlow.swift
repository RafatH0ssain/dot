import AppKit
import DotCore
import SwiftUI

/// The words of the confirmation shown before a key goes to a new address.
///
/// The title names the provider and the host the key would go to. The body
/// says what changed, or that Dot has never sent this key to that host, and
/// asks only when the person made the change. Both are here so the alert and
/// the test that pins them read the same text.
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

    /// The title of the alert.
    static func messageText(providerID: String, host: String) -> String {
        "Send your \(providerName(providerID)) key to \(host)?"
    }

    /// The sentence under the title.
    ///
    /// - Parameters:
    ///   - oldHost: the host the key is bound to, when it is bound to one.
    ///   - newHost: the host the configuration now names.
    static func informativeText(oldHost: String?, newHost: String) -> String {
        if let oldHost {
            return "This provider's address changed from \(oldHost) to \(newHost). Only continue if you made this change."
        }
        return "Dot has not sent this key to \(newHost) before. Only continue if that is the address you set."
    }

    /// The host a person reads for a stored origin.
    static func host(of origin: String?) -> String? {
        guard let origin else { return nil }
        return EndpointOrigin(string: origin)?.displayHost ?? origin
    }
}

/// Builds the endpoint confirmation alert, with the app icon NSAlert supplies.
@MainActor
enum CredentialEndpointAlertFactory {
    static func make(providerID: String, oldHost: String?, newHost: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = CredentialEndpointNotice.messageText(providerID: providerID, host: newHost)
        alert.informativeText = CredentialEndpointNotice.informativeText(oldHost: oldHost, newHost: newHost)
        alert.addButton(withTitle: CredentialEndpointNotice.continueTitle)
        alert.addButton(withTitle: CredentialEndpointNotice.deferTitle)
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = "\u{1b}"
        return alert
    }
}

/// The gate the app asks before a key goes to a new address.
///
/// The same shape as ``CredentialAccessControl``: a closure the tests replace
/// so no test ever shows a dialog, and the live one presents the alert.
@MainActor
struct CredentialEndpointControl {
    /// Asks whether the key of `providerID` may go to a new host.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is about to be sent.
    ///   - oldHost: the host the key is bound to, when it is bound to one.
    ///   - newHost: the host the configuration now names.
    ///   - completion: called once with whether the person chose Continue.
    /// - Returns: whether the explanation took the request. `false` means no
    ///   explanation was owed and the completion was never called.
    var request: @MainActor (String, String?, String, @escaping @MainActor (Bool) -> Void) -> Bool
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

/// The native confirmation.
@MainActor
final class NativeCredentialEndpointPresenter {
    func present(providerID: String, oldHost: String?, newHost: String) -> Bool {
        let alert = CredentialEndpointAlertFactory.make(
            providerID: providerID,
            oldHost: oldHost,
            newHost: newHost
        )
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension CredentialEndpointControl {
    /// The control the app uses: a real NSAlert, answered on the main actor.
    @MainActor
    static func live() -> CredentialEndpointControl {
        let presenter = NativeCredentialEndpointPresenter()
        return CredentialEndpointControl { providerID, oldHost, newHost, completion in
            completion(presenter.present(providerID: providerID, oldHost: oldHost, newHost: newHost))
            return true
        }
    }

    /// A control whose answer a test decides, with no dialog.
    @MainActor
    static func answering(_ allow: Bool, onAsk: @escaping @MainActor (String, String?, String) -> Void = { _, _, _ in }) -> CredentialEndpointControl {
        CredentialEndpointControl { providerID, oldHost, newHost, completion in
            onAsk(providerID, oldHost, newHost)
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
/// chooses Continue binds the key to the new origin and the request goes on;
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
    ///   - endpoint: the address the request will be sent to.
    ///   - purpose: whether a person asked for this request. A passive request
    ///     never shows the alert.
    ///   - control: the confirmation, when the app has one. Without it a
    ///     mismatch is treated as not checked.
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
        let first = CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoint: endpoint,
            purpose: purpose,
            credentials: credentials,
            bundle: bundle
        )
        return await continuing(
            first,
            providerID: providerID,
            endpoint: endpoint,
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
        guard case .needsConfirmation(let oldOrigin, let newOrigin) = decision,
              let control
        else { return decision }

        let oldHost = CredentialEndpointNotice.host(of: oldOrigin)
        let newHost = CredentialEndpointNotice.host(of: newOrigin) ?? newOrigin
        let allowed = await confirm(control, providerID: providerID, oldHost: oldHost, newHost: newHost)
        guard allowed,
              CredentialEndpointBinding.bind(providerID: providerID, endpoint: endpoint, bundle: bundle)
        else { return .notChecked }
        return CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoint: endpoint,
            purpose: purpose,
            credentials: credentials,
            bundle: bundle
        )
    }

    /// Waits for one answer from the control.
    private static func confirm(
        _ control: CredentialEndpointControl,
        providerID: String,
        oldHost: String?,
        newHost: String
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            _ = control.request(providerID, oldHost, newHost) { answer in
                continuation.resume(returning: answer)
            }
        }
    }
}
