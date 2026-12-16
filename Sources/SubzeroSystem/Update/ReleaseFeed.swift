import Foundation
import SubzeroCore

/// Source of the latest published release.
public protocol ReleaseFetching: Sendable {
    func latestRelease() async throws -> GitHubRelease
    /// `CHANGELOG.md` as of `tag`; nil when this source has none.
    func changelog(tag: String) async throws -> String?
}

extension ReleaseFetching {
    public func changelog(tag: String) async throws -> String? { nil }
}

public enum ReleaseFeedError: Error, Equatable, Sendable {
    /// GitHub's unauthenticated limit (60 requests an hour per IP) is used up.
    case rateLimited
    case http(Int)
    /// Not a release JSON.
    case invalidResponse
}

/// `GET https://api.github.com/repos/<repository>/releases/latest`, and the changelog of a release from
/// `raw.githubusercontent.com`. Sends nothing about the user beyond the app version in `User-Agent`.
public struct ReleaseFeed: ReleaseFetching {
    public static let repository = "Igor-bite/subzero"
    /// A changelog bigger than this is not a changelog.
    static let maxChangelogSize = 1_000_000

    private let repository: String
    private let url: URL
    private let userAgent: String
    private let session: URLSession

    public init(repository: String = Self.repository, userAgent: String, session: URLSession = .shared) {
        self.repository = repository
        url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        self.userAgent = userAgent
        self.session = session
    }

    public func latestRelease() async throws -> GitHubRelease {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ReleaseFeedError.invalidResponse }
        switch http.statusCode {
        case 200..<300:
            do { return try GitHubRelease.decode(data) } catch { throw ReleaseFeedError.invalidResponse }
        case 429:
            throw ReleaseFeedError.rateLimited
        case 403 where http.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0":
            throw ReleaseFeedError.rateLimited
        default:
            throw ReleaseFeedError.http(http.statusCode)
        }
    }

    /// `https://raw.githubusercontent.com/<repository>/<tag>/CHANGELOG.md`. Nil when the tag has none (404).
    public func changelog(tag: String) async throws -> String? {
        guard AppVersion(tag) != nil,
              let url = URL(string: "https://raw.githubusercontent.com/\(repository)/\(tag)/CHANGELOG.md")
        else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ReleaseFeedError.invalidResponse }
        switch http.statusCode {
        case 200..<300:
            guard data.count <= Self.maxChangelogSize, let text = String(data: data, encoding: .utf8) else {
                throw ReleaseFeedError.invalidResponse
            }
            return text
        case 404:
            return nil
        case 429:
            throw ReleaseFeedError.rateLimited
        default:
            throw ReleaseFeedError.http(http.statusCode)
        }
    }
}
