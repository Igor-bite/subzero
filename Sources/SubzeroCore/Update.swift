import Foundation

/// Release version `major.minor.patch`, as Subzero tags (`v0.5.0`) and bundles (`0.5.0`) carry it.
public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    /// Accepts `1.2.3` and `v1.2.3`: exactly three non-negative decimal numbers, nothing else.
    public init?(_ text: String) {
        let body = text.hasPrefix("v") ? text.dropFirst() : Substring(text)
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber), let value = Int(part) else { return nil }
            numbers.append(value)
        }
        (major, minor, patch) = (numbers[0], numbers[1], numbers[2])
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// The fields of a GitHub release (`GET /repos/{owner}/{repo}/releases/latest`) the updater needs.
public struct GitHubRelease: Decodable, Equatable, Sendable {
    public struct Asset: Decodable, Equatable, Sendable {
        public let name: String
        public let size: Int
        /// `sha256:<hex>` for assets uploaded since mid-2025; absent on older ones.
        public let digest: String?
        public let downloadURL: URL

        public init(name: String, size: Int, digest: String?, downloadURL: URL) {
            self.name = name
            self.size = size
            self.digest = digest
            self.downloadURL = downloadURL
        }

        enum CodingKeys: String, CodingKey {
            case name, size, digest
            case downloadURL = "browser_download_url"
        }
    }

    public let tag: String
    public let name: String?
    /// Release notes, Markdown.
    public let notes: String?
    public let pageURL: URL
    public let draft: Bool
    public let prerelease: Bool
    public let assets: [Asset]

    public init(tag: String, name: String? = nil, notes: String? = nil, pageURL: URL, draft: Bool = false, prerelease: Bool = false, assets: [Asset]) {
        self.tag = tag
        self.name = name
        self.notes = notes
        self.pageURL = pageURL
        self.draft = draft
        self.prerelease = prerelease
        self.assets = assets
    }

    enum CodingKeys: String, CodingKey {
        case tag = "tag_name"
        case name
        case notes = "body"
        case pageURL = "html_url"
        case draft, prerelease, assets
    }

    public var version: AppVersion? { AppVersion(tag) }

    public static func decode(_ data: Data) throws -> GitHubRelease {
        try JSONDecoder().decode(GitHubRelease.self, from: data)
    }
}

/// A release newer than the running app, with the archive to install.
public struct UpdateOffer: Equatable, Sendable {
    public let release: GitHubRelease
    public let version: AppVersion
    public let asset: GitHubRelease.Asset
    /// Lowercase hex SHA-256 of the archive from the asset's `digest`, if GitHub published one.
    public let sha256: String?

    public init(release: GitHubRelease, version: AppVersion, asset: GitHubRelease.Asset, sha256: String?) {
        self.release = release
        self.version = version
        self.asset = asset
        self.sha256 = sha256
    }
}

public enum UpdateFeedError: Error, Equatable, Sendable {
    /// The tag is not `vX.Y.Z`.
    case malformedTag(String)
    /// A draft or pre-release.
    case unpublished
    /// No archive with the expected name (the name is given).
    case missingAsset(String)
    /// The archive is bigger than the updater accepts (its size is given).
    case assetTooLarge(Int)
}

/// The update `release` offers over `current`, or `nil` when it is not newer.
/// The archive must be named exactly `"\(appName)-\(version).zip"`.
public func updateOffer(
    for release: GitHubRelease,
    appName: String,
    current: AppVersion,
    maxAssetSize: Int = 200_000_000
) throws(UpdateFeedError) -> UpdateOffer? {
    guard !release.draft, !release.prerelease else { throw .unpublished }
    guard let version = release.version else { throw .malformedTag(release.tag) }
    guard version > current else { return nil }
    let expected = "\(appName)-\(version).zip"
    guard let asset = release.assets.first(where: { $0.name == expected }) else { throw .missingAsset(expected) }
    guard asset.size <= maxAssetSize else { throw .assetTooLarge(asset.size) }
    return UpdateOffer(release: release, version: version, asset: asset, sha256: sha256(fromDigest: asset.digest))
}

private func sha256(fromDigest digest: String?) -> String? {
    guard let digest, digest.hasPrefix("sha256:") else { return nil }
    let hex = digest.dropFirst("sha256:".count).lowercased()
    guard !hex.isEmpty, hex.allSatisfy(\.isHexDigit) else { return nil }
    return hex
}

/// When automatic update checks run.
public enum UpdateSchedule {
    public static let interval: TimeInterval = 3600
    /// Opening «Обновления» checks again only after this long.
    public static let reopenGap: TimeInterval = 60

    /// A check is due when there was none, the last one is at least `interval` old, or the clock moved back.
    public static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        let age = now.timeIntervalSince(lastCheck)
        return age < 0 || age >= interval
    }
}
