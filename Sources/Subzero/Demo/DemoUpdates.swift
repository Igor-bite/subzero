#if DEBUG
import AppKit
import SubzeroCore
import SubzeroSystem

/// Updates of the demo: the running version is always the latest, and nothing can be downloaded or installed.
struct DemoUpdates: ReleaseFetching, UpdateDownloading, UpdateVerifying, BundleInstalling {
    struct Unavailable: Error {}

    let version: String

    @MainActor
    func model() -> UpdateModel {
        UpdateModel(
            currentVersion: AppVersion(version), appURL: Bundle.main.bundleURL, appName: "Subzero",
            feed: self, downloader: self, verifier: self, installer: self, defaults: .standard,
            isFrozen: { false }, pausedUntil: { nil }, terminate: { NSApp.terminate(nil) }
        )
    }

    func latestRelease() async throws -> GitHubRelease {
        GitHubRelease(tag: "v\(version)", pageURL: URL(string: "https://example.com/")!, assets: [])
    }

    func download(_ asset: GitHubRelease.Asset, into directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        throw Unavailable()
    }

    func verify(archive: URL, offer: UpdateOffer, installedApp: URL) throws -> VerifiedUpdate { throw Unavailable() }
    func recheck(_ update: VerifiedUpdate) throws { throw Unavailable() }
    func replace(installed: URL, with new: URL) throws { throw Unavailable() }
    func relaunch(_ app: URL, afterExitOf pid: Int32) throws { throw Unavailable() }
}
#endif
