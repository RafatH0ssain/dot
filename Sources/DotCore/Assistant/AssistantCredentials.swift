import Foundation

/// The Keychain side of the assistant's chat provider.
///
/// A chat key is the same kind of item a speech key is: service
/// `DOT_API_KEY_<ID>`, account the lowercase id. A vendor that already has a
/// speech key uses the same id here (`openai`, `groq`), so one key serves both
/// capabilities and the person is not asked for it twice.
///
/// The split is the one the rest of the app keeps. "Is there a key?" is
/// answered from the item's attributes and never decrypts
/// (``hasKey(for:)``); the key itself is handed out only by
/// ``authorize(for:endpoint:purpose:cache:bundle:)``, which asks
/// ``CredentialEndpointBinding`` whether it may go to the address the request
/// names.
public enum AssistantCredentials {
    /// Whether a chat provider has a key, without decrypting the item.
    public static func hasKey(for providerID: String) -> Bool {
        CredentialStore.hasKey(for: providerID)
    }

    /// Which chat providers have a key, answered in one batch without decrypting.
    public static func hasKeys(for providerIDs: [String]) -> Set<String> {
        CredentialStore.hasKeys(for: providerIDs)
    }

    /// Whether the stored key of a chat provider may go to an address.
    ///
    /// The key is the one ``CredentialCache`` already resolved: this never
    /// decrypts, so a caller awaits ``CredentialCache/resolved(for:)`` off the
    /// main actor before asking when the key has not been read yet.
    ///
    /// - Parameters:
    ///   - providerID: the chat provider id.
    ///   - endpoint: the address the request will be sent to.
    ///   - purpose: whether a person asked for this request.
    ///   - cache: the session cache every read goes through.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key. Only
    ///   ``CredentialEndpointBinding/Authorization/allowed(_:)`` carries it.
    public static func authorize(
        for providerID: String,
        endpoint: URL,
        purpose: CredentialEndpointBinding.Purpose,
        cache: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) -> CredentialEndpointBinding.Authorization {
        CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoint: endpoint,
            purpose: purpose,
            credentials: cache,
            bundle: bundle
        )
    }

    /// Stores a key, registers it as a secret, and updates the cache.
    ///
    /// - Parameters:
    ///   - key: the secret. It is written to the Keychain and nowhere else.
    ///   - providerID: the provider id.
    ///   - endpoint: the address the provider sends to now. When one is given,
    ///     the origin is bound beside the key in the same Keychain write.
    ///   - cache: the session cache, so the next request does not decrypt.
    /// - Throws: ``CredentialError`` when the Keychain refuses the write.
    public static func store(
        _ key: String,
        for providerID: String,
        endpoint: URL? = nil,
        cache: CredentialCache = .shared
    ) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let endpoint {
            try await CredentialStore.write(trimmed, providerID: providerID, endpoint: endpoint)
        } else {
            try await CredentialStore.write(trimmed, providerID: providerID)
        }
        Log.shared.registerSecret(trimmed)
        cache.store(trimmed, for: providerID)
    }

    /// Removes a key from the Keychain and forgets the cached one.
    public static func delete(
        for providerID: String,
        cache: CredentialCache = .shared
    ) async throws {
        try await CredentialStore.delete(providerID: providerID)
        cache.invalidate(providerID)
    }
}
