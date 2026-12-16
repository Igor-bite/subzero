import Foundation
import Observation
import SubzeroCore
import SubzeroSystem

/// In-app updates from GitHub Releases: checks, downloads, verifies and installs, then restarts the app.
/// Never installs while something is frozen (quitting would release it), and carries a pause across the restart.
@MainActor @Observable final class UpdateModel {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateOffer)
        case downloading(UpdateOffer, progress: Double)
        case verifying(UpdateOffer)
        /// Verified and staged, waiting for the install block to clear.
        case ready(UpdateOffer, VerifiedUpdate)
        case installing(UpdateOffer)
        case failed(String, offer: UpdateOffer?)
    }

    enum Keys {
        static let autoCheck = "autoCheckUpdates"
        static let lastCheck = "lastUpdateCheck"
        static let dismissed = "dismissedUpdateVersion"
        static let pauseHandoff = "updatePauseHandoff"
    }

    private(set) var state: State = .idle
    private(set) var lastCheck: Date?
    /// Failures of automatic checks: shown in the «Обновления» page only.
    private(set) var lastCheckError: String?
    private(set) var dismissedVersion: String?
    /// What changed from the running version up to the offered one, newest first: from `CHANGELOG.md`
    /// of the offered tag, else from the release's own notes. Empty when neither says anything.
    private(set) var changes: [Changelog.Release] = []
    var autoCheck: Bool {
        didSet { defaults.set(autoCheck, forKey: Keys.autoCheck) }
    }

    let currentVersion: AppVersion?
    let appURL: URL

    @ObservationIgnored private let appName: String
    @ObservationIgnored private let feed: any ReleaseFetching
    @ObservationIgnored private let downloader: any UpdateDownloading
    @ObservationIgnored private let verifier: any UpdateVerifying
    @ObservationIgnored private let installer: any BundleInstalling
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let downloadDirectory: URL
    @ObservationIgnored private let isFrozen: @MainActor () -> Bool
    @ObservationIgnored private let pausedUntil: @MainActor () -> Date?
    @ObservationIgnored private let location: @MainActor (URL, Bool) -> InstallConditions
    @ObservationIgnored private let terminate: @MainActor () -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var scheduleTask: Task<Void, Never>?
    /// Where the app lives, read once and refreshed before installing (cheap to keep, slow-ish to read every frame).
    private var place: InstallConditions

    init(
        currentVersion: AppVersion?,
        appURL: URL,
        appName: String,
        feed: any ReleaseFetching,
        downloader: any UpdateDownloading,
        verifier: any UpdateVerifying,
        installer: any BundleInstalling,
        defaults: UserDefaults,
        downloadDirectory: URL = UpdateFiles.directory,
        isFrozen: @escaping @MainActor () -> Bool,
        pausedUntil: @escaping @MainActor () -> Date?,
        location: @escaping @MainActor (URL, Bool) -> InstallConditions = InstallLocation.conditions,
        terminate: @escaping @MainActor () -> Void,
        now: @escaping () -> Date = Date.init
    ) {
        self.currentVersion = currentVersion
        self.appURL = appURL
        self.appName = appName
        self.feed = feed
        self.downloader = downloader
        self.verifier = verifier
        self.installer = installer
        self.defaults = defaults
        self.downloadDirectory = downloadDirectory
        self.isFrozen = isFrozen
        self.pausedUntil = pausedUntil
        self.location = location
        self.terminate = terminate
        self.now = now
        autoCheck = defaults.object(forKey: Keys.autoCheck) as? Bool ?? true
        lastCheck = defaults.object(forKey: Keys.lastCheck) as? Date
        dismissedVersion = defaults.string(forKey: Keys.dismissed)
        place = location(appURL, false)
    }

    // MARK: Derived state

    /// The update being offered or worked on.
    var offer: UpdateOffer? {
        switch state {
        case .available(let offer), .downloading(let offer, _), .verifying(let offer), .ready(let offer, _), .installing(let offer):
            offer
        case .failed(_, let offer):
            offer
        case .idle, .checking, .upToDate:
            nil
        }
    }

    /// Why the update cannot be installed right now, if it cannot.
    var block: UpdateBlock? {
        var conditions = place
        conditions.somethingFrozen = isFrozen()
        return updateBlock(conditions)
    }

    /// The pause that will carry over the update restart, if protection is paused.
    var pauseToKeep: Date? { pausedUntil() }

    var showsMenuCard: Bool {
        guard let offer else { return false }
        return offer.version.description != dismissedVersion
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing: true
        default: false
        }
    }

    // MARK: Actions

    /// «Обновления» opened: checks right away, unless automatic checks are off or the last one is under
    /// a minute old (switching pages back and forth must not run into GitHub's hourly limit).
    /// Shows its progress like «Проверить сейчас» while nothing is offered; with an offer it checks quietly
    /// so a failure cannot hide the offer.
    func checkOnOpen() async {
        guard autoCheck, !isBusy else { return }
        if let lastCheck, (0..<UpdateSchedule.reopenGap).contains(now().timeIntervalSince(lastCheck)) { return }
        await check(userInitiated: offer == nil)
    }

    /// Asks GitHub for the latest release. Automatic checks fail silently (see `lastCheckError`)
    /// and never disturb an update already offered.
    func check(userInitiated: Bool) async {
        guard !isBusy else { return }
        let previous = state
        if userInitiated { state = .checking }
        let started = state
        do {
            let release = try await feed.latestRelease()
            let checkedAt = now()
            lastCheck = checkedAt
            defaults.set(checkedAt, forKey: Keys.lastCheck)
            lastCheckError = nil
            // An update started while GitHub was answering: its state wins.
            guard state == started else { return }
            let current = currentVersion ?? AppVersion("0.0.0")!
            guard let offer = try updateOffer(for: release, appName: appName, current: current) else {
                state = .upToDate
                changes = []
                return
            }
            if case .ready(let staged, _) = previous, staged.version == offer.version {
                state = previous
            } else {
                state = .available(offer)
            }
            await loadChanges(for: offer)
        } catch {
            let text = updateErrorText(error)
            guard state == started else {
                lastCheckError = text
                return
            }
            if userInitiated {
                state = .failed(text, offer: nil)
            } else {
                lastCheckError = text
                state = previous
            }
        }
    }

    /// Best effort: a changelog that cannot be had leaves the release notes, never a failed check.
    private func loadChanges(for offer: UpdateOffer) async {
        var releases: [Changelog.Release] = []
        if let text = try? await feed.changelog(tag: offer.release.tag) {
            releases = Changelog(markdown: text).releases(after: currentVersion, upTo: offer.version)
        }
        if releases.isEmpty, let notes = offer.release.notes {
            releases = Changelog(markdown: "## \(offer.version)\n" + notes).releases(after: nil, upTo: offer.version)
        }
        // Another check or a dismissal moved on meanwhile.
        guard self.offer?.version == offer.version else { return }
        changes = releases
    }

    /// Downloads and verifies the offered update, then installs it unless something blocks that.
    func update() async {
        guard !isBusy, let offer else { return }
        if case .ready = state {
            install()
            return
        }
        state = .downloading(offer, progress: 0)
        do {
            let file = try await downloader.download(offer.asset, into: downloadDirectory) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, case .downloading(let current, _) = self.state, current == offer else { return }
                    self.state = .downloading(offer, progress: fraction)
                }
            }
            state = .verifying(offer)
            let verifier = verifier
            let appURL = appURL
            let verified = try await Task.detached {
                try verifier.verify(archive: file, offer: offer, installedApp: appURL)
            }.value
            try? FileManager.default.removeItem(at: file)
            state = .ready(offer, verified)
            install()
        } catch {
            state = .failed(updateErrorText(error), offer: offer)
        }
    }

    /// Replaces the app with the staged update and quits; the helper starts the new version.
    /// Stays `.ready` while something blocks the install.
    func install() {
        guard case .ready(let offer, let verified) = state else { return }
        place = location(appURL, false)
        guard block == nil else { return }
        do {
            try verifier.recheck(verified)
        } catch {
            try? FileManager.default.removeItem(at: verified.stagingDirectory)
            state = .failed(updateErrorText(error), offer: offer)
            return
        }
        state = .installing(offer)
        let handedOff = writePauseHandoff()
        do {
            try installer.replace(installed: appURL, with: verified.appURL)
            try? FileManager.default.removeItem(at: verified.stagingDirectory)
            try installer.relaunch(appURL, afterExitOf: getpid())
        } catch {
            if handedOff { defaults.removeObject(forKey: Keys.pauseHandoff) }
            state = .failed(updateErrorText(error), offer: offer)
            return
        }
        terminate()
    }

    /// «Проверить обновления…» from the app or Dock menu: show the «Обновления» page and check now.
    func checkFromMenu() {
        WindowOpener.shared.openSettings(page: .updates)
        Task { await check(userInitiated: true) }
    }

    /// Hides the menu card until a newer version shows up.
    func dismiss() {
        guard let offer else { return }
        dismissedVersion = offer.version.description
        defaults.set(dismissedVersion, forKey: Keys.dismissed)
    }

    /// First automatic check 10 s after launch, then every 5 minutes looks whether an hour has passed
    /// (waking hourly would often land just short of the hour after a slow answer and skip a whole one).
    func startSchedule() {
        guard scheduleTask == nil else { return }
        scheduleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while !Task.isCancelled {
                guard let self else { return }
                if self.autoCheck, UpdateSchedule.isDue(lastCheck: self.lastCheck, now: self.now()) {
                    await self.check(userInitiated: false)
                }
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    #if DEBUG
    /// Snapshots only: show a given state without network or files.
    func debugSet(_ state: State) {
        self.state = state
    }
    #endif

    // MARK: Pause across the restart

    private func writePauseHandoff() -> Bool {
        guard let until = pausedUntil(),
              let data = try? JSONEncoder().encode(PauseHandoff(until: until, writtenAt: now()))
        else { return false }
        defaults.set(data, forKey: Keys.pauseHandoff)
        return true
    }

    /// The pause end left by the version that installed this one, if fresh. Reads it once: the record is removed.
    static func takePauseHandoff(from defaults: UserDefaults, now: Date) -> Date? {
        guard let data = defaults.data(forKey: Keys.pauseHandoff) else { return nil }
        defaults.removeObject(forKey: Keys.pauseHandoff)
        return (try? JSONDecoder().decode(PauseHandoff.self, from: data))?.restorableUntil(now: now)
    }
}
