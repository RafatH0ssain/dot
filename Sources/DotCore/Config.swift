import Foundation

/// What the HUD's card is made of.
public enum HUDMaterial: String, Codable, Sendable, CaseIterable {
    /// Liquid Glass, the modern system material. The default where it exists.
    case glass
    /// The black analytic rounded rectangle. The fallback everywhere else, and
    /// an explicit choice everywhere.
    case black

    /// The human-readable name of the material.
    public var title: String {
        switch self {
        case .glass: "Glass"
        case .black: "Black"
        }
    }
}

/// The appearance Dot's windows are drawn in.
public enum AppearanceMode: String, Codable, Sendable, CaseIterable {
    /// Follow the Mac's current appearance.
    case system
    /// Always use the warm paper palette.
    case light
    /// Always use the deep ink palette. The shipped default.
    case dark
}

/// The visual effect style of incoming audio on the HUD island.
public enum HUDVisualizer: String, Codable, Sendable, CaseIterable {
    /// One mirrored wave drawn from the right edge, each moment of the voice
    /// kept as it was spoken.
    case stretch
    /// A coiled filament that glows from ember red to white hot with the
    /// loudness of the voice.
    case filament
    /// Dust born at a glowing point and carried left, opening with the voice.
    /// The raw value stays `silk` so saved settings keep their choice.
    case silk
    /// A scrolling grid of separate dots, each lit by one band of the voice's
    /// spectrum.
    case matrix
    /// Particles on five rings around a lit core, each ring spinning and tilting on its own.
    case haloEdge = "halo-edge"

    /// The human-readable name of the visualizer.
    public var title: String {
        switch self {
        case .stretch: "Wave"
        case .filament: "Filament"
        case .silk: "Stardust"
        case .matrix: "Dot matrix"
        case .haloEdge: "Orbit"
        }
    }

    /// The short summary of what the visualizer looks like.
    public var detail: String {
        switch self {
        case .stretch: "One mirrored wave drawn from the right edge, each moment of the voice kept as it was spoken."
        case .filament: "A coiled filament that glows from ember red to white hot with the loudness of the voice."
        case .silk: "Dust born at a glowing point and carried left, opening wider as the voice gets louder."
        case .matrix: "A scrolling grid of separate dots, each lit by one band of the voice's spectrum."
        case .haloEdge: "Particles on five rings around a lit core, the rings widening with every syllable."
        }
    }
}

/// How the record shortcut starts and ends a recording.
///
/// The two interactions are one setting apart: the shortcut, the watcher and
/// the card are the same in both. What changes is which edge of the key ends
/// the recording — the next press, or the release.
public enum RecordingMode: String, Codable, Sendable, CaseIterable {
    /// Press to start, press again to stop. The default.
    case toggle
    /// Press and hold while speaking; the release stops the recording.
    case hold

    /// The human-readable name of the mode.
    public var title: String {
        switch self {
        case .toggle: "Press to start, press to stop"
        case .hold: "Hold while speaking"
        }
    }

    /// The line that states the interaction plainly.
    public var detail: String {
        switch self {
        case .toggle: "Press the shortcut to start, and press it again to stop."
        case .hold: "Hold the shortcut while you speak, and let go to stop."
        }
    }
}

/// How a service expects its key on a request.
///
/// The two spellings cover the OpenAI-compatible services Dot can reach: most
/// document `Authorization: Bearer`, some document a bare `api-key` header. The
/// choice belongs to the endpoint, so it is a setting and not a provider type.
public enum AuthStyle: String, Codable, Sendable, CaseIterable {
    /// `Authorization: Bearer <key>`, what most services document.
    case bearer
    /// `api-key: <key>`, what some services document instead.
    case apiKey = "api-key"

    /// The header the key travels in.
    public var header: String {
        switch self {
        case .bearer: "Authorization"
        case .apiKey: "api-key"
        }
    }

    /// The header value that carries a key.
    ///
    /// - Parameter key: the secret. It is written into one header and nowhere
    ///   else.
    public func value(for key: String) -> String {
        switch self {
        case .bearer: "Bearer \(key)"
        case .apiKey: key
        }
    }
}

/// The settings of one provider.
///
/// Every provider gets the same shape, so switching provider never changes
/// the shape of the configuration file.
public struct ProviderConfig: Codable, Sendable, Equatable {
    /// The model id to ask for. `nil` lets the provider use its own default.
    public var model: String?
    /// The base URL of an OpenAI-compatible service, e.g.
    /// `https://api.openai.com/v1`. Only the OpenAI-compatible provider uses
    /// it.
    public var baseURL: String?
    /// The language hint sent with the audio. `nil` lets the provider decide.
    public var language: String?
    /// How the service expects its key. `nil` means the documented default,
    /// ``AuthStyle/bearer``.
    public var authStyle: AuthStyle?
    /// Optional Deepgram smart formatting (`smart_format=true` by default).
    public var smartFormat: Bool?
    /// Optional Deepgram punctuation & capitalization (`punctuate=true` by default).
    public var punctuate: Bool?
    /// Optional Deepgram paragraph splitting (`paragraphs`).
    public var paragraphs: Bool?
    /// Optional Deepgram filler word retention (`filler_words`: uh, um).
    public var fillerWords: Bool?
    /// Optional Deepgram profanity filter (`profanity_filter`).
    public var profanityFilter: Bool?
    /// Optional Deepgram spoken-number-to-digits conversion (`numerals`).
    public var numerals: Bool?
    /// Optional Deepgram speaker diarization (`diarize`).
    public var diarize: Bool?
    /// Optional comma-separated Deepgram/ElevenLabs keyterms or keywords (`keyterm`/`keywords`/`keyterms`).
    public var keyterms: String?
    /// Optional ElevenLabs non-speech sound event tagging (`tag_audio_events`).
    public var tagAudioEvents: Bool?
    /// Optional ElevenLabs filler/false-start filtering (`no_verbatim`).
    public var noVerbatim: Bool?
    /// Optional ElevenLabs maximum number of speakers (`num_speakers`, 1...32).
    public var numSpeakers: Int?
    /// Optional ElevenLabs automatic agent/customer speaker role detection (`detect_speaker_roles`).
    public var detectSpeakerRoles: Bool?
    /// Optional ElevenLabs workspace speaker library matching (`use_speaker_library`).
    public var useSpeakerLibrary: Bool?
    /// Optional ElevenLabs timestamp precision (`timestamps_granularity`: `"word"`, `"character"`, `"none"`).
    public var timestampsGranularity: String?
    /// Optional ElevenLabs entity detection (`entity_detection`: `"all"`, `"pii"`, `"phi"`, `"pci"`, `"offensive_language"`).
    public var entityDetection: String?
    /// Optional ElevenLabs natural-language post-edit prompt (`transcript_edit`).
    public var transcriptEdit: String?
    /// Optional Azure region, e.g. "eastus", "westus", "westeurope".
    public var azureRegion: String?
    /// Optional Azure recognition mode: "conversation", "dictation", "interactive".
    public var azureRecognitionMode: String?
    /// Optional Azure profanity filter mode: "masked", "removed", "raw".
    public var azureProfanityFilter: String?
    /// Optional Azure output format: "detailed", "simple".
    public var azureOutputFormat: String?
    /// Optional Azure server-side audio storage (`storeAudio=true/false`).
    public var azureStoreAudio: Bool?
    /// Zero data retention (ZDR): asks the service to keep this audio out of
    /// its retention. Only the providers whose endpoint documents a parameter
    /// for it send it, which is Deepgram, ElevenLabs and Azure; a fresh
    /// configuration leaves the value empty everywhere else, because a request
    /// to those services cannot carry it.
    public var zeroDataRetention: Bool?
    /// Optional temperature (e.g. 0.0 to 1.0 for Groq/OpenAI).
    public var temperature: Double?
    /// Optional context / prompt hint for transcription style or vocabulary.
    public var prompt: String?
    /// Optional response format, e.g. "json", "verbose_json", "text".
    public var responseFormat: String?

    /// Creates the settings of one provider.
    public init(
        model: String? = nil,
        baseURL: String? = nil,
        language: String? = nil,
        authStyle: AuthStyle? = nil,
        smartFormat: Bool? = nil,
        punctuate: Bool? = nil,
        paragraphs: Bool? = nil,
        fillerWords: Bool? = nil,
        profanityFilter: Bool? = nil,
        numerals: Bool? = nil,
        diarize: Bool? = nil,
        keyterms: String? = nil,
        tagAudioEvents: Bool? = nil,
        noVerbatim: Bool? = nil,
        numSpeakers: Int? = nil,
        detectSpeakerRoles: Bool? = nil,
        useSpeakerLibrary: Bool? = nil,
        timestampsGranularity: String? = nil,
        entityDetection: String? = nil,
        transcriptEdit: String? = nil,
        azureRegion: String? = nil,
        azureRecognitionMode: String? = nil,
        azureProfanityFilter: String? = nil,
        azureOutputFormat: String? = nil,
        azureStoreAudio: Bool? = nil,
        zeroDataRetention: Bool? = nil,
        temperature: Double? = nil,
        prompt: String? = nil,
        responseFormat: String? = nil
    ) {
        self.model = model
        self.baseURL = baseURL
        self.language = language
        self.authStyle = authStyle
        self.smartFormat = smartFormat
        self.punctuate = punctuate
        self.paragraphs = paragraphs
        self.fillerWords = fillerWords
        self.profanityFilter = profanityFilter
        self.numerals = numerals
        self.diarize = diarize
        self.keyterms = keyterms
        self.tagAudioEvents = tagAudioEvents
        self.noVerbatim = noVerbatim
        self.numSpeakers = numSpeakers
        self.detectSpeakerRoles = detectSpeakerRoles
        self.useSpeakerLibrary = useSpeakerLibrary
        self.timestampsGranularity = timestampsGranularity
        self.entityDetection = entityDetection
        self.transcriptEdit = transcriptEdit
        self.azureRegion = azureRegion
        self.azureRecognitionMode = azureRecognitionMode
        self.azureProfanityFilter = azureProfanityFilter
        self.azureOutputFormat = azureOutputFormat
        self.azureStoreAudio = azureStoreAudio
        self.zeroDataRetention = zeroDataRetention
        self.temperature = temperature
        self.prompt = prompt
        self.responseFormat = responseFormat
    }

    private enum CodingKeys: String, CodingKey {
        case model
        case baseURL
        case language
        case authStyle
        case smartFormat
        case punctuate
        case paragraphs
        case fillerWords
        case profanityFilter
        case numerals
        case diarize
        case keyterms
        case tagAudioEvents
        case noVerbatim
        case numSpeakers
        case detectSpeakerRoles
        case useSpeakerLibrary
        case timestampsGranularity
        case entityDetection
        case transcriptEdit
        case azureRegion
        case azureRecognitionMode
        case azureProfanityFilter
        case azureOutputFormat
        case azureStoreAudio
        case zeroDataRetention
        case temperature
        case prompt
        case responseFormat
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
        self.baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL)
        self.language = try container.decodeIfPresent(String.self, forKey: .language)
        // The header style is the file's only enum-valued key. Reading it the
        // tolerant way keeps a hand-edited spelling from resetting every other
        // setting in the file.
        self.authStyle = (try? container.decodeIfPresent(AuthStyle.self, forKey: .authStyle)) ?? nil
        self.smartFormat = try container.decodeIfPresent(Bool.self, forKey: .smartFormat)
        self.punctuate = try container.decodeIfPresent(Bool.self, forKey: .punctuate)
        self.paragraphs = try container.decodeIfPresent(Bool.self, forKey: .paragraphs)
        self.fillerWords = try container.decodeIfPresent(Bool.self, forKey: .fillerWords)
        self.profanityFilter = try container.decodeIfPresent(Bool.self, forKey: .profanityFilter)
        self.numerals = try container.decodeIfPresent(Bool.self, forKey: .numerals)
        self.diarize = try container.decodeIfPresent(Bool.self, forKey: .diarize)
        self.keyterms = try container.decodeIfPresent(String.self, forKey: .keyterms)
        self.tagAudioEvents = try container.decodeIfPresent(Bool.self, forKey: .tagAudioEvents)
        self.noVerbatim = try container.decodeIfPresent(Bool.self, forKey: .noVerbatim)
        self.numSpeakers = try container.decodeIfPresent(Int.self, forKey: .numSpeakers)
        self.detectSpeakerRoles = try container.decodeIfPresent(Bool.self, forKey: .detectSpeakerRoles)
        self.useSpeakerLibrary = try container.decodeIfPresent(Bool.self, forKey: .useSpeakerLibrary)
        self.timestampsGranularity = try container.decodeIfPresent(String.self, forKey: .timestampsGranularity)
        self.entityDetection = try container.decodeIfPresent(String.self, forKey: .entityDetection)
        self.transcriptEdit = try container.decodeIfPresent(String.self, forKey: .transcriptEdit)
        self.azureRegion = try container.decodeIfPresent(String.self, forKey: .azureRegion)
        self.azureRecognitionMode = try container.decodeIfPresent(String.self, forKey: .azureRecognitionMode)
        self.azureProfanityFilter = try container.decodeIfPresent(String.self, forKey: .azureProfanityFilter)
        self.azureOutputFormat = try container.decodeIfPresent(String.self, forKey: .azureOutputFormat)
        self.azureStoreAudio = try container.decodeIfPresent(Bool.self, forKey: .azureStoreAudio)
        self.zeroDataRetention = try container.decodeIfPresent(Bool.self, forKey: .zeroDataRetention)
        self.temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        self.prompt = try container.decodeIfPresent(String.self, forKey: .prompt)
        self.responseFormat = try container.decodeIfPresent(String.self, forKey: .responseFormat)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(baseURL, forKey: .baseURL)
        try container.encodeIfPresent(language, forKey: .language)
        try container.encodeIfPresent(authStyle, forKey: .authStyle)
        try container.encodeIfPresent(smartFormat, forKey: .smartFormat)
        try container.encodeIfPresent(punctuate, forKey: .punctuate)
        try container.encodeIfPresent(paragraphs, forKey: .paragraphs)
        try container.encodeIfPresent(fillerWords, forKey: .fillerWords)
        try container.encodeIfPresent(profanityFilter, forKey: .profanityFilter)
        try container.encodeIfPresent(numerals, forKey: .numerals)
        try container.encodeIfPresent(diarize, forKey: .diarize)
        try container.encodeIfPresent(keyterms, forKey: .keyterms)
        try container.encodeIfPresent(tagAudioEvents, forKey: .tagAudioEvents)
        try container.encodeIfPresent(noVerbatim, forKey: .noVerbatim)
        try container.encodeIfPresent(numSpeakers, forKey: .numSpeakers)
        try container.encodeIfPresent(detectSpeakerRoles, forKey: .detectSpeakerRoles)
        try container.encodeIfPresent(useSpeakerLibrary, forKey: .useSpeakerLibrary)
        try container.encodeIfPresent(timestampsGranularity, forKey: .timestampsGranularity)
        try container.encodeIfPresent(entityDetection, forKey: .entityDetection)
        try container.encodeIfPresent(transcriptEdit, forKey: .transcriptEdit)
        try container.encodeIfPresent(azureRegion, forKey: .azureRegion)
        try container.encodeIfPresent(azureRecognitionMode, forKey: .azureRecognitionMode)
        try container.encodeIfPresent(azureProfanityFilter, forKey: .azureProfanityFilter)
        try container.encodeIfPresent(azureOutputFormat, forKey: .azureOutputFormat)
        try container.encodeIfPresent(azureStoreAudio, forKey: .azureStoreAudio)
        try container.encodeIfPresent(zeroDataRetention, forKey: .zeroDataRetention)
        try container.encodeIfPresent(temperature, forKey: .temperature)
        try container.encodeIfPresent(prompt, forKey: .prompt)
        try container.encodeIfPresent(responseFormat, forKey: .responseFormat)
    }
}

/// Whether Dot keeps a Markdown copy of what it delivers, and where.
///
/// The archive is a second copy written for a person to read and search, not
/// the record Dot itself uses: the history stays the only thing the app reads
/// back, and an archive that cannot be written never costs a transcript.
///
/// Every field is read on its own, so a block a hand edit damaged falls back
/// to the shipped default without taking the rest of the configuration with
/// it.
public struct TranscriptArchiveSettings: Codable, Equatable, Sendable {
    /// Whether a delivered transcript and its rewrites are written to the
    /// folder.
    public var enabled: Bool
    /// The folder the person chose, or `nil` for
    /// ``TranscriptArchiveFolder/defaultURL(home:)``.
    public var folderPath: String?
    /// A plain bookmark of the chosen folder.
    ///
    /// A path alone stops naming the folder as soon as it is moved or renamed;
    /// a bookmark follows the folder itself. It is a plain bookmark rather than
    /// a security-scoped one because Dot is not sandboxed, so only the
    /// resolution it gives is wanted, not a grant.
    public var folderBookmark: Data?

    /// The settings a configuration without them has: off, and the default
    /// folder.
    public static let `default` = TranscriptArchiveSettings(
        enabled: false,
        folderPath: nil,
        folderBookmark: nil
    )

    /// Creates the archive settings.
    public init(enabled: Bool = false, folderPath: String? = nil, folderBookmark: Data? = nil) {
        self.enabled = enabled
        self.folderPath = folderPath
        self.folderBookmark = folderBookmark
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case folderPath
        case folderBookmark
    }

    /// Reads the block, keeping every field it can.
    ///
    /// A field of the wrong type is dropped rather than thrown: the bookmark of
    /// a folder that was written by a build of another platform must not cost
    /// the person the switch they turned on.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = TranscriptArchiveSettings.default
        self.enabled = ((try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil)
            ?? fallback.enabled
        self.folderPath = (try? container.decodeIfPresent(String.self, forKey: .folderPath)) ?? nil
        self.folderBookmark = (try? container.decodeIfPresent(Data.self, forKey: .folderBookmark)) ?? nil
    }
}

/// Dot's configuration.
///
/// The file lives at `~/Library/Application Support/Dot/config.json`. Every
/// field has a default, so a missing file — or a file that only sets one
/// field — is perfectly valid.
public struct DotConfig: Codable, Sendable, Equatable {
    /// The id of the provider that is used.
    public var provider: String
    /// The settings of every provider the user has configured.
    public var providers: [String: ProviderConfig]
    /// The shortcut that starts and stops a recording.
    public var hotkey: Hotkey
    /// The shortcut that pastes the last transcript again.
    public var pasteHotkey: Hotkey
    /// The shortcut that opens the dictation palette.
    public var paletteHotkey: Hotkey
    /// Whether the transcript is pasted into the frontmost application.
    public var autoPaste: Bool
    /// Whether single-clicking the menu bar icon starts or stops recording.
    public var fastRecord: Bool
    /// How long the transcript stays on screen, in seconds.
    public var hudDwellSeconds: Double
    /// How many transcripts Dot keeps in its history.
    ///
    /// The store trims to this number every time it writes. It is a setting
    /// rather than a constant because twenty was an arbitrary choice made in
    /// the engine, and a person who dictates all day wants more than that.
    public var historyLimit: Int
    /// The revision of the dwell this configuration was written with.
    ///
    /// A file written by a build from before the dwell changed has no revision
    /// at all, which decodes as `0`: that is how
    /// ``HUDDwellMigration/apply(to:)`` tells a stored old default from a value
    /// the user chose.
    public var hudDwellRevision: Int
    /// The longest segment that is sent in one request, in seconds.
    ///
    /// `0` means "use the provider's own capability"; a value above zero caps
    /// every provider at once. The request never carries more than the smaller
    /// of this value and the provider's capability.
    public var maxSegmentSeconds: Int
    /// The microphone to use; `nil` means the system default input.
    public var microphoneDeviceUID: String?
    /// Whether the transcript itself may be written to the log.
    public var logTranscripts: Bool
    /// What the HUD's card is made of.
    public var hudMaterial: HUDMaterial
    /// How the windows follow the system appearance.
    ///
    /// A fresh configuration opens in ``AppearanceMode/dark``. A file written
    /// before the setting existed keeps the system choice that build followed,
    /// so upgrading never changes how the windows look. ``AppearanceMode/system``
    /// and ``AppearanceMode/light`` are the person's own choice, and the file
    /// records whichever one is in force.
    public var appearance: AppearanceMode
    /// What visualizer the HUD island uses to draw incoming audio.
    public var hudVisualizer: HUDVisualizer
    /// How the record shortcut starts and ends a recording.
    public var recordingMode: RecordingMode
    /// Whether the HUD island appears without the notch emergence animation.
    public var reduceMotion: Bool
    /// Which mouse button, if any, is held to record.
    public var mouseTriggerButton: MouseTriggerButton
    /// The words Dot writes instead of the words it heard.
    ///
    /// A name or an abbreviation is misheard the same way every time, so the
    /// correction is written once and belongs in the file with the rest of the
    /// person's settings rather than in the memory of one launch.
    public var wordReplacements: [WordReplacement]
    /// Whether a transcript is rewritten for the app it is going into.
    ///
    /// Off by default. A rewrite changes the words that are inserted, so it is
    /// opt-in and it is announced on the card whenever it runs.
    public var outputGrammarEnabled: Bool
    /// The target the person chose for one app, keyed by bundle identifier.
    ///
    /// An empty row means the table decides, which is why an override is a
    /// dictionary of exceptions rather than a list of every app.
    public var outputGrammarTargets: [String: DictationTarget]
    /// What Dot learned about each microphone, keyed by its CoreAudio UID.
    ///
    /// The level meter and the level scale read it; the audio that is sent to a
    /// provider never does. An empty book is the shipped state, and a device
    /// with no entry is drawn on the fixed window.
    public var microphoneCalibration: [String: MicrophoneCalibration]
    /// Everything the voice assistant reads.
    ///
    /// One block, at the top level of the file. It is not a field of any
    /// provider: the migration that retires dead providers deletes keys it
    /// does not know from that table, and assistant settings must survive it.
    public var assistant: AssistantConfiguration
    /// Whether a Markdown copy of every delivered take is kept.
    ///
    /// Off by default. The archive is a second copy for the person to read, so
    /// it is opt-in and it is written after the history, never instead of it.
    public var transcriptArchive: TranscriptArchiveSettings

    /// The configuration Dot starts with.
    public static let `default` = DotConfig(
        provider: ProviderIdentifier.openAI,
        providers: DotConfig.defaultProviders,
        hotkey: .defaultRecord,
        pasteHotkey: .defaultPaste,
        paletteHotkey: .defaultPalette,
        autoPaste: true,
        fastRecord: false,
        hudDwellSeconds: HUDDwell.defaultSeconds,
        hudDwellRevision: HUDDwell.revision,
        historyLimit: HistoryStore.limit,
        maxSegmentSeconds: 30,
        microphoneDeviceUID: nil,
        logTranscripts: false,
        hudMaterial: .glass,
        appearance: .dark,
        hudVisualizer: .stretch,
        recordingMode: .toggle,
        reduceMotion: false,
        mouseTriggerButton: .off,
        wordReplacements: [],
        outputGrammarEnabled: false,
        outputGrammarTargets: [:],
        microphoneCalibration: [:],
        assistant: .default,
        transcriptArchive: .default
    )

    /// The settings the providers start with.
    ///
    /// Each endpoint is read from the provider that calls it, so there is one
    /// definition of every base URL in the module. A model is left empty on
    /// purpose: the list a provider offers is read from its own API once a key
    /// is stored, and the provider's `defaultModel` is used until then.
    public static let defaultProviders: [String: ProviderConfig] = [
        ProviderIdentifier.openAI: ProviderConfig(
            baseURL: OpenAICompatibleProvider.defaultBaseURL.absoluteString
        ),
        ProviderIdentifier.groq: ProviderConfig(
            baseURL: GroqProvider.defaultBaseURL.absoluteString,
            temperature: 0.0,
            responseFormat: "json"
        ),
        ProviderIdentifier.azure: ProviderConfig(
            baseURL: AzureSpeechProvider.defaultBaseURL.absoluteString,
            azureRegion: AzureSpeechProvider.defaultRegion,
            azureRecognitionMode: AzureSpeechProvider.defaultRecognitionMode,
            azureProfanityFilter: AzureSpeechProvider.defaultProfanityFilter,
            azureOutputFormat: AzureSpeechProvider.defaultOutputFormat,
            zeroDataRetention: true
        ),
        ProviderIdentifier.deepgram: ProviderConfig(
            baseURL: DeepgramProvider.defaultBaseURL.absoluteString,
            zeroDataRetention: true
        ),
        ProviderIdentifier.elevenLabs: ProviderConfig(
            baseURL: ElevenLabsProvider.defaultBaseURL.absoluteString,
            zeroDataRetention: true
        ),
        ProviderIdentifier.xiaomi: ProviderConfig(
            baseURL: XiaomiASRProvider.defaultBaseURL.absoluteString
        ),
        ProviderIdentifier.apple: ProviderConfig(),
    ]

    /// Creates a configuration.
    public init(
        provider: String = ProviderIdentifier.openAI,
        providers: [String: ProviderConfig] = DotConfig.defaultProviders,
        hotkey: Hotkey = .defaultRecord,
        pasteHotkey: Hotkey = .defaultPaste,
        paletteHotkey: Hotkey = .defaultPalette,
        autoPaste: Bool = true,
        fastRecord: Bool = false,
        hudDwellSeconds: Double = HUDDwell.defaultSeconds,
        hudDwellRevision: Int = HUDDwell.revision,
        historyLimit: Int = HistoryStore.limit,
        maxSegmentSeconds: Int = 30,
        microphoneDeviceUID: String? = nil,
        logTranscripts: Bool = false,
        hudMaterial: HUDMaterial = .glass,
        appearance: AppearanceMode = .dark,
        hudVisualizer: HUDVisualizer = .stretch,
        recordingMode: RecordingMode = .toggle,
        reduceMotion: Bool = false,
        mouseTriggerButton: MouseTriggerButton = .off,
        wordReplacements: [WordReplacement] = [],
        outputGrammarEnabled: Bool = false,
        outputGrammarTargets: [String: DictationTarget] = [:],
        microphoneCalibration: [String: MicrophoneCalibration] = [:],
        assistant: AssistantConfiguration = .default,
        transcriptArchive: TranscriptArchiveSettings = .default
    ) {
        self.provider = provider
        self.providers = providers
        self.hotkey = hotkey
        self.pasteHotkey = pasteHotkey
        self.paletteHotkey = paletteHotkey
        self.autoPaste = autoPaste
        self.fastRecord = fastRecord
        self.hudDwellSeconds = hudDwellSeconds
        self.hudDwellRevision = hudDwellRevision
        self.historyLimit = max(1, historyLimit)
        self.maxSegmentSeconds = maxSegmentSeconds
        self.microphoneDeviceUID = microphoneDeviceUID
        self.logTranscripts = logTranscripts
        self.hudMaterial = hudMaterial
        self.appearance = appearance
        self.hudVisualizer = hudVisualizer
        self.recordingMode = recordingMode
        self.reduceMotion = reduceMotion
        self.mouseTriggerButton = mouseTriggerButton
        self.wordReplacements = wordReplacements
        self.outputGrammarEnabled = outputGrammarEnabled
        self.outputGrammarTargets = outputGrammarTargets
        self.microphoneCalibration = microphoneCalibration
        self.assistant = assistant
        self.transcriptArchive = transcriptArchive
    }

    /// The folder the configuration lives in, relative to the home directory.
    ///
    /// The identity migration and the history store both derive their paths
    /// from this one string, so the folder can never be named twice.
    public static let directoryName = "Library/Application Support/Dot"

    /// The directory the configuration lives in.
    public static func directoryURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The full path of the configuration file.
    public static func defaultURL() -> URL {
        directoryURL().appendingPathComponent("config.json")
    }

    /// The target a transcript for `bundleIdentifier` is written for.
    ///
    /// - Parameter bundleIdentifier: the app that was frontmost when the
    ///   recording started.
    public func dictationTarget(for bundleIdentifier: String?) -> DictationTarget {
        DictationTarget.resolved(
            bundleIdentifier: bundleIdentifier,
            overrides: outputGrammarTargets
        )
    }

    /// The settings of one provider, or the defaults for it.
    public func settings(for providerID: String) -> ProviderConfig {
        providers[providerID] ?? DotConfig.defaultProviders[providerID] ?? ProviderConfig()
    }

    /// The largest configuration file Dot reads.
    ///
    /// A configuration is kilobytes. The ceiling is four megabytes, the same
    /// as the largest answer the transport reads. What is checked is the file
    /// behind one open descriptor, not the path: `fstat` on the descriptor must
    /// report a regular file, and its size may not exceed the ceiling; the
    /// bytes are then read from that same descriptor and the read stops one
    /// byte past the ceiling. A file that grows after `fstat` is therefore
    /// refused too, and no path is read at all before it is known to be a
    /// regular file.
    public static let maximumFileBytes = 4 * 1024 * 1024

    /// Reads the configuration, falling back to the defaults.
    ///
    /// A broken file is never fatal: Dot logs it and starts with the defaults
    /// so a typo cannot make the app unusable. A file past
    /// ``maximumFileBytes`` is refused the same way, and the line says how
    /// large it was so the cause is in the log rather than guessed. A file that
    /// is refused, for its size, for not being a regular file or for not
    /// decoding, is first moved aside, unchanged, by ``ConfigFile``: the
    /// defaults the next save writes must never land on a file this launch
    /// could not read. A file that cannot even be opened, examined or read is
    /// not moved aside, since the failure may pass and the file may be good:
    /// its path is closed to this run's saves instead, and the next launch
    /// tries the file again.
    ///
    /// Decoding is pure: it knows nothing about the Keychain and nothing about
    /// which providers can be built, so a file that names a retired provider
    /// still loads. The selected id is corrected by
    /// ``ProviderMigration/retireDeadProviders(in:probe:)`` at launch, before
    /// anything builds a provider from it.
    ///
    /// - Parameters:
    ///   - url: the file to read.
    ///   - log: the log the refusal is written to.
    /// - Returns: the stored configuration, or the defaults.
    public static func load(from url: URL = defaultURL(), log: Log = .shared) -> DotConfig {
        ConfigFile.load(from: url, log: log)
    }

    /// Writes the configuration.
    ///
    /// - Throws: ``ConfigError/retiredProvider(_:)`` when the selected provider
    ///   is not one Dot ships. The file is the record of what the next launch
    ///   builds, so an id that cannot be built must never reach it; the launch
    ///   correction runs before the first save, so this refusal only fires on a
    ///   bug.
    ///   ``ConfigError/fileLeftInPlace(_:)`` when the launch could not read the
    ///   file at `url` and left it where it is, because the move aside failed
    ///   or because the file could not be opened, examined or read: that file
    ///   is the person's and this run must not write over it, so every save is
    ///   refused instead.
    /// The file is written `0600` in a folder that is `0700`: the endpoint of
    /// every configured service is in it, and so is the microphone book.
    public func save(to url: URL = defaultURL()) throws {
        guard ProviderRegistry.knows(provider) else {
            throw ConfigError.retiredProvider(provider)
        }
        guard !ConfigWriteBarrier.isClosed(url.path) else {
            throw ConfigError.fileLeftInPlace(url.path)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try SecureFile.write(data, to: url)
    }
}

/// The configuration refuses to be written.
public enum ConfigError: Error, Equatable, LocalizedError {
    /// The selected provider id is not one Dot ships.
    case retiredProvider(String)
    /// The configuration file could not be read and was left where it is: the
    /// move aside failed, or the file could not be opened, examined or read.
    /// This run must not write over it.
    case fileLeftInPlace(String)

    public var errorDescription: String? {
        switch self {
        case .retiredProvider(let id):
            "The configuration cannot be saved: there is no provider called '\(id)'."
        case .fileLeftInPlace(let path):
            "The configuration cannot be saved: \(path) could not be read and was left where it is."
        }
    }
}

/// One element of the stored corrections list, read without failing the list.
///
/// An element that is not a row object at all decodes as `nil`, so it is
/// dropped while the other rows and the rest of the configuration survive.
private struct LossyWordReplacement: Decodable {
    let value: WordReplacement?

    init(from decoder: Decoder) throws {
        value = try? WordReplacement(from: decoder)
    }
}

extension CodingUserInfoKey {
    /// The log a configuration decode sends its dropped-correction count to.
    static let dotConfigLog = CodingUserInfoKey(rawValue: "com.andlo.dot.configLog")!
}

extension DotConfig {
    /// Decoding that fills in the defaults for the fields a file does not set.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = DotConfig.default
        self.provider = try container.decodeIfPresent(String.self, forKey: .provider) ?? fallback.provider
        self.providers = try container.decodeIfPresent([String: ProviderConfig].self, forKey: .providers)
            ?? fallback.providers
        self.hotkey = try container.decodeIfPresent(Hotkey.self, forKey: .hotkey) ?? fallback.hotkey
        self.pasteHotkey = try container.decodeIfPresent(Hotkey.self, forKey: .pasteHotkey) ?? fallback.pasteHotkey
        self.paletteHotkey = try container.decodeIfPresent(Hotkey.self, forKey: .paletteHotkey)
            ?? fallback.paletteHotkey
        self.autoPaste = try container.decodeIfPresent(Bool.self, forKey: .autoPaste) ?? fallback.autoPaste
        self.fastRecord = try container.decodeIfPresent(Bool.self, forKey: .fastRecord) ?? fallback.fastRecord
        self.hudDwellSeconds = try container.decodeIfPresent(Double.self, forKey: .hudDwellSeconds)
            ?? fallback.hudDwellSeconds
        // No revision is a file from before the dwell changed: zero is what
        // makes the migration run once, on that file.
        self.hudDwellRevision = try container.decodeIfPresent(Int.self, forKey: .hudDwellRevision) ?? 0
        // A file written before the history limit was a setting has no field,
        // and a hand-edited one may hold a number no store could honour: both
        // load, clamped to something a list can be.
        let storedLimit = try container.decodeIfPresent(Int.self, forKey: .historyLimit)
        self.historyLimit = min(max(storedLimit ?? fallback.historyLimit, 1), 500)
        self.maxSegmentSeconds = try container.decodeIfPresent(Int.self, forKey: .maxSegmentSeconds)
            ?? fallback.maxSegmentSeconds
        self.microphoneDeviceUID = try container.decodeIfPresent(String.self, forKey: .microphoneDeviceUID)
        self.logTranscripts = try container.decodeIfPresent(Bool.self, forKey: .logTranscripts) ?? fallback.logTranscripts
        // The three appearance choices are enum valued. A hand-edited file can
        // name one no build knows, and a decoding that throws here would take
        // the whole file with it: the endpoints, the shortcuts and the
        // microphone book would all come back as the shipped defaults. A value
        // that does not decode loads as the default for its own field.
        let storedMaterial = (try? container.decodeIfPresent(HUDMaterial.self, forKey: .hudMaterial)) ?? nil
        self.hudMaterial = storedMaterial ?? fallback.hudMaterial
        // Dark is the choice a fresh install opens on, not a rewrite of the
        // choice an existing file already made. A file written before the
        // setting existed has no key, and the build that wrote it followed the
        // system; reading it as dark would change the person's appearance
        // without their asking. So the shipped default is dark when there is
        // no file at all, and the system when a file simply says nothing.
        let storedAppearance = (try? container.decodeIfPresent(AppearanceMode.self, forKey: .appearance)) ?? nil
        self.appearance = storedAppearance ?? .system
        let storedVisualizer = (try? container.decodeIfPresent(HUDVisualizer.self, forKey: .hudVisualizer)) ?? nil
        self.hudVisualizer = storedVisualizer ?? fallback.hudVisualizer
        // A file written before the interaction was a setting has no field, and
        // a hand-edited one may name a mode no build knows: both load as the
        // default instead of failing the whole configuration.
        let storedMode = (try? container.decodeIfPresent(
            RecordingMode.self,
            forKey: .recordingMode
        )) ?? nil
        self.recordingMode = storedMode ?? fallback.recordingMode
        self.reduceMotion = ((try? container.decodeIfPresent(Bool.self, forKey: .reduceMotion)) ?? nil)
            ?? fallback.reduceMotion
        // A file written before the mouse trigger existed has no field, and a
        // hand-edited one may name a button no build knows: both load as off.
        let storedMouseButton = (try? container.decodeIfPresent(
            MouseTriggerButton.self,
            forKey: .mouseTriggerButton
        )) ?? nil
        self.mouseTriggerButton = storedMouseButton ?? fallback.mouseTriggerButton
        // A file written before the corrections existed has no field, and one
        // edited by hand may hold a row of the wrong shape: both load as no
        // corrections, because a list of words is not a reason to lose the
        // settings around it. Each element is read on its own so a non-object
        // element is dropped and the rest of the list is kept. A row whose two
        // fields are empty after trimming is dropped here, at load, never at
        // save: a row the person has just added is empty while they type in it.
        let storedReplacements = (try? container.decodeIfPresent(
            [LossyWordReplacement].self,
            forKey: .wordReplacements
        )) ?? nil
        let decodedReplacements = (storedReplacements ?? []).compactMap(\.value)
        let filledReplacements = decodedReplacements.filter {
            !$0.write.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let droppedReplacements = (storedReplacements?.count ?? 0) - filledReplacements.count
        if droppedReplacements > 0 {
            let log = (decoder.userInfo[.dotConfigLog] as? Log) ?? Log.shared
            log.info("config.word_replacements.dropped", ["count": .int(droppedReplacements)])
        }
        self.wordReplacements = filledReplacements
        self.outputGrammarEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .outputGrammarEnabled
        ) ?? fallback.outputGrammarEnabled
        // An unknown target name in a hand-edited file drops that one row
        // instead of failing the whole file.
        let storedOverrides = try? container.decodeIfPresent(
            [String: DictationTarget].self,
            forKey: .outputGrammarTargets
        )
        self.outputGrammarTargets = DictationTarget.normalizedOverrides(storedOverrides ?? nil ?? [:])
        // A file written before the book existed has no field, and a hand-edited
        // one may hold values no microphone could produce: both load, and only
        // what can be drawn is kept.
        let storedBook = try? container.decodeIfPresent(
            [String: MicrophoneCalibration].self,
            forKey: .microphoneCalibration
        )
        self.microphoneCalibration = MicrophoneCalibrationBook.sanitized(storedBook ?? nil ?? [:])
        // The assistant's block is read the tolerant way too: a file written
        // before it existed has none, and one edited by hand may carry a block
        // no build can decode. Either way the rest of the file, the dictation
        // provider above all, stays as it was.
        self.assistant = ((try? container.decodeIfPresent(
            AssistantConfiguration.self,
            forKey: .assistant
        )) ?? nil) ?? fallback.assistant
        // The archive block is read the tolerant way for the same reason, and a
        // block of the wrong shape falls back whole: a number where the block
        // belongs is a hand edit, not a reason to lose the endpoints above.
        self.transcriptArchive = ((try? container.decodeIfPresent(
            TranscriptArchiveSettings.self,
            forKey: .transcriptArchive
        )) ?? nil) ?? fallback.transcriptArchive
    }
}

/// The ids the built-in providers use.
///
/// They are stable strings: they are written into the configuration file and
/// they never change.
public enum ProviderIdentifier {
    /// Any service that speaks the OpenAI transcription shape.
    public static let openAI = "openai"
    /// Groq ultra-fast speech-to-text API.
    public static let groq = "groq"
    /// Microsoft Azure Cognitive Services Speech-to-Text.
    public static let azure = "azure"
    /// Deepgram's hosted speech-to-text service (`/v1/listen`).
    public static let deepgram = "deepgram"
    /// ElevenLabs' hosted Scribe speech-to-text service (`/v1/speech-to-text`).
    public static let elevenLabs = "elevenlabs"
    /// Xiaomi's hosted MiMo speech-to-text model.
    public static let xiaomi = "xiaomi"
    /// Apple's on-device transcriber.
    public static let apple = "apple"
    /// A retired provider id. Nothing can select it any more; the string is a
    /// tombstone so a configuration file written by an older build still
    /// decodes, and ``ProviderMigration`` can rewrite it.
    public static let bridge = "bridge"
}
