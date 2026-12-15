import CoreGraphics
import Dispatch
import DotCore
import Foundation
import os
import QuartzCore

/// The pixel-identical key of one still visualizer image.
struct VisualizerStillKey: Hashable {
    let visualizer: HUDVisualizer
    let material: HUDMaterial
    let widthPx: Int
    let heightPx: Int
}

/// Renders a still swatch on a worker. The frame is built on the main actor and
/// is `Sendable`; the renderer owns its bitmap context and touches no shared
/// mutable state.
enum VisualizerStillRenderer {
    #if DEBUG
    private static let counters = OSAllocatedUnfairLock<
        (renders: Int, mainRenders: Int, contentsSet: [CFTimeInterval])
    >(initialState: (0, 0, []))

    static func debugReset() {
        counters.withLock { $0 = (0, 0, []) }
    }

    static var debugRenderCount: Int { counters.withLock { $0.renders } }
    static var debugMainRenderCount: Int { counters.withLock { $0.mainRenders } }
    static func debugContentsSetTimes() -> [CFTimeInterval] { counters.withLock { $0.contentsSet } }

    static func debugNoteContentsSet() {
        counters.withLock { $0.contentsSet.append(CACurrentMediaTime()) }
    }

    #endif

    /// The entry the worker queue calls. `dispatchPrecondition` keeps a future
    /// caller from quietly putting raster work back on the main thread.
    nonisolated static func renderOnWorker(
        frame: VisualizerFrame,
        size: CGSize,
        scale: CGFloat
    ) -> CGImage? {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        counters.withLock { $0.renders += 1 }
        #endif
        return renderImage(frame: frame, size: size, scale: scale)
    }

    /// The same pixels the synchronous path drew before the off-main change.
    nonisolated static func renderImage(
        frame: VisualizerFrame,
        size: CGSize,
        scale: CGFloat
    ) -> CGImage? {
        #if DEBUG
        if Thread.isMainThread { counters.withLock { $0.mainRenders += 1 } }
        #endif
        guard size.width > 1, size.height > 1 else { return nil }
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
        VisualizerCGRenderer.draw(frame, in: context, size: size)
        return context.makeImage()
    }
}

/// Main-thread lookup, bounded storage and worker rendering of still swatches.
///
/// No view ever waits for a raster. A miss is enqueued once per key, deduplicated
/// across the five swatches, and delivered back on the main actor. The worker
/// never reads the cache or the feed; it only draws the frame it was handed.
@MainActor
final class VisualizerStillImageCache {
    struct Entry {
        let image: CGImage
        let bytes: Int
    }

    static let shared = VisualizerStillImageCache()
    static let byteLimit = 16 * 1024 * 1024

    private var entries: [VisualizerStillKey: Entry] = [:]
    /// Least recently used first.
    private var recency: [VisualizerStillKey] = []
    private var totalBytes = 0
    private var inFlight: Set<VisualizerStillKey> = []
    private var completions: [VisualizerStillKey: [@MainActor (CGImage?) -> Void]] = [:]
    private let worker = DispatchQueue(label: "dot.swatch.still", qos: .userInitiated)
    #if DEBUG
    private var workerSuspended = false
    #endif

    static func key(
        visualizer: HUDVisualizer,
        material: HUDMaterial,
        size: CGSize,
        scale: CGFloat
    ) -> VisualizerStillKey? {
        guard size.width > 1, size.height > 1 else { return nil }
        let safeScale = max(1, scale)
        return VisualizerStillKey(
            visualizer: visualizer,
            material: material,
            widthPx: max(1, Int((size.width * safeScale).rounded(.up))),
            heightPx: max(1, Int((size.height * safeScale).rounded(.up)))
        )
    }

    func cachedImage(for key: VisualizerStillKey) -> CGImage? {
        guard let entry = entries[key] else { return nil }
        if let index = recency.firstIndex(of: key) {
            recency.remove(at: index)
        }
        recency.append(key)
        return entry.image
    }

    /// Returns an image immediately on a hit. On a miss the completion runs on
    /// the main actor once the worker has drawn the key.
    @discardableResult
    func request(
        key: VisualizerStillKey,
        size: CGSize,
        scale: CGFloat,
        completion: @escaping @MainActor (CGImage?) -> Void
    ) -> CGImage? {
        if let image = cachedImage(for: key) { return image }
        completions[key, default: []].append(completion)
        guard inFlight.insert(key).inserted else { return nil }
        let frame = stillFrame(for: key)
        worker.async(qos: .userInitiated) { [weak self] in
            let image = VisualizerStillRenderer.renderOnWorker(
                frame: frame, size: size, scale: scale)
            DispatchQueue.main.async { [weak self] in
                self?.finish(key: key, image: image)
            }
        }
        prefetchSiblings(of: key, frame: frame, size: size, scale: scale)
        return nil
    }

    private func prefetchSiblings(
        of key: VisualizerStillKey,
        frame: VisualizerFrame,
        size: CGSize,
        scale: CGFloat
    ) {
        for visualizer in HUDVisualizer.allCases where visualizer != key.visualizer {
            let sibling = VisualizerStillKey(
                visualizer: visualizer,
                material: key.material,
                widthPx: key.widthPx,
                heightPx: key.heightPx
            )
            guard entries[sibling] == nil, inFlight.insert(sibling).inserted else { continue }
            let siblingFrame: VisualizerFrame = {
                var frame = frame
                frame.visualizer = visualizer
                return frame
            }()
            worker.async { [weak self] in
                let image = VisualizerStillRenderer.renderOnWorker(
                    frame: siblingFrame, size: size, scale: scale)
                DispatchQueue.main.async { [weak self] in
                    self?.finish(key: sibling, image: image)
                }
            }
        }
    }

    private func stillFrame(for key: VisualizerStillKey) -> VisualizerFrame {
        let feed = VisualizerFeeds.still
        return VisualizerFrame(
            visualizer: key.visualizer,
            material: key.material,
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

    private func finish(key: VisualizerStillKey, image: CGImage?) {
        inFlight.remove(key)
        if let image { store(key: key, image: image) }
        let waiting = completions.removeValue(forKey: key) ?? []
        for completion in waiting { completion(image) }
    }

    private func store(key: VisualizerStillKey, image: CGImage) {
        if entries[key] == nil {
            let bytes = key.widthPx * key.heightPx * 4
            entries[key] = Entry(image: image, bytes: bytes)
            recency.append(key)
            totalBytes += bytes
        }
        while totalBytes > Self.byteLimit, let oldest = recency.first {
            recency.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                totalBytes -= removed.bytes
            }
        }
    }

    #if DEBUG
    func debugImage(for key: VisualizerStillKey) -> CGImage? { entries[key]?.image }

    func debugInsert(key: VisualizerStillKey, image: CGImage) {
        store(key: key, image: image)
    }

    func debugFinish(key: VisualizerStillKey, image: CGImage) {
        finish(key: key, image: image)
    }

    func debugReset() {
        entries.removeAll()
        recency.removeAll()
        inFlight.removeAll()
        completions.removeAll()
        totalBytes = 0
        VisualizerStillRenderer.debugReset()
    }

    var debugTotalBytes: Int { totalBytes }
    var debugEntryCount: Int { entries.count }

    func debugSuspendWorker() {
        guard !workerSuspended else { return }
        worker.suspend()
        workerSuspended = true
    }

    func debugResumeWorker() {
        guard workerSuspended else { return }
        worker.resume()
        workerSuspended = false
    }
    #endif
}
