import Foundation

/// The provider the configuration asks for could not be built.
public enum ProviderRegistryError: Error, Equatable, LocalizedError {
    /// The configuration names a provider Dot does not know.
    case unknownProvider(String)
    /// The OpenAI-compatible provider has no usable base URL.
    case missingBaseURL(String)
    /// The base URL is not an address Dot will send audio or a key to.
    case refusedEndpoint(String, EndpointPolicy.Rejection)
    /// The Azure region is not one Dot will build a host from.
    case invalidRegion(String)

    public var errorDescription: String? {
        switch self {
        case .unknownProvider(let id):
            "There is no provider called '\(id)'."
        case .missingBaseURL(let id):
            "The provider '\(id)' has no base URL."
        case .refusedEndpoint(let id, let rejection):
            "\(id.capitalized): \(rejection.localizedDescription)"
        case .invalidRegion(let id):
            "The provider '\(id)' needs an Azure region name of lowercase letters and digits."
        }
    }
}

/// Builds the providers out of the configuration.
///
/// The registry is the only place that knows which providers exist; the rest
/// of Dot works with the ``Provider`` interface alone. It is also the only
/// place that turns a provider id into a key, and it does that through
/// ``CredentialCache`` and ``CredentialEndpointBinding``: a provider is built
/// from a key that has already been resolved once, and only when that key may
/// go to the address the request names.
public enum ProviderRegistry {
    /// The ids of the providers Dot ships with.
    ///
    /// These are what Dot can build, not what it offers: the picker and the menu
    /// draw ``ProviderPreset`` rows, several of which can select one id here.
    public static let builtInIDs = [
        ProviderIdentifier.openAI,
        ProviderIdentifier.groq,
        ProviderIdentifier.azure,
        ProviderIdentifier.deepgram,
        ProviderIdentifier.elevenLabs,
        ProviderIdentifier.xiaomi,
        ProviderIdentifier.apple,
    ]

    /// Whether Dot ships a provider with this id.
    ///
    /// This is the single answer to "may this id be written into a
    /// configuration?". A configuration that names any other id cannot be built,
    /// so the launch correction retires it and ``DotConfig/save(to:)`` refuses
    /// to write it.
    public static func knows(_ id: String) -> Bool {
        builtInIDs.contains(id)
    }

    /// Builds one provider.
    ///
    /// The key the provider carries comes from
    /// ``CredentialEndpointBinding/authorize(providerID:endpoint:purpose:credentials:bundle:)``
    /// for the address the branch's request goes to: a key bound elsewhere, or
    /// an unbound key at a custom address, is left out and the provider is
    /// built without it. A caller that wants to ask a person first, such as the
    /// press flow and a Check, awaits the confirmation before this runs, so the
    /// binding is already written when the provider is built.
    ///
    /// - Parameters:
    ///   - id: the provider id.
    ///   - config: the configuration the provider's settings come from.
    ///   - credentials: where the key comes from. Pass ``CredentialCache/empty``
    ///     or a cache view that answers from memory only to build the provider
    ///     without reading the Keychain.
    ///   - purpose: whether a person asked for this request. The availability
    ///     probe is passive: it never binds a key and never sends one that is
    ///     unbound or bound elsewhere.
    ///   - bundle: the Keychain item that holds the key bindings. Tests pass an
    ///     in-memory store so they never read the login Keychain.
    /// - Throws: ``ProviderRegistryError/unknownProvider(_:)`` when the id is
    ///   not one Dot knows.
    public static func makeProvider(
        id: String,
        config: DotConfig,
        credentials: CredentialCache = .shared,
        purpose: CredentialEndpointBinding.Purpose = .active,
        bundle: CredentialBundleStore = .shared
    ) throws -> any Provider {
        try buildProvider(id: id, config: config) { endpoints in
            apiKey(
                for: id,
                endpoints: endpoints,
                credentials: credentials,
                purpose: purpose,
                bundle: bundle
            )
        }
    }

    /// Builds one provider from the key function its requests use.
    ///
    /// Every branch asks for its key once, with the full set of addresses its
    /// requests can contact, so the decision is always about those origins: an
    /// Azure region's speech host and token host, and a repointed Xiaomi
    /// endpoint, are their own origins.
    ///
    /// - Parameters:
    ///   - id: the provider id.
    ///   - config: the configuration the provider's settings come from.
    ///   - key: the key that may be sent to the given addresses, or `nil`.
    /// - Returns: the provider.
    /// - Throws: ``ProviderRegistryError`` when the id or the endpoint cannot
    ///   be used.
    private static func buildProvider(
        id: String,
        config: DotConfig,
        key: ([URL]) -> String?
    ) throws -> any Provider {
        switch id {
        case ProviderIdentifier.openAI:
            let settings = config.settings(for: id)
            let url = try endpoint(settings.baseURL, id: id, fallback: nil)
            return OpenAICompatibleProvider(
                baseURL: url,
                apiKey: key([url]),
                authStyle: settings.authStyle ?? .bearer,
                temperature: settings.temperature,
                prompt: settings.prompt,
                responseFormat: settings.responseFormat,
                timestampsGranularity: settings.timestampsGranularity
            )
        case ProviderIdentifier.groq:
            let settings = config.settings(for: id)
            let url = try endpoint(settings.baseURL, id: id, fallback: GroqProvider.defaultBaseURL)
            return GroqProvider(
                baseURL: url,
                apiKey: key([url]),
                temperature: settings.temperature,
                prompt: settings.prompt,
                responseFormat: settings.responseFormat ?? "json",
                timestampsGranularity: settings.timestampsGranularity
            )
        case ProviderIdentifier.azure:
            let settings = config.settings(for: id)
            let url = try optionalEndpoint(settings.baseURL, id: id)
            let resolvedRegion = azureRegion(settings)
            guard AzureSpeechProvider.isValidRegion(resolvedRegion) else {
                throw ProviderRegistryError.invalidRegion(id)
            }
            let resolvedMode = azureMode(settings)
            let profanity = settings.azureProfanityFilter?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedProfanity = (profanity?.isEmpty == false) ? profanity! : AzureSpeechProvider.defaultProfanityFilter
            let format = settings.azureOutputFormat?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedFormat = (format?.isEmpty == false) ? format! : AzureSpeechProvider.defaultOutputFormat
            let requestURLs = AzureSpeechProvider.requestURLs(
                baseURL: url,
                region: resolvedRegion,
                mode: resolvedMode
            )
            return AzureSpeechProvider(
                baseURL: url,
                region: resolvedRegion,
                recognitionMode: resolvedMode,
                profanityFilter: resolvedProfanity,
                outputFormat: resolvedFormat,
                storeAudio: settings.azureStoreAudio,
                zeroDataRetention: settings.zeroDataRetention ?? true,
                apiKey: key(requestURLs)
            )
        case ProviderIdentifier.deepgram:
            let settings = config.settings(for: id)
            let url = try endpoint(settings.baseURL, id: id, fallback: DeepgramProvider.defaultBaseURL)
            return DeepgramProvider(
                baseURL: url,
                apiKey: key([url]),
                smartFormat: settings.smartFormat ?? true,
                punctuate: settings.punctuate ?? true,
                paragraphs: settings.paragraphs ?? false,
                fillerWords: settings.fillerWords ?? false,
                profanityFilter: settings.profanityFilter ?? false,
                numerals: settings.numerals ?? false,
                diarize: settings.diarize ?? false,
                keyterms: settings.keyterms,
                zeroDataRetention: settings.zeroDataRetention ?? true
            )
        case ProviderIdentifier.elevenLabs:
            let settings = config.settings(for: id)
            let url = try endpoint(settings.baseURL, id: id, fallback: ElevenLabsProvider.defaultBaseURL)
            return ElevenLabsProvider(
                baseURL: url,
                apiKey: key([url]),
                tagAudioEvents: settings.tagAudioEvents ?? false,
                noVerbatim: settings.noVerbatim ?? false,
                diarize: settings.diarize ?? false,
                numSpeakers: settings.numSpeakers,
                detectSpeakerRoles: settings.detectSpeakerRoles ?? false,
                useSpeakerLibrary: settings.useSpeakerLibrary ?? false,
                timestampsGranularity: settings.timestampsGranularity ?? "word",
                entityDetection: settings.entityDetection,
                keyterms: settings.keyterms,
                transcriptEdit: settings.transcriptEdit,
                zeroDataRetention: settings.zeroDataRetention ?? true
            )
        case ProviderIdentifier.xiaomi:
            let settings = config.settings(for: id)
            let endpoint = storedEndpoint(config: config)
            try checkEndpoint(endpoint.url, id: id)
            // An endpoint that was pointed somewhere else is no longer the
            // service this id was written for. It is the user's own endpoint,
            // so it is called with the shape every other custom endpoint gets.
            guard !endpoint.isOwned else {
                return OpenAICompatibleProvider(
                    id: id,
                    baseURL: endpoint.url,
                    apiKey: key([endpoint.url]),
                    authStyle: settings.authStyle ?? .bearer,
                    temperature: settings.temperature,
                    prompt: settings.prompt,
                    responseFormat: settings.responseFormat,
                    timestampsGranularity: settings.timestampsGranularity
                )
            }
            return XiaomiASRProvider(
                baseURL: endpoint.url,
                apiKey: key([endpoint.url])
            )
        case ProviderIdentifier.apple:
            let settings = config.settings(for: id)
            let locale = settings.language ?? "en_US"
            return AppleSpeechProvider(localeIdentifier: locale)
        default:
            throw ProviderRegistryError.unknownProvider(id)
        }
    }

    /// The Azure region a configuration names, or the shipped default.
    private static func azureRegion(_ settings: ProviderConfig) -> String {
        let region = settings.azureRegion?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (region?.isEmpty == false) ? region! : AzureSpeechProvider.defaultRegion
    }

    /// The Azure recognition mode a configuration names, or the shipped default.
    private static func azureMode(_ settings: ProviderConfig) -> String {
        let mode = settings.azureRecognitionMode?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (mode?.isEmpty == false) ? mode! : AzureSpeechProvider.defaultRecognitionMode
    }

    /// Every address a provider's requests can contact for a configuration.
    ///
    /// The origins of these addresses are what the stored key of the provider
    /// is bound to. Azure answers on two: the speech host a transcription
    /// posts to and the token host a check posts to. Xiaomi is the address it
    /// is repointed at, and a provider with no address (the on-device one, or
    /// an OpenAI-compatible row with no base URL) has none. A configuration
    /// whose address Dot refuses, whose Azure region is not a region name, or
    /// whose provider id is not one Dot stores keys for answers no address at
    /// all, so nothing can be sent.
    ///
    /// - Parameters:
    ///   - providerID: the provider id.
    ///   - config: the configuration the provider's settings come from.
    /// - Returns: the addresses, or an empty list when the configuration names
    ///   none Dot can use.
    public static func requestEndpoints(for providerID: String, config: DotConfig) -> [URL] {
        guard CredentialEndpointBinding.isValidProviderID(providerID) else { return [] }
        let settings = config.settings(for: providerID)
        switch providerID {
        case ProviderIdentifier.openAI:
            guard let url = try? endpoint(settings.baseURL, id: providerID, fallback: nil) else { return [] }
            return [url]
        case ProviderIdentifier.groq:
            guard let url = try? endpoint(settings.baseURL, id: providerID, fallback: GroqProvider.defaultBaseURL) else { return [] }
            return [url]
        case ProviderIdentifier.azure:
            let region = azureRegion(settings)
            guard AzureSpeechProvider.isValidRegion(region) else { return [] }
            let stored: URL?
            do {
                stored = try optionalEndpoint(settings.baseURL, id: providerID)
            } catch {
                return []
            }
            return AzureSpeechProvider.requestURLs(
                baseURL: stored,
                region: region,
                mode: azureMode(settings)
            )
        case ProviderIdentifier.deepgram:
            guard let url = try? endpoint(settings.baseURL, id: providerID, fallback: DeepgramProvider.defaultBaseURL) else { return [] }
            return [url]
        case ProviderIdentifier.elevenLabs:
            guard let url = try? endpoint(settings.baseURL, id: providerID, fallback: ElevenLabsProvider.defaultBaseURL) else { return [] }
            return [url]
        case ProviderIdentifier.xiaomi:
            let endpoint = storedEndpoint(config: config)
            return EndpointPolicy.validate(endpoint.url) == nil ? [endpoint.url] : []
        default:
            return []
        }
    }

    /// The first address a provider's requests go to for a configuration.
    ///
    /// The one-address form of ``requestEndpoints(for:config:)`` for callers
    /// that only need to name an address; a binding decision must use the
    /// full list.
    ///
    /// - Parameters:
    ///   - providerID: the provider id.
    ///   - config: the configuration the provider's settings come from.
    /// - Returns: the address, or `nil` when the configuration names none Dot
    ///   can use.
    public static func requestEndpoint(for providerID: String, config: DotConfig) -> URL? {
        requestEndpoints(for: providerID, config: config).first
    }

    /// Reads the base URL a provider's settings name, and refuses one Dot will
    /// not send a key or audio to.
    ///
    /// A remote endpoint is only reached over TLS. `http` is accepted for a
    /// loopback address, which is the local whisper.cpp, LM Studio or Ollama
    /// case the OpenAI-compatible provider exists for.
    ///
    /// - Parameters:
    ///   - stored: the base URL as the configuration holds it.
    ///   - id: the provider id, for the error a refusal carries.
    ///   - fallback: the endpoint to use when the configuration names none.
    /// - Returns: the endpoint to call.
    /// - Throws: ``ProviderRegistryError`` when there is no endpoint, or it is
    ///   one Dot refuses.
    private static func endpoint(_ stored: String?, id: String, fallback: URL?) throws -> URL {
        let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            guard let fallback else { throw ProviderRegistryError.missingBaseURL(id) }
            return fallback
        }
        do {
            return try EndpointPolicy.url(from: trimmed)
        } catch let rejection as EndpointPolicy.Rejection {
            throw ProviderRegistryError.refusedEndpoint(id, rejection)
        }
    }

    /// Reads a base URL that may be absent.
    private static func optionalEndpoint(_ stored: String?, id: String) throws -> URL? {
        let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        return try endpoint(trimmed, id: id, fallback: nil)
    }

    /// Refuses an endpoint that is already a URL.
    private static func checkEndpoint(_ url: URL, id: String) throws {
        if let rejection = EndpointPolicy.validate(url) {
            throw ProviderRegistryError.refusedEndpoint(id, rejection)
        }
    }

    /// Whether the configured endpoint is called with the OpenAI-compatible
    /// shape.
    ///
    /// The shape belongs to the endpoint, not to the id the configuration was
    /// written under. A stored endpoint whose URL was changed is the user's own
    /// endpoint: it is called the way every other custom endpoint is, and its
    /// key travels in the header the configuration names instead of one its
    /// implementation happens to hardcode.
    ///
    /// The provider factory and the Settings page ask this same question, so
    /// the header control the page shows is the setting the request reads.
    ///
    /// - Parameter config: the configuration to read.
    /// - Returns: whether the endpoint speaks the OpenAI shape.
    public static func isGenericEndpoint(config: DotConfig) -> Bool {
        switch config.provider {
        case ProviderIdentifier.openAI:
            return true
        case ProviderIdentifier.xiaomi:
            return storedEndpoint(config: config).isOwned
        default:
            return false
        }
    }

    /// The endpoint a stored provider id points at.
    ///
    /// - Parameter config: the configuration to read.
    /// - Returns: the URL the endpoint is called at, and whether it is an
    ///   endpoint the user pointed the stored id at rather than the service the
    ///   id was written for.
    private static func storedEndpoint(config: DotConfig) -> (url: URL, isOwned: Bool) {
        let stored = config.settings(for: ProviderIdentifier.xiaomi).baseURL ?? ""
        guard let url = urlOnly(stored) else {
            return (XiaomiASRProvider.defaultBaseURL, false)
        }
        return (url, !sameURL(stored, XiaomiASRProvider.defaultBaseURL.absoluteString))
    }

    /// A URL a stored string names, when it names one.
    private static func urlOnly(_ stored: String) -> URL? {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    /// Compares two URLs without a trailing slash, ignoring case.
    private static func sameURL(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ value: String) -> String {
            var value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while value.hasSuffix("/") { value.removeLast() }
            return value
        }
        return normalized(lhs) == normalized(rhs)
    }

    /// Builds the provider the configuration selects.
    ///
    /// - Parameters:
    ///   - config: the configuration.
    ///   - credentials: where the key comes from.
    ///   - purpose: whether a person asked for this request.
    ///   - bundle: the Keychain item that holds the key bindings.
    /// - Throws: ``ProviderRegistryError/unknownProvider(_:)`` when the
    ///   configuration names a provider Dot does not know.
    public static func selectedProvider(
        config: DotConfig,
        credentials: CredentialCache = .shared,
        purpose: CredentialEndpointBinding.Purpose = .active,
        bundle: CredentialBundleStore = .shared
    ) throws -> any Provider {
        try makeProvider(
            id: config.provider,
            config: config,
            credentials: credentials,
            purpose: purpose,
            bundle: bundle
        )
    }

    /// The providers that can be used right now.
    ///
    /// The Settings menu lists exactly these, so a provider that is not
    /// running is never offered. The question is passive: a probe never binds a
    /// key and never sends one that is unbound or bound to another address.
    public static func availableProviders(
        config: DotConfig,
        credentials: CredentialCache = .shared,
        bundle: CredentialBundleStore = .shared
    ) async -> [any Provider] {
        var available: [any Provider] = []
        for id in builtInIDs {
            guard let provider = try? makeProvider(
                id: id,
                config: config,
                credentials: credentials,
                purpose: .passive,
                bundle: bundle
            )
            else { continue }
            if await provider.isAvailable() {
                available.append(provider)
            }
        }
        return available
    }

    /// Asks a provider's service whether it accepts a key.
    ///
    /// The caller has already decided that this key may be sent, because it
    /// came from
    /// ``CredentialEndpointBinding/authorize(providerID:endpoint:purpose:credentials:bundle:)``
    /// or from text the person typed, so the provider is built from it as
    /// given. This never touches the Keychain. A provider that cannot be built
    /// from the stored settings answers with the reason instead of a request.
    ///
    /// - Parameters:
    ///   - id: the provider id.
    ///   - config: the configuration the provider's settings come from.
    ///   - apiKey: the key, when the provider has one.
    /// - Returns: what the provider's own service said about the key.
    public static func verifyCredentials(
        id: String,
        config: DotConfig,
        apiKey: String?
    ) async -> CredentialCheck {
        let provider: any Provider
        do {
            provider = try buildProvider(id: id, config: config) { _ in
                CredentialVerifier.credential(apiKey)
            }
        } catch {
            if case ProviderRegistryError.unknownProvider = error {
                return .unavailable(error.localizedDescription)
            }
            return .needsSetup(error.localizedDescription)
        }
        guard let verifying = provider as? any CredentialVerifying else {
            return .unavailable("That service cannot check its key.")
        }
        return await verifying.verifyCredentials()
    }

    /// The API key of a provider, when the key may go to every address.
    ///
    /// The one function a provider's key comes from.
    /// ``CredentialEndpointBinding/authorize(providerID:endpoints:purpose:credentials:bundle:)``
    /// decides: a key bound to other origins, an unbound key at a custom
    /// address, and any key a passive request would send are left out; the
    /// caller that wants to ask a person awaits ``CredentialEndpointFlow``
    /// first, and the binding is written when this asks again.
    ///
    /// - Parameters:
    ///   - providerID: the provider id.
    ///   - endpoints: every address the provider's requests can contact.
    ///   - credentials: the cache that holds the resolved keys.
    ///   - purpose: whether a person asked for this request.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: the key, or `nil` when one may not be sent.
    public static func apiKey(
        for providerID: String,
        endpoints: [URL],
        credentials: CredentialCache,
        purpose: CredentialEndpointBinding.Purpose = .active,
        bundle: CredentialBundleStore = .shared
    ) -> String? {
        guard case .allowed(let key) = CredentialEndpointBinding.authorize(
            providerID: providerID,
            endpoints: endpoints,
            purpose: purpose,
            credentials: credentials,
            bundle: bundle
        ), !key.isEmpty else { return nil }
        return key
    }

    /// The API key of a provider, when the key may go to that address.
    ///
    /// The one-address form of ``apiKey(for:endpoints:credentials:purpose:bundle:)``
    /// for callers that name a single address.
    ///
    /// - Parameters:
    ///   - providerID: the provider id.
    ///   - endpoint: the address the provider's request goes to.
    ///   - credentials: the cache that holds the resolved keys.
    ///   - purpose: whether a person asked for this request.
    ///   - bundle: the Keychain item that holds the bindings.
    /// - Returns: the key, or `nil` when one may not be sent.
    public static func apiKey(
        for providerID: String,
        endpoint: URL,
        credentials: CredentialCache,
        purpose: CredentialEndpointBinding.Purpose = .active,
        bundle: CredentialBundleStore = .shared
    ) -> String? {
        apiKey(
            for: providerID,
            endpoints: [endpoint],
            credentials: credentials,
            purpose: purpose,
            bundle: bundle
        )
    }
}
