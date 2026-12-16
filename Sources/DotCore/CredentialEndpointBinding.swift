import Foundation

/// The origin a provider's key may be sent to.
///
/// An origin is the scheme, the lowercased host and the effective port of an
/// address: the parts a path, a query or a fragment cannot change. It is
/// stored with the key inside the one Keychain item (see
/// ``CredentialEndpointBinding``) and never in `config.json`, so a process that
/// can edit the configuration cannot also move the key's allowed address.
///
/// A host with a trailing dot is read as the same host without it, the way DNS
/// reads the two names as one. A host that reaches this type with characters
/// outside ASCII (a percent-encoded international name, for example) fails
/// closed: it is no origin, so an address this app cannot compare byte for byte
/// is never bound and never allowed. A Unicode name that the platform's URL
/// parser has already read as its punycode spelling is compared as that ASCII
/// name, which is the name the network resolves.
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
    /// An address that names a user or a password is refused outright: the
    /// credentials before the `@` are not part of the origin a person sees, and
    /// a key bound to an address carrying one would be sent to a server the
    /// person never named.
    ///
    /// - Parameter url: the address a request is sent to.
    /// - Returns: the origin, or `nil` when the address names no host, a user or
    ///   a password, a non-ASCII host, or a scheme this app does not speak.
    public init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == EndpointPolicy.secureScheme || scheme == EndpointPolicy.cleartextScheme
        else { return nil }
        guard url.user == nil, url.password == nil else { return nil }
        guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return nil }
        var normalizedHost = rawHost
        if normalizedHost.hasSuffix(".") { normalizedHost.removeLast() }
        guard !normalizedHost.isEmpty, Self.isASCIIHost(normalizedHost) else { return nil }
        let port: Int
        if let stated = url.port {
            guard stated > 0, stated <= 65_535 else { return nil }
            port = stated
        } else if scheme == EndpointPolicy.secureScheme {
            port = 443
        } else {
            port = 80
        }
        self.scheme = scheme
        self.host = normalizedHost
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
    ///
    /// The port is named only when it is not the scheme's own: a key bound to
    /// `https://api.openai.com:443` and one bound to
    /// `https://api.openai.com:8443` are different origins, and an alert that
    /// printed only the host would say the address did not change.
    public var displayHost: String {
        let schemeDefault = scheme == EndpointPolicy.secureScheme ? 443 : 80
        let renderedHost = host.contains(":") ? "[\(host)]" : host
        return port == schemeDefault ? renderedHost : "\(renderedHost):\(port)"
    }

    /// The host as a person reads it in a sentence, with the scheme in front.
    ///
    /// A host name alone can name two different origins: `http://127.0.0.1`
    /// and `https://127.0.0.1` both read `127.0.0.1`, and a sentence that
    /// said an address changed from one to the other would print the same
    /// host on both sides. The scheme is named only when a host name alone
    /// would hide the difference.
    public var displayAddress: String {
        "\(scheme)://\(displayHost)"
    }

    /// Whether a host is written in ASCII only.
    ///
    /// Letters, digits, the hyphen, the dot and the colon of an IPv6 address
    /// are all an origin compares; everything else, including a percent sign
    /// and a non-ASCII letter, is refused so no address is compared by a rule
    /// the server could read differently.
    private static func isASCIIHost(_ host: String) -> Bool {
        host.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x61 ... 0x7A, // a-z
                 0x41 ... 0x5A, // A-Z
                 0x30 ... 0x39, // 0-9
                 0x2D, // -
                 0x2E, // .
                 0x3A, // :
                 0x5F: // _
                return true
            default:
                return false
            }
        }
    }
}

/// The full set of origins one provider's request can contact.
///
/// Most providers answer on one origin. Azure is the exception: a check posts
/// the key to the token host while a transcription posts it to the speech host,
/// and both belong to the same key. The set is stored as its origins' spellings
/// joined by commas, sorted so one decision always has one spelling.
public struct EndpointOriginSet: Hashable, Sendable, CustomStringConvertible {
    /// The origins, sorted by their stored spelling.
    public let origins: [EndpointOrigin]

    /// Builds a set of origins.
    ///
    /// - Parameter origins: at least one origin. An empty set is no set.
    public init?(_ origins: [EndpointOrigin]) {
        guard !origins.isEmpty else { return nil }
        self.origins = Array(Set(origins)).sorted { $0.description < $1.description }
    }

    /// Reads the origins of a list of addresses.
    ///
    /// - Parameter urls: every address the request can contact. One address
    ///   that is not an origin makes the whole set unusable.
    public init?(urls: [URL]) {
        var parsed: [EndpointOrigin] = []
        for url in urls {
            guard let origin = EndpointOrigin(url: url) else { return nil }
            parsed.append(origin)
        }
        self.init(parsed)
    }

    /// Reads the stored spelling, the origins joined by commas.
    ///
    /// - Parameter string: the value kept beside the key.
    /// - Returns: the set, or `nil` when the string is not the canonical
    ///   spelling of a set of origins.
    public init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pieces = trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        var parsed: [EndpointOrigin] = []
        for piece in pieces {
            guard let origin = EndpointOrigin(string: piece) else { return nil }
            parsed.append(origin)
        }
        guard let set = EndpointOriginSet(parsed), set.description == trimmed.lowercased() else {
            return nil
        }
        self = set
    }

    /// The stored spelling: the origins' spellings joined by commas.
    public var description: String {
        origins.map(\.description).joined(separator: ",")
    }

    /// The hosts as a person reads them, one per origin, in stored order.
    ///
    /// Two origins can reach one host over two schemes, and one host name is
    /// named once in a sentence. A pair of sets whose names would hide two
    /// different origins is read through ``sentenceHosts(old:new:)`` instead.
    public var hosts: [String] {
        hostNames(withScheme: false)
    }

    /// The hosts of two sets as a sentence names them.
    ///
    /// A host name alone can name two different origins: `http://127.0.0.1`
    /// and `https://127.0.0.1` both read `127.0.0.1`, and a sentence that
    /// said an address changed from one to the other would print the same
    /// host on both sides. When any two origins of the two sets, whether from
    /// one set or from one each, would share a host name, every host of both
    /// sets is named with its scheme instead.
    ///
    /// - Parameters:
    ///   - old: the origins the key is bound to, when it is bound to any.
    ///   - new: the origins the request would reach.
    /// - Returns: the names of both sets, in stored order, each name once.
    public static func sentenceHosts(
        old: EndpointOriginSet?,
        new: EndpointOriginSet
    ) -> (old: [String], new: [String]) {
        let all = (old?.origins ?? []) + new.origins
        let sharedName = Dictionary(grouping: all, by: \.displayHost)
            .values.contains { Set($0).count > 1 }
        guard sharedName else { return (old?.hosts ?? [], new.hosts) }
        return (
            old?.hostNames(withScheme: true) ?? [],
            new.hostNames(withScheme: true)
        )
    }

    /// The hosts of the set in stored order, each name once.
    private func hostNames(withScheme: Bool) -> [String] {
        var seen = Set<String>()
        return origins.compactMap { origin in
            let name = withScheme ? origin.displayAddress : origin.displayHost
            return seen.insert(name).inserted ? name : nil
        }
    }

    /// Whether the set names one origin.
    public func contains(_ origin: EndpointOrigin) -> Bool {
        origins.contains(origin)
    }

    /// Whether every origin of `other` belongs to this set.
    public func containsAll(_ other: EndpointOriginSet) -> Bool {
        other.origins.allSatisfy { origins.contains($0) }
    }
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
    /// one bundle item.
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

    /// What may be done with the key of one provider for one set of addresses.
    public enum Authorization: Sendable, Equatable {
        /// The key may be sent to every origin of the set.
        case allowed(String)
        /// The key is bound to other origins, and a person has to allow the
        /// new ones before it is sent there. `oldOrigins` is `nil` for a key
        /// that has never been bound and points at a custom address. Both
        /// carry parsed origins only, so no caller can render a stored value
        /// that was not an origin.
        case needsConfirmation(oldOrigins: EndpointOriginSet?, newOrigins: EndpointOriginSet)
        /// No key may be sent: there is none, or a passive request found one
        /// that is unbound or bound to other origins.
        case notChecked
    }

    /// Whether `providerID` is a provider id Dot may store or look up.
    ///
    /// Provider ids are keys of the one Keychain map, and binding slots sit in
    /// the same map under ``reservedKeyPrefix``. An id that could name a slot
    /// (any id with a colon) or that carries other punctuation is refused by
    /// every read, write, delete and decision, so configuration text cannot
    /// aim a write at another provider's binding. Every id Dot ships is ASCII
    /// letters, digits, `.`, `_` and `-`.
    public static func isValidProviderID(_ providerID: String) -> Bool {
        guard !providerID.isEmpty, providerID.utf8.count <= 128 else { return false }
        return providerID.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a") ... UInt8(ascii: "z"),
                 UInt8(ascii: "A") ... UInt8(ascii: "Z"),
                 UInt8(ascii: "0") ... UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"):
                return true
            default:
                return false
            }
        }
    }

    /// Decides whether the stored key of `providerID` may be sent to every
    /// address of `endpoints`.
    ///
    /// The key is the one the credential cache has already resolved: this
    /// call never decrypts the Keychain item, so it cannot put a system
    /// prompt on screen by itself. A caller that needs the decrypt awaits
    /// ``CredentialCache/resolved(for:)`` or the cache's async resolution read
    /// off the main actor first. The bundle is read from memory when the key
    /// read loaded it, which is the same read that produced the key.
    ///
    /// A provider whose requests can reach more than one origin (Azure's
    /// speech host and token host) passes all of them: the key is allowed only
    /// when every origin is bound, and the confirmation lists the whole set.
    ///
    /// A stored binding that does not parse as a set of origins is treated as
    /// no binding at all: it allows nothing and is never handed to a log or a
    /// person.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is about to be sent.
    ///   - endpoints: every address the request can be sent to.
    ///   - purpose: whether a person asked for this request.
    ///   - credentials: the session cache that holds the resolved key.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: what may be done with the key.
    public static func authorize(
        providerID: String,
        endpoints: [URL],
        purpose: Purpose,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) -> Authorization {
        guard isValidProviderID(providerID) else {
            logInvalidProviderID()
            return .notChecked
        }
        guard let required = EndpointOriginSet(urls: endpoints) else { return .notChecked }
        guard let key = credentials.resolvedKey(for: providerID), !key.isEmpty else { return .notChecked }

        let stored: String?
        do {
            stored = try bundle.endpointOrigin(for: providerID)
        } catch {
            return .notChecked
        }
        let binding = stored.flatMap(EndpointOriginSet.init(string:))

        if let binding {
            if binding.containsAll(required) {
                return .allowed(key)
            }
            logMismatch(providerID: providerID, from: binding, to: required)
            if purpose == .passive {
                return .notChecked
            }
            return .needsConfirmation(oldOrigins: binding, newOrigins: required)
        }
        if purpose == .passive {
            return .notChecked
        }

        // A key that was stored before bindings existed (or one just saved by
        // a build without them) has no origin yet. The service's own addresses
        // bind without a question; any other address is a person's choice to
        // confirm.
        if required == defaultOrigins(for: providerID),
           bundle.setEndpointOriginSoon(required.description, for: providerID) {
            return .allowed(key)
        }
        return .needsConfirmation(oldOrigins: nil, newOrigins: required)
    }

    /// Decides whether the stored key of `providerID` may be sent to `endpoint`.
    ///
    /// The one-address form of ``authorize(providerID:endpoints:purpose:credentials:bundle:)``
    /// for providers whose requests reach one origin.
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
        authorize(
            providerID: providerID,
            endpoints: [endpoint],
            purpose: purpose,
            credentials: credentials,
            bundle: bundle
        )
    }

    /// Binds the key of `providerID` to the origins of `endpoints`.
    ///
    /// Called when a person chose Continue on the confirmation, and when a new
    /// key is saved in Settings, so the binding and the key land in the same
    /// Keychain write as the save. The new set replaces the old one: an origin
    /// the person replaced is no longer allowed.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is being bound.
    ///   - endpoints: every address the request can be sent to.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: whether the binding was written.
    @discardableResult
    public static func bind(
        providerID: String,
        endpoints: [URL],
        bundle: CredentialBundleStore = .shared
    ) -> Bool {
        guard isValidProviderID(providerID) else {
            logInvalidProviderID()
            return false
        }
        guard let set = EndpointOriginSet(urls: endpoints) else { return false }
        return (try? bundle.setEndpointOrigin(set.description, for: providerID)) != nil
    }

    /// Binds the key of `providerID` to the origins of `endpoints`, off the
    /// calling thread.
    ///
    /// The form of ``bind(providerID:endpoints:bundle:)`` for a caller on an
    /// actor that answers a person's Continue: the binding is published in
    /// memory before the Keychain write starts and the write is awaited, so
    /// the request that follows the call sees the new binding and is sent only
    /// after it is durable.
    ///
    /// - Parameters:
    ///   - providerID: the provider whose key is being bound.
    ///   - endpoints: every address the request can be sent to.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: whether the binding was written. A failed write leaves the
    ///   previous binding in place and the caller sends nothing.
    @discardableResult
    public static func bindAsync(
        providerID: String,
        endpoints: [URL],
        bundle: CredentialBundleStore = .shared
    ) async -> Bool {
        guard isValidProviderID(providerID) else {
            logInvalidProviderID()
            return false
        }
        guard let set = EndpointOriginSet(urls: endpoints) else { return false }
        do {
            try await bundle.setEndpointOriginAsync(set.description, for: providerID)
            return true
        } catch {
            Log.shared.warn("credential.binding.write_failed")
            return false
        }
    }

    /// Binds the key of `providerID` to the origin of `endpoint`.
    ///
    /// The one-address form of ``bind(providerID:endpoints:bundle:)`` for
    /// providers whose requests reach one origin.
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
        bind(providerID: providerID, endpoints: [endpoint], bundle: bundle)
    }

    /// The origins a provider's own service lives at, when Dot knows them.
    ///
    /// A key with no binding yet binds without a question only when the full
    /// set of addresses is this set. A provider with no default of its own (a
    /// custom endpoint, an Azure region that differs from the shipped one)
    /// always asks first.
    ///
    /// - Parameter providerID: the provider id.
    /// - Returns: the built-in default origins, or `nil`.
    public static func defaultOrigins(for providerID: String) -> EndpointOriginSet? {
        guard isValidProviderID(providerID) else { return nil }
        let urls: [URL]
        switch providerID {
        case ProviderIdentifier.openAI:
            urls = [OpenAICompatibleProvider.defaultBaseURL]
        case ProviderIdentifier.groq:
            urls = [GroqProvider.defaultBaseURL]
        case ProviderIdentifier.deepgram:
            urls = [DeepgramProvider.defaultBaseURL]
        case ProviderIdentifier.elevenLabs:
            urls = [ElevenLabsProvider.defaultBaseURL]
        case ProviderIdentifier.xiaomi:
            urls = [XiaomiASRProvider.defaultBaseURL]
        case ProviderIdentifier.azure:
            urls = AzureSpeechProvider.requestURLs(
                baseURL: nil,
                region: AzureSpeechProvider.defaultRegion,
                mode: AzureSpeechProvider.defaultRecognitionMode
            )
        default:
            // The assistant vendors keep their built-in addresses in the
            // catalogue, so the default origins are read from there rather
            // than copied.
            guard let row = AssistantProviderCatalogue.shippedRow(for: providerID),
                  let base = row.defaultBaseURL
            else { return nil }
            urls = [base]
        }
        return EndpointOriginSet(urls: urls)
    }

    /// The value stored under the reserved key for one provider.
    static func reservedKey(for providerID: String) -> String {
        reservedKeyPrefix + providerID
    }

    /// Whether a key of the bundle map is a binding rather than a provider's key.
    static func isReservedKey(_ key: String) -> Bool {
        key.hasPrefix(reservedKeyPrefix)
    }

    /// One line for a refused provider id.
    ///
    /// The id itself is never written: it came from configuration text, and a
    /// refused one may carry anything, including a value shaped like a key.
    static func logInvalidProviderID() {
        Log.shared.warn("credential.provider_id.invalid")
    }

    /// One log line for a key that met addresses it is not bound to.
    ///
    /// The line names the provider and the two host sets only: a key never
    /// goes into a log, and neither does a stored binding value that was not a
    /// parsed origin nor a path or a query a service put in the URL. The
    /// scheme is named when the two sets would otherwise print the same host
    /// name for two different origins.
    private static func logMismatch(
        providerID: String,
        from old: EndpointOriginSet,
        to new: EndpointOriginSet
    ) {
        let names = EndpointOriginSet.sentenceHosts(old: old, new: new)
        Log.shared.warn("credential.endpoint_mismatch", [
            "provider": .string(providerID),
            "old_host": .string(names.old.joined(separator: ",")),
            "new_host": .string(names.new.joined(separator: ",")),
        ])
    }
}
