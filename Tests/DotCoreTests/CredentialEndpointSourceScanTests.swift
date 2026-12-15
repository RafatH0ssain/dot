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
        ("the bundle store's read-only entry point", #"CredentialStore\.read\("#),
        ("the assistant credential wrappers", #"AssistantCredentials\.(key|cachedKey|resolvedKey)\("#),
    ]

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
        }
        XCTAssertGreaterThan(scanned, 40, "the scan checked almost no sources")
        XCTAssertTrue(
            violations.isEmpty,
            "a stored key can be read without asking the endpoint binding:\n"
                + violations.joined(separator: "\n")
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
