import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import ImageIO
import QuartzCore

/// An animated GIF's frames, every one drawn at the size it shows at, for a layer to play.
///
/// Drawn once, up front, because a GIF frame costs more to decode the bigger the GIF is, and
/// decoding one for every frame shown keeps a core busy for as long as a big GIF is in view.
/// Core Animation plays frames it's handed without the app doing anything more. The price is
/// memory, all the frames at once, which `memoryBudget` bounds.
nonisolated struct AnimationFrames {
    /// A surface a frame: a layer shows a surface as it is, where it would copy an image.
    let surfaces: [IOSurface]
    /// How long each frame shows, in seconds.
    let durations: [Double]

    /// What the frames of one animation may take. A longer one's frames are drawn smaller, and
    /// show softer. Enough for about 100 frames at the Mac log's size on a 2x screen.
    static let memoryBudget = 48 * 1024 * 1024

    /// The frames of the GIF in `file`, to fill `room`, in pixels, and see-through where the GIF
    /// is. A smaller GIF keeps its own size unless `enlarging`, for the layer to stretch: that's
    /// softer, but takes less memory. Nil if they can't be had, or if the task is cancelled first.
    @concurrent
    static func load(from file: URL, filling room: CGSize, enlarging: Bool) async -> AnimationFrames? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1, let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }

        // A thumbnail of each frame is the whole picture at that point: ImageIO puts together
        // the frames before it, which a GIF's frame only records the changes from. It's as big as
        // the GIF, to be scaled once, by the drawing.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ]
        let gif = CGSize(width: width, height: height)
        let size = pixelSize(frames: count, filling: enlarging || room.width < gif.width ? room : gif)
        var surfaces: [IOSurface] = []
        var durations: [Double] = []
        for index in 0..<count {
            guard !Task.isCancelled,
                  let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
                  let surface = surface(drawing: frame, size: size) else { return nil }
            surfaces.append(surface)
            // ImageIO's delay is the browsers': a GIF asking for 10 ms or less gets 100.
            let timing = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            durations.append(timing?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1)
        }
        return AnimationFrames(surfaces: surfaces, durations: durations)
    }

    /// The size to draw that many frames at: exactly the `room` they fill, since a layer that has
    /// to stretch them, if only by a pixel, blurs them; or smaller, to fit the budget.
    static func pixelSize(frames: Int, filling room: CGSize) -> CGSize {
        let scale = min(1, (Double(memoryBudget) / (room.width * room.height * 4 * Double(frames))).squareRoot())
        return CGSize(width: max(1, (room.width * scale).rounded(.down)), height: max(1, (room.height * scale).rounded(.down)))
    }

    /// `frame` drawn into a surface of `size` pixels.
    private static func surface(drawing frame: CGImage, size: CGSize) -> IOSurface? {
        let width = Int(size.width), height = Int(size.height)
        // What a GIF's colors are in. A surface that doesn't say is shown in the screen's own
        // colors, which on a wide-gamut screen are more saturated than the still thumbnail's.
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                                   .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
        surface.setAttachment(colorSpace.copyICCData()! as Data, forKey: kIOSurfaceICCProfile as String)

        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: surface.bytesPerRow, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .high
        context.draw(frame, in: CGRect(origin: .zero, size: size))
        return surface
    }

    /// Shows the frames as a layer's contents, each for its own time, over and over.
    var animation: CAKeyframeAnimation {
        let total = durations.reduce(0, +)
        var elapsed = 0.0
        let animation = CAKeyframeAnimation(keyPath: #keyPath(CALayer.contents))
        animation.values = surfaces
        // When each frame starts, and when the last one ends, as fractions of the whole.
        animation.keyTimes = [0] + durations.map { duration in
            elapsed += duration
            return NSNumber(value: elapsed / total)
        }
        animation.calculationMode = .discrete
        animation.duration = total
        animation.repeatCount = .infinity
        return animation
    }
}

extension CALayer {
    /// Whether the layer's clock is stopped, and with it the frames it plays. Stopped, it holds
    /// the frame it's on, and started again it goes on from there; taking the animation away
    /// would start it over.
    var isClockStopped: Bool {
        get { speed == 0 }
        set {
            guard newValue != isClockStopped else { return }
            if newValue {
                let stoppedAt = convertTime(CACurrentMediaTime(), from: nil)
                speed = 0
                timeOffset = stoppedAt
            } else {
                let stoppedAt = timeOffset
                speed = 1
                timeOffset = 0
                beginTime = 0
                beginTime = convertTime(CACurrentMediaTime(), from: nil) - stoppedAt
            }
        }
    }
}
