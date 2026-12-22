import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import os
#if os(macOS)
import AppKit
#endif

/// The pictures the log shows under messages that link to some. They're kept in memory for the
/// messages there are, and on disk for the next time one is linked to.
@Observable
final class ThumbnailService {
    // Tests run from the command line have no bundle.
    private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "tests", category: "Thumbnails")

    /// What to show under each message, by its ID, in the order its links come in.
    private(set) var thumbnails: [UUID: [MessageThumbnail]] = [:]
    /// The links of each message that has any, from when it's added until it's discarded: how a
    /// picture that arrives late knows its place, or that it has none any more.
    @ObservationIgnored private var links: [UUID: [URL]] = [:]

    private let directory: URL
    private let session: URLSession

    /// The Caches folder is the system's to empty when the disk runs full.
    init(directory: URL = .cachesDirectory.appending(path: "ChatApp/ImageCache", directoryHint: .isDirectory), session: URLSession = .shared) {
        self.directory = directory
        self.session = session
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Earlier versions kept a list here of what every link led to.
        UserDefaults.standard.removeObject(forKey: "LinkCache.v1")
        Task {
            do {
                try await Self.prune(directory)
            } catch {
                Self.logger.error("Pruning the thumbnails failed: \(String(describing: error))")
            }
        }
    }

    /// Shows the pictures `message` links to: at once those on disk, and the others as they come.
    func addThumbnails(for message: ChatMessage) {
        // The same links the log makes clickable, each once.
        var seen = Set<URL>()
        let links = Formatting.webLinks(in: message.text).map(\.url).filter { seen.insert($0).inserted }
        guard !links.isEmpty else { return }
        self.links[message.id] = links
        for link in links {
            if let image = cachedImage(for: link) {
                show(thumbnail(for: link, image: image), for: link, in: message.id)
            } else {
                Task { await fetchThumbnail(for: link, in: message.id) }
            }
        }
    }

    /// Forgets the pictures of messages that are gone: trimmed from their log, or closed with it.
    func discardThumbnails(for messageIDs: [UUID]) {
        for id in messageIDs {
            links[id] = nil
            thumbnails[id] = nil
        }
    }

    /// Has `messageID` show `thumbnail` for `link`, in the link's place, or nothing when it's nil.
    private func show(_ thumbnail: MessageThumbnail?, for link: URL, in messageID: UUID) {
        guard let links = links[messageID] else { return }   // discarded meanwhile
        var shown = (thumbnails[messageID] ?? []).filter { $0.url != link }
        if let thumbnail { shown.append(thumbnail) }
        thumbnails[messageID] = links.compactMap { link in shown.first { $0.url == link } }
    }

    // MARK: - Fetching

    /// Finds out whether `link` leads to a picture, and shows it if so. A blank thumbnail holds
    /// its place until it's here, and goes if it can't be had, which with links people post is
    /// nothing unusual.
    private func fetchThumbnail(for link: URL, in messageID: UUID) async {
        do {
            // What a video's picture is called is known. Anything else has to be asked about.
            let video = Self.youTubeThumbnailURL(for: link)
            if video == nil { guard try await leadsToPicture(link) else { return } }
            show(MessageThumbnail(url: link), for: link, in: messageID)

            let data = try await download(video ?? link)
            let image = try await Self.makeThumbnail(from: data, savingTo: file(for: link), animationTo: animationFile(for: link))
            show(thumbnail(for: link, image: image), for: link, in: messageID)
        } catch {
            Self.logger.info("No thumbnail for \(link): \(String(describing: error))")
            show(nil, for: link, in: messageID)
        }
    }

    private enum Failure: Error { case notPicture, tooBig, undecodable }

    /// Pictures bigger than this get no thumbnail.
    private nonisolated static let maximumSize = 10 * 1024 * 1024

    /// Asks the server what `link` is, without fetching it: it could be anything, of any size,
    /// and some links do something when they're followed, or work only once. So a server that
    /// doesn't answer such questions gets no thumbnail, rather than its link downloaded to see.
    private func leadsToPicture(_ link: URL) async throws -> Bool {
        var request = URLRequest(url: link)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        return Self.isPicture(response) && response.expectedContentLength <= Self.maximumSize
    }

    /// Whether the server answers with a picture the log can show: on the iPhone not an SVG,
    /// which it has no way to draw (see vectorThumbnail).
    private nonisolated static func isPicture(_ response: URLResponse) -> Bool {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() else { return false }
        #if os(macOS)
        return type.hasPrefix("image/")
        #else
        return type.hasPrefix("image/") && !type.hasPrefix("image/svg")
        #endif
    }

    /// Downloads a picture off the main actor. It goes to a file first, so a link to some huge
    /// file can't fill up memory.
    @concurrent
    private nonisolated func download(_ url: URL) async throws -> Data {
        let (file, response) = try await session.download(for: URLRequest(url: url, timeoutInterval: 30))
        defer { try? FileManager.default.removeItem(at: file) }
        guard Self.isPicture(response) else { throw Failure.notPicture }
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= Self.maximumSize else { throw Failure.tooBig }
        return try Data(contentsOf: file)
    }

    /// The picture for a youtube.com or youtu.be link to a video.
    static func youTubeThumbnailURL(for url: URL) -> URL? {
        let path = url.pathComponents   // the first is "/"
        let videoID: String? = switch url.host?.lowercased() {
        case "youtu.be", "www.youtu.be":
            path.dropFirst().first
        case "youtube.com", "www.youtube.com", "m.youtube.com":
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
                ?? (path.count >= 3 && path[1] == "shorts" ? path[2] : nil)
        default:
            nil
        }
        guard let videoID, !videoID.isEmpty else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")
    }

    // MARK: - On disk

    /// Where the thumbnail for `link` is kept, under a name any link can have.
    private func file(for link: URL) -> URL {
        let hash = SHA256.hash(data: Data(link.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(hash).cache")
    }

    /// Where an animated GIF is kept as it came, beside the thumbnail of its first frame.
    private func animationFile(for link: URL) -> URL {
        file(for: link).deletingPathExtension().appendingPathExtension("gif.cache")
    }

    private func thumbnail(for link: URL, image: CGImage) -> MessageThumbnail {
        let animation = animationFile(for: link)
        let isAnimated = FileManager.default.fileExists(atPath: animation.path(percentEncoded: false))
        return MessageThumbnail(url: link, image: image, animation: isAnimated ? animation : nil)
    }

    private func cachedImage(for link: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: file(for: link)),   // nil when it isn't there
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // Seen again, it's kept for another month, and so is its animation, if it has one.
        for file in [file(for: link), animationFile(for: link)] {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path(percentEncoded: false))
        }
        return image
    }

    /// Removes the files of pictures not seen for a month.
    @concurrent
    private nonisolated static func prune(_ directory: URL) async throws {
        let monthAgo = Date.now.addingTimeInterval(-30 * 24 * 60 * 60)
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        where file.pathExtension == "cache" {
            if let seen = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, seen < monthAgo {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: - Drawing

    /// Draws the thumbnail of a picture, off the main actor, and saves it to `file`. An animated
    /// GIF's is its first frame, and the GIF itself is saved to `animationFile`, to play from.
    ///
    /// Saving is best-effort: a thumbnail that isn't on disk is fetched again the next time, and
    /// an animation that isn't stays still.
    @concurrent
    private nonisolated static func makeThumbnail(from data: Data, savingTo file: URL, animationTo animationFile: URL) async throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw Failure.undecodable }

        if CGImageSourceGetCount(source) > 1, CGImageSourceGetType(source) as String? == UTType.gif.identifier {
            try? data.write(to: animationFile, options: .atomic)   // whole or not at all, for whoever reads it
        } else {
            try? FileManager.default.removeItem(at: animationFile)   // the link may have led to one before
        }

        let maxPixelSize = 600
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? vectorThumbnail(from: data, maxPixelSize: maxPixelSize) else { throw Failure.undecodable }

        let png = NSMutableData()
        if let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) { try? (png as Data).write(to: file) }
        }
        return image
    }

    /// An SVG, which ImageIO doesn't read, drawn with its longest side `maxPixelSize`, however
    /// small it says it is: it's drawn, not scaled, so it's sharp at any size. Only the Mac's
    /// NSImage reads it, as a still; the iPhone doesn't ask (isPicture), and gets nil. The
    /// one other kind NSImage reads and ImageIO doesn't is PDF, which no server calls an image.
    nonisolated static func vectorThumbnail(from data: Data, maxPixelSize: Int) -> CGImage? {
        #if os(macOS)
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = Double(maxPixelSize) / max(image.size.width, image.size.height)
        var rect = CGRect(x: 0, y: 0, width: max(1, (image.size.width * scale).rounded()),
                          height: max(1, (image.size.height * scale).rounded()))
        // A point a pixel: without it the rect is in points, and the image comes out at the screen's scale.
        return image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform.identity])
        #else
        return nil
        #endif
    }
}
