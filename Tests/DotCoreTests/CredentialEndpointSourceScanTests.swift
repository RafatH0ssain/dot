import Foundation
import XCTest

@testable import DotCore

/// The stored key of a provider is handed out by one function.
///
/// ``CredentialEndpointBinding/authorize(providerID:endpoint:purpose:credentials:bundle:)``
/// is the only place that reads a resolved key from the session cache for a
/// request. A consumer that reached for the cache's key accessors directly
/// would send a key bound to another address without asking, so this scan
/// fails when any source outside the credential layer names them.
final class CredentialEndpointSourceScanTests: XCTestCase {
    /// The files that may name the storage accessors: the binding decision and
    /// the stores that own them. Every other source asks the binding.
    private let storageReaders: Set<String> = [
        "Sources/DotCore/CredentialEndpointBinding.swift",
        "Sources/DotCore/CredentialCache.swift",
        "Sources/DotCore/Credentials.swift",
    ]

    /// The files that may call `resolveFound`: the cache that owns it and the
    /// consumers that resolve the stored key before they ask the binding or
    /// the access gate in the same file. Any other file fails the scan.
    private let resolutionReaders: Set<String> = [
        "Sources/DotCore/CredentialCache.swift",
        "Sources/Dot/SpeechEngineStatus.swift",
        "Sources/Dot/Rewrite/RewriteProviderFactory.swift",
        "Sources/Dot/AppDelegate.swift",
        "Sources/Dot/Settings/AssistantPage.swift",
    ]

    /// One call shape the scan refuses outside the files allowed to name it.
    private struct Rule {
        let name: String
        let pattern: String
        let allowed: Set<String>
    }

    /// The accessors, as a reader of the source sees them.
    ///
    /// The key accessor and `resolveFound` patterns match any receiver: a
    /// consumer that stored the cache in a local under another name would
    /// still reach the stored key, so the scan cannot rely on the receiver's
    /// spelling. `Self.key(for:)` is the one exception, the palette's keyboard
    /// key lookup, which names no stored key.
    private var rules: [Rule] {
        [
            Rule(
                name: "the storage's decrypting key accessor",
                pattern: #"(?<!Self)\.key\(for:"#,
                allowed: storageReaders
            ),
            Rule(
                name: "the cache's resolved key accessor",
                pattern: #"\.resolvedKey\(for:"#,
                allowed: storageReaders
            ),
            Rule(
                name: "the cache's async resolved read",
                pattern: #"\.resolved\(for:"#,
                allowed: storageReaders
            ),
            Rule(
                name: "the bundle store's read-only entry point",
                pattern: #"CredentialStore\.read\("#,
                allowed: storageReaders
            ),
            Rule(
                name: "the cache's resolution read",
                pattern: #"resolveFound\("#,
                allowed: resolutionReaders
            ),
        ]
    }

    private func scanViolations(relative: String, text: String) throws -> [String] {
        var violations: [String] = []
        let lines = text.components(separatedBy: .newlines)
        for rule in rules where !rule.allowed.contains(relative) {
            let regex = try NSRegularExpression(pattern: rule.pattern)
            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if regex.firstMatch(in: line, range: range) != nil {
                    violations.append("\(relative):\(index + 1): \(rule.name)")
                }
            }
        }
        return violations
    }

    private func sourcesRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
    }

    private func sourceFiles() throws -> (root: URL, files: [URL]) {
        let root = sourcesRoot()
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil),
            "the Sources directory could not be listed"
        )
        var files: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            files.append(url)
        }
        return (root, files)
    }

    func testNoConsumerReadsAStoredKeyOutsideTheBinding() throws {
        let (root, files) = try sourceFiles()
        XCTAssertGreaterThan(files.count, 40, "the scan found almost no sources; is the root right?")
        var violations: [String] = []
        var scanned = 0
        for file in files {
            let relative = "Sources/" + String(file.path.dropFirst(root.path.count + 1))
            scanned += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            violations.append(contentsOf: try scanViolations(relative: relative, text: text))
        }
        XCTAssertGreaterThan(scanned, 40, "the scan checked almost no sources")
        XCTAssertTrue(
            violations.isEmpty,
            "a stored key can be read without asking the endpoint binding:\n"
                + violations.joined(separator: "\n")
        )
    }

    /// The scan reports a planted unguarded read through every shape a consumer
    /// could write, aliases included, and passes a read that goes through the
    /// binding or the palette's keyboard key lookup.
    func testTheScanFindsAPlantedUnguardedRead() throws {
        let planted = [
            "let cacheKey = CredentialCache.shared.key(for: providerID)",
            "let bundledKey = CredentialStore.bundle.key(for: providerID)",
            "let localKey = credentialCache.key(for: providerID)",
            "let reader = credentialCache",
            "let aliasKey = reader.key(for: providerID)",
            "let source = CredentialCache.shared",
            "let found = await source.resolveFound(providerID)",
            "guard let key = Self.key(for: event) else { return false }",
        ].joined(separator: "\n")
        let found = try scanViolations(relative: "Sources/Dot/Planted.swift", text: planted)
        let reportedLines = Set(
            found.compactMap { $0.split(separator: ":").dropFirst().first.map(String.init) }
        )
        XCTAssertEqual(
            reportedLines,
            ["1", "2", "3", "5", "7"],
            "the scan missed a planted raw read:\n" + found.joined(separator: "\n")
        )

        let guarded = """
            let endpoints = ProviderRegistry.requestEndpoints(for: providerID, config: config)
            if case .allowed(let allowed) = CredentialEndpointBinding.authorize(
                providerID: providerID,
                endpoints: endpoints,
                purpose: .passive,
                credentials: cache,
                bundle: bundle
            ) {
                _ = allowed
            }
            """
        XCTAssertTrue(
            try scanViolations(relative: "Sources/Dot/Guarded.swift", text: guarded).isEmpty,
            "the scan flagged a read that goes through the binding"
        )
    }

    /// The allow lists are per rule: a consumer allowed to resolve the cached
    /// key is still refused the decrypting accessor, and the cache that owns
    /// `resolveFound` is not refused for defining and calling it.
    func testEachFileIsAllowedOnlyTheAccessorsItOwns() throws {
        let rawRead = "let key = CredentialCache.shared.key(for: providerID)"
        XCTAssertFalse(
            try scanViolations(relative: "Sources/Dot/AppDelegate.swift", text: rawRead).isEmpty,
            "a consumer in the resolution allow list reached the decrypting accessor"
        )
        let owner = "let found = await cache.resolveFound(providerID)"
        XCTAssertTrue(
            try scanViolations(relative: "Sources/DotCore/CredentialCache.swift", text: owner).isEmpty,
            "the cache that owns resolveFound failed the scan for calling it"
        )
    }

    /// The scan is not vacuously true: the file it trusts names the accessor
    /// the scan looks for, and the consumers it lets through call the binding.
    func testTheScannedAccessorIsTheOneTheBindingUses() throws {
        let root = sourcesRoot()
        let binding = try String(
            contentsOf: root.appendingPathComponent("DotCore/CredentialEndpointBinding.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            binding.contains("credentials.resolvedKey(for: providerID)"),
            "the binding stopped reading the resolved key; update the scan with it"
        )
        let decisions = [
            "CredentialEndpointBinding.authorize(",
            "CredentialEndpointFlow.authorize(",
            "CredentialEndpointFlow.continuing(",
            "CredentialEndpointBinding.bind(",
        ]
        for consumer in [
            "DotCore/Providers/ProviderRegistry.swift",
            "DotCore/Assistant/AssistantCredentials.swift",
            "Dot/SpeechEngineStatus.swift",
            "Dot/AppDelegate.swift",
            "Dot/SettingsView.swift",
            "Dot/Settings/AssistantPage.swift",
            "Dot/Rewrite/RewriteProviderFactory.swift",
        ] {
            let text = try String(contentsOf: root.appendingPathComponent(consumer), encoding: .utf8)
            XCTAssertTrue(
                decisions.contains { text.contains($0) },
                "\(consumer) names no endpoint-binding decision"
            )
        }
    }
}
