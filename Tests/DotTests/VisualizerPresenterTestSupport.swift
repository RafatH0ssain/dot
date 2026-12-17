import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// A voice that is a fixed function of time, so the main thread and the
/// visualizer's thread can be fed the same reading for the same moment.
enum ScriptedVoice {
    static func reading(at time: Double) -> VisualizerAudioReading {
        let level = 0.02 + 0.30 * (0.5 + 0.5 * sin(2 * .pi * 2.3 * time))
            * (0.6 + 0.4 * sin(2 * .pi * 0.37 * time + 1.1))
        func band(_ frequency: Double, _ offset: Double) -> Double {
            0.05 + 0.6 * (0.5 + 0.5 * sin(2 * .pi * frequency * time + offset))
        }
        return VisualizerAudioReading(
            level: level,
            spectrum: AudioSpectrumFrame(bands: (
                band(1.7, 0.0),
                band(2.9, 0.7),
                band(0.8, 1.9),
                band(3.6, 2.4),
                band(1.2, 3.3)
            ))
        )
    }

    /// Reads the voice at the media clock's current time.
    static let liveReader = VisualizerAudioReader {
        reading(at: CACurrentMediaTime())
    }
}

/// What a delivered frame carried, without its pixels.
struct DeliveredFrameRecord: Sendable {
    let timestamp: CFTimeInterval
    let generation: Int
    let epoch: Int
    let level: Double
    let width: Int
    let height: Int
    let scale: CGFloat
}

/// Collects the frames the visualizer's thread delivers on the timer clock.
final class DeliveredFrameCollector: Sendable {
    private let frames = OSAllocatedUnfairLock(initialState: [DeliveredFrameRecord]())

    var delivery: @Sendable (VisualizerDeliveredFrame) -> Void {
        { [frames] delivered in
            let record = DeliveredFrameRecord(
                timestamp: delivered.timestamp,
                generation: delivered.generation,
                epoch: delivered.epoch,
                level: delivered.frame.level,
                width: delivered.geometry.width,
                height: delivered.geometry.height,
                scale: delivered.geometry.scale
            )
            frames.withLock { $0.append(record) }
        }
    }

    var all: [DeliveredFrameRecord] {
        frames.withLock { $0 }
    }

    var count: Int {
        frames.withLock { $0.count }
    }
}

/// The fields of two frames that differ, compared bit for bit.
///
/// `VisualizerFrame` is not `Equatable`, and the equality of
/// `AudioSpectrumFrame` leaves out the sample stamp a style finds a
/// measurement by, so this compares every stored field itself.
func visualizerFrameDifferences(_ lhs: VisualizerFrame, _ rhs: VisualizerFrame) -> [String] {
    func same(_ a: Double, _ b: Double) -> Bool { a.bitPattern == b.bitPattern }
    func same(_ a: [Double], _ b: [Double]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
    }
    func same(_ a: AudioSpectrumFrame, _ b: AudioSpectrumFrame) -> Bool {
        same(a.bands.0, b.bands.0) && same(a.bands.1, b.bands.1) && same(a.bands.2, b.bands.2)
            && same(a.bands.3, b.bands.3) && same(a.bands.4, b.bands.4) && a.sample == b.sample
    }
    var differences: [String] = []
    if lhs.visualizer != rhs.visualizer { differences.append("visualizer") }
    if lhs.material != rhs.material { differences.append("material") }
    if !same(lhs.history, rhs.history) { differences.append("history") }
    if lhs.spectrumHistory.count != rhs.spectrumHistory.count
        || !zip(lhs.spectrumHistory, rhs.spectrumHistory).allSatisfy({ same($0, $1) }) {
        differences.append("spectrumHistory")
    }
    if !same(lhs.time, rhs.time) { differences.append("time") }
    if !same(lhs.level, rhs.level) { differences.append("level") }
    if !same(lhs.phase, rhs.phase) { differences.append("phase") }
    if !same(lhs.pulse, rhs.pulse) { differences.append("pulse") }
    if !same(lhs.ceiling, rhs.ceiling) { differences.append("ceiling") }
    if !same(lhs.speechTop, rhs.speechTop) { differences.append("speechTop") }
    if !same(lhs.speechTops, rhs.speechTops) { differences.append("speechTops") }
    if lhs.writtenSamples != rhs.writtenSamples { differences.append("writtenSamples") }
    if !same(lhs.windowSpanDB, rhs.windowSpanDB) { differences.append("windowSpanDB") }
    if !same(lhs.reveal, rhs.reveal) { differences.append("reveal") }
    if lhs.reduceMotion != rhs.reduceMotion { differences.append("reduceMotion") }
    if lhs.highlight != rhs.highlight { differences.append("highlight") }
    if !same(lhs.glassRingLift, rhs.glassRingLift) { differences.append("glassRingLift") }
    if !same(lhs.glassRingInkGain, rhs.glassRingInkGain) { differences.append("glassRingInkGain") }
    switch (lhs.wave, rhs.wave) {
    case (nil, nil):
        break
    case let (left?, right?):
        if !same(left.shares, right.shares) || !same(left.ready, right.ready) {
            differences.append("waveSeries")
        }
        if !same(left.mapBottomDBFS, right.mapBottomDBFS) { differences.append("waveMapBottom") }
        if !same(left.mapSpanDB, right.mapSpanDB) { differences.append("waveMapSpan") }
    default:
        differences.append("wave")
    }
    return differences
}

/// A layer that hands the store Core Animation gives it to the live
/// visualizer layer's own drawing and keeps the bytes it ends with.
final class StoreCaptureLayer: CALayer {
    let live = LiveVisualizerLayer()
    var pixels: [UInt8] = []
    var storeWidth = 0
    var storeHeight = 0
    var storeColorSpace: String?
    var storeBitmapInfo: UInt32 = 0
    var storeTransform: CGAffineTransform = .identity

    override init() {
        super.init()
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func draw(in ctx: CGContext) {
        storeWidth = ctx.width
        storeHeight = ctx.height
        storeColorSpace = ctx.colorSpace?.name as String?
        storeBitmapInfo = ctx.bitmapInfo.rawValue
        storeTransform = ctx.ctm
        live.draw(in: ctx)
        guard let data = ctx.data else {
            pixels = []
            return
        }
        let rowBytes = ctx.width * 4
        var copy = [UInt8](repeating: 0, count: rowBytes * ctx.height)
        let source = data.assumingMemoryBound(to: UInt8.self)
        copy.withUnsafeMutableBufferPointer { destination in
            guard let base = destination.baseAddress else { return }
            for row in 0..<ctx.height {
                memcpy(base + row * rowBytes, source + row * ctx.bytesPerRow, rowBytes)
            }
        }
        pixels = copy
    }
}

/// Points the shared log at a temporary directory, never at the user's real
/// `~/Library/Logs/Dot/Dot.log`.
final class TemporaryLog {
    let directory: URL
    var url: URL { directory.appendingPathComponent(Log.fileName) }

    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-visualizer-presenter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(Log.shared.openFile(at: url))
    }

    /// The lines of one event written so far.
    func lines(_ event: String) throws -> [[String: Any]] {
        Log.shared.flush()
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { $0["event"] as? String == event }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Runs the main run loop until a condition holds or the time is up.
@MainActor
@discardableResult
func spinMainRunLoop(upTo seconds: TimeInterval, until condition: () -> Bool = { false }) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
    return condition()
}

/// The Metal device the presenter tests draw with, or `nil` where there is
/// none, as on a CI runner without a usable GPU.
///
/// `DOT_TEST_NO_METAL=1` makes it `nil` on any machine, so the tests' path
/// without a device can be run where one exists.
func presenterTestDevice() -> (any MTLDevice)? {
    #if DEBUG
    if ProcessInfo.processInfo.environment["DOT_TEST_NO_METAL"] == "1" { return nil }
    #endif
    return MTLCreateSystemDefaultDevice()
}

/// The Metal device for a test that cannot run without one; skips the test
/// where there is none.
func requirePresenterTestDevice() throws -> any MTLDevice {
    let device = presenterTestDevice()
    try XCTSkipUnless(device != nil, "no Metal device")
    return device!
}
