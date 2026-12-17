import CoreGraphics
import DotCore
import XCTest
@testable import Dot

/// Renders and measures the shipped Wave row on the delivery cases the evidence
/// asks for.
///
/// The tests skip unless `WAVE_DYNAMICS_EVIDENCE_OUT` names the directory the
/// frames and measurements go into. They drive the real `VisualizerFrameProducer`
/// over the real tap measurement of the speech take and of the test tones, so
/// every number and every pixel comes from the code the app draws with.
@MainActor
final class WaveDynamicsEvidenceTests: XCTestCase {
    /// The six frames the contact, glass and stress sheets show, on the 60 Hz
    /// tick grid: half a second in and then across the take's phrases.
    static let moments = [30, 180, 330, 540, 840, 1440]

    // MARK: - Speech

    func testSpeechEvidence() throws {
        let output = try Self.outputDirectory()
        let decoded = try WaveDynamicsFixture.decodeSpeech()
        let speech48 = try WaveDynamicsFixture.resampled(
            decoded.samples,
            from: decoded.sampleRate,
            to: 48_000
        )
        let speech16 = try WaveDynamicsFixture.resampled(
            decoded.samples,
            from: decoded.sampleRate,
            to: 16_000
        )
        let quiet = WaveDynamicsFixture.gained(speech48, decibels: -12)
        let loud = WaveDynamicsFixture.gained(speech48, decibels: 12)

        _ = try runSpeechCase(
            name: "speech-48k1024",
            audio: speech48,
            sampleRate: 48_000,
            blockFrames: 1024,
            gainDB: 0,
            referenceAudio: speech48,
            referenceRate: 48_000,
            renderAll: false,
            renderMoments: true,
            renderGlass: false,
            output: output
        )
        _ = try runSpeechCase(
            name: "speech-16k1024",
            audio: speech16,
            sampleRate: 16_000,
            blockFrames: 1024,
            gainDB: 0,
            referenceAudio: speech16,
            referenceRate: 16_000,
            renderAll: false,
            renderMoments: true,
            renderGlass: false,
            output: output
        )
        _ = try runSpeechCase(
            name: "speech-48k4800",
            audio: speech48,
            sampleRate: 48_000,
            blockFrames: 4800,
            gainDB: 0,
            referenceAudio: speech48,
            referenceRate: 48_000,
            renderAll: false,
            renderMoments: true,
            renderGlass: false,
            output: output
        )
        _ = try runSpeechCase(
            name: "speech-48k1024-minus12",
            audio: quiet,
            sampleRate: 48_000,
            blockFrames: 1024,
            gainDB: -12,
            referenceAudio: speech48,
            referenceRate: 48_000,
            renderAll: false,
            renderMoments: true,
            renderGlass: false,
            output: output
        )
        _ = try runSpeechCase(
            name: "speech-48k1024-plus12",
            audio: loud,
            sampleRate: 48_000,
            blockFrames: 1024,
            gainDB: 12,
            referenceAudio: speech48,
            referenceRate: 48_000,
            renderAll: false,
            renderMoments: true,
            renderGlass: false,
            output: output
        )
    }

    /// The per-mic map: three simulated inputs on the 48 kHz / 1024 take, each
    /// calibrated by what the app's own calibration code learns from a take at
    /// that gain. The same three gains without a calibration are the three
    /// `speech-48k1024` cases above (`L_s` nil, the first take on a new mic).
    func testPerMicMapEvidence() throws {
        let output = try Self.outputDirectory()
        let decoded = try WaveDynamicsFixture.decodeSpeech()
        let speech48 = try WaveDynamicsFixture.resampled(
            decoded.samples,
            from: decoded.sampleRate,
            to: 48_000
        )
        let gains: [(name: String, gain: Double)] = [
            ("speech-48k1024-minus12-learned", -12),
            ("speech-48k1024-learned", 0),
            ("speech-48k1024-plus12-learned", 12)
        ]
        for entry in gains {
            let audio = WaveDynamicsFixture.gained(speech48, decibels: entry.gain)
            let learned = try WaveDynamicsFixture.learnedCalibration(
                audio: audio,
                sampleRate: 48_000,
                blockFrames: 1024
            )
            let map = WaveDynamicsFixture.mapSummary(
                calibration: learned.calibration,
                takeFloorDBFS: learned.observation.noiseFloorDBFS
            )
            print(String(
                format: "WAVE-MAP %@ gain %+d samples %d peak %.3f observe floor %.3f peak %.3f speech %@ -> entry floor %.3f peak %.3f speech %@ B %.3f T %.3f S %.3f",
                entry.name, Int(entry.gain), learned.samples, learned.peakDBFS,
                learned.observation.noiseFloorDBFS,
                learned.observation.peakDBFS,
                learned.observation.speechDBFS.map { String(format: "%.3f", $0) } ?? "nil",
                learned.calibration.noiseFloorDBFS,
                learned.calibration.peakDBFS,
                learned.calibration.speechDBFS.map { String(format: "%.3f", $0) } ?? "nil",
                map.windowBottomDBFS,
                map.topDBFS ?? .nan,
                map.spanDB
            ))
            _ = try runSpeechCase(
                name: entry.name,
                audio: audio,
                sampleRate: 48_000,
                blockFrames: 1024,
                gainDB: entry.gain,
                referenceAudio: speech48,
                referenceRate: 48_000,
                calibration: learned.calibration,
                map: map,
                renderAll: entry.gain == 0,
                renderMoments: true,
                renderGlass: entry.gain == 0,
                output: output
            )
        }
    }

    @discardableResult
    private func runSpeechCase(
        name: String,
        audio: [Float],
        sampleRate: Double,
        blockFrames: Int,
        gainDB: Double,
        referenceAudio: [Float],
        referenceRate: Double,
        calibration: MicrophoneCalibration? = nil,
        map: WaveMapSummary? = nil,
        renderAll: Bool,
        renderMoments: Bool,
        renderGlass: Bool,
        output: URL
    ) throws -> WaveCaseResult {
        let simulation = WaveTakeSimulation(
            audio: audio,
            sampleRate: sampleRate,
            blockFrames: blockFrames,
            calibration: calibration
        )
        let summary = map ?? WaveDynamicsFixture.mapSummary(calibration: calibration)
        let collector = WaveCaseCollector(ticks: simulation.frames)
        let renderer = WaveStripRenderer()
        let frames = output.appendingPathComponent("frames", isDirectory: true)
        let blackDir = frames.appendingPathComponent(name, isDirectory: true)
        let glassDir = frames.appendingPathComponent("glass-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: blackDir, withIntermediateDirectories: true)
        if renderGlass {
            try FileManager.default.createDirectory(at: glassDir, withIntermediateDirectories: true)
        }
        let moments = Set(Self.moments)
        var rendered = 0
        let outcome = try simulation.run { frameIndex, frame in
            collector.observe(frameIndex: frameIndex, frame: frame)
            let black = renderAll || (renderMoments && moments.contains(frameIndex))
            guard black || (renderGlass && moments.contains(frameIndex)) else { return }
            if black {
                try self.writePNG(
                    frame,
                    material: .black,
                    to: blackDir.appendingPathComponent("\(frameIndex).png"),
                    renderer: renderer
                )
                rendered += 1
            }
            if renderGlass, moments.contains(frameIndex) {
                try self.writePNG(
                    frame,
                    material: .glass,
                    to: glassDir.appendingPathComponent("\(frameIndex).png"),
                    renderer: renderer
                )
            }
        }
        let reference = WaveDynamicsFixture.referenceBins(
            referenceAudio,
            sampleRate: referenceRate,
            count: outcome.completedBins
        )
        let result = collector.result(
            name: name,
            sampleRate: sampleRate,
            blockFrames: blockFrames,
            gainDB: gainDB,
            completedBins: outcome.completedBins,
            referenceDBFS: reference.decibels,
            measuredDBFS: outcome.measuredDBFS,
            silent: reference.silent,
            map: summary
        )
        XCTAssertEqual(
            try XCTUnwrap(outcome.mapBottomDBFS),
            summary.windowBottomDBFS,
            accuracy: 1e-9,
            "\(name): the frames did not carry the map bottom the test resolved"
        )
        XCTAssertEqual(
            try XCTUnwrap(outcome.mapSpanDB),
            summary.spanDB,
            accuracy: 1e-9,
            "\(name): the frames did not carry the map span the test resolved"
        )
        try WaveDynamicsEvidenceJSON.write(
            WaveDynamicsEvidenceJSON.object(for: result),
            to: output.appendingPathComponent("json/\(name).json")
        )
        let marks = result.marks["V3"]?.height.count ?? 0
        print("WAVE-EVIDENCE \(name) frames \(outcome.frames) blocks \(outcome.blocksDelivered) bins \(outcome.completedBins) marks \(marks) rendered \(rendered)")
        return result
    }

    // MARK: - Steady tone

    func testSteadyTone() throws {
        let output = try Self.outputDirectory()
        let cases: [(name: String, rate: Double, blockFrames: Int)] = [
            ("tone-steady-48k1024", 48_000, 1024),
            ("tone-steady-16k1024", 16_000, 1024),
            ("tone-steady-48k4800", 48_000, 4800)
        ]
        var report: [String: Any] = [
            "rmsDBFS": -30,
            "frequency": 1000,
            "seconds": 2.6,
            "marksRead": [16, 38]
        ]
        for entry in cases {
            let audio = WaveDynamicsFixture.steadyTone(
                sampleRate: entry.rate,
                seconds: 2.6,
                rmsDBFS: -30
            )
            let simulation = WaveTakeSimulation(
                audio: audio,
                sampleRate: entry.rate,
                blockFrames: entry.blockFrames
            )
            let collector = WaveCaseCollector(ticks: simulation.frames)
            let outcome = try simulation.run { frameIndex, frame in
                collector.observe(frameIndex: frameIndex, frame: frame)
            }
            let reference = WaveDynamicsFixture.referenceBins(
                audio,
                sampleRate: entry.rate,
                count: outcome.completedBins
            )
            let result = collector.result(
                name: entry.name,
                sampleRate: entry.rate,
                blockFrames: entry.blockFrames,
                gainDB: 0,
                completedBins: outcome.completedBins,
                referenceDBFS: reference.decibels,
                measuredDBFS: outcome.measuredDBFS,
                silent: reference.silent
            )
            let heights = result.marks["V3"]?.height ?? []
            XCTAssertGreaterThan(heights.count, 38, "\(entry.name): \(heights.count) marks")
            let read = Array(heights[16..<min(39, heights.count)])
            var maxDelta = 0.0
            if read.count > 1 {
                for index in 1..<read.count {
                    maxDelta = max(maxDelta, abs(read[index] - read[index - 1]))
                }
            }
            print(String(format: "WAVE-TONE %@ maxDelta %.6f", entry.name, maxDelta))
            XCTAssertLessThan(
                maxDelta,
                0.1,
                "\(entry.name) steady-tone mark drift \(maxDelta) pt"
            )
            report[entry.name] = [
                "sampleRate": entry.rate,
                "blockFrames": entry.blockFrames,
                "marks": ["V3": ["height": read, "maxDelta": maxDelta]]
            ]
        }
        try WaveDynamicsEvidenceJSON.write(report, to: output.appendingPathComponent("json/tone-steady.json"))
    }

    // MARK: - Amplitude-modulated tone

    func testAmTonePattern() throws {
        let output = try Self.outputDirectory()
        let rate = 48_000.0
        let tone = WaveDynamicsFixture.amplitudeModulatedTone(
            sampleRate: rate,
            seconds: 1.5,
            peakRMSDBFS: -24
        )
        let audio = tone + [Float](repeating: 0, count: Int(rate * 0.2))
        let simulation = WaveTakeSimulation(audio: audio, sampleRate: rate, blockFrames: 1024)
        let collector = WaveCaseCollector(ticks: simulation.frames)
        let renderer = WaveStripRenderer()
        let dir = output.appendingPathComponent("frames/tone-am", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var rendered = 0
        let outcome = try simulation.run { frameIndex, frame in
            collector.observe(frameIndex: frameIndex, frame: frame)
            try self.writePNG(
                frame,
                material: .black,
                to: dir.appendingPathComponent("\(frameIndex).png"),
                renderer: renderer
            )
            rendered += 1
        }
        let reference = WaveDynamicsFixture.referenceBins(
            audio,
            sampleRate: rate,
            count: outcome.completedBins
        )
        let result = collector.result(
            name: "tone-am",
            sampleRate: rate,
            blockFrames: 1024,
            gainDB: 0,
            completedBins: outcome.completedBins,
            referenceDBFS: reference.decibels,
            measuredDBFS: outcome.measuredDBFS,
            silent: reference.silent
        )
        try WaveDynamicsEvidenceJSON.write(
            WaveDynamicsEvidenceJSON.object(for: result),
            to: output.appendingPathComponent("json/tone-am.json")
        )
        print("WAVE-EVIDENCE tone-am frames \(outcome.frames) bins \(outcome.completedBins) rendered \(rendered)")
    }

    // MARK: - Helpers

    private static func outputDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["WAVE_DYNAMICS_EVIDENCE_OUT"] else {
            throw XCTSkip("set WAVE_DYNAMICS_EVIDENCE_OUT to write the Wave dynamics evidence")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    private func writePNG(
        _ frame: VisualizerFrame,
        material: HUDMaterial,
        to url: URL,
        renderer: WaveStripRenderer
    ) throws {
        guard let data = renderer.png(frame, material: material) else {
            throw NSError(
                domain: "WaveDynamicsEvidenceTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "the strip renderer produced no PNG"]
            )
        }
        try data.write(to: url)
    }
}
