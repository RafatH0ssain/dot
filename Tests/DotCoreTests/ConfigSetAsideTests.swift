import XCTest

@testable import DotCore

/// What a launch does with a configuration file it cannot read.
///
/// The file carries the endpoint of every configured service, the shortcuts and
/// the microphone book. None of that may be lost because a build could not read
/// the file: it is moved aside, byte for byte, under a name beside it, the run
/// carries on with the defaults, and the next save writes a fresh file. A file
/// that cannot be moved is not written over at all.
final class ConfigSetAsideTests: XCTestCase {
    private var directory: URL!
    private var url: URL!
    private var logURL: URL!
    private var log: Log!

    /// The stem every set-aside name starts with.
    private let stem = "config-unreadable-"

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-config-set-aside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("config.json")
        logURL = directory.appendingPathComponent("Dot.log")
        log = Log()
        XCTAssertTrue(log.openFile(at: logURL))
    }

    override func tearDownWithError() throws {
        // A test that made the folder read-only restores it first: neither the
        // folder nor anything in it can be removed otherwise.
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: directory.path
        )
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - The three refusals

    /// A file past the ceiling is moved aside, not replaced.
    func testAConfigPastTheCeilingIsSetAsideAndAFreshOneIsWritten() throws {
        let original = Self.oversizedConfig()
        try original.write(to: url)

        XCTAssertEqual(DotConfig.load(from: url, log: log), .default, "a file past the ceiling was loaded")

        let moved = try XCTUnwrap(try setAsideFiles().first, "the refused file was not set aside")
        XCTAssertEqual(try setAsideFiles().count, 1, "more than one file was set aside")
        XCTAssertEqual(try Data(contentsOf: moved.url), original, "the set-aside file does not hold the original bytes")
        XCTAssertEqual(
            SecureFile.permissions(of: moved.url),
            0o600,
            "the set-aside file is readable by other accounts"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: url.path),
            "the refused file is still at the configuration path"
        )

        let line = try XCTUnwrap(try logLine("config.set_aside"), "the move was not logged")
        XCTAssertEqual(line["reason"] as? String, "too_large")
        XCTAssertEqual(line["file"] as? String, moved.name)
        XCTAssertFalse(try logText().contains("groq"), "the log line carries the file's contents")

        // The defaults apply, and the next save writes a fresh file beside the
        // one that was kept.
        try DotConfig.default.save(to: url)
        XCTAssertEqual(DotConfig.load(from: url), .default, "the fresh file did not load")
        XCTAssertEqual(
            try Data(contentsOf: moved.url),
            original,
            "the save overwrote the set-aside file"
        )
    }

    /// A file that does not decode is moved aside, not replaced.
    func testAConfigThatDoesNotDecodeIsSetAsideAndAFreshOneIsWritten() throws {
        let original = Data(#"{"provider": "groq", "hotkey": }"#.utf8)
        try original.write(to: url)

        XCTAssertEqual(DotConfig.load(from: url, log: log), .default, "a file that does not decode was loaded")

        let moved = try XCTUnwrap(try setAsideFiles().first, "the refused file was not set aside")
        XCTAssertEqual(try Data(contentsOf: moved.url), original, "the set-aside file does not hold the original bytes")
        XCTAssertEqual(SecureFile.permissions(of: moved.url), 0o600)
        XCTAssertEqual(try logLine("config.set_aside")?["reason"] as? String, "decode_failed")

        try DotConfig.default.save(to: url)
        XCTAssertEqual(DotConfig.load(from: url), .default)
        XCTAssertEqual(try Data(contentsOf: moved.url), original, "the save overwrote the set-aside file")
    }

    /// A folder where the configuration belongs is moved aside whole.
    func testADirectoryAtTheConfigPathIsSetAsideAndAFreshConfigIsWritten() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: url.appendingPathComponent("kept.txt"))

        XCTAssertEqual(DotConfig.load(from: url, log: log), .default, "a folder was read as a configuration")

        let moved = try XCTUnwrap(try setAsideFiles().first, "the refused folder was not set aside")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: moved.url.path, isDirectory: &isDirectory),
            "the set-aside path is not there"
        )
        XCTAssertTrue(isDirectory.boolValue, "the set-aside path is not the folder that was there")
        XCTAssertEqual(
            try Data(contentsOf: moved.url.appendingPathComponent("kept.txt")),
            Data("kept".utf8),
            "the folder was moved without its contents"
        )
        XCTAssertEqual(try logLine("config.set_aside")?["reason"] as? String, "not_regular")

        try DotConfig.default.save(to: url)
        XCTAssertEqual(DotConfig.load(from: url), .default, "the fresh file did not load")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: moved.url.appendingPathComponent("kept.txt").path),
            "the save reached into the set-aside folder"
        )
    }

    // MARK: - A move that fails

    /// A folder that refuses the rename leaves the file alone and closes it to
    /// the run's saves.
    ///
    /// A folder nobody can write to refuses both the rename and a fresh file,
    /// so nothing here may be replaced: the file keeps its exact bytes, the
    /// line names the `errno`, and the save is refused by the configuration
    /// rather than by whatever the writer hits first.
    func testARenameThatFailsLeavesTheFileUntouchedAndRefusesEverySave() throws {
        let original = Data(#"{"provider": }"#.utf8)
        try original.write(to: url)
        XCTAssertEqual(chmod(directory.path, 0o500), 0)
        defer { _ = chmod(directory.path, 0o700) }

        XCTAssertEqual(DotConfig.load(from: url, log: log), .default, "the defaults did not apply")

        let line = try XCTUnwrap(try logLine("config.set_aside_failed"), "the failed move was not logged")
        XCTAssertEqual(line["reason"] as? String, "decode_failed")
        XCTAssertEqual(line["errno"] as? Int, Int(EACCES), "the line does not name the errno")
        XCTAssertEqual(try setAsideFiles().count, 0, "a file was moved in a folder that refuses the rename")
        XCTAssertFalse(try logText().contains("provider"), "the log line carries the file's contents")

        XCTAssertThrowsError(try DotConfig.default.save(to: url)) { error in
            XCTAssertTrue(
                error is ConfigError,
                "the save was not refused by the configuration: \(error)"
            )
        }
        XCTAssertEqual(try Data(contentsOf: url), original, "the configuration file was replaced")

        // Nothing may write it, whatever the folder allows: the refusal is the
        // run's, not the folder's.
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        XCTAssertThrowsError(try DotConfig.default.save(to: url)) { error in
            XCTAssertTrue(error is ConfigError, "the save was not refused once the folder was writable: \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: url), original, "the configuration file was replaced")
    }

    /// A refusal never overwrites what an earlier refusal preserved.
    ///
    /// The name carries the second of the move, so the test puts a file at
    /// every name the second around now could produce. Whichever second the
    /// load lands in, its plain name is taken and the file has to be numbered.
    func testASetAsideBesideATakenNameIsNumberedInsteadOfOverwriting() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let now = Date()
        var kept: [String: Data] = [:]
        for offset in -30...30 {
            let stamp = formatter.string(from: now.addingTimeInterval(TimeInterval(offset)))
            let name = "\(stem)\(stamp).json"
            let bytes = Data("earlier set-aside \(offset)".utf8)
            try bytes.write(to: directory.appendingPathComponent(name))
            kept[name] = bytes
        }

        let broken = Data(#"{"provider": }"#.utf8)
        try broken.write(to: url)
        XCTAssertEqual(DotConfig.load(from: url, log: log), .default)

        let created = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
            .subtracting(kept.keys)
            .subtracting(["config.json", "Dot.log"])
        XCTAssertEqual(created.count, 1, "expected one set-aside file, found \(created.sorted())")
        let name = try XCTUnwrap(created.first)
        XCTAssertTrue(
            name.hasSuffix("-2.json"),
            "a name that was already taken was used or overwritten: \(name)"
        )
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(name)), broken)
        XCTAssertEqual(try logLine("config.set_aside")?["file"] as? String, name)
        for (keptName, bytes) in kept {
            XCTAssertEqual(
                try Data(contentsOf: directory.appendingPathComponent(keptName)),
                bytes,
                "an earlier set-aside was overwritten: \(keptName)"
            )
        }
    }

    // MARK: - Helpers

    /// A configuration one byte past the ceiling, with a valid head.
    private static func oversizedConfig() -> Data {
        var data = Data(repeating: 0x20, count: DotConfig.maximumFileBytes + 1)
        let valid = Data(#"{"provider":"groq"}"#.utf8)
        data.replaceSubrange(0..<valid.count, with: valid)
        return data
    }

    /// The set-aside files in the folder, oldest name first.
    private func setAsideFiles() throws -> [(name: String, url: URL)] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(stem) }
            .sorted()
            .map { ($0, directory.appendingPathComponent($0)) }
    }

    /// The log, once everything written so far has reached the file.
    private func logText() throws -> String {
        log.flush()
        return try String(contentsOf: logURL, encoding: .utf8)
    }

    /// The first line of the log whose event is `event`.
    private func logLine(_ event: String) throws -> [String: Any]? {
        try logText()
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .first { $0["event"] as? String == event }
    }
}
