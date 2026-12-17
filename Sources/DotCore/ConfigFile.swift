import Foundation

/// Reads the configuration file, and moves aside what cannot be read.
///
/// The file at the configuration path belongs to the person who wrote it: it
/// carries the endpoint of every service they configured, their shortcuts and
/// the microphone book. A launch that cannot read it must not let the next save
/// replace it with the defaults, so such a file is renamed, byte for byte, to a
/// name beside it and only then do the defaults apply:
///
///     config-unreadable-20260101T120000Z.json
///
/// The name carries the UTC second the move happened in, and the load says so
/// on one `config.set_aside` line that names the new file and nothing of its
/// contents. A file that cannot be moved stays where it is, is reported on one
/// `config.set_aside_failed` line with the `errno`, and is closed to every save
/// of this run by ``ConfigWriteBarrier``.
///
/// A file that cannot be opened, examined or read is a different case. The
/// error (`EACCES`, too many open files, an I/O error) says the file could not
/// be looked at this time, not that its bytes are unusable, and it may pass.
/// Such a file is left where it is rather than moved aside, the load reports it
/// on one `config.unreadable` line with the reason and the `errno`, and the
/// path is closed to every save of this run by ``ConfigWriteBarrier`` so the
/// defaults cannot replace bytes that were never read. The next launch tries
/// the file again.
enum ConfigFile {
    /// Why a file at the configuration path was not read.
    ///
    /// The spelling is the `reason` field of the `config.set_aside` line, so a
    /// log reader can tell a file that was too large from one that was not a
    /// file at all.
    enum Refusal: String {
        /// The file is larger than ``DotConfig/maximumFileBytes``.
        case tooLarge = "too_large"
        /// The path is not a regular file.
        case notRegular = "not_regular"
        /// The bytes are not a configuration this build can decode.
        case decodeFailed = "decode_failed"
    }

    /// Why a file at the configuration path could not be opened or read.
    ///
    /// The spelling is the `reason` field of the `config.unreadable` line.
    /// These are failures to look at the file, not verdicts on its bytes: the
    /// file is left where it is and the next launch tries it again.
    private enum ReadFailure: String {
        /// `open` failed with an `errno` other than `ENOENT`.
        case openFailed = "open_failed"
        /// `fstat` on the open descriptor failed.
        case statFailed = "stat_failed"
        /// A read on the open descriptor failed with an `errno` other than
        /// `EINTR`.
        case readFailed = "read_failed"
    }

    /// The stem of the name a refused configuration is moved to.
    static let setAsideStem = "config-unreadable"

    /// How many numbered names beside one stamp are tried before the file is
    /// left where it is.
    ///
    /// Only a file refused in the same second as an earlier refusal needs a
    /// number at all, so a handful is enough for any real launch history; the
    /// bound is what keeps the loop finite on a folder full of them.
    static let setAsideAttempts = 100

    /// Reads the configuration, or the defaults when there is none to read.
    ///
    /// A file that is missing is the first launch: the defaults apply and
    /// nothing is logged. A file that is there and cannot be used is set aside
    /// first, so the defaults never land on top of it. A file that cannot be
    /// opened, examined or read is not set aside, because the failure may pass
    /// and the file may be good: its path is closed to this run's saves
    /// instead, and the next launch tries the file again.
    ///
    /// - Parameters:
    ///   - url: the file to read.
    ///   - log: the log the refusal is written to.
    /// - Returns: the stored configuration, or the defaults.
    static func load(from url: URL, log: Log) -> DotConfig {
        guard let data = read(from: url, log: log) else { return .default }
        // A file an older build wrote is still `0644`, and it names every
        // endpoint the app talks to. Reading it is the moment to restrict it.
        SecureFile.tighten(url)
        do {
            let decoder = JSONDecoder()
            decoder.userInfo[.dotConfigLog] = log
            return try decoder.decode(DotConfig.self, from: data)
        } catch {
            log.warn("config.unreadable", [
                "path": .string(url.path),
                "error": .string(error.localizedDescription),
            ])
            setAside(url, reason: .decodeFailed, tighten: true, log: log)
            return .default
        }
    }

    /// The bytes of the configuration file, read through one descriptor.
    ///
    /// One descriptor is opened, `fstat` on it is what decides, and the bytes
    /// are read from that same descriptor: what was checked is what is read.
    /// The descriptor is opened `O_NONBLOCK | O_CLOEXEC`, so a FIFO or a device
    /// at the path answers `fstat` without waiting for a writer and nothing
    /// Dot starts inherits the descriptor. The symbolic link is followed on
    /// purpose: a configuration a person keeps in a dotfiles repository is a
    /// link, and it keeps working.
    ///
    /// `fstat` must report a regular file: anything else is set aside as
    /// `not_regular` without a byte being read. A regular file is read in
    /// chunks until end of file or until more than
    /// ``DotConfig/maximumFileBytes`` bytes have arrived, whichever comes
    /// first, so a file that grows after the check is refused as `too_large`
    /// instead of being loaded into memory.
    ///
    /// A file that cannot be opened, examined or read is not refused: the error
    /// may be transient and the file may be perfectly good, so it is left where
    /// it is. One `config.unreadable` line records the `reason` and the
    /// `errno`, and ``ConfigWriteBarrier`` closes the path to this run's saves
    /// so bytes that were never read are never replaced. The next launch tries
    /// the file again.
    ///
    /// - Parameters:
    ///   - url: the file to read.
    ///   - log: the log a refusal is written to.
    /// - Returns: the bytes, or `nil` when there is nothing this build can read.
    private static func read(from url: URL, log: Log) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            // No file at all is the first launch, not a refusal.
            let failure = errno
            guard failure != ENOENT else { return nil }
            failRead(url, reason: .openFailed, errno: failure, log: log)
            return nil
        }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0 else {
            let failure = errno
            failRead(url, reason: .statFailed, errno: failure, log: log)
            return nil
        }
        guard information.st_mode & S_IFMT == S_IFREG else {
            setAside(url, reason: .notRegular, tighten: false, log: log)
            return nil
        }
        let cap = DotConfig.maximumFileBytes
        // A file already past the ceiling when it is first looked at is
        // refused without reading any of it.
        if Int(information.st_size) > cap {
            log.warn("config.too_large", [
                "path": .string(url.path),
                "bytes": .int(Int(information.st_size)),
            ])
            setAside(url, reason: .tooLarge, tighten: true, log: log)
            return nil
        }
        var data = Data()
        data.reserveCapacity(min(Int(information.st_size), cap) + 1)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        while total <= cap {
            let wanted = min(buffer.count, cap + 1 - total)
            let got = Darwin.read(descriptor, &buffer, wanted)
            if got > 0 {
                data.append(contentsOf: buffer[0..<got])
                total += got
                continue
            }
            if got == 0 { break }
            guard errno == EINTR else {
                let failure = errno
                failRead(url, reason: .readFailed, errno: failure, log: log)
                return nil
            }
        }
        // The ceiling is checked on the bytes that actually arrived, so a file
        // that grew after `fstat` is refused rather than loaded.
        if total > cap {
            log.warn("config.too_large", [
                "path": .string(url.path),
                "bytes": .int(total),
            ])
            setAside(url, reason: .tooLarge, tighten: true, log: log)
            return nil
        }
        return data
    }

    /// Records that a file could not be opened or read, and keeps this run's
    /// saves away from it.
    ///
    /// Nothing is moved aside here: an error from `open`, `fstat` or `read`
    /// says the file could not be looked at this time, not that its bytes are
    /// unusable. A transient failure (too many open files, an I/O error, a mode
    /// being changed) would otherwise carry a good configuration out from under
    /// the person. The defaults apply for this run, every save throws
    /// ``ConfigError/fileLeftInPlace(_:)``, and the next launch tries the file.
    ///
    /// - Parameters:
    ///   - url: the configuration path.
    ///   - reason: what failed.
    ///   - failure: the `errno` the call reported.
    ///   - log: the log the line is written to.
    private static func failRead(_ url: URL, reason: ReadFailure, errno failure: Int32, log: Log) {
        log.warn("config.unreadable", [
            "path": .string(url.path),
            "reason": .string(reason.rawValue),
            "errno": .int(Int(failure)),
        ])
        ConfigWriteBarrier.close(url.path)
    }

    /// Moves a file this launch could not read to a name beside it.
    ///
    /// A rename keeps the bytes and moves the file in one step: nothing is
    /// copied, so a file past the ceiling costs no memory to preserve, and no
    /// reader can find a half-moved file. A regular file is restricted to its
    /// owner first, because what it holds is the endpoints and the microphone
    /// book. A path that is not a regular file keeps the mode it has: a link's
    /// own mode means nothing, and a folder's is not Dot's to change.
    ///
    /// A name already taken gets `-2`, `-3` and so on, so a refusal never
    /// overwrites what an earlier refusal preserved. The name is exclusive, so
    /// two launches cannot take the same one.
    ///
    /// When every name is taken, or the rename is refused, the file is left
    /// where it is, `config.set_aside_failed` records why, and
    /// ``ConfigWriteBarrier`` closes the path to this run's saves: a file that
    /// was never read is never replaced.
    ///
    /// The move is by path, after the descriptor the refusal was decided on has
    /// been closed: a file that replaces the refused one at the path in that
    /// window is what is moved, and it is moved whole, so its bytes are kept.
    ///
    /// - Parameters:
    ///   - url: the file to move.
    ///   - reason: why it was not read.
    ///   - tighten: whether the file is a regular file to restrict first.
    ///   - log: the log the move is written to.
    /// - Returns: `true` when the file was moved.
    @discardableResult
    static func setAside(_ url: URL, reason: Refusal, tighten: Bool, log: Log) -> Bool {
        if tighten { SecureFile.tighten(url) }
        let directory = url.deletingLastPathComponent()
        let stamp = utcStamp()
        var failure: Int32 = EEXIST
        for attempt in 1...setAsideAttempts {
            let name = attempt == 1
                ? "\(setAsideStem)-\(stamp).json"
                : "\(setAsideStem)-\(stamp)-\(attempt).json"
            let destination = directory.appendingPathComponent(name)
            if renamex_np(url.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                log.warn("config.set_aside", [
                    "reason": .string(reason.rawValue),
                    "file": .string(name),
                ])
                return true
            }
            failure = errno
            guard failure == EEXIST else { break }
        }
        log.warn("config.set_aside_failed", [
            "reason": .string(reason.rawValue),
            "path": .string(url.path),
            "errno": .int(Int(failure)),
            "error": .string(String(cString: strerror(failure))),
        ])
        ConfigWriteBarrier.close(url.path)
        return false
    }

    /// The current UTC time as a set-aside name writes it.
    ///
    /// `strftime` rather than a formatter: the format is fixed and has no
    /// locale, and the call is nothing next to the rename it names.
    ///
    /// - Parameter date: the moment to spell.
    /// - Returns: the time as `yyyyMMdd'T'HHmmss'Z'`.
    static func utcStamp(_ date: Date = Date()) -> String {
        var seconds = time_t(date.timeIntervalSince1970)
        var parts = tm()
        _ = gmtime_r(&seconds, &parts)
        var buffer = [CChar](repeating: 0, count: 32)
        _ = strftime(&buffer, buffer.count, "%Y%m%dT%H%M%SZ", &parts)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// The configuration files this run must not write.
///
/// A load that could not read a file and could not move it aside leaves the
/// person's bytes where they are, and every save of the run has to leave them
/// alone too: the defaults a save would write are not what the file says, and
/// replacing a file that was never read is how a configuration is lost. The set
/// is per process, which is exactly the run the file belongs to; nothing is
/// written down, so the next launch tries the file again.
enum ConfigWriteBarrier {
    /// Guards ``closedPaths``, which ``DotConfig/save(to:)`` reads from a save
    /// queue and ``ConfigFile`` writes from the launch path.
    private static let lock = NSLock()

    nonisolated(unsafe) private static var closedPaths: Set<String> = []

    /// Refuses every later write to `path` in this run.
    ///
    /// - Parameter path: the configuration path to protect.
    static func close(_ path: String) {
        lock.lock()
        closedPaths.insert(path)
        lock.unlock()
    }

    /// Whether a write to `path` is refused.
    ///
    /// - Parameter path: the configuration path to ask about.
    static func isClosed(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return closedPaths.contains(path)
    }
}
