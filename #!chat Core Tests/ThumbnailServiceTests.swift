import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import __chat

/// The thumbnail service against made-up servers, each test with a host and a folder of its own.
struct ThumbnailServiceTests {
    private let host = "\(UUID().uuidString.lowercased()).example"
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    private func service() -> ThumbnailService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWeb.self]
        return ThumbnailService(directory: folder, session: URLSession(configuration: configuration))
    }

    /// Has the server give these answers to whoever asks for `path`, in turn, the last one for good.
    private func serve(_ path: String, _ answers: FakeWeb.Answer...) -> URL {
        let url = URL(string: "https://\(host)/\(path)")!
        FakeWeb.pages.withLock { $0[url] = answers }
        return url
    }

    /// What the server was asked, as in "HEAD /a.png".
    private var requests: [String] {
        FakeWeb.requests.withLock { $0.filter { $0.host() == host }.map(\.text) }
    }

    private func message(_ text: String) -> ChatMessage {
        ChatMessage(time: .now, text: text, senderNick: "bob", isPrivmsg: true)
    }

    private func image(frames: Int = 1, as type: UTType = .png) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil)!
        for frame in 0..<frames {
            let context = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.fill(CGRect(x: frame * 8, y: 5, width: 8, height: 8))
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        }
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Waits for something the service does in its own time.
    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "it never happened")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func `A picture linked to is shown, and the next time comes from disk`() async throws {
        let link = serve("a.png", .init(type: "image/png", body: image()))
        let first = service(), said = message("look: \(link)")
        first.addThumbnails(for: said)
        try await eventually { first.thumbnails[said.id]?.first?.image != nil }
        #expect(first.thumbnails[said.id]?.map(\.url) == [link])
        #expect(first.thumbnails[said.id]?.first?.animation == nil)
        #expect(requests == ["HEAD /a.png", "GET /a.png"])

        let next = service(), again = message("\(link) again")
        next.addThumbnails(for: again)
        #expect(next.thumbnails[again.id]?.first?.image?.width == 40)   // at once
        #expect(requests.count == 2)
    }

    @Test func `An animated GIF comes with the file to play it from`() async throws {
        let gif = image(frames: 3, as: .gif)
        let link = serve("a.gif", .init(type: "image/gif", body: gif))
        let service = service(), said = message("\(link)")
        service.addThumbnails(for: said)
        try await eventually { service.thumbnails[said.id]?.first?.image != nil }
        let file = try #require(service.thumbnails[said.id]?.first?.animation)
        #expect(try Data(contentsOf: file) == gif)
    }

    @Test func `Pictures are in the order of their links, whichever comes first`() async throws {
        let slow = serve("slow.png", .init(type: "image/png", body: image(), delay: 0.3))
        let fast = serve("fast.png", .init(type: "image/png", body: image()))
        let service = service(), said = message("\(slow) then \(fast)")
        service.addThumbnails(for: said)
        try await eventually { service.thumbnails[said.id]?.contains { $0.url == fast && $0.image != nil } == true }
        try await eventually { service.thumbnails[said.id]?.count { $0.image != nil } == 2 }
        #expect(service.thumbnails[said.id]?.map(\.url) == [slow, fast])
    }

    @Test func `A picture that can't be had after all leaves no blank`() async throws {
        let gone = serve("gone.png", .init(type: "image/png"), .init(status: 404, type: "text/html"))
        let huge = serve("huge.png", .init(type: "image/png"), .init(type: "image/png", body: image() + Data(count: 11 * 1024 * 1024)))
        let broken = serve("broken.png", .init(type: "image/png", body: Data("not a picture".utf8)))
        let service = service()
        for link in [gone, huge, broken] {
            let said = message("\(link)")
            service.addThumbnails(for: said)
            try await eventually { service.thumbnails[said.id] != nil }               // its place is held...
            try await eventually { service.thumbnails[said.id]?.isEmpty == true }     // ...and given up
        }
    }

    @Test func `A server's bad moment isn't held against the link`() async throws {
        let link = serve("a.png", .init(status: 503, type: "text/html"), .init(type: "image/png", body: image()))
        let service = service()
        service.addThumbnails(for: message("\(link)"))
        try await eventually { requests.count == 1 }
        let again = message("\(link) works now")
        service.addThumbnails(for: again)
        try await eventually { service.thumbnails[again.id]?.first?.image != nil }
    }

    @Test func `A link is never followed unless the server says it's a picture`() async throws {
        let page = serve("unsubscribe", .init(type: "text/html"))
        // These would send a picture, but don't say so when asked.
        let refusals = [403, 405, 501].map { serve("\($0).png", .init(status: $0, type: "text/html"), .init(type: "image/png", body: image())) }
        let picture = serve("a.png", .init(type: "image/png", body: image(), delay: 0.2))
        let service = service(), said = message(([page] + refusals + [picture]).map(\.absoluteString).joined(separator: " "))
        service.addThumbnails(for: said)
        try await eventually { service.thumbnails[said.id]?.first?.image != nil }
        #expect(service.thumbnails[said.id]?.map(\.url) == [picture])
        #expect(requests.filter { $0.hasPrefix("GET") } == ["GET /a.png"])
        #expect(requests.count { $0.hasPrefix("HEAD") } == 5)
    }

    @Test func `A picture that arrives for a message that's gone goes nowhere`() async throws {
        let link = serve("a.png", .init(type: "image/png", body: image(), delay: 0.1))
        let service = service(), said = message("\(link)")
        service.addThumbnails(for: said)
        try await eventually { service.thumbnails[said.id] != nil }
        service.discardThumbnails(for: [said.id])
        // It's shown as soon as it's saved, so then it has arrived.
        try await eventually { try! !FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        #expect(service.thumbnails.isEmpty)
    }
}

/// The web as these tests make it up. URLSession creates one of these for each request.
private nonisolated final class FakeWeb: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status = 200
        var type: String
        var body = Data()
        /// Seconds before it's given.
        var delay = 0.0
    }

    struct Request {
        var url: URL
        var method: String
        var text: String { "\(method) \(url.path())" }
        func host() -> String? { url.host() }
    }

    static let pages = Mutex<[URL: [Answer]]>([:])
    static let requests = Mutex<[Request]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!, method = request.httpMethod!
        Self.requests.withLock { $0.append(Request(url: url, method: method)) }
        let answer = Self.pages.withLock { pages in
            pages[url]!.count > 1 ? pages[url]!.removeFirst() : pages[url]![0]
        }
        // Every request is started on the same thread, so none may keep it waiting.
        Timer.scheduledTimer(withTimeInterval: answer.delay, repeats: false) { [self] _ in
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: ["Content-Type": answer.type])!
            client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if method == "GET" { client!.urlProtocol(self, didLoad: answer.body) }
            client!.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
