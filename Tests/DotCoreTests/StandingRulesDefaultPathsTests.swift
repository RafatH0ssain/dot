import XCTest

@testable import DotCore

/// Every path that decides `standingRulesEnabled`, so the question "could the
/// switch be on without the person turning it on?" has an answer per path.
///
/// The paths are, in the order `RewriteConfiguration.init(from:)` tries them
/// (`Sources/DotCore/Rewrite/RewriteConfiguration.swift`):
///
/// 1. Fresh configuration: `init(standingRulesEnabled: Bool = false)` at
///    `:62` and `static let default = RewriteConfiguration()` at `:54`.
/// 2. First launch, no file: `DotConfig.load(from:)` returns `.default`
///    (`Sources/DotCore/ConfigFile.swift:81-82`).
/// 3. A file with no standing keys and nothing retired beside them: the
///    fallback at `:607-608` is `RewriteConfiguration.default` (off).
/// 4. Explicit standing keys: `:586-593`, on only when the stored
///    `standingRulesEnabled` is true or unreadable (then the fallback, off).
/// 5. Generated prompt override from the previous build: `:596-601`,
///    `.withRules` turns the block on with the rules it carried; `.withoutRules`
///    turns it off.
/// 6. Retired working-rules block migration: `:498-517`, on when the old block
///    was on (`workingRulesEnabled` true, or absent, which `enabled ?? true` at
///    `:510` reads as on) and its text is non-empty and differs from the
///    shipped default rules.
///
/// Paths 5 and 6 are the two that can leave the switch on without a click in
/// this build. `Sources/Dot/Settings/AssistantPage.swift:1181-1193` and the
/// binding at `:1440-1448` are the only product writers of the field, and the
/// binding only writes a changed value.
final class StandingRulesDefaultPathsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-standing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func load(_ json: String) throws -> DotConfig {
        let url = directory.appendingPathComponent("config-\(UUID().uuidString).json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        return DotConfig.load(from: url)
    }

    private func fixture(_ name: String) throws -> DotConfig {
        let url = try XCTUnwrap(
            Bundle.module.url(
                forResource: name,
                withExtension: "json",
                subdirectory: "Fixtures/StandingRules"
            ),
            "the fixture \(name).json is missing from the test bundle"
        )
        return DotConfig.load(from: url)
    }

    // MARK: Path 1: fresh configuration

    func testAFreshConfigurationHasStandingRulesOff() {
        XCTAssertFalse(RewriteConfiguration().standingRulesEnabled, "RewriteConfiguration.swift:62 default is not off")
        XCTAssertFalse(RewriteConfiguration.default.standingRulesEnabled, "RewriteConfiguration.swift:54 default is not off")
        XCTAssertFalse(DotConfig.default.assistant.rewrite.standingRulesEnabled, "DotConfig.default has standing rules on")
        XCTAssertEqual(DotConfig.default.assistant.rewrite.standingRules, "")
        XCTAssertNil(DotConfig.default.assistant.rewrite.standingRulesText)
    }

    // MARK: Path 2: first launch, no configuration file

    func testAFirstLaunchWithNoFileHasStandingRulesOff() {
        let missing = directory.appendingPathComponent("no-such-config.json")
        let config = DotConfig.load(from: missing)
        XCTAssertFalse(config.assistant.rewrite.standingRulesEnabled, "ConfigFile.swift:82 returned a config with standing rules on")
        XCTAssertNil(config.assistant.rewrite.standingRulesText)
    }

    // MARK: Path 3: fallback when the file says nothing

    func testAFileWithoutStandingOrRetiredKeysFallsBackToOff() throws {
        let config = try load(#"{"provider": "deepgram", "assistant": {"rewrite": {"styles": ["concise"]}}}"#)
        XCTAssertFalse(config.assistant.rewrite.standingRulesEnabled, "RewriteConfiguration.swift:607 fallback is not off")
        XCTAssertEqual(config.assistant.rewrite.standingRules, "")
        let empty = try load("{}")
        XCTAssertFalse(empty.assistant.rewrite.standingRulesEnabled, "RewriteConfiguration.swift:607 fallback is not off for an empty file")
    }

    // MARK: Path 4: the new keys

    func testAnExplicitStandingSwitchOnIsHonoured() throws {
        let config = try load(#"{"assistant": {"rewrite": {"standingRulesEnabled": true, "standingRules": "- Mine."}}}"#)
        XCTAssertTrue(config.assistant.rewrite.standingRulesEnabled, "an explicit true was dropped")
        XCTAssertEqual(config.assistant.rewrite.standingRules, "- Mine.")
    }

    func testAnExplicitStandingSwitchOffIsHonoured() throws {
        let config = try load(#"{"assistant": {"rewrite": {"standingRulesEnabled": false, "standingRules": "- Mine."}}}"#)
        XCTAssertFalse(config.assistant.rewrite.standingRulesEnabled)
    }

    func testAnUnreadableStandingSwitchFallsBackToOff() throws {
        for bad in [#""standingRulesEnabled": "yes""#, #""standingRulesEnabled": 1"#,
                    #""standingRulesEnabled": [true]"#, #""standingRulesEnabled": {"on": true}"#] {
            let config = try load(#"{"assistant": {"rewrite": {\#(bad)}}}"#)
            XCTAssertFalse(
                config.assistant.rewrite.standingRulesEnabled,
                "RewriteConfiguration.swift:587-590 read \(bad) as on instead of the off fallback"
            )
        }
    }

    // MARK: Path 5: generated prompt override from the previous build

    func testAPreviousBuildPromptCarryingRulesTurnsStandingRulesOn() throws {
        let config = try fixture("previous-build-own-rules")
        XCTAssertTrue(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:600-601 did not adopt the rules the previous build's prompt carried"
        )
        XCTAssertTrue(config.assistant.rewrite.standingRules.contains("- Mine."))
        XCTAssertTrue(config.assistant.rewrite.standingRules.contains("- Keep it short."))
        XCTAssertNil(config.assistant.rewrite.builtInInstructions["prompt"], "the generated override was kept")
    }

    /// The previous build's whole template with the shipped rules inside it is
    /// also a generated shape (`RewriteConfiguration.swift:399-408`), and it
    /// turns the block on with those rules even though they are the shipped
    /// list, because the retired block's migration would have left them off.
    func testAPreviousBuildWholeTemplateTurnsStandingRulesOn() throws {
        let config = try fixture("previous-build-default-rules")
        XCTAssertTrue(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:600-601 left the whole previous template's rules off"
        )
        XCTAssertTrue(config.assistant.rewrite.standingRules.contains("- Read the relevant code before you change it."))
    }

    /// A generated override whose rules hold a lone carriage return is still
    /// the previous producer's output and turns the block on.
    func testAPreviousBuildPromptWithALoneCarriageReturnTurnsStandingRulesOn() throws {
        let config = try fixture("previous-build-lone-cr-rules")
        XCTAssertTrue(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:600-601 left the lone-carriage-return override's rules off"
        )
        XCTAssertEqual(config.assistant.rewrite.standingRules, "- A.\r- B.")
    }

    /// A kept hand edit to the Agent prompt is not a generated shape and does
    /// not turn the block on.
    func testAHandEditedPromptOverrideStaysOff() throws {
        let config = try fixture("previous-build-user-edit")
        XCTAssertEqual(config.assistant.rewrite.builtInInstructions["prompt"], "Write the task as a checklist.")
        XCTAssertFalse(config.assistant.rewrite.standingRulesEnabled, "RewriteConfiguration.swift:600 turned the block on for a hand edit")
    }

    func testAPreviousBuildPromptWithoutRulesStaysOff() throws {
        let config = try fixture("previous-build-without-rules")
        XCTAssertFalse(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:596-598 turned the block on for a prompt with no rules"
        )
        XCTAssertEqual(config.assistant.rewrite.standingRules, "")
        XCTAssertNil(config.assistant.rewrite.builtInInstructions["prompt"], "the generated override was kept")
    }

    // MARK: Path 6: the retired working-rules block

    func testALegacyBlockTurnedOnWithOwnRulesTurnsStandingRulesOn() throws {
        let config = try fixture("legacy-own-rules-on")
        XCTAssertTrue(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:603-605, :517 did not adopt a retired block that was on with the person's own rules"
        )
        XCTAssertTrue(config.assistant.rewrite.standingRules.contains("- Mine."))
        XCTAssertTrue(config.assistant.rewrite.standingRules.contains("- Keep it short."))
    }

    func testALegacyBlockWithoutASwitchDefaultsToOnWithOwnRules() throws {
        // `enabled ?? true` at RewriteConfiguration.swift:510: a retired block
        // that carried rules and no switch reads as on.
        let config = try load(#"""
        {"assistant": {"rewrite": {"workingRules": "## Working rules\n- Mine."}}}
        """#)
        XCTAssertTrue(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:510, :517 did not read a missing switch as on"
        )
        XCTAssertTrue(config.assistant.rewrite.standingRules.contains("- Mine."))
    }

    func testALegacyBlockWithTheShippedDefaultRulesStaysOff() throws {
        let config = try fixture("legacy-default-rules-on")
        XCTAssertFalse(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:512-514 turned the block on for the shipped default rules"
        )
        XCTAssertEqual(config.assistant.rewrite.standingRules, "")
    }

    func testALegacyBlockTurnedOffStaysOff() throws {
        let config = try fixture("legacy-block-off")
        XCTAssertFalse(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:510 turned the block on for a retired block that was off"
        )
        XCTAssertEqual(config.assistant.rewrite.standingRules, "")
    }

    func testALegacyBlockWithAnEmptyTextStaysOff() throws {
        let config = try load(#"""
        {"assistant": {"rewrite": {"workingRulesEnabled": true, "workingRules": "   \n"}}}
        """#)
        XCTAssertFalse(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:513-516 turned the block on for an empty retired block"
        )
    }

    // MARK: Precedence

    func testTheStandingKeysOutrankAPreviousBuildPromptOverride() throws {
        let config = try load(#"""
        {"assistant": {"rewrite": {
          "styles": ["prompt"],
          "standingRulesEnabled": false,
          "standingRules": "- Mine now.",
          "builtInInstructions": {"prompt": "Write the task as a checklist."}
        }}}
        """#)
        XCTAssertFalse(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:586 let a generated prompt override outrank explicit standing keys"
        )
    }

    func testTheStandingKeysOutrankTheRetiredWorkingRulesBlock() throws {
        let config = try load(#"""
        {"assistant": {"rewrite": {
          "standingRulesEnabled": false,
          "standingRules": "- Mine now.",
          "workingRulesEnabled": true,
          "workingRules": "## Working rules\n- Old."
        }}}
        """#)
        XCTAssertFalse(
            config.assistant.rewrite.standingRulesEnabled,
            "RewriteConfiguration.swift:586 let a retired working-rules block outrank explicit standing keys"
        )
        XCTAssertEqual(config.assistant.rewrite.standingRules, "- Mine now.")
    }

    /// A previous build's own rules in the generated prompt override are the
    /// only file contents that turn the switch on without a standing keys
    /// block; every other path stays off.
    func testTheTruePathsAreTheThreeNamedOnes() throws {
        let onPaths: [(String, DotConfig)] = [
            ("standingRulesEnabled true", try load(#"{"assistant": {"rewrite": {"standingRulesEnabled": true}}}"#)),
            ("previous-build-own-rules", try fixture("previous-build-own-rules")),
            ("legacy-own-rules-on", try fixture("legacy-own-rules-on")),
            ("legacy block with rules and no switch", try load(#"{"assistant": {"rewrite": {"workingRules": "- Mine."}}}"#)),
        ]
        for (name, config) in onPaths {
            XCTAssertTrue(config.assistant.rewrite.standingRulesEnabled, "\(name) was off")
        }
        let offPaths: [(String, DotConfig)] = [
            ("default", DotConfig.default),
            ("empty file", try load("{}")),
            ("previous-build-without-rules", try fixture("previous-build-without-rules")),
            ("legacy-default-rules-on", try fixture("legacy-default-rules-on")),
            ("legacy-block-off", try fixture("legacy-block-off")),
        ]
        for (name, config) in offPaths {
            XCTAssertFalse(config.assistant.rewrite.standingRulesEnabled, "\(name) was on")
        }
    }
}
