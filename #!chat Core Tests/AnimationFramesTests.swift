import Foundation
import IOSurface
import ImageIO
import QuartzCore
import Testing
import UniformTypeIdentifiers
@testable import __chat

struct AnimationFramesTests {
    /// A 40 × 30 GIF in a temporary file, a frame for each delay, with a square that moves
    /// along. Its background is blue, or nothing at all.
    private func gif(delays: [Double], seeThrough: Bool = false) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).gif")
        let destination = try #require(CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, delays.count, nil))
        for (index, delay) in delays.enumerated() {
            let context = try #require(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            if !seeThrough {
                context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
            }
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: index * 8, y: 5, width: 8, height: 8))
            let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]]
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
        }
        try #require(CGImageDestinationFinalize(destination))
        return file
    }

    @Test func `Every frame comes out, at the animation's own size when that's small enough`() async throws {
        let file = try gif(delays: [0.05, 0.2, 0.07])
        defer { try! FileManager.default.removeItem(at: file) }
        let frames = try #require(await AnimationFrames.load(from: file, filling: CGSize(width: 400, height: 300), enlarging: false))
        #expect(frames.surfaces.map(\.width) == [40, 40, 40])
        #expect(frames.surfaces.map(\.height) == [30, 30, 30])
        #expect(frames.durations == [0.05, 0.2, 0.07])
    }

    @Test func `Frames fill exactly the pixels they're shown in, whatever the animation's own proportions`() async throws {
        let file = try gif(delays: [0.1, 0.1])
        defer { try! FileManager.default.removeItem(at: file) }
        let frames = try #require(await AnimationFrames.load(from: file, filling: CGSize(width: 20, height: 14), enlarging: false))
        #expect(frames.surfaces.map(\.width) == [20, 20])
        #expect(frames.surfaces.map(\.height) == [14, 14])
    }

    @Test func `A frame that asks for next to no delay gets a tenth of a second`() async throws {
        let file = try gif(delays: [0, 0.01, 0.02])
        defer { try! FileManager.default.removeItem(at: file) }
        let frames = try #require(await AnimationFrames.load(from: file, filling: CGSize(width: 400, height: 300), enlarging: false))
        #expect(frames.durations == [0.1, 0.1, 0.02])
    }

    @Test func `The frames play in turn, each for its share of the whole, and start over`() async throws {
        let file = try gif(delays: [0.1, 0.3, 0.1])
        defer { try! FileManager.default.removeItem(at: file) }
        let animation = try #require(await AnimationFrames.load(from: file, filling: CGSize(width: 400, height: 300), enlarging: false)).animation
        #expect(animation.values?.count == 3)
        #expect(animation.keyTimes?.map(\.doubleValue) == [0, 0.2, 0.8, 1])
        #expect(animation.duration == 0.5)
        #expect(animation.calculationMode == .discrete)
        #expect(animation.repeatCount == .infinity)
    }

    @Test func `A see-through GIF's frames are see-through where it is`() async throws {
        let file = try gif(delays: [0.1, 0.1], seeThrough: true)
        defer { try! FileManager.default.removeItem(at: file) }
        let frames = try #require(await AnimationFrames.load(from: file, filling: CGSize(width: 400, height: 300), enlarging: false))
        // The square is 8 across, 17 down from the top, and moves 8 to the right in the second frame.
        #expect(frames.surfaces.map { alpha(of: $0, x: 4, y: 21) } == [0xFF, 0])
        #expect(frames.surfaces.map { alpha(of: $0, x: 12, y: 21) } == [0, 0xFF])
        #expect(frames.surfaces.map { alpha(of: $0, x: 30, y: 4) } == [0, 0])
    }

    /// How opaque a surface's pixel is, counted from its top left: blue, green, red, alpha.
    private func alpha(of surface: IOSurface, x: Int, y: Int) -> UInt8 {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return surface.baseAddress.load(fromByteOffset: y * surface.bytesPerRow + x * 4 + 3, as: UInt8.self)
    }

    @Test func `A still image has no frames to play`() async throws {
        let file = try gif(delays: [0.1])
        defer { try! FileManager.default.removeItem(at: file) }
        #expect(await AnimationFrames.load(from: file, filling: CGSize(width: 400, height: 300), enlarging: false) == nil)
    }

    @Test func `A cancelled task gets no frames`() async throws {
        let file = try gif(delays: [0.1, 0.1])
        defer { try! FileManager.default.removeItem(at: file) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }     // before the first frame, for certain
            return await AnimationFrames.load(from: file, filling: CGSize(width: 400, height: 300), enlarging: false)
        }
        #expect(await task.value == nil)
    }

    @Test func `A layer whose clock stops holds where it was, and goes on from there`() async throws {
        let layer = CALayer()
        layer.isClockStopped = true
        let stoppedAt = layer.convertTime(CACurrentMediaTime(), from: nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(layer.convertTime(CACurrentMediaTime(), from: nil) == stoppedAt)
        layer.isClockStopped = false
        #expect(layer.speed == 1)
        #expect(abs(layer.convertTime(CACurrentMediaTime(), from: nil) - stoppedAt) < 0.05)
    }

    @Test func `A GIF smaller than its room is enlarged only when asked`() async throws {
        let file = try gif(delays: [0.1, 0.1])
        defer { try! FileManager.default.removeItem(at: file) }
        let room = CGSize(width: 80, height: 60)
        #expect(await AnimationFrames.load(from: file, filling: room, enlarging: true)?.surfaces.map(\.width) == [80, 80])
        #expect(await AnimationFrames.load(from: file, filling: room, enlarging: false)?.surfaces.map(\.width) == [40, 40])
    }

    @Test func `A long animation's frames are drawn smaller, to fit the memory budget`() {
        // 400 × 300 frames are 480,000 bytes each, so 104 fit in the budget.
        let room = CGSize(width: 400, height: 300)
        #expect(AnimationFrames.pixelSize(frames: 104, filling: room) == room)
        // Four times as many frames fit at half the size, which is a quarter of the bytes.
        let size = AnimationFrames.pixelSize(frames: 416, filling: room)
        #expect(size == CGSize(width: 200, height: 150))
        #expect(Int(size.width * size.height) * 4 * 416 <= AnimationFrames.memoryBudget)
    }
}
