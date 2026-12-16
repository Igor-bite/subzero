import Foundation
import Synchronization
import Testing
import SubzeroCore
import SubzeroSystem
@testable import Subzero

// MARK: - Fakes

private func release(_ version: String) -> GitHubRelease {
    let name = "Subzero-\(version).zip"
    let asset = GitHubRelease.Asset(name: name, size: 10, digest: nil, downloadURL: URL(string: "https://example.com/\(name)")!)
    return GitHubRelease(tag: "v\(version)", notes: "notes", pageURL: URL(string: "https://example.com/v\(version)")!, assets: [asset])
}

private final class FakeFeed: ReleaseFetching, @unchecked Sendable {
    let result = Mutex<Result<GitHubRelease, ReleaseFeedError>>(.success(release("0.5.0")))
    let delay = Mutex<Duration>(.zero)
    let changelogText = Mutex<String?>(nil)
    let calls = Mutex(0)
    func changelog(tag: String) async throws -> String? { changelogText.withLock { $0 } }
    func latestRelease() async throws -> GitHubRelease {
        calls.withLock { $0 += 1 }
        let delay = delay.withLock { $0 }
        if delay > .zero { try? await Task.sleep(for: delay) }
        return try result.withLock { $0 }.get()
    }
}

private final class FakeDownloader: UpdateDownloading, @unchecked Sendable {
    let calls = Mutex(0)
    /// Runs inside every download, before it finishes.
    let during: @Sendable () async -> Void
    init(during: @escaping @Sendable () async -> Void = {}) { self.during = during }

    func download(_ asset: GitHubRelease.Asset, into directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        calls.withLock { $0 += 1 }
        await during()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(asset.name)
        try Data(count: asset.size).write(to: file)
        progress(1)
        return file
    }
}

private struct FakeVerifier: UpdateVerifying {
    let root: URL
    var recheckFails = false
    func recheck(_ update: VerifiedUpdate) throws {
        if recheckFails { throw UpdateVerifyError.signatureRejected("changed") }
    }
    func verify(archive: URL, offer: UpdateOffer, installedApp: URL) throws -> VerifiedUpdate {
        let staging = root.appendingPathComponent("staging-\(UUID().uuidString)")
        let app = staging.appendingPathComponent("Subzero.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        return VerifiedUpdate(appURL: app, version: offer.version, stagingDirectory: staging)
    }
}

private final class FakeInstaller: BundleInstalling, @unchecked Sendable {
    let replaced = Mutex(0)
    let relaunched = Mutex(0)
    let failReplace: Bool
    init(failReplace: Bool = false) { self.failReplace = failReplace }

    func replace(installed: URL, with new: URL) throws {
        if failReplace { throw CocoaError(.fileWriteNoPermission) }
        replaced.withLock { $0 += 1 }
    }

    func relaunch(_ app: URL, afterExitOf pid: Int32) throws { relaunched.withLock { $0 += 1 } }
}

@MainActor private final class Box {
    var frozen = false
    var pausedUntil: Date?
    var terminated = 0
    /// Moves the model's clock this far past the harness's `now`.
    var elapsed: TimeInterval = 0
}

@MainActor
private struct Harness {
    let model: UpdateModel
    let box: Box
    let feed: FakeFeed
    let downloader: FakeDownloader
    let installer: FakeInstaller
    let defaults: UserDefaults
    let now: Date

    init(current: String = "0.4.2", downloader: FakeDownloader = FakeDownloader(), installer: FakeInstaller = FakeInstaller(), box: Box = Box(), recheckFails: Bool = false) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-model-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: "subzero-tests-\(UUID().uuidString)")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let feed = FakeFeed()
        self.box = box
        self.feed = feed
        self.downloader = downloader
        self.installer = installer
        self.defaults = defaults
        self.now = now
        model = UpdateModel(
            currentVersion: AppVersion(current), appURL: root.appendingPathComponent("Applications/Subzero.app"), appName: "Subzero",
            feed: feed, downloader: downloader, verifier: FakeVerifier(root: root, recheckFails: recheckFails), installer: installer,
            defaults: defaults, downloadDirectory: root.appendingPathComponent("downloads"),
            isFrozen: { box.frozen },
            pausedUntil: { box.pausedUntil },
            location: { app, frozen in
                InstallConditions(hasTeamID: true, appPath: app.path, volumeIsReadOnly: false, folderIsWritable: true, somethingFrozen: frozen)
            },
            terminate: { box.terminated += 1 },
            now: { now.addingTimeInterval(box.elapsed) }
        )
    }
}

// MARK: - Tests

@MainActor
struct UpdateModelTests {
    @Test func checkFindsNewerRelease() async throws {
        let h = Harness()
        await h.model.check(userInitiated: true)
        guard case .available(let offer) = h.model.state else { Issue.record("state \(h.model.state)"); return }
        #expect(offer.version == AppVersion("0.5.0"))
        #expect(h.model.lastCheck == h.now)
        #expect(h.defaults.object(forKey: "lastUpdateCheck") as? Date == h.now)
        #expect(h.model.showsMenuCard)
    }

    /// The page shows every version between the installed one and the offered one, from the changelog.
    @Test func checkLoadsChangesSinceTheInstalledVersion() async {
        let h = Harness(current: "0.4.2")
        h.feed.changelogText.withLock {
            $0 = "## 0.5.0 — 1 декабря\n### Новое\n- a\n## 0.4.3\n### Исправлено\n- b\n## 0.4.2\n### Новое\n- old"
        }
        await h.model.check(userInitiated: true)
        #expect(h.model.changes.map(\.version.description) == ["0.5.0", "0.4.3"])
        #expect(ChangesTexts.summary(h.model.changes) == "1 новая возможность, 1 исправление")
        #expect(ChangesTexts.span(h.model.changes, current: h.model.currentVersion) == "С вашей 0.4.2 вышло 2 версии")
    }

    /// No changelog: the release's own notes, if they say anything; the generated compare link does not.
    @Test func changesFallBackToReleaseNotes() async {
        let h = Harness()
        await h.model.check(userInitiated: true)
        #expect(h.model.changes.isEmpty)

        let notes = Harness()
        notes.feed.result.withLock {
            let r = release("0.5.0")
            $0 = .success(GitHubRelease(tag: r.tag, notes: "**Исправлено**\n- c", pageURL: r.pageURL, assets: r.assets))
        }
        await notes.model.check(userInitiated: true)
        #expect(notes.model.changes.first?.sections.first?.items == ["c"])
        #expect(ChangesTexts.versionTitle(notes.model.changes[0]) == "Версия 0.5.0")
    }

    @Test func checkReportsUpToDate() async {
        let h = Harness(current: "0.5.0")
        await h.model.check(userInitiated: true)
        #expect(h.model.state == .upToDate)
        #expect(!h.model.showsMenuCard)
    }

    @Test func autoCheckFailureStaysOutOfMenu() async {
        let h = Harness()
        h.feed.result.withLock { $0 = .failure(.rateLimited) }
        await h.model.check(userInitiated: false)
        #expect(h.model.state == .idle)
        #expect(!h.model.showsMenuCard)
        #expect(h.model.lastCheckError != nil)
    }

    /// Opening «Обновления» checks at once, but not again within a minute.
    @Test func openingThePageChecksUnlessJustChecked() async {
        let h = Harness()
        await h.model.checkOnOpen()
        #expect(h.feed.calls.withLock { $0 } == 1)
        #expect(h.model.offer?.version == AppVersion("0.5.0"))

        h.box.elapsed = 30
        await h.model.checkOnOpen()
        #expect(h.feed.calls.withLock { $0 } == 1)

        h.box.elapsed = 60
        await h.model.checkOnOpen()
        #expect(h.feed.calls.withLock { $0 } == 2)
    }

    /// With an update offered, a failed check on opening the page keeps the offer.
    @Test func openingThePageKeepsTheOfferOnFailure() async {
        let h = Harness()
        await h.model.check(userInitiated: true)
        h.feed.result.withLock { $0 = .failure(.rateLimited) }
        h.box.elapsed = 120
        await h.model.checkOnOpen()
        #expect(h.feed.calls.withLock { $0 } == 2)
        #expect(h.model.offer?.version == AppVersion("0.5.0"))
        #expect(h.model.lastCheckError != nil)
    }

    /// Automatic checks off: opening the page sends nothing.
    @Test func openingThePageRespectsAutoCheckOff() async {
        let h = Harness()
        h.model.autoCheck = false
        await h.model.checkOnOpen()
        #expect(h.feed.calls.withLock { $0 } == 0)
    }

    @Test func manualCheckFailureIsShown() async {
        let h = Harness()
        h.feed.result.withLock { $0 = .failure(.rateLimited) }
        await h.model.check(userInitiated: true)
        guard case .failed(_, let offer) = h.model.state else { Issue.record("state \(h.model.state)"); return }
        #expect(offer == nil)
    }

    @Test func updateInstallsAndTerminates() async {
        let h = Harness()
        await h.model.check(userInitiated: true)
        await h.model.update()
        #expect(h.installer.replaced.withLock { $0 } == 1)
        #expect(h.installer.relaunched.withLock { $0 } == 1)
        #expect(h.box.terminated == 1)
    }

    @Test func freezeDuringDownloadStopsBeforeInstall() async {
        let box = Box()
        let h = Harness(downloader: FakeDownloader(during: { await MainActor.run { box.frozen = true } }), box: box)
        await h.model.check(userInitiated: true)
        await h.model.update()
        guard case .ready = h.model.state else { Issue.record("state \(h.model.state)"); return }
        #expect(h.model.block == .frozen)
        #expect(h.installer.replaced.withLock { $0 } == 0)
        #expect(box.terminated == 0)

        box.frozen = false
        #expect(h.model.block == nil)
        h.model.install()
        #expect(h.installer.replaced.withLock { $0 } == 1)
        #expect(box.terminated == 1)
    }

    @Test func pauseIsHandedOff() async {
        let box = Box()
        let h = Harness(box: box)
        box.pausedUntil = h.now.addingTimeInterval(600)
        await h.model.check(userInitiated: true)
        await h.model.update()
        #expect(UpdateModel.takePauseHandoff(from: h.defaults, now: h.now.addingTimeInterval(5)) == h.now.addingTimeInterval(600))
        #expect(UpdateModel.takePauseHandoff(from: h.defaults, now: h.now.addingTimeInterval(6)) == nil)
    }

    @Test func noPauseWritesNoHandoff() async {
        let h = Harness()
        await h.model.check(userInitiated: true)
        await h.model.update()
        #expect(h.defaults.data(forKey: "updatePauseHandoff") == nil)
    }

    @Test func installFailureKeepsAppRunning() async {
        let box = Box()
        let h = Harness(installer: FakeInstaller(failReplace: true), box: box)
        box.pausedUntil = .distantFuture
        await h.model.check(userInitiated: true)
        await h.model.update()
        guard case .failed(_, let offer) = h.model.state else { Issue.record("state \(h.model.state)"); return }
        #expect(offer?.version == AppVersion("0.5.0"))
        #expect(box.terminated == 0)
        #expect(h.defaults.data(forKey: "updatePauseHandoff") == nil)
    }

    @Test func secondUpdateWhileBusyIsIgnored() async {
        let h = Harness(downloader: FakeDownloader(during: { try? await Task.sleep(for: .milliseconds(50)) }))
        await h.model.check(userInitiated: true)
        async let first: Void = h.model.update()
        async let second: Void = h.model.update()
        _ = await (first, second)
        #expect(h.downloader.calls.withLock { $0 } == 1)
    }

    @Test func autoCheckInFlightDoesNotOverrideUpdate() async throws {
        let h = Harness()
        await h.model.check(userInitiated: true)
        h.feed.delay.withLock { $0 = .milliseconds(200) }
        let auto = Task { await h.model.check(userInitiated: false) }
        try await Task.sleep(for: .milliseconds(20))   // the automatic check is waiting for GitHub
        await h.model.update()
        await auto.value
        #expect(h.box.terminated == 1)
        #expect(h.model.state == .installing(h.model.offer!))
    }

    @Test func stagedUpdateIsRecheckedBeforeReplace() async {
        let box = Box()
        let h = Harness(box: box, recheckFails: true)
        await h.model.check(userInitiated: true)
        await h.model.update()
        guard case .failed(let message, _) = h.model.state else { Issue.record("state \(h.model.state)"); return }
        #expect(message == "подпись не совпадает с установленной версией")
        #expect(h.installer.replaced.withLock { $0 } == 0)
        #expect(box.terminated == 0)
    }

    @Test func dismissHidesCardForThatVersionOnly() async {
        let h = Harness()
        await h.model.check(userInitiated: true)
        h.model.dismiss()
        #expect(!h.model.showsMenuCard)
        #expect(h.defaults.string(forKey: "dismissedUpdateVersion") == "0.5.0")
        h.feed.result.withLock { $0 = .success(release("0.6.0")) }
        await h.model.check(userInitiated: false)
        #expect(h.model.showsMenuCard)
    }

    @Test func autoCheckSettingIsPersisted() {
        let h = Harness()
        #expect(h.model.autoCheck)
        h.model.autoCheck = false
        #expect(h.defaults.object(forKey: "autoCheckUpdates") as? Bool == false)
    }
}
