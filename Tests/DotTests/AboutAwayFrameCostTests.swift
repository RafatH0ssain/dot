import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import Dot

private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

/// Main-thread allocations made while the hook is installed.
nonisolated(unsafe) private var awayAllocations: UInt64 = 0

/// The matrix leaf's Canvas draws seen since the counter was reset.
nonisolated(unsafe) private var awayCanvasDraws = 0

/// Counts only allocations, and only on the main thread, so a background
/// thread's work cannot move a frame's number.
private let awayAllocationHook: MallocLogger = { type, _, _, _, _, _ in
    if type & 0x2 != 0, pthread_main_np() != 0 { awayAllocations &+= 1 }
}

/// The cost of one frame with the companion away from its corner, counted in
/// retired instructions and main-thread allocations instead of wall-clock
/// time, so a busy host cannot move the number.
///
/// The scenario is the plate's own matrix path at 2x: a pointer crossing the
/// plate, the dot away from its corner and following it, so the dot moves,
/// stretches along its velocity and its spring has not settled. The harness is
/// a measurement, not a gate: it skips unless `DOT_ABOUT_AWAY_COST` names the
/// build being measured, and prints one `AWAY-COST` line per run.
@MainActor
final class AboutAwayFrameCostTests: XCTestCase {
    private let size = CGSize(width: 565, height: 380)
    private let plate = CGSize(width: 565, height: 136)
    private let warmupFrames = 60
    private let countedFrames = 600

    func testTheAwayFrameCost() throws {
        guard let label = ProcessInfo.processInfo.environment["DOT_ABOUT_AWAY_COST"] else {
            throw XCTSkip("set DOT_ABOUT_AWAY_COST to measure an away frame")
        }
        FontFixture.register()
        let symbol = try XCTUnwrap(
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger"),
            "the allocator's logging hook is not exported"
        )
        let slot = symbol.assumingMemoryBound(to: Optional<MallocLogger>.self)
        let previous = slot.pointee
        slot.pointee = awayAllocationHook
        defer { slot.pointee = previous }

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * 2,
            pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), "no bitmap")
        bitmap.size = size

        let home = AboutMotion.Plate.discCentre(plateSize: plate)
        var clock = AboutMotionClock()
        var companion: AboutCompanionTimeline?
        var instructions: [Double] = []
        var allocations: [Double] = []
        var stretches: [Double] = []
        var draws = 0
        var away = 0
        var stretched = 0
        let hosting = NSHostingView(rootView: rootView(clock: clock, time: 0))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.layoutSubtreeIfNeeded()
        for _ in 0..<3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            hosting.layoutSubtreeIfNeeded()
        }
        let total = warmupFrames + countedFrames
        for frame in 0..<total {
            let time = Double(frame) / 60.0 * 1000.0
            let t = Double(frame) / 60.0
            let target = CGPoint(
                x: 282.5 + 200 * sin(t * 4.0),
                y: 60 + 22 * sin(t * 5.3)
            )
            if clock.pointer == nil {
                clock.pointer = AboutPointerTimeline(point: target, at: time)
            } else {
                clock.pointer?.retarget(to: target, at: time)
            }
            if companion == nil {
                companion = AboutCompanionTimeline(home: home, toward: target, at: time)
            } else {
                companion?.follow(target, at: time)
            }
            clock.companion = companion
            let input = clock.input(at: time)
            let pose = AboutMotion.companionPose(input: input, plateSize: plate)
            let counted = frame >= warmupFrames
            if let state = input.companion, !input.companionSettled, state.velocity != .zero {
                if counted { away += 1 }
            }
            if pose.stretch > 1.001, counted { stretched += 1 }

            awayAllocations = 0
            awayCanvasDraws = 0
            let before = retiredInstructions()
            hosting.rootView = rootView(clock: clock, time: time)
            hosting.layoutSubtreeIfNeeded()
            hosting.cacheDisplay(in: NSRect(origin: .zero, size: size), to: bitmap)
            let spent = Double(retiredInstructions() &- before)
            let made = Double(awayAllocations)
            draws += awayCanvasDraws
            if counted {
                instructions.append(spent)
                allocations.append(made)
                stretches.append(Double(pose.stretch))
            }
        }

        print(String(
            format: "AWAY-COST %@ frames %d instructions median %.0f min %.0f max %.0f; allocations median %.1f min %.0f max %.0f; stretch median %.3f min %.3f max %.3f; canvas draws %d; away %d; stretched %d",
            label, instructions.count,
            median(instructions), instructions.min() ?? 0, instructions.max() ?? 0,
            median(allocations), allocations.min() ?? 0, allocations.max() ?? 0,
            median(stretches), stretches.min() ?? 0, stretches.max() ?? 0,
            draws, away, stretched
        ))
        XCTAssertEqual(draws, total, "the matrix leaf did not draw on every frame")
        XCTAssertEqual(away, countedFrames, "the dot was not away in every counted frame")
        XCTAssertGreaterThan(stretched, countedFrames / 2, "the dot was not stretched in most counted frames")
    }

    /// The page one frame asks for, at the clock's reading of `time`.
    private func rootView(clock: AboutMotionClock, time: Double) -> AnyView {
        let page = AboutPage(
            version: "1.0",
            build: "1",
            previewUpdate: .idle,
            previewClock: clock,
            previewTime: time,
            onCanvasDraw: { _ in awayCanvasDraws += 1 }
        )
        return AnyView(
            ScrollView(.vertical) {
                page.frame(width: size.width)
            }
            .frame(width: size.width, height: size.height)
            .background(DotTheme.paper)
            .environment(\.colorScheme, .dark)
            .environment(\.displayScale, 2)
        )
    }

    private func retiredInstructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_instructions : 0
    }

    private func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }
}
