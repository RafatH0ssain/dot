import AppKit
import CoreGraphics
import DotCore
import os
import QuartzCore
import SwiftUI
import XCTest
@testable import Dot

@MainActor
final class VisualizerStillSwatchTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        onMain {
            XCTAssertTrue(FontFixture.register(), "Satoshi must be registered before swatch layout")
            let cache = VisualizerStillImageCache.shared
            cache.debugResumeWorker()
            cache.debugReset()
            VisualizerStillSwatchNSView.debugReduceMotionOverride = nil
        }
    }

    override func tearDownWithError() throws {
        onMain {
            VisualizerStillSwatchNSView.debugReduceMotionOverride = nil
            let cache = VisualizerStillImageCache.shared
            cache.debugResumeWorker()
            cache.debugReset()
        }
        try super.tearDownWithError()
    }

    nonisolated private func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated(body)
            }
        }
    }

    func testWorkerPixelsMatchTheOldSynchronousRenderAtTheRealSwatchSize() throws {
        let size = realSwatchSize()
        XCTAssertGreaterThan(size.width, 1)
        XCTAssertGreaterThan(size.height, 1)
        for scale in [CGFloat(1), CGFloat(2)] {
            for material in HUDMaterial.allCases {
                for visualizer in HUDVisualizer.allCases {
                    let expected = try XCTUnwrap(legacyRender(
                        visualizer: visualizer, material: material, size: size, scale: scale))
                    let frame = stillFrame(visualizer: visualizer, material: material)
                    let box = OSAllocatedUnfairLock<CGImage?>(initialState: nil)
                    let done = expectation(description: "worker render \(visualizer) \(material) \(scale)")
                    DispatchQueue(label: "dot.test.still.worker").async {
                        let image = VisualizerStillRenderer.renderOnWorker(
                            frame: frame, size: size, scale: scale)
                        box.withLock { $0 = image }
                        done.fulfill()
                    }
                    wait(for: [done], timeout: 10)
                    let actual = try XCTUnwrap(box.withLock { $0 })
                    XCTAssertEqual(imageBytes(actual), imageBytes(expected),
                                   "\(visualizer) \(material) \(scale)x")
                }
            }
        }
    }

    func testFullAppearanceBuildPutsNoStillRenderOnTheMainThread() throws {
        let renderedBefore = VisualizerStillRenderer.debugRenderCount
        _ = appearanceHost()
        let deadline = Date().addingTimeInterval(10)
        while VisualizerStillRenderer.debugRenderCount < renderedBefore + 5,
              Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertGreaterThanOrEqual(
            VisualizerStillRenderer.debugRenderCount - renderedBefore, 5,
            "the Appearance page asks for five still swatches")
        XCTAssertEqual(VisualizerStillRenderer.debugMainRenderCount, 0,
                       "no still image may be rendered on the main thread")
    }

    func testAppearanceSwatchesAreDeliveredWithinBudgetAcrossRepeatedBuilds() throws {
        var delays: [CFTimeInterval] = []
        for _ in 0 ..< 20 {
            let cache = VisualizerStillImageCache.shared
            cache.debugReset()
            let store = ConfigStore(config: .default)
            let view = SettingsView(
                store: store,
                providers: MenuBuilder.providerRows(config: store.config) { _ in false },
                tab: 3,
                onChange: {},
                onSetAPIKey: { _, _, _ in nil },
                onChangeShortcut: {}
            )
            let host = NSHostingView(rootView: AnyView(view.environment(\.settingsHeadless, true)))
            host.frame = NSRect(x: 0, y: 0, width: 820, height: 600)
            host.layoutSubtreeIfNeeded()
            let visibleAt = CACurrentMediaTime()
            let deadline = Date().addingTimeInterval(2)
            while VisualizerStillRenderer.debugContentsSetTimes().count < 5,
                  Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            let times = VisualizerStillRenderer.debugContentsSetTimes().prefix(5)
            XCTAssertEqual(times.count, 5, "the Appearance page asks for five still swatches")
            delays.append((times.max() ?? visibleAt) - visibleAt)
        }
        let sorted = delays.sorted()
        let p50 = sorted[Int((Double(sorted.count - 1) * 0.50).rounded(.up))]
        let p95 = sorted[Int((Double(sorted.count - 1) * 0.95).rounded(.up))]
        print(String(format: "SWATCH_DELIVERY n=%d p50=%.1fms p95=%.1fms max=%.1fms",
                     sorted.count, p50 * 1000, p95 * 1000, (sorted.last ?? 0) * 1000))
        if FrameTiming.isEnforced {
            XCTAssertLessThanOrEqual(p95, 0.15, "all five swatches should be set within 150 ms")
        }
    }

    func testAStaleSizeResultIsNotAppliedButIsCached() throws {
        let cache = VisualizerStillImageCache.shared
        cache.debugSuspendWorker()
        defer { cache.debugResumeWorker() }

        let view = VisualizerStillSwatchNSView(
            visualizer: .stretch, material: .black, preferredScale: 1)
        view.frame = NSRect(x: 0, y: 0, width: 160, height: 22)
        view.debugRequestContents()
        let firstKey = try XCTUnwrap(view.debugCurrentKey(), "the first size was not requested")

        view.frame = NSRect(x: 0, y: 0, width: 220, height: 22)
        view.debugRequestContents()
        let secondKey = try XCTUnwrap(view.debugCurrentKey(), "the new size was not requested")
        XCTAssertNotEqual(firstKey, secondKey)

        let staleImage = try XCTUnwrap(legacyRender(
            visualizer: .stretch, material: .black,
            size: CGSize(width: 160, height: 22), scale: 1))
        cache.debugFinish(key: firstKey, image: staleImage)

        XCTAssertNil(view.layer?.contents, "an image for the old size reached the layer")
        XCTAssertNotNil(cache.debugImage(for: firstKey), "a stale result should still be cached")
    }

    func testTheByteLimitedCacheEvictsLeastRecentlyUsedImages() throws {
        let cache = VisualizerStillImageCache.shared
        for index in 0 ..< 20 {
            let visualizer = HUDVisualizer.allCases[index % HUDVisualizer.allCases.count]
            let material = HUDMaterial.allCases[(index / HUDVisualizer.allCases.count) % HUDMaterial.allCases.count]
            let wide = index >= HUDVisualizer.allCases.count * HUDMaterial.allCases.count
            let key = VisualizerStillKey(
                visualizer: visualizer, material: material,
                widthPx: wide ? 1024 : 512, heightPx: wide ? 256 : 512)
            cache.debugInsert(key: key, image: try solidImage(width: 2, height: 2))
        }
        XCTAssertLessThanOrEqual(cache.debugTotalBytes, VisualizerStillImageCache.byteLimit)
        XCTAssertEqual(cache.debugTotalBytes, cache.debugEntryCount * 512 * 512 * 4)
        XCTAssertEqual(cache.debugEntryCount, VisualizerStillImageCache.byteLimit / (512 * 512 * 4))
        let first = VisualizerStillKey(
            visualizer: HUDVisualizer.allCases[0], material: HUDMaterial.allCases[0],
            widthPx: 512, heightPx: 512)
        XCTAssertNil(cache.debugImage(for: first), "the oldest image should have been evicted")
    }

    func testReduceMotionAppliesTheImageWithoutATransition() throws {
        let cache = VisualizerStillImageCache.shared
        cache.debugSuspendWorker()
        defer { cache.debugResumeWorker() }
        VisualizerStillSwatchNSView.debugReduceMotionOverride = true

        let reduced = VisualizerStillSwatchNSView(
            visualizer: .stretch, material: .black, preferredScale: 1)
        reduced.frame = NSRect(x: 0, y: 0, width: 160, height: 22)
        reduced.debugRequestContents()
        let reducedKey = try XCTUnwrap(reduced.debugCurrentKey())
        let image = try XCTUnwrap(legacyRender(
            visualizer: .stretch, material: .black,
            size: CGSize(width: 160, height: 22), scale: 1))
        cache.debugFinish(key: reducedKey, image: image)
        XCTAssertEqual(reduced.debugContentsApplied, 1)
        XCTAssertEqual(reduced.debugTransitionsApplied, 0)

        VisualizerStillSwatchNSView.debugReduceMotionOverride = false
        let animated = VisualizerStillSwatchNSView(
            visualizer: .filament, material: .black, preferredScale: 1)
        animated.frame = NSRect(x: 0, y: 0, width: 160, height: 22)
        animated.debugRequestContents()
        let animatedKey = try XCTUnwrap(animated.debugCurrentKey())
        cache.debugFinish(key: animatedKey, image: image)
        XCTAssertEqual(animated.debugContentsApplied, 1)
        XCTAssertEqual(animated.debugTransitionsApplied, 1)
    }

    // MARK: - Fixtures

    private func appearanceHost() -> NSHostingView<AnyView> {
        let store = ConfigStore(config: .default)
        let view = SettingsView(
            store: store,
            providers: MenuBuilder.providerRows(config: store.config) { _ in false },
            tab: 3,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {}
        )
        let host = NSHostingView(rootView: AnyView(view.environment(\.settingsHeadless, true)))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 600)
        for _ in 0 ..< 3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return host
    }

    private func realSwatchSize() -> CGSize {
        func find(_ view: NSView?) -> NSView? {
            guard let view else { return nil }
            if String(describing: type(of: view)).contains("VisualizerStillSwatchNSView") {
                return view
            }
            for sub in view.subviews {
                if let found = find(sub) { return found }
            }
            return nil
        }
        return find(appearanceHost())?.bounds.size ?? CGSize(width: 160, height: 22)
    }

    private func stillFrame(
        visualizer: HUDVisualizer,
        material: HUDMaterial
    ) -> VisualizerFrame {
        let feed = VisualizerFeeds.still
        return VisualizerFrame(
            visualizer: visualizer,
            material: material,
            history: feed.history,
            spectrumHistory: feed.ring,
            time: feed.time,
            level: 0.68,
            phase: feed.phase,
            pulse: 0.25,
            ceiling: 1,
            reveal: 1,
            reduceMotion: false,
            highlight: true
        )
    }

    /// The exact render the swatch performed on main before the off-main change.
    private func legacyRender(
        visualizer: HUDVisualizer,
        material: HUDMaterial,
        size: CGSize,
        scale: CGFloat
    ) -> CGImage? {
        let safeScale = max(1, scale)
        let widthPx = max(1, Int((size.width * safeScale).rounded(.up)))
        let heightPx = max(1, Int((size.height * safeScale).rounded(.up)))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: widthPx * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(heightPx))
        context.scaleBy(x: safeScale, y: -safeScale)
        VisualizerCGRenderer.draw(
            stillFrame(visualizer: visualizer, material: material),
            in: context,
            size: size
        )
        return context.makeImage()
    }

    private func solidImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw TestError.noContext }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func imageBytes(_ image: CGImage) -> Data {
        guard let data = image.dataProvider?.data else { return Data() }
        return Data(bytes: CFDataGetBytePtr(data), count: CFDataGetLength(data))
    }

    private enum TestError: Error {
        case noContext
    }
}
