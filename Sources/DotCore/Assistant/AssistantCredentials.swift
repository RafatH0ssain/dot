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
/// (``hasKey(for:)``); the key itself never comes from here. It is resolved
/// through ``CredentialCache`` and handed out only by
/// ``CredentialEndpointBinding``, which decides whether it may go to every
/// address the request names.
public enum AssistantCredentials {
    /// Whether a chat provider has a key, without decrypting the item.
    public static func hasKey(for providerID: String) -> Bool {
        CredentialStore.hasKey(for: providerID)
    }

    /// Which chat providers have a key, answered in one batch without decrypting.
    public static func hasKeys(for providerIDs: [String]) -> Set<String> {
        CredentialStore.hasKeys(for: providerIDs)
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
