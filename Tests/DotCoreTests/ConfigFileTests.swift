import XCTest

@testable import DotCore

/// How the configuration file is opened and read.
///
/// The file is checked and read through one descriptor, so what was checked is
/// what is read. These tests read the two things that depended on the path
/// rather than the file: a link to a configuration still works, and something
/// that is not a regular file is refused as `not_regular` at once, without
/// waiting for a writer and without a byte of it being read.
final class ConfigFileTests: XCTestCase {
    private var directory: URL!
    private var url: URL!
    private var logURL: URL!
    private var log: Log!

    /// The stem every set-aside name starts with.
    private let stem = "config-unreadable-"

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-config-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("config.json")
        logURL = directory.appendingPathComponent("Dot.log")
        log = Log()
        XCTAssertTrue(log.openFile(at: logURL))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A configuration that is a symbolic link still loads.
    ///
    /// The link is followed on purpose: a configuration a person keeps in a
    /// dotfiles repository is a link, and the ceiling applies to the bytes
    /// behind it.
    func testAConfigurationThatIsASymbolicLinkStillLoads() throws {
        let target = directory.appendingPathComponent("dotfiles-config.json")
        var config = DotConfig.default
        config.provider = "groq"
        try config.save(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        XCTAssertEqual(DotConfig.load(from: url, log: log).provider, "groq", "a linked configuration did not load")
        XCTAssertEqual(try setAsideFiles().count, 0, "a linked configuration was set aside")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: target.path),
            "the file the link points at was moved"
        )
    }

    /// A named pipe where the configuration belongs is refused at once.
    ///
    /// Reading a FIFO waits for a writer that is never going to come: opening
    /// it `O_NONBLOCK` and asking `fstat` what it is refuses it in microseconds.
    func testAFIFOAtTheConfigPathIsRefusedAsNotRegularWithoutBlocking() throws {
        XCTAssertEqual(mkfifo(url.path, 0o600), 0, "could not make a FIFO at the configuration path")

        let started = Date()
        let loaded = DotConfig.load(from: url, log: log)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(loaded, .default, "a FIFO was read as a configuration")
        XCTAssertLessThan(elapsed, 1, "the load took \(elapsed)s on a FIFO with no writer")

        let moved = try XCTUnwrap(try setAsideFiles().first, "the FIFO was not set aside")
        var information = stat()
        XCTAssertEqual(lstat(moved.url.path, &information), 0)
        XCTAssertEqual(information.st_mode & S_IFMT, S_IFIFO, "the set-aside path is not the FIFO")
        XCTAssertEqual(try logLine("config.set_aside")?["reason"] as? String, "not_regular")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: url.path),
            "the FIFO is still at the configuration path"
        )

        try DotConfig.default.save(to: url)
        XCTAssertEqual(DotConfig.load(from: url, log: log), .default, "the fresh file did not load")
    }

    /// A device where the configuration belongs is refused at once, and the
    /// device itself is not touched.
    ///
    /// Reading `/dev/zero` never ends. The link at the configuration path is
    /// what `fstat` reports as a character device, and what is set aside is the
    /// link: the device keeps its mode and its place.
    func testADeviceAtTheConfigPathIsRefusedAsNotRegularWithoutBlocking() throws {
        let device = URL(fileURLWithPath: "/dev/zero")
        let modeBefore = SecureFile.permissions(of: device)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: device)

        let started = Date()
        let loaded = DotConfig.load(from: url, log: log)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(loaded, .default, "a device was read as a configuration")
        XCTAssertLessThan(elapsed, 1, "the load took \(elapsed)s on a device")

        let moved = try XCTUnwrap(try setAsideFiles().first, "the link to the device was not set aside")
        var information = stat()
        XCTAssertEqual(lstat(moved.url.path, &information), 0)
        XCTAssertEqual(information.st_mode & S_IFMT, S_IFLNK, "the set-aside path is not the link")
        XCTAssertEqual(try logLine("config.set_aside")?["reason"] as? String, "not_regular")
        XCTAssertTrue(FileManager.default.fileExists(atPath: device.path), "the device was moved")
        XCTAssertEqual(SecureFile.permissions(of: device), modeBefore, "the device's mode was changed")
    }

    // MARK: - Helpers

    /// The set-aside files in the folder, oldest name first.
    private func setAsideFiles() throws -> [(name: String, url: URL)] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(stem) }
            .sorted()
            .map { ($0, directory.appendingPathComponent($0)) }
    }

    /// The first line of the log whose event is `event`.
    private func logLine(_ event: String) throws -> [String: Any]? {
        log.flush()
        return try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .first { $0["event"] as? String == event }
    }
}
