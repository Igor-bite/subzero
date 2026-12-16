import Foundation
import NetworkExtension
import SubzeroCore
import SystemExtensions
import Testing
@testable import SubzeroSystem

/// The parts of the filter link that need no NetworkExtension or SystemExtensions call.
@MainActor
@Suite struct FilterLinkTests {
    private let appURL = URL(filePath: "/Applications/Subzero.app", directoryHint: .isDirectory)
    private let embedded = "/Applications/Subzero.app/Contents/Library/SystemExtensions/com.example.subzero.filter.systemextension"
    private let info: [String: Any] = [
        FilterConfiguration.bundleIDKey: "com.example.subzero.filter",
        FilterConfiguration.machServiceKey: "ABCDE12345.com.example.subzero.filter.xpc",
    ]

    private func ip(_ s: String) -> SubzeroCore.IPAddress { SubzeroCore.IPAddress(s)! }

    private func resolve(
        info: [String: Any]? = nil, teamID: String? = "ABCDE12345", existing: Set<String>? = nil
    ) -> FilterConfiguration? {
        FilterConfiguration.resolve(
            info: info ?? self.info, bundleURL: appURL, teamID: teamID,
            fileExists: { (existing ?? [embedded]).contains($0) })
    }

    // MARK: - Configuration

    /// The test runner has no filter keys and no embedded extension, like an ad-hoc build.
    @Test func filterUnavailableWithoutEmbeddedExtension() {
        #expect(FilterConfiguration.fromMainBundle() == nil)
        let system = FakeFilterSystem()
        let link = FilterLink(configuration: FilterConfiguration.fromMainBundle(), bundleURL: appURL, system: system)
        #expect(link.state == .unavailable)
        link.enable(explicit: true)
        link.send(FilterLink.placeholderSnapshot)
        link.disable()
        #expect(link.state == .unavailable)
        #expect(system.calls.isEmpty)
    }

    @Test func configurationNeedsKeysExtensionAndTeam() throws {
        let configuration = try #require(resolve())
        #expect(configuration.filterBundleID == "com.example.subzero.filter")
        #expect(configuration.machService == "ABCDE12345.com.example.subzero.filter.xpc")
        #expect(configuration.peerRequirement == #"identifier "com.example.subzero.filter" and anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345""#)

        #expect(resolve(info: [FilterConfiguration.bundleIDKey: "com.example.subzero.filter"]) == nil)
        #expect(resolve(info: [FilterConfiguration.machServiceKey: "ABCDE12345.x.xpc"]) == nil)
        #expect(resolve(info: [FilterConfiguration.bundleIDKey: "", FilterConfiguration.machServiceKey: "x"]) == nil)
        #expect(resolve(info: [FilterConfiguration.bundleIDKey: "../x", FilterConfiguration.machServiceKey: "x"]) == nil)
        #expect(resolve(info: [FilterConfiguration.bundleIDKey: #"a" or "b"#, FilterConfiguration.machServiceKey: "x"]) == nil)
        // Keys written, extension not embedded.
        #expect(resolve(existing: []) == nil)
        // Ad-hoc signature: no team to check the extension against.
        #expect(resolve(teamID: nil) == nil)
        #expect(resolve(teamID: "") == nil)
        #expect(resolve(teamID: #"X" or anchor apple"#) == nil)
    }

    // MARK: - /Applications

    @Test func notInApplicationsDetected() {
        func inApplications(_ path: String) -> Bool {
            FilterActivation.isInApplications(URL(filePath: path, directoryHint: .isDirectory))
        }
        #expect(inApplications("/Applications/Subzero.app"))
        #expect(inApplications("/Applications/Utilities/Subzero.app"))
        #expect(!inApplications("/Users/me/Applications/Subzero.app"))
        #expect(!inApplications("/Users/me/Projects/SubZero/Subzero.app"))
        #expect(!inApplications("/Applications/../tmp/Subzero.app"))
        #expect(!inApplications("/ApplicationsX/Subzero.app"))
        #expect(!inApplications("/Applications"))
        #expect(!inApplications("/private/var/folders/xy/T/AppTranslocation/1234/d/Subzero.app"))

        // The link says so up front and never asks the system.
        let system = FakeFilterSystem()
        let configuration = resolve()
        let link = FilterLink(
            configuration: configuration, bundleURL: URL(filePath: "/Users/me/Downloads/Subzero.app"), system: system)
        #expect(link.state == .notInApplications)
        link.enable(explicit: true)
        #expect(link.state == .notInApplications)
        #expect(system.calls.isEmpty)
    }

    // MARK: - Wire

    @Test func snapshotEncodingIsStable() throws {
        let rule = UUID()
        let path = PathFingerprint(hops: [.address(ip("10.8.0.1")), .silent, .destination])
        let utun = NetInterface(name: "utun4", kind: .tunnel, addresses: [ip("10.8.0.2")], networks: [IPNetwork("10.8.0.0/24")!])
        let snapshot = FilterSnapshot(
            enabled: true, action: .drop, hold: true,
            rules: [AppRule(id: rule, name: "Telegram", kind: .bundle(path: "/Applications/Telegram.app"))],
            targets: [42: rule, 4242: rule],
            context: RouteContext(
                references: [PathKey(interface: utun.key, fingerprint: path)], referenceAllowed: true,
                labels: [PathKey(interface: utun.key, fingerprint: path): .vpn], allowed: [],
                proxyInterfaces: ["tunnel:utun4": "sing-box"]),
            fingerprints: [
                FingerprintKey(interface: utun.key, address: ip("149.154.167.51")): .known(path),
                FingerprintKey(interface: utun.key, address: ip("2001:db8::1")): .failed,
            ],
            interfaces: [utun], networkID: "gw:192.168.88.1@aa:bb:cc:dd:ee:ff", sequence: 12)

        let data = try #require(FilterLink.encode(snapshot))
        #expect(FilterWire.decode(FilterSnapshot.self, from: data) == snapshot)
        // The same snapshot always gives the same bytes.
        #expect(FilterLink.encode(snapshot) == data)
        // The field names are the contract with an extension of another build.
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == [
            "version", "enabled", "action", "hold", "rules", "processRules", "targets", "context", "fingerprints",
            "interfaces", "networkID", "sequence",
        ])
        #expect(object["version"] as? Int == FilterSnapshot.currentVersion)

        // Sent on a (re)connect before the engine has a snapshot: the filter must pass everything.
        let placeholder = FilterLink.placeholderSnapshot
        #expect(!placeholder.enabled)
        #expect(placeholder.rules.isEmpty && placeholder.targets.isEmpty)
        let placeholderData = try #require(FilterLink.encode(placeholder))
        #expect(FilterWire.decode(FilterSnapshot.self, from: placeholderData) == placeholder)
    }

    // MARK: - Errors

    @Test func systemErrorsMapToLinkStates() {
        func state(_ domain: String, _ code: Int) -> FilterLinkState {
            FilterActivation.state(for: NSError(domain: domain, code: code))
        }
        let extensions = OSSystemExtensionError.errorDomain
        #expect(state(extensions, OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue) == .notInApplications)
        #expect(state(NEFilterErrorDomain, NEFilterManagerError.configurationPermissionDenied.rawValue) == .needsFilterPermission)
        for code in [1, 2, 4, 8, 9, 10, 11, 13] {
            guard case .failed(let message) = state(extensions, code) else {
                Issue.record("code \(code) is not a failure")
                continue
            }
            #expect(!message.isEmpty)
        }
        guard case .failed(let message) = state(NEFilterErrorDomain, NEFilterManagerError.configurationInvalid.rawValue)
        else {
            Issue.record("invalid configuration is not a failure")
            return
        }
        #expect(!message.isEmpty)
        #expect(state("SomeDomain", 99) != .running)
    }

    // MARK: - State machine (fake system)

    /// - Parameter quiet: how long after its own NetworkExtension call the link ignores change notifications.
    private func makeLink(
        _ system: FakeFilterSystem, quiet: Duration = .zero, uninstallTimeout: Duration = .seconds(30)
    ) -> FilterLink {
        FilterLink(
            configuration: resolve(), bundleURL: appURL, system: system,
            settleDelay: .milliseconds(20), reconnectDelay: .milliseconds(20), ownChangeQuiet: quiet,
            uninstallTimeout: uninstallTimeout)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// Enabled, saved, connected and settled.
    private func connectedLink(_ system: FakeFilterSystem, quiet: Duration = .zero) async throws -> FilterLink {
        let link = makeLink(system, quiet: quiet)
        link.enable(explicit: true)
        system.finishActivation(.completed)
        await link.configurationIdle()
        let settled = await waitUntil { link.state == .waitingForApp }
        try #require(settled)
        return link
    }

    private var sampleSnapshot: FilterSnapshot {
        var snapshot = FilterLink.placeholderSnapshot
        snapshot.enabled = true
        snapshot.action = .drop
        snapshot.sequence = 5
        return snapshot
    }

    @Test func activationWaitsForApprovalThenConnects() async throws {
        let system = FakeFilterSystem()
        let link = makeLink(system)
        var seen: [FilterLinkState] = []
        link.onStateChange = { seen.append($0) }
        #expect(link.state == .off)

        link.enable(explicit: true)
        #expect(link.state == .starting)
        #expect(system.calls == ["activate com.example.subzero.filter"])
        system.finishActivation(.needsApproval)
        #expect(link.state == .needsApproval)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(system.calls.contains("enableFilter"))
        let connection = try #require(system.connections.first)
        // The extension ignores a silent connection: it opens with a snapshot.
        #expect(connection.snapshots == [FilterLink.placeholderSnapshot])

        let settled = await waitUntil { link.state == .waitingForApp }
        #expect(settled)
        link.send(sampleSnapshot)
        #expect(link.state == .running)
        #expect(connection.snapshots.last == sampleSnapshot)
        #expect(seen == [.starting, .needsApproval, .starting, .waitingForApp, .running])
    }

    @Test func activationOutsideApplicationsFolderIsReported() {
        let system = FakeFilterSystem()
        let link = makeLink(system)
        link.enable(explicit: true)
        system.finishActivation(.failed(NSError(
            domain: OSSystemExtensionError.errorDomain,
            code: OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue)))
        #expect(link.state == .notInApplications)
    }

    @Test func refusedContentFilterNeedsPermission() async {
        let system = FakeFilterSystem()
        system.enableError = NSError(
            domain: NEFilterErrorDomain, code: NEFilterManagerError.configurationPermissionDenied.rawValue)
        let link = makeLink(system)
        link.enable(explicit: true)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(link.state == .needsFilterPermission)
        #expect(system.connections.isEmpty)
    }

    @Test func answersAfterDisableAreIgnored() async {
        let system = FakeFilterSystem()
        let link = makeLink(system)
        link.enable(explicit: true)
        link.disable()
        #expect(link.state == .off)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(link.state == .off)
        #expect(!system.calls.contains("enableFilter"))
        #expect(system.calls.last == "disableFilter")
        #expect(system.connections.isEmpty)
    }

    @Test func enableWhileStartingIsNoOp() {
        let system = FakeFilterSystem()
        let link = makeLink(system)
        link.enable(explicit: true)
        link.enable(explicit: true)
        #expect(system.activations.count == 1)
        #expect(link.state == .starting)
    }

    /// The system asks "allow filtering?" while the user turns the monitor off: the off wins.
    @Test func disableWhileSystemAsksIsAppliedLast() async throws {
        let system = FakeFilterSystem()
        system.holdEnable = true
        let link = makeLink(system)
        link.enable(explicit: true)
        system.finishActivation(.completed)
        let holding = await waitUntil { system.isHoldingEnable }
        try #require(holding)
        link.disable()
        #expect(link.state == .off)
        // The user allows filtering only now.
        system.releaseEnable()
        await link.configurationIdle()
        #expect(system.saved == .disabled)
        // The queued disable ran after the save, not while the system was still asking.
        #expect(!system.disableSaw.contains(.missing))
        #expect(system.calls.last == "disableFilter")
        #expect(link.state == .off)
        #expect(system.connections.isEmpty)
    }

    @Test func filterTurnedOffInSettingsStopsTheLink() async throws {
        let system = FakeFilterSystem()
        let link = try await connectedLink(system)
        let first = try #require(system.connections.first)

        system.saved = .disabled
        system.configurationChanged()
        await link.configurationIdle()
        #expect(link.state == .disabledInSettings)
        #expect(first.invalidated)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(system.connections.count == 1)

        // Back on in System Settings: connects again.
        system.saved = .enabled
        system.configurationChanged()
        await link.configurationIdle()
        #expect(system.connections.count == 2)
        let settled = await waitUntil { link.state == .waitingForApp }
        #expect(settled)

        // Our own disable is not "off in settings".
        link.disable()
        system.configurationChanged()
        await link.configurationIdle()
        #expect(link.state == .off)
    }

    @Test func dropsInARowReportFailureUntilTheExtensionTalks() async throws {
        let system = FakeFilterSystem()
        let link = try await connectedLink(system)
        for attempt in 1...FilterLink.failingAfter {
            system.connections.last?.events(.invalidated)
            if attempt < FilterLink.failingAfter { #expect(link.state == .starting) }
            let reconnected = await waitUntil { system.connections.count == attempt + 1 }
            try #require(reconnected)
        }
        // Settling alone does not clear the failure: no flapping between failed and running.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(link.state == .failed("нет связи с расширением"))
        // A message from the extension proves the connection.
        system.connections.last?.events(.probe(ProbeRequest(interface: "tunnel:utun4", address: ip("1.1.1.1"))))
        #expect(link.state == .waitingForApp)
    }

    @Test func uninstallRemovesConfigurationAndExtension() async throws {
        let system = FakeFilterSystem()
        let link = try await connectedLink(system)
        await link.uninstall()
        #expect(link.state == .off)
        #expect(system.saved == .missing)
        #expect(Array(system.calls.suffix(2)) == ["removeFilter", "deactivate com.example.subzero.filter"])
        #expect(system.connections.first?.invalidated == true)
    }

    /// The system often finishes removing a network extension only on restart: the link says so
    /// instead of a plain «выключено», since it is still listed in System Settings until then.
    @Test func uninstallFinishedOnRebootSaysSo() async throws {
        let system = FakeFilterSystem()
        system.deactivationResult = .completedAfterReboot
        let link = try await connectedLink(system)
        await link.uninstall()
        #expect(link.state == .removedPendingReboot)
        #expect(system.saved == .missing)
    }

    /// A removal waiting on the user (an administrator's password) past the timeout reports it, then
    /// takes the request's own outcome when it comes.
    @Test func uninstallPastTheTimeoutTakesTheLateOutcome() async throws {
        let system = FakeFilterSystem()
        system.deactivationResult = nil
        let link = makeLink(system, uninstallTimeout: .milliseconds(20))
        link.enable(explicit: true)
        system.finishActivation(.completed)
        await link.configurationIdle()
        try #require(await waitUntil { link.state == .waitingForApp })

        await link.uninstall()
        guard case .failed = link.state else {
            Issue.record("expected a timeout failure, got \(link.state)")
            return
        }
        system.finishDeactivation(.completed)
        #expect(await waitUntil { link.state == .off })
    }

    // MARK: - Final review fixes

    /// I1. `flush` hands the latest snapshot over and waits for the extension to take it; without a
    /// connection there is nothing to wait for.
    @Test func flushWaitsOnTheConnectionForTheLatestSnapshot() async throws {
        let system = FakeFilterSystem()
        let idle = makeLink(system)
        idle.flush(timeout: 1)
        #expect(system.connections.isEmpty)

        let link = try await connectedLink(system)
        let connection = try #require(system.connections.first)
        var off = sampleSnapshot
        off.enabled = false
        link.send(off)
        link.flush(timeout: 1)
        #expect(connection.flushes.count == 1)
        #expect(connection.flushes.first?.snapshot == off)
        #expect(connection.flushes.first?.timeout == 1)
    }

    /// I4. A burst of change notifications gives one status check, not one each.
    @Test func burstOfConfigurationChangesIsOneCheck() async throws {
        let system = FakeFilterSystem()
        let link = try await connectedLink(system)
        let before = system.statusReads
        for _ in 0..<5 { system.configurationChanged() }
        await link.configurationIdle()
        #expect(system.statusReads == before + 1)
        #expect(link.state == .waitingForApp)
    }

    /// I4. Our own load or save posts the same notification: right after one it is ignored, so a
    /// status check never sets off the next. Later ones are checked again.
    @Test func notificationRightAfterOwnCallIsIgnored() async throws {
        let system = FakeFilterSystem()
        let quiet = Duration.milliseconds(600)
        let link = try await connectedLink(system, quiet: quiet)
        // Past the echo of the save that turned the filter on.
        try await Task.sleep(for: quiet + .milliseconds(100))
        system.configurationChanged()
        await link.configurationIdle()
        #expect(system.statusReads == 1)
        // The check's own load posts it again: ignored.
        system.configurationChanged()
        await link.configurationIdle()
        #expect(system.statusReads == 1)

        // A change later on is checked again.
        try await Task.sleep(for: quiet + .milliseconds(100))
        system.saved = .disabled
        system.configurationChanged()
        await link.configurationIdle()
        #expect(system.statusReads == 2)
        #expect(link.state == .disabledInSettings)
    }

    /// M2. Turned off by the user in System Settings: a launch leaves it off and says so; the user
    /// turning it back on there, or «Включить расширение», brings it back.
    @Test func filterOffInSettingsStaysOffOnLaunch() async throws {
        let system = FakeFilterSystem()
        system.saved = .disabled
        let link = makeLink(system)
        link.enable(explicit: false)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(link.state == .disabledInSettings)
        #expect(!system.calls.contains("enableFilter"))
        #expect(system.saved == .disabled)
        #expect(system.connections.isEmpty)

        system.saved = .enabled
        system.configurationChanged()
        await link.configurationIdle()
        #expect(system.connections.count == 1)
        #expect(await waitUntil { link.state == .waitingForApp })
    }

    @Test func explicitEnableTurnsTheFilterBackOn() async throws {
        let system = FakeFilterSystem()
        system.saved = .disabled
        let link = makeLink(system)
        link.enable(explicit: false)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(link.state == .disabledInSettings)

        link.enable(explicit: true)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(system.calls.contains("enableFilter"))
        #expect(system.saved == .enabled)
        #expect(system.connections.count == 1)
    }

    /// M2. No saved filter yet (first launch, or removed): a launch creates it, enabled.
    @Test func launchCreatesMissingFilter() async {
        let system = FakeFilterSystem()
        let link = makeLink(system)
        link.enable(explicit: false)
        system.finishActivation(.completed)
        await link.configurationIdle()
        #expect(system.saved == .enabled)
        #expect(system.connections.count == 1)
    }
}

/// Stands in for the system: records calls, lets the test answer requests, never touches
/// SystemExtensions, NetworkExtension or XPC.
@MainActor
private final class FakeFilterSystem: FilterSystemControl {
    private(set) var calls: [String] = []
    private(set) var activations: [@MainActor (ExtensionRequestEvent) -> Void] = []
    private(set) var connections: [FakeConnection] = []
    /// The saved state each `disableFilter` found.
    private(set) var disableSaw: [FilterStatus] = []
    var saved: FilterStatus = .missing
    var enableError: NSError?
    var holdEnable = false
    private var enableGate: CheckedContinuation<Void, Never>?
    private var changeHandler: (@MainActor @Sendable () -> Void)?

    var isHoldingEnable: Bool { enableGate != nil }

    func finishActivation(_ event: ExtensionRequestEvent) { activations.last?(event) }

    func releaseEnable() {
        enableGate?.resume()
        enableGate = nil
    }

    func configurationChanged() { changeHandler?() }

    func activate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        calls.append("activate \(extensionID)")
        activations.append(events)
    }

    /// What a deactivation request answers at once; nil holds it until `finishDeactivation`.
    var deactivationResult: ExtensionRequestEvent? = .completed
    private var heldDeactivation: (@MainActor (ExtensionRequestEvent) -> Void)?

    func deactivate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        calls.append("deactivate \(extensionID)")
        if let deactivationResult { events(deactivationResult) } else { heldDeactivation = events }
    }

    func finishDeactivation(_ event: ExtensionRequestEvent) {
        heldDeactivation?(event)
        heldDeactivation = nil
    }

    func enableFilter() async throws {
        calls.append("enableFilter")
        if holdEnable { await withCheckedContinuation { enableGate = $0 } }
        if let enableError { throw enableError }
        saved = .enabled
    }

    func disableFilter() async throws {
        calls.append("disableFilter")
        disableSaw.append(saved)
        if saved == .enabled { saved = .disabled }
    }

    func removeFilter() async throws {
        calls.append("removeFilter")
        saved = .missing
    }

    /// `filterStatus` calls (loads of the saved configuration).
    private(set) var statusReads = 0

    func filterStatus() async throws -> FilterStatus {
        statusReads += 1
        return saved
    }

    func observeFilterChanges(_ handler: @escaping @MainActor @Sendable () -> Void) {
        changeHandler = handler
    }

    func connect(
        _ configuration: FilterConfiguration, events: @escaping @MainActor @Sendable (FilterConnectionEvent) -> Void
    ) -> any FilterConnectionHandle {
        let connection = FakeConnection(events: events)
        connections.append(connection)
        return connection
    }
}

@MainActor
private final class FakeConnection: FilterConnectionHandle {
    let events: @MainActor @Sendable (FilterConnectionEvent) -> Void
    private(set) var snapshots: [FilterSnapshot] = []
    private(set) var invalidated = false

    init(events: @escaping @MainActor @Sendable (FilterConnectionEvent) -> Void) {
        self.events = events
    }

    func send(snapshot: FilterSnapshot) { snapshots.append(snapshot) }
    func send(probeResult: ProbeResult) {}
    func invalidate() { invalidated = true }

    private(set) var flushes: [(snapshot: FilterSnapshot, timeout: TimeInterval)] = []

    func flush(snapshot: FilterSnapshot, timeout: TimeInterval) -> Bool {
        flushes.append((snapshot, timeout))
        return true
    }
}
