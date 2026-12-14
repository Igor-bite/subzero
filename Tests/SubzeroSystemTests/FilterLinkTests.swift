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
        let system = RecordingFilterSystem()
        let link = FilterLink(configuration: FilterConfiguration.fromMainBundle(), bundleURL: appURL, system: system)
        #expect(link.state == .unavailable)
        link.enable()
        link.send(FilterLink.placeholderSnapshot)
        link.disable()
        #expect(link.state == .unavailable)
        #expect(system.calls.isEmpty)
    }

    @Test func configurationNeedsKeysExtensionAndTeam() throws {
        let configuration = try #require(resolve())
        #expect(configuration.filterBundleID == "com.example.subzero.filter")
        #expect(configuration.machService == "ABCDE12345.com.example.subzero.filter.xpc")
        #expect(configuration.peerRequirement == #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345""#)

        #expect(resolve(info: [FilterConfiguration.bundleIDKey: "com.example.subzero.filter"]) == nil)
        #expect(resolve(info: [FilterConfiguration.machServiceKey: "ABCDE12345.x.xpc"]) == nil)
        #expect(resolve(info: [FilterConfiguration.bundleIDKey: "", FilterConfiguration.machServiceKey: "x"]) == nil)
        #expect(resolve(info: [FilterConfiguration.bundleIDKey: "../x", FilterConfiguration.machServiceKey: "x"]) == nil)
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
        let system = RecordingFilterSystem()
        let configuration = resolve()
        let link = FilterLink(
            configuration: configuration, bundleURL: URL(filePath: "/Users/me/Downloads/Subzero.app"), system: system)
        #expect(link.state == .notInApplications)
        link.enable()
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
            "version", "enabled", "action", "hold", "rules", "targets", "context", "fingerprints", "interfaces",
            "networkID", "sequence",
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
}

/// Stands in for the system: records what the link asked for and never answers.
@MainActor
private final class RecordingFilterSystem: FilterSystemControl {
    private(set) var calls: [String] = []

    func activate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        calls.append("activate \(extensionID)")
    }

    func deactivate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        calls.append("deactivate \(extensionID)")
    }

    func enableFilter() async throws { calls.append("enableFilter") }
    func disableFilter() async throws { calls.append("disableFilter") }
    func removeFilter() async throws { calls.append("removeFilter") }
}
