import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import os
#if os(macOS)
import AppKit
#endif

final class ImageCacheService {
    private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "ImageCache")

    // In-memory thumbnails keyed by ChatMessage.id
    private var messageThumbnails: [UUID: [MessageThumbnail]] = [:]

    // Called on the main thread whenever thumbnails change for a message
    var onThumbnailUpdated: ((UUID, [MessageThumbnail]) -> Void)?
    
    // Decoded images, which NSCache gives up when memory runs short
    private let imageCache = NSCache<NSString, CGImage>()
    private let imageCacheDirectory: URL = {
        // Use Caches directory - the system can purge this under disk pressure
        let cacheDir = URL.cachesDirectory.appending(path: "ChatApp/ImageCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        return cacheDir
    }()

    // Cache retention period (30 days)
    private let cacheMaxAge: TimeInterval = 30 * 24 * 60 * 60
    
    // Link cache for content type detection
    struct LinkCacheEntry: Codable { let contentType: String; let lastChecked: Date }
    private let linkCacheKey = "LinkCache.v1"
    private var linkCache: [String: LinkCacheEntry] = [:] { didSet { persistLinkCache() } }
    private var linkCacheSaveTask: Task<Void, any Error>?

    init() {
        setupImageCache()
        loadLinkCacheAndPrune()
        pruneOldCacheFiles()
    }
    
    private func setupImageCache() {
        // Configure NSCache with reasonable limits
        imageCache.countLimit = 100 // Maximum 100 images in memory
        imageCache.totalCostLimit = 50 * 1024 * 1024 // 50MB memory limit
    }
    
    private func loadLinkCacheAndPrune() {
        if let data = UserDefaults.standard.data(forKey: linkCacheKey),
           let dict = try? JSONDecoder().decode([String: LinkCacheEntry].self, from: data) {
            // Prune entries older than 30 days
            let cutoff = Date().addingTimeInterval(-cacheMaxAge)
            linkCache = dict.filter { $0.value.lastChecked >= cutoff }
        }
    }

    private func pruneOldCacheFiles() {
        // Run in the background to avoid blocking startup
        Task.detached(priority: .utility) { [imageCacheDirectory, cacheMaxAge] in
            let fileManager = FileManager.default
            let cutoffDate = Date().addingTimeInterval(-cacheMaxAge)

            do {
                let files = try fileManager.contentsOfDirectory(
                    at: imageCacheDirectory,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: .skipsHiddenFiles
                )

                var prunedCount = 0
                for fileURL in files {
                    guard fileURL.pathExtension == "cache" else { continue }

                    let resourceValues = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                    if let modDate = resourceValues.contentModificationDate, modDate < cutoffDate {
                        try fileManager.removeItem(at: fileURL)
                        prunedCount += 1
                    }
                }

                if prunedCount > 0 {
                    Self.logger.info("Pruned \(prunedCount) old image cache files")
                }
            } catch {
                // Cache pruning is best-effort, don't crash on errors
                Self.logger.error("Cache pruning failed: \(String(describing: error))")
            }
        }
    }
    
    /// Debounced: bursts of link checks coalesce into one write. Encoding happens on main,
    /// where linkCache lives, so it can't race with further mutations.
    private func persistLinkCache() {
        linkCacheSaveTask?.cancel()
        linkCacheSaveTask = Task { [weak self] in
            // Task.sleep only throws on cancellation, i.e. when a newer save supersedes this one.
            try await Task.sleep(for: .seconds(1))
            guard let self else { return }
            // Strings and Dates always encode; a failure here is a programming error.
            let data = try! JSONEncoder().encode(self.linkCache)
            UserDefaults.standard.set(data, forKey: self.linkCacheKey)
        }
    }
    
    // MARK: - Image Caching Helpers
    
    private func cacheKeyForURL(_ urlString: String) -> String {
        // Create a safe filename from URL using SHA256 hash
        SHA256.hash(data: Data(urlString.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    
    private func cachedImage(for urlString: String) -> CGImage? {
        let cacheKey = cacheKeyForURL(urlString)

        // Check memory cache first
        if let cachedImage = imageCache.object(forKey: cacheKey as NSString) {
            return cachedImage
        }

        // Check disk cache
        let fileURL = imageCacheDirectory.appending(path: "\(cacheKey).cache")
        guard let data = try? Data(contentsOf: fileURL),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        // Touch the file to update modification date (keeps frequently-used images from being pruned),
        // and its animation's, if it has one
        for file in [fileURL, animationFile(forKey: cacheKey)] {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path(percentEncoded: false))
        }

        // Store in memory cache for next time
        imageCache.setObject(image, forKey: cacheKey as NSString, cost: Self.memoryCost(of: image))
        return image
    }

    /// Roughly what an image costs in memory once drawn (4 bytes a pixel), so the memory
    /// cache's total cost limit means something.
    private static func memoryCost(of image: CGImage) -> Int {
        image.width * image.height * 4
    }

    /// Where an animated GIF is kept, as it was downloaded, beside the thumbnail of its first
    /// frame. It ends in ".cache" too, so it's pruned at the same age.
    private func animationFile(forKey cacheKey: String) -> URL {
        imageCacheDirectory.appending(path: "\(cacheKey).gif.cache")
    }
    
    // MARK: - Thumbnail Processing

    /// Forgets the in-memory thumbnail entries (and the images they hold strongly) for
    /// messages that no longer exist — trimmed past the log cap, or removed along with their
    /// channel/PM/server. Images still loading for them are dropped when they arrive. The
    /// NSCache and disk caches are untouched: they're URL-keyed and bounded on their own.
    func discardThumbnails(for messageIDs: [UUID]) {
        for id in messageIDs {
            messageThumbnails.removeValue(forKey: id)
        }
    }

    /// Sets the loaded image for `url` in a message's thumbnail list (appending the entry if
    /// it's new), along with its animation if it's cached as one, and publishes the updated list.
    private func setThumbnailImage(_ image: CGImage, url: String, messageID: UUID) {
        guard var list = messageThumbnails[messageID] else { return }   // discarded meanwhile
        let animationFile = animationFile(forKey: cacheKeyForURL(url))
        let animation = FileManager.default.fileExists(atPath: animationFile.path(percentEncoded: false)) ? animationFile : nil
        if let idx = list.firstIndex(where: { $0.url == url }) {
            list[idx].image = image
            list[idx].animation = animation
        } else {
            list.append(MessageThumbnail(url: url, image: image, animation: animation))
        }
        messageThumbnails[messageID] = list
        onThumbnailUpdated?(messageID, list)
    }

    /// Reserves a not-yet-loaded thumbnail slot for `url`; publishes only if one was added.
    private func addThumbnailPlaceholder(url: String, messageID: UUID) {
        guard var list = messageThumbnails[messageID] else { return }   // discarded meanwhile
        guard !list.contains(where: { $0.url == url }) else { return }
        list.append(MessageThumbnail(url: url, image: nil))
        messageThumbnails[messageID] = list
        onThumbnailUpdated?(messageID, list)
    }

    func scanMessageForThumbnails(_ message: ChatMessage, showImageThumbnails: Bool) {
        guard showImageThumbnails else { return }
        // The same links the log makes clickable, each once.
        var seen = Set<String>()
        let links = Formatting.webLinks(in: message.text).map(\.url).filter { seen.insert($0.absoluteString).inserted }
        guard !links.isEmpty else { return }

        // The message has an entry from now until it's discarded, which is how results that
        // arrive after that know to go nowhere.
        messageThumbnails[message.id] = []
        for url in links {
            let key = url.absoluteString
            // YouTube: we know the thumbnail URL without a HEAD request
            if let ytThumbURL = Self.youTubeThumbnailURL(for: url) {
                if let cachedImage = cachedImage(for: key) {
                    setThumbnailImage(cachedImage, url: key, messageID: message.id)
                } else {
                    addThumbnailPlaceholder(url: key, messageID: message.id)
                    fetchImage(urlString: ytThumbURL, messageID: message.id, displayURL: key)
                }
            } else {
                if let cached = linkCache[key], Self.getsThumbnail(contentType: cached.contentType) {
                    addThumbnailPlaceholder(url: key, messageID: message.id)
                }
                fetchThumbnailIfNeeded(for: key, messageID: message.id)
            }
        }
    }

    /// Extracts a YouTube thumbnail URL from a youtube.com or youtu.be link.
    static func youTubeThumbnailURL(for url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        var videoID: String?

        if host == "youtu.be" || host == "www.youtu.be" {
            videoID = url.pathComponents.dropFirst().first
        } else if host == "youtube.com" || host == "www.youtube.com" || host == "m.youtube.com" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let v = components.queryItems?.first(where: { $0.name == "v" })?.value {
                videoID = v
            } else if url.pathComponents.count >= 3 && url.pathComponents[1] == "shorts" {
                videoID = url.pathComponents[2]
            }
        }

        guard let id = videoID, !id.isEmpty else { return nil }
        return "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"
    }
    
    private func fetchThumbnailIfNeeded(for urlString: String, messageID: UUID) {
        // First check if we have a cached image
        if let cachedImage = cachedImage(for: urlString) {
            setThumbnailImage(cachedImage, url: urlString, messageID: messageID)
            return
        }
        
        if let cached = linkCache[urlString] {
            if Self.getsThumbnail(contentType: cached.contentType) {
                fetchImage(urlString: urlString, messageID: messageID)
            }
            return
        }
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        Task { [weak self] in
            let resp: URLResponse
            do {
                (_, resp) = try await URLSession.shared.data(for: req)
            } catch {
                // Unreachable links are expected in chat; log and skip the thumbnail.
                Self.logger.info("HEAD request failed for \(urlString): \(String(describing: error))")
                return
            }
            guard let self else { return }

            let ct = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
            self.linkCache[urlString] = LinkCacheEntry(contentType: ct, lastChecked: Date())
            if Self.getsThumbnail(contentType: ct) {
                self.addThumbnailPlaceholder(url: urlString, messageID: messageID)
                self.fetchImage(urlString: urlString, messageID: messageID)
            }
        }
    }

    /// Whether a link that serves `contentType` gets a thumbnail: any image, but on the iPhone
    /// not an SVG, which it has no way to draw (see vectorThumbnail). There it would only hold
    /// a place that never fills.
    private static func getsThumbnail(contentType: String) -> Bool {
        let type = contentType.lowercased()
        #if os(macOS)
        return type.hasPrefix("image/")
        #else
        return type.hasPrefix("image/") && !type.hasPrefix("image/svg")
        #endif
    }
    
    /// Fetches an image from `urlString` and stores the result.
    /// `displayURL` overrides the URL used for caching and click targets (e.g. YouTube video URL
    /// when fetching from i.ytimg.com). If nil, `urlString` is used for both.
    private func fetchImage(urlString: String, messageID: UUID, displayURL: String? = nil) {
        let cacheKey = displayURL ?? urlString
        guard let url = URL(string: urlString) else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30.0

        let memoryKey = cacheKeyForURL(cacheKey)
        let fileURL = imageCacheDirectory.appending(path: "\(memoryKey).cache")
        let animationURL = animationFile(forKey: memoryKey)

        Task { [weak self] in
            let data: Data?
            do {
                data = try await Self.download(request)
            } catch {
                // Unreachable images are expected in chat; log and skip the thumbnail.
                Self.logger.info("Image fetch failed for \(urlString): \(String(describing: error))")
                return
            }

            guard let data, let cg = await Self.makeThumbnail(from: data, cachingPNGAt: fileURL, animationAt: animationURL),
                  let self else { return }

            self.imageCache.setObject(cg, forKey: memoryKey as NSString, cost: Self.memoryCost(of: cg))
            self.setThumbnailImage(cg, url: cacheKey, messageID: messageID)
        }
    }

    /// Images bigger than this get no thumbnail.
    private nonisolated static let maximumImageSize = 10 * 1024 * 1024

    /// Downloads an image off the main actor; nil when it's too big. It goes to a file first,
    /// so a link to some huge file can't fill up memory.
    @concurrent
    private nonisolated static func download(_ request: URLRequest) async throws -> Data? {
        let (file, _) = try await URLSession.shared.download(for: request)
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let data = size <= maximumImageSize ? try Data(contentsOf: file) : nil
        try FileManager.default.removeItem(at: file)
        return data
    }

    /// Decodes a downscaled thumbnail and writes it to the disk cache, off the main actor.
    /// A CGImage is Sendable, so it can cross back to main. An animated GIF's thumbnail is its
    /// first frame, and the GIF itself is kept at `animationURL`, to play from.
    @concurrent
    private nonisolated static func makeThumbnail(from data: Data, cachingPNGAt fileURL: URL, animationAt animationURL: URL) async -> CGImage? {
        guard !data.isEmpty, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        #if os(macOS)   // the iPhone doesn't play them yet, and would keep megabytes for nothing
        // Best-effort, like the thumbnail's own file below: without it the thumbnail stays still.
        // Whatever the link served before, which may have been an animation, goes.
        try? FileManager.default.removeItem(at: animationURL)
        if CGImageSourceGetCount(src) > 1, CGImageSourceGetType(src) as String? == UTType.gif.identifier {
            try? data.write(to: animationURL, options: .atomic)   // whole or not at all, for whoever reads it
        }
        #endif

        let maxPixelSize = 600
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? vectorThumbnail(from: data, maxPixelSize: maxPixelSize) else { return nil }

        // The disk cache is best-effort (Caches can be purged at any time), so a failed write
        // only means the thumbnail is re-fetched next launch.
        let pngData = NSMutableData()
        if let destination = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, cg, nil)
            if CGImageDestinationFinalize(destination) {
                try? (pngData as Data).write(to: fileURL)
            }
        }
        return cg
    }

    /// An SVG, which ImageIO doesn't read, drawn with its longest side `maxPixelSize`, however
    /// small it says it is: it's drawn, not scaled, so it's sharp at any size. Only the Mac's
    /// NSImage reads it, as a still; the iPhone doesn't ask (getsThumbnail), and gets nil. The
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