import Foundation
import Synchronization
import Testing
import SubzeroCore
import SubzeroSystem

/// Serves canned responses by URL path, so tests running in parallel do not see each other's stubs.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()
    }

    private static let routes = Mutex<[String: Reply]>([:])
    private static let seen = Mutex<[String: URLRequest]>([:])

    static func serve(_ path: String, _ reply: Reply) { routes.withLock { $0[path] = reply } }
    static func request(for path: String) -> URLRequest? { seen.withLock { $0[path] } }

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.seen.withLock { $0[path] = request }
        guard let reply = Self.routes.withLock({ $0[path] }), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private let releaseJSON = """
{"html_url": "https://github.com/Igor-bite/subzero/releases/tag/v0.5.0", "tag_name": "v0.5.0", "name": "Subzero 0.5.0",
 "draft": false, "prerelease": false, "body": "notes",
 "assets": [{"name": "Subzero-0.5.0.zip", "size": 3071294, "digest": null,
             "browser_download_url": "https://github.com/Igor-bite/subzero/releases/download/v0.5.0/Subzero-0.5.0.zip"}]}
"""

struct ReleaseFeedTests {
    /// A unique repository per test routes its request to its own stub.
    private func feed() -> (ReleaseFeed, path: String) {
        let repository = "test/\(UUID().uuidString)"
        return (ReleaseFeed(repository: repository, userAgent: "Subzero/0.5.0", session: StubProtocol.session),
                "/repos/\(repository)/releases/latest")
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The changelog comes from the tag's `CHANGELOG.md` on raw.githubusercontent.com; a tag without one is nil.
    @Test func changelogOfATag() async throws {
        let repository = "test/\(UUID().uuidString)"
        let feed = ReleaseFeed(repository: repository, userAgent: "Subzero/0.5.0", session: StubProtocol.session)
        let path = "/\(repository)/v0.6.0/CHANGELOG.md"
        StubProtocol.serve(path, .init(status: 200, body: Data("## 0.6.0\n### Новое\n- x".utf8)))
        #expect(try await feed.changelog(tag: "v0.6.0") == "## 0.6.0\n### Новое\n- x")
        let request = try #require(StubProtocol.request(for: path))
        #expect(request.url?.host() == "raw.githubusercontent.com")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Subzero/0.5.0")

        StubProtocol.serve("/\(repository)/v0.7.0/CHANGELOG.md", .init(status: 404))
        #expect(try await feed.changelog(tag: "v0.7.0") == nil)
        // Only a version tag goes into the URL.
        #expect(try await feed.changelog(tag: "../main") == nil)
    }

    @Test func sendsUserAgentAndAccept() async throws {
        let (feed, path) = feed()
        StubProtocol.serve(path, .init(status: 200, body: Data(releaseJSON.utf8)))
        _ = try await feed.latestRelease()
        let request = try #require(StubProtocol.request(for: path))
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Subzero/0.5.0")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        // Nothing about the user's locale: URLSession would otherwise add the system languages.
        #expect(request.value(forHTTPHeaderField: "Accept-Language") == "en")
        #expect(request.url?.host() == "api.github.com")
        #expect(request.timeoutInterval == 15)
    }

    @Test func defaultFeedTargetsSubzeroRepository() {
        #expect(ReleaseFeed.repository == "Igor-bite/subzero")
    }

    @Test func decodesLatestRelease() async throws {
        let (feed, path) = feed()
        StubProtocol.serve(path, .init(status: 200, body: Data(releaseJSON.utf8)))
        #expect(try await feed.latestRelease().tag == "v0.5.0")
    }

    @Test func rateLimitedResponseIsReported() async throws {
        let (feed, path) = feed()
        StubProtocol.serve(path, .init(status: 403, headers: ["x-ratelimit-remaining": "0"]))
        await #expect(throws: ReleaseFeedError.rateLimited) { try await feed.latestRelease() }
        StubProtocol.serve(path, .init(status: 429))
        await #expect(throws: ReleaseFeedError.rateLimited) { try await feed.latestRelease() }
    }

    @Test func serverErrorIsReported() async throws {
        let (feed, path) = feed()
        StubProtocol.serve(path, .init(status: 502))
        await #expect(throws: ReleaseFeedError.http(502)) { try await feed.latestRelease() }
        StubProtocol.serve(path, .init(status: 403))
        await #expect(throws: ReleaseFeedError.http(403)) { try await feed.latestRelease() }
    }

    @Test func garbageBodyIsInvalidResponse() async throws {
        let (feed, path) = feed()
        StubProtocol.serve(path, .init(status: 200, body: Data("<html>".utf8)))
        await #expect(throws: ReleaseFeedError.invalidResponse) { try await feed.latestRelease() }
    }

    private func asset(size: Int) -> (GitHubRelease.Asset, path: String) {
        let path = "/dl/\(UUID().uuidString)/Subzero-0.6.0.zip"
        return (GitHubRelease.Asset(name: "Subzero-0.6.0.zip", size: size, digest: nil,
                                    downloadURL: URL(string: "https://github.com\(path)")!), path)
    }

    @Test func downloadWritesFileAndReportsProgress() async throws {
        let body = Data((0..<1000).map { UInt8($0 % 251) })
        let (asset, path) = asset(size: 1000)
        StubProtocol.serve(path, .init(status: 200, body: body))
        let dir = try tempDir()
        let reported = Mutex<[Double]>([])
        let file = try await UpdateDownloader(userAgent: "Subzero/0.5.0", session: StubProtocol.session)
            .download(asset, into: dir) { value in reported.withLock { $0.append(value) } }
        #expect(file == dir.appendingPathComponent("Subzero-0.6.0.zip"))
        #expect(try Data(contentsOf: file) == body)
        #expect(reported.withLock { $0.last } == 1.0)
        let request = try #require(StubProtocol.request(for: path))
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Subzero/0.5.0")
        #expect(request.value(forHTTPHeaderField: "Accept-Language") == "en")
    }

    @Test func downloadRejectsSizeMismatch() async throws {
        for (served, declared) in [(1000, 999), (999, 1000)] {
            let (asset, path) = asset(size: declared)
            StubProtocol.serve(path, .init(status: 200, body: Data(count: served)))
            let dir = try tempDir()
            await #expect(throws: UpdateDownloadError.self) {
                _ = try await UpdateDownloader(userAgent: "Subzero/0.5.0", session: StubProtocol.session).download(asset, into: dir) { _ in }
            }
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(asset.name).path))
        }
    }

    @Test func downloadReportsHTTPError() async throws {
        let (asset, path) = asset(size: 10)
        StubProtocol.serve(path, .init(status: 404))
        await #expect(throws: UpdateDownloadError.http(404)) {
            _ = try await UpdateDownloader(userAgent: "Subzero/0.5.0", session: StubProtocol.session).download(asset, into: try tempDir()) { _ in }
        }
    }
}
