import CoreGraphics
import DotCore
import XCTest
@testable import Dot

/// Pixel identity of every visualizer the Wave dynamics work must not touch.
///
/// The test renders the five visualizers at three fixed frames into the exact
/// backing store the live layer draws into. Run once on the base commit with
/// `WAVE_DYNAMICS_IDENTITY_MODE=baseline` to write the reference pixels, then
/// with `=verify` after the change: every byte of the other four visualizers
/// has to be the same. The Wave is drawn on the new row and its difference
/// from the origin/main frames is printed, not asserted on.
///
/// Set `WAVE_DYNAMICS_IDENTITY_DIR` to the directory that holds the baseline.
final class WaveDynamicsIdentityTests: XCTestCase {
    private static let size = CGSize(width: 323.5, height: 26)
    private static let scale: CGFloat = 2
    private static let times: [Double] = [4.5, 9.25, 14.0]
    private static let phases: [Double] = [0.0, 0.4, 0.8]
    /// The four visualizers whose pixels must not move.
    private static let untouched: [HUDVisualizer] = [.filament, .silk, .matrix, .haloEdge]
    /// The Wave, whose new row is expected to differ and is reported only.
    private static let changed: HUDVisualizer = .stretch

    func testTheOtherVisualizersPixelsMatchTheBaseline() throws {
        guard let directory = ProcessInfo.processInfo.environment["WAVE_DYNAMICS_IDENTITY_DIR"] else {
            throw XCTSkip("set WAVE_DYNAMICS_IDENTITY_DIR to the baseline directory")
        }
        let mode = ProcessInfo.processInfo.environment["WAVE_DYNAMICS_IDENTITY_MODE"] ?? "verify"
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let geometry = VisualizerRasterGeometry(size: Self.size, scale: Self.scale)

        for visualizer in Self.untouched {
            for (index, time) in Self.times.enumerated() {
                let frame = Self.fixedFrame(
                    visualizer: visualizer,
                    time: time,
                    phase: Self.phases[index]
                )
                let name = "\(visualizer.rawValue)-\(index)"
                let pixels = try Self.render(frame, geometry: geometry)
                let binaryURL = root.appendingPathComponent(name + ".bin")
                let pngURL = root.appendingPathComponent(name + ".png")
                if mode == "baseline" {
                    try pixels.raw.write(to: binaryURL)
                    try pixels.png.write(to: pngURL)
                } else {
                    let expected = try Data(contentsOf: binaryURL)
                    XCTAssertEqual(pixels.raw.count, expected.count, "\(name): pixel size changed")
                    if pixels.raw != expected {
                        let differing = zip(pixels.raw, expected).filter { $0 != $1 }.count
                        XCTFail("\(name): \(differing) bytes changed")
                    }
                }
            }
        }

        // The Wave draws on the new row, so its frames are reported against
        // the origin/main baseline rather than held to it.
        guard mode != "baseline" else { return }
        for (index, time) in Self.times.enumerated() {
            let frame = Self.fixedFrame(
                visualizer: Self.changed,
                time: time,
                phase: Self.phases[index]
            )
            let name = "\(Self.changed.rawValue)-\(index)"
            let binaryURL = root.appendingPathComponent(name + ".bin")
            let pixels = try Self.render(frame, geometry: geometry)
            guard let expected = try? Data(contentsOf: binaryURL) else { continue }
            let differing = zip(pixels.raw, expected).filter { $0 != $1 }.count
            print("WAVE-IDENTITY \(name) baselineBytes \(expected.count) candidateBytes \(pixels.raw.count) differingBytes \(differing)")
        }
    }

    /// The raw backing store and PNG bytes of one frame drawn into a fresh
    /// context, as the live layer's rasterizer draws it.
    private static func render(
        _ frame: VisualizerFrame,
        geometry: VisualizerRasterGeometry
    ) throws -> (raw: Data, png: Data) {
        let rasterizer = VisualizerRasterizer()
        let context = try XCTUnwrap(VisualizerRasterizer.makeContext(data: nil, geometry: geometry))
        rasterizer.render(frame, into: context, geometry: geometry)
        let raw = try XCTUnwrap(context.data).withMemoryRebound(
            to: UInt8.self,
            capacity: geometry.bytesPerRow * geometry.height
        ) { pointer in
            Data(bytes: pointer, count: geometry.bytesPerRow * geometry.height)
        }
        let image = try XCTUnwrap(context.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        return (raw, png)
    }

    /// Three deterministic frames with the fields every style reads.
    private static func fixedFrame(visualizer: HUDVisualizer, time: Double, phase: Double) -> VisualizerFrame {
        let length = VoiceMeter.historyLength
        let tick = Int((time * 60).rounded(.down)) + 1
        var history = [Double](repeating: 0, count: length)
        var speechTops = [Double](repeating: VoiceMeter.defaultSpeechTop, count: length)
        var spectrum = [AudioSpectrumFrame](repeating: .zero, count: length)
        for index in 0..<length {
            let x = Double(index) / Double(length)
            let envelope = 0.5
                + 0.42 * sin(2 * .pi * (2.1 * x + time * 0.37))
                * (0.55 + 0.45 * cos(2 * .pi * (5 * x - time * 0.11)))
            history[index] = min(1, max(0, envelope))
            speechTops[index] = 0.30 + 0.4 * x
            func band(_ frequency: Double, _ offset: Double) -> Double {
                0.05 + 0.85 * (0.5 + 0.5 * sin(2 * .pi * frequency * x + offset + time * 0.23))
            }
            spectrum[index] = AudioSpectrumFrame(
                bands: (
                    band(1.1, 0.2),
                    band(1.9, 1.3),
                    band(0.7, 2.4),
                    band(2.7, 0.4),
                    band(1.4, 3.1)
                ),
                sample: tick - (length - 1 - index)
            )
        }
        return VisualizerFrame(
            visualizer: visualizer,
            material: .black,
            history: history,
            spectrumHistory: spectrum,
            time: time,
            level: 0.42,
            phase: phase,
            pulse: 0.3,
            ceiling: 0.81,
            speechTop: 0.45,
            speechTops: speechTops,
            writtenSamples: tick + 1,
            windowSpanDB: 58,
            reveal: 1,
            reduceMotion: false,
            highlight: true
        )
    }
}
