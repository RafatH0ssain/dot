import CoreGraphics
import DotCore
import Foundation
import Metal
import os

/// The pixel grid Core Animation gives ``LiveVisualizerLayer`` for a size and a
/// scale, which is the grid the visualizer's thread draws on.
///
/// Measured on a geometry-flipped layer: the backing store is the bounds times
/// the scale, rounded to the nearest whole pixel in each direction with halves
/// going up (316.5 pt at 1x is 317 px; 190.24 pt at 2x is 380 px), and the
/// drawing clip is the whole store.
struct VisualizerRasterGeometry: Equatable, Sendable {
    /// The visualizer's size, in points.
    let size: CGSize
    /// Pixels per point.
    let scale: CGFloat
    /// The store's width, in pixels.
    let width: Int
    /// The store's height, in pixels.
    let height: Int

    init(size: CGSize, scale: CGFloat) {
        self.size = size
        self.scale = scale
        let validScale = scale.isFinite && scale > 0
        width = validScale && size.width.isFinite && size.width > 0
            ? Int((size.width * scale).rounded()) : 0
        height = validScale && size.height.isFinite && size.height > 0
            ? Int((size.height * scale).rounded()) : 0
    }

    /// Whether there is nothing to draw on.
    var isEmpty: Bool { width <= 0 || height <= 0 }

    /// The row stride, aligned the way Core Animation aligns its stores.
    var bytesPerRow: Int { (width * 4 + 63) / 64 * 64 }

    /// The largest visualizer the island can show, in points.
    ///
    /// The live visualizer fills the recording card's row between its label
    /// and its controls at the waveform's fixed height, so it is never wider
    /// than the widest card less the card's padding on both sides. The
    /// visualizer's thread draws into surfaces and drawables of this size, so
    /// a card that springs between widths never needs a new one.
    static var maximumSize: CGSize {
        let widest = max(
            HUDState.recordingWidth,
            HUDState.readyWidth,
            HUDState.liveWidth,
            HUDState.transcriptWidth
        )
        return CGSize(width: widest - 2 * HUDTheme.padding, height: HUDTheme.waveformHeight)
    }

    /// The canvas of the largest visualizer at a scale.
    static func canvas(scale: CGFloat) -> VisualizerRasterGeometry {
        VisualizerRasterGeometry(size: maximumSize, scale: scale)
    }
}

/// Draws visualizer frames into memory the way ``LiveVisualizerLayer`` draws
/// them into its backing store.
///
/// The context is the one Core Animation hands the layer: sRGB, eight bits per
/// channel, premultiplied alpha first in little-endian words (BGRA in memory),
/// a transform that puts the layer's top-left corner at the origin with y going
/// down, scaled by the backing scale, and memory cleared before every frame. The
/// bytes it writes are the bytes the layer writes for the same frame, which is
/// what lets the visualizer's thread copy them to the screen unchanged.
///
/// An instance owns its renderer scratch and is confined to one thread.
final class VisualizerRasterizer {
    /// The colour space the renderer draws in and the presenter's layer is
    /// tagged with.
    static let colorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    /// The pixel layout of the layer's store: BGRA in memory, premultiplied.
    static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private let scratch = VisualizerRenderScratch()

    /// A bitmap context over `data` for one geometry.
    ///
    /// - Parameters:
    ///   - data: memory of at least `geometry.bytesPerRow × geometry.height`
    ///     bytes, or `nil` for memory the context owns.
    ///   - geometry: the grid to draw on.
    /// - Returns: the context, or `nil` for an empty grid.
    static func makeContext(data: UnsafeMutableRawPointer?, geometry: VisualizerRasterGeometry) -> CGContext? {
        guard !geometry.isEmpty else { return nil }
        return CGContext(
            data: data,
            width: geometry.width,
            height: geometry.height,
            bitsPerComponent: 8,
            bytesPerRow: geometry.bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    /// Draws one frame in the top-left corner of a canvas, replacing
    /// everything the canvas held.
    ///
    /// The frame is drawn at its own size and clipped to the pixels the live
    /// layer's store would have at that size, so the corner holds the bytes
    /// the layer would hold and the rest of the canvas stays clear.
    ///
    /// - Parameters:
    ///   - frame: the frame.
    ///   - context: a context from ``makeContext(data:geometry:)`` for `canvas`.
    ///   - geometry: the visualizer's size and scale for this frame.
    ///   - canvas: the grid the context was made for, at least as large.
    func render(
        _ frame: VisualizerFrame,
        into context: CGContext,
        geometry: VisualizerRasterGeometry,
        canvas: VisualizerRasterGeometry
    ) {
        guard !geometry.isEmpty, let data = context.data else { return }
        memset(data, 0, context.bytesPerRow * context.height)
        let width = min(geometry.width, canvas.width)
        let height = min(geometry.height, canvas.height)
        context.saveGState()
        // Bitmap space has its origin at the bottom-left pixel, so the top-left
        // corner of the canvas starts `canvas.height - height` rows up.
        context.clip(to: CGRect(x: 0, y: canvas.height - height, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(canvas.height))
        context.scaleBy(x: geometry.scale, y: -geometry.scale)
        VisualizerCGRenderer.draw(frame, in: context, size: geometry.size, scratch: scratch)
        context.restoreGState()
    }

    /// Draws one frame on a canvas of its own size.
    func render(_ frame: VisualizerFrame, into context: CGContext, geometry: VisualizerRasterGeometry) {
        render(frame, into: context, geometry: geometry, canvas: geometry)
    }
}

/// Which of the pool's surfaces are being copied to the screen.
///
/// The completion handler of a command buffer runs on a thread of Metal's own
/// and marks its surface free; the visualizer's thread claims surfaces. This is
/// the only state the two share.
final class VisualizerSurfaceClaims: Sendable {
    private let busy = OSAllocatedUnfairLock(
        initialState: [Bool](repeating: false, count: VisualizerRasterPool.capacity)
    )

    /// Claims a surface that is free.
    func claim(_ index: Int) -> Bool {
        busy.withLock { busy in
            guard !busy[index] else { return false }
            busy[index] = true
            return true
        }
    }

    /// Frees a surface.
    func release(_ index: Int) {
        busy.withLock { $0[index] = false }
    }

    /// How many surfaces are claimed.
    var claimedCount: Int {
        busy.withLock { $0.filter { $0 }.count }
    }
}

/// The memory the visualizer's thread draws into: three surfaces at most.
///
/// A surface is memory a bitmap context draws into and, on the display path, a
/// Metal buffer the GPU copies to the drawable. A surface is drawn into again
/// only once the command buffer that copied it has completed; when all three
/// are still being copied the frame is skipped instead of waiting.
///
/// An instance is confined to the visualizer's thread, apart from
/// ``claims``.
final class VisualizerRasterPool {
    static let capacity = 3

    struct Surface {
        /// The Metal buffer under the context, on the display path.
        let buffer: (any MTLBuffer)?
        let context: CGContext
        let geometry: VisualizerRasterGeometry
    }

    let claims = VisualizerSurfaceClaims()
    private let device: (any MTLDevice)?
    private var surfaces: [Surface?] = Array(repeating: nil, count: VisualizerRasterPool.capacity)

    /// - Parameter device: the device whose buffers the surfaces live in, or
    ///   `nil` for plain memory, which is what a test clock draws into.
    init(device: (any MTLDevice)?) {
        self.device = device
    }

    /// How many surfaces exist, claimed or not.
    var surfaceCount: Int { surfaces.compactMap { $0 }.count }

    /// Claims a free surface of a canvas, making or remaking one if needed.
    /// The canvas only changes with the backing scale, so surfaces are made
    /// once per display, not once per size the card passes through.
    ///
    /// - Returns: the surface and its index, or `nil` when every surface is
    ///   still being copied or memory for a new one could not be had.
    func acquire(_ geometry: VisualizerRasterGeometry) -> (index: Int, surface: Surface)? {
        guard !geometry.isEmpty else { return nil }
        for index in surfaces.indices where surfaces[index]?.geometry == geometry {
            if claims.claim(index), let surface = surfaces[index] {
                return (index, surface)
            }
        }
        for index in surfaces.indices where surfaces[index]?.geometry != geometry {
            guard claims.claim(index) else { continue }
            surfaces[index] = nil
            guard let surface = makeSurface(geometry) else {
                claims.release(index)
                return nil
            }
            surfaces[index] = surface
            return (index, surface)
        }
        return nil
    }

    private func makeSurface(_ geometry: VisualizerRasterGeometry) -> Surface? {
        if let device {
            let length = geometry.bytesPerRow * geometry.height
            guard let buffer = device.makeBuffer(length: length, options: .storageModeShared),
                  let context = VisualizerRasterizer.makeContext(data: buffer.contents(), geometry: geometry)
            else { return nil }
            return Surface(buffer: buffer, context: context, geometry: geometry)
        }
        guard let context = VisualizerRasterizer.makeContext(data: nil, geometry: geometry) else { return nil }
        return Surface(buffer: nil, context: context, geometry: geometry)
    }
}
