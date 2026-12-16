import AppKit
import SwiftUI
import XCTest
@testable import Dot

/// Contact sheets and 60 fps clips of each row icon's story, for review.
///
/// Skipped unless `DOT_ICON_STORY_DIR` names a directory. Each icon gets a
/// sheet at 2x and one at 1x: the sheet's frames at their true pixel size
/// across the top, then the rest frame, eight evenly spaced frames and the
/// story's beat boundaries magnified with nearest-neighbour sampling, so a
/// pixel of the render is a square on the sheet. The layout box is shaded
/// and the canvas margin around it is the page's paper, so a part that
/// leaves the canvas would show cut at the sheet cell's edge. The clip is
/// the story at 60 fps with 200 ms of rest before it and 300 ms after, each
/// frame drawn offscreen from the timeline's pose at that instant, so no
/// animation or display link is involved.
@MainActor
final class AboutRowIconStoryEvidenceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    private static var directory: URL? {
        guard let path = ProcessInfo.processInfo.environment["DOT_ICON_STORY_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The beat boundaries of each story, in ms after the dwell.
    static let beats: [AboutRowIcon: [Double]] = [
        .globe: [70, 140, 470, 800, 940, 1_080],
        .code: [190, 415, 680, 690, 725, 800, 830, 1_080],
        .issue: [80, 160, 240, 280, 340, 400, 450, 487, 508, 600, 648, 746, 820, 1_100],
        .support: [180, 300, 380, 440, 520, 600, 660, 825, 866, 1_120],
        .licence: [130, 310, 490, 550, 705, 885, 945, 960, 1_080],
        .welcome: [100, 240, 350, 490, 620, 760, 910, 1_020],
        .log: [120, 240, 455, 540, 650, 760, 980, 1_140],
    ]

    private static let paper = Color(.sRGB, red: 0.973, green: 0.957, blue: 0.929)
    private static let shade = Color(.sRGB, red: 0.925, green: 0.902, blue: 0.862)
    private static let ink = Color(.sRGB, red: 0.290, green: 0.271, blue: 0.247)

    func testTheStoriesRenderToSheetsAndClips() throws {
        guard let directory = Self.directory else { throw XCTSkip("DOT_ICON_STORY_DIR is not set") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for icon in AboutRowIcon.allCases {
            try writeSheet(icon, scale: 2, magnify: 4, to: directory)
            try writeSheet(icon, scale: 1, magnify: 8, to: directory)
            try writeClip(icon, to: directory)
        }
    }

    /// The icon's canvas at `pose`: the parts in the row's ink, the layout
    /// box shaded and the margin around it.
    private func frame(_ icon: AboutRowIcon, pose: AboutIconPose, scale: CGFloat) throws -> CGImage {
        let view = AboutRowIconLeaf.posed(icon, pose: pose)
            .font(DotType.font(16, .medium))
            .foregroundStyle(Self.ink)
            .background(Self.shade)
            .padding(icon.canvasMargin)
            .background(Self.paper)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return try XCTUnwrap(renderer.cgImage, "\(icon.symbol) frame did not render")
    }

    private struct Cell {
        let label: String
        let image: CGImage
    }

    private func writeSheet(_ icon: AboutRowIcon, scale: CGFloat, magnify: CGFloat, to directory: URL) throws {
        let duration = icon.storyDuration
        var even = [Cell(label: "rest", image: try frame(icon, pose: .rest, scale: scale))]
        for step in 1...8 {
            let time = (duration * Double(step) / 9).rounded()
            even.append(Cell(label: "\(Int(time)) ms", image: try frame(icon, pose: icon.story(at: time).pose, scale: scale)))
        }
        var beats: [Cell] = []
        for time in Self.beats[icon] ?? [] {
            beats.append(Cell(label: "\(Int(time)) ms", image: try frame(icon, pose: icon.story(at: time).pose, scale: scale)))
        }
        let size = CGSize(width: CGFloat(even[0].image.width), height: CGFloat(even[0].image.height))
        let all = even + beats
        let sheet = VStack(alignment: .leading, spacing: 8) {
            Text("\(icon.symbol)    \(Int(scale))x render shown \(Int(magnify))x    story \(Int(duration)) ms after the 120 ms dwell")
                .font(.system(size: 13, weight: .semibold))
            Text("the frames below, in order, at true pixel size").font(.system(size: 10))
            HStack(spacing: 4) {
                ForEach(all.indices, id: \.self) { index in
                    Image(decorative: all[index].image, scale: 1).interpolation(.none)
                }
            }
            Text("rest and eight evenly spaced frames").font(.system(size: 10))
            strip(even, size: size, magnify: magnify)
            Text("beat boundaries").font(.system(size: 10))
            strip(beats, size: size, magnify: magnify)
        }
        .foregroundStyle(Color.black)
        .padding(12)
        .background(Color.white)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 1
        try write(try XCTUnwrap(renderer.cgImage), to: directory.appendingPathComponent("\(icon)-\(Int(scale))x.png"))
    }

    private func strip(_ cells: [Cell], size: CGSize, magnify: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(cells.indices, id: \.self) { index in
                VStack(spacing: 3) {
                    Image(decorative: cells[index].image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: size.width * magnify, height: size.height * magnify)
                    Text(cells[index].label).font(.system(size: 11, weight: .medium).monospacedDigit())
                }
            }
        }
    }

    /// The story at 60 fps: each frame at 2x shown 4x, with the true-size
    /// frame beside it and the time since the dwell ended.
    private func writeClip(_ icon: AboutRowIcon, to directory: URL) throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else {
            return XCTFail("ffmpeg is not at \(ffmpeg)")
        }
        let frames = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-icon-story-\(icon)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: frames) }
        let lead = 200.0
        let trail = 300.0
        let count = Int(((lead + icon.storyDuration + trail) * 60 / 1_000).rounded(.up))
        var timeline = AboutIconTimeline(icon: icon)
        timeline.enter(at: 0, allowed: true)
        timeline.begin(at: AboutIconTimeline.dwell, allowed: true)
        let magnify: CGFloat = 4
        for index in 0..<count {
            let time = Double(index) * 1_000 / 60 - lead
            let image = try frame(icon, pose: timeline.pose(at: AboutIconTimeline.dwell + time), scale: 2)
            let size = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
            let width = (size.width * magnify + size.width + 3 * 12) / 2
            let height = (size.height * magnify + 2 * 12 + 18) / 2
            let label = time < 0 ? "rest" : String(format: "%.0f ms", time)
            let view = HStack(alignment: .top, spacing: 12) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: size.width * magnify, height: size.height * magnify)
                VStack(alignment: .leading, spacing: 6) {
                    Image(decorative: image, scale: 1).interpolation(.none)
                    Text(label).font(.system(size: 12, weight: .medium).monospacedDigit())
                }
            }
            .foregroundStyle(Color.black)
            .padding(12)
            .frame(width: width.rounded(.up) * 2, height: height.rounded(.up) * 2, alignment: .topLeading)
            .background(Color.white)
            .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            try write(try XCTUnwrap(renderer.cgImage), to: frames.appendingPathComponent(String(format: "frame-%04d.png", index)))
        }
        let output = directory.appendingPathComponent("\(icon).mp4")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-y", "-loglevel", "error", "-framerate", "60",
            "-i", frames.appendingPathComponent("frame-%04d.png").path,
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18", output.path,
        ]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "ffmpeg failed for \(icon.symbol)")
        print("ICON-STORY-CLIP \(icon.symbol) \(count) frames -> \(output.path)")
    }

    private func write(_ image: CGImage, to url: URL) throws {
        let bitmap = NSBitmapImageRep(cgImage: image)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }
}
