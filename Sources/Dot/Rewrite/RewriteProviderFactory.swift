import DotCore
import Foundation

/// The chat service a rewrite is asked of.
///
/// It is a protocol so a test can stream a rewrite from a fake: the runner's
/// job is the state machine around the stream, and the real factory is only the
/// settings-to-provider step the assistant already performs.
@MainActor
protocol RewriteProviderFactory {
    /// The assistant's block of the configuration.
    var assistant: AssistantConfiguration { get }
    /// Whether a key is stored for the chosen service, answered without
    /// decrypting it.
    func hasKey() -> Bool
    /// The model a rewrite is asked for.
    func model() -> String
    /// Builds a provider with the rewrite's own sampling temperature.
    func makeProvider(temperature: Double) async throws -> any ChatProvider
}

/// A rewrite whose first key read was left for the person to start.
enum RewriteAccessDeferredError: Error {
    case deferred
}

/// The live factory: the assistant's configuration, its key and its model.
struct AssistantRewriteProviderFactory: RewriteProviderFactory {
    /// The session cache every key read goes through.
    let credentials: CredentialCache
    /// The assistant's block of the configuration.
    let configuration: () -> AssistantConfiguration
    /// The one explanation a user action may owe before a key read.
    let accessRequest: @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Bool
    /// The confirmation a key bound to another address owes before a rewrite
    /// sends it. Without one a mismatch is treated as not checked.
    let endpointControl: CredentialEndpointControl?
    /// Where the key bindings live. Tests pass an in-memory store so they
    /// never read the login Keychain.
    let bundle: CredentialBundleStore

    init(
        credentials: CredentialCache,
        configuration: @escaping () -> AssistantConfiguration,
        accessRequest: @escaping @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Bool = { _, completion in
            completion(true)
            return true
        },
        endpointControl: CredentialEndpointControl? = nil,
        bundle: CredentialBundleStore = .shared
    ) {
        self.credentials = credentials
        self.configuration = configuration
        self.accessRequest = accessRequest
        self.endpointControl = endpointControl
        self.bundle = bundle
    }

    var assistant: AssistantConfiguration { configuration() }

    func hasKey() -> Bool {
        // The same sanitized record the provider is built from: a hand-edited
        // blank id falls back to the build's default, and its key item is the
        // one the page and the offer have to agree on.
        AssistantCredentials.hasKey(for: assistant.chat.resolvedProviderID)
    }

    func model() -> String {
        AssistantProviderCatalogue.model(for: configuration().chat)
    }

    func makeProvider(temperature: Double) async throws -> any ChatProvider {
        let chat = configuration().chat
        let providerID = chat.resolvedProviderID
        let row = AssistantProviderCatalogue.row(for: providerID)
        // A service on this Mac has no key, and reading one would ask the
        // person for a Keychain item they never made. A build whose first read
        // is still unexplained asks before it decrypts; Not Now leaves the
        // rewrite without a provider rather than putting a prompt on screen.
        let key: String?
        if row.requiresKey {
            let resolved: Bool = await withCheckedContinuation { continuation in
                let consumed = accessRequest(providerID) { allowed in
                    continuation.resume(returning: allowed)
                }
                if !consumed { continuation.resume(returning: true) }
            }
            guard resolved else { throw RewriteAccessDeferredError.deferred }
            _ = await credentials.resolveFound(providerID)
            // A rewrite is a user action, so the key is asked for actively: an
            // unbound key binds to the service's own address without a question
            // and a key bound elsewhere asks once. Not Now sends nothing and
            // goes back to the offer. The addresses are read from the request
            // targets ``makeProvider`` below is built from, so the origins the
            // alert names are the origins the rewrite can reach: the model's
            // route and the models request address the page's check sends.
            let endpoints = try AssistantProviderCatalogue.requestEndpoints(settings: chat)
            let decision = await CredentialEndpointFlow.authorize(
                providerID: providerID,
                endpoints: endpoints,
                purpose: .active,
                control: endpointControl,
                credentials: credentials,
                bundle: bundle
            )
            guard case .allowed(let allowed) = decision else {
                throw RewriteAccessDeferredError.deferred
            }
            key = allowed
        } else {
            key = nil
        }
        return try AssistantProviderCatalogue.makeProvider(
            settings: chat,
            apiKey: key,
            temperature: temperature,
            // A rewrite is two sentences: a vendor whose row can turn its
            // reasoning off for one does.
            forRewrite: true
        )
    }
}
