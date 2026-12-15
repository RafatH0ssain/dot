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
    /// The files that may name the raw accessors: the binding decision and the
    /// cache that stores the keys. Every other source asks the binding.
    private let allowed: Set<String> = [
        "Sources/DotCore/CredentialEndpointBinding.swift",
        "Sources/DotCore/CredentialCache.swift",
        "Sources/DotCore/Credentials.swift",
    ]

    /// The raw key accessors, as a reader of the source sees them.
    private let accessors: [(name: String, pattern: String)] = [
        (
            "the cache's decrypting key accessor",
            #"\b(credentials|credentialCache|cache|bundle|store)\.key\(for:"#
        ),
        ("the cache's resolved key accessor", #"\.resolvedKey\(for:"#),
        ("the cache's async resolved read", #"\.resolved\(for:"#),
        ("the shared cache's decrypting key accessor", #"\bCredentialCache\.shared\.key\(for:"#),
        ("the bundle store's decrypting key accessor", #"\bCredentialStore\.bundle\.key\(for:"#),
        ("the bundle store's read-only entry point", #"CredentialStore\.read\("#),
        ("the assistant credential wrappers", #"AssistantCredentials\.(key|cachedKey|resolvedKey)\("#),
    ]

    private func scanViolations(relative: String, text: String) throws -> [String] {
        var violations: [String] = []
        let lines = text.components(separatedBy: .newlines)
        for (name, pattern) in accessors {
            let regex = try NSRegularExpression(pattern: pattern)
            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if regex.firstMatch(in: line, range: range) != nil {
                    violations.append("\(relative):\(index + 1): \(name)")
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
            guard !allowed.contains(relative) else { continue }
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
    /// could write, and passes a read that goes through the binding.
    func testTheScanFindsAPlantedUnguardedRead() throws {
        let planted = [
            "let cacheKey = CredentialCache.shared.key(for: providerID)",
            "let bundledKey = CredentialStore.bundle.key(for: providerID)",
            "let localKey = credentialCache.key(for: providerID)",
        ].joined(separator: "\n")
        let found = try scanViolations(relative: "Sources/Dot/Planted.swift", text: planted)
        let reportedLines = Set(
            found.compactMap { $0.split(separator: ":").dropFirst().first.map(String.init) }
        )
        XCTAssertEqual(
            reportedLines,
            ["1", "2", "3"],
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
