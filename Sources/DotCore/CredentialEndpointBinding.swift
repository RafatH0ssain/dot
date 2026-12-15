import Foundation

/// The origin a provider's key may be sent to.
///
/// An origin is the scheme, the lowercased host and the effective port of an
/// address: the parts a path, a query or a fragment cannot change. It is
/// stored with the key inside the one Keychain item (see
/// ``CredentialEndpointBinding``) and never in `config.json`, so a process that
/// can edit the configuration cannot also move the key's allowed address.
public struct EndpointOrigin: Hashable, Sendable, CustomStringConvertible {
    /// The lowercased scheme, `https` or `http`.
    public let scheme: String
    /// The lowercased host, without brackets for an IPv6 address.
    public let host: String
    /// The port actually reached: the one the address names, or the scheme's
    /// default.
    public let port: Int

    /// Reads the origin of an address.
    ///
    /// - Parameter url: the address a request is sent to.
    /// - Returns: the origin, or `nil` when the address names no host, or a
    ///   scheme with no default port this app speaks.
    public init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
              let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        let port: Int
        if let stated = url.port {
            port = stated
        } else if scheme == EndpointPolicy.secureScheme {
            port = 443
        } else if scheme == EndpointPolicy.cleartextScheme {
            port = 80
        } else {
            return nil
        }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    /// Reads the stored spelling, `scheme://host:port`.
    ///
    /// - Parameter string: the value kept beside the key.
    /// - Returns: the origin, or `nil` when the string is not one origin.
    public init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil,
              let url = components.url,
              let origin = EndpointOrigin(url: url),
              origin.description == trimmed.lowercased()
        else { return nil }
        self = origin
    }

    /// The stored spelling: lowercased scheme and host, effective port.
    public var description: String {
        let renderedHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(renderedHost):\(port)"
    }

    /// The host as a person reads it in a sentence.
    public var displayHost: String { host }
}

/// Whether the key of a provider may go to an address, and the one function
/// that hands a stored key to a caller.
///
/// A key belongs to the service it was entered for. `config.json` names the
/// address Dot sends to, and a process running as the same person can edit
/// that file: point a keyed provider at a server of its own and the next
/// dictation hands it the key. The origin a key is bound to therefore lives
/// in the Keychain item with the key, not in the configuration.
///
/// Every caller that puts a key on a request asks this type first. Only
/// ``Authorization/allowed(_:)`` carries the key; no other answer does.
public enum CredentialEndpointBinding {
    /// The prefix of the reserved key under which a binding is stored in the
    /// one bundle item. A provider id never starts with it.
    public static let reservedKeyPrefix = "endpoint-origin:"

    /// What a request is for.
    ///
    /// A passive request is one the person did not ask for directly: the
    /// Settings page appearing, a background probe of a service, the model
    /// list read while an address is being edited. A passive request never
    /// binds a key and never sends one that is unbound or bound elsewhere.
    /// An active request is one a person asked for: a press, a rewrite or a
    /// Check they pressed.
    public enum Purpose: Sendable {
        case active
        case passive
    }

    /// What may be done with the key of one provider for one address.
    public enum Authorization: Sendable, Equatable {
        /// The key may be sent to that origin.
        case allowed(String)
        /// The key is bound to another origin, and a person has to allow the
        /// new one before it is sent there. `oldOrigin` is `nil` for a key
        /// that has never been bound and points at a custom address.
        case needsConfirmation(oldOrigin: String?, newOrigin: String)
        /// No key may be sent: there is none, or a passive request found one
        /// that is unbound or bound to another origin.
        case notChecked
    }

    /// Decides whether the stored key of `providerID` may be sent to `endpoint`.
    ///
    /// The key is the one the credential cache has already resolved: this
    /// call never decrypts the Keychain item, so it cannot put a system
    /// prompt on screen by itself. A caller that needs the decrypt awaits
    /// ``CredentialCache/resolved(for:)`` or ``CredentialCache/resolveFound(_:)``
    /// off the main actor first. The bundle is read from memory when the key
    /// read loaded it, which is the same read that produced the key.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is about to be sent.
    ///   - endpoint: the address the request will be sent to.
    ///   - purpose: whether a person asked for this request.
    ///   - credentials: the session cache that holds the resolved key.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key.
    public static func authorize(
        providerID: String,
        endpoint: URL,
        purpose: Purpose,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) -> Authorization {
        guard let origin = EndpointOrigin(url: endpoint)?.description else { return .notChecked }
        guard let key = credentials.resolvedKey(for: providerID), !key.isEmpty else { return .notChecked }

        let binding: String?
        do {
            binding = try bundle.endpointOrigin(for: providerID)
        } catch {
            return .notChecked
        }

        if binding == origin {
            return .allowed(key)
        }
        if purpose == .passive {
            if let binding, binding != origin {
                logMismatch(providerID: providerID, from: binding, to: origin)
            }
            return .notChecked
        }
        if let binding {
            logMismatch(providerID: providerID, from: binding, to: origin)
            return .needsConfirmation(oldOrigin: binding, newOrigin: origin)
        }

        // A key that was stored before bindings existed (or one just saved by
        // a build without them) has no origin yet. The service's own endpoint
        // binds without a question; any other address is a person's choice to
        // confirm.
        if origin == defaultOrigin(for: providerID)?.description {
            guard (try? bundle.setEndpointOrigin(origin, for: providerID)) != nil else {
                return .notChecked
            }
            return .allowed(key)
        }
        return .needsConfirmation(oldOrigin: nil, newOrigin: origin)
    }

    /// Binds the key of `providerID` to the origin of `endpoint`.
    ///
    /// Called when a person chose Continue on the confirmation, and when a new
    /// key is saved in Settings, so the binding and the key land in the same
    /// Keychain write as the save.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is being bound.
    ///   - endpoint: the address the request will be sent to.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: whether the binding was written.
    @discardableResult
    public static func bind(
        providerID: String,
        endpoint: URL,
        bundle: CredentialBundleStore = .shared
    ) -> Bool {
        guard let origin = EndpointOrigin(url: endpoint)?.description else { return false }
        return (try? bundle.setEndpointOrigin(origin, for: providerID)) != nil
    }

    /// The origin a provider's own service lives at, when Dot knows one.
    ///
    /// A key with no binding yet binds without a question only when the address
    /// is this origin. A provider with no default of its own (a custom
    /// endpoint, an Azure region that differs from the shipped one) always
    /// asks first.
    ///
    /// - Parameter providerID: the provider id.
    /// - Returns: the built-in default origin, or `nil`.
    public static func defaultOrigin(for providerID: String) -> EndpointOrigin? {
        let url: URL?
        switch providerID {
        case ProviderIdentifier.openAI: url = OpenAICompatibleProvider.defaultBaseURL
        case ProviderIdentifier.groq: url = GroqProvider.defaultBaseURL
        case ProviderIdentifier.deepgram: url = DeepgramProvider.defaultBaseURL
        case ProviderIdentifier.elevenLabs: url = ElevenLabsProvider.defaultBaseURL
        case ProviderIdentifier.xiaomi: url = XiaomiASRProvider.defaultBaseURL
        case ProviderIdentifier.azure: url = AzureSpeechProvider.defaultBaseURL
        default: url = nil
        }
        if let url { return EndpointOrigin(url: url) }
        // The assistant vendors keep their built-in addresses in the catalogue,
        // so the default origin is read from there rather than copied.
        if let row = AssistantProviderCatalogue.shippedRow(for: providerID),
           let base = row.defaultBaseURL {
            return EndpointOrigin(url: base)
        }
        return nil
    }

    /// The value stored under the reserved key for one provider.
    static func reservedKey(for providerID: String) -> String {
        reservedKeyPrefix + providerID
    }

    /// Whether a key of the bundle map is a binding rather than a provider's key.
    static func isReservedKey(_ key: String) -> Bool {
        key.hasPrefix(reservedKeyPrefix)
    }

    /// One log line for a key that met an address it is not bound to.
    ///
    /// The line names the provider and the two origins only: a key never goes
    /// into a log, and neither does a path or a query a service put in the URL.
    private static func logMismatch(providerID: String, from old: String, to new: String) {
        let oldHost = EndpointOrigin(string: old)?.displayHost ?? old
        let newHost = EndpointOrigin(string: new)?.displayHost ?? new
        Log.shared.warn("credential.endpoint_mismatch", [
            "provider": .string(providerID),
            "old_host": .string(oldHost),
            "new_host": .string(newHost),
        ])
    }
}
