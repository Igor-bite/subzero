import Foundation
import Testing

@testable import SubzeroCore

@Suite struct FilterDecisionTests {
    private func ip(_ s: String) -> IPAddress { IPAddress(s)! }
    private func hop(_ s: String) -> Hop { .address(ip(s)) }

    private let en0 = NetInterface(
        name: "en0", kind: .physical, addresses: [IPAddress("192.168.88.20")!],
        networks: [IPNetwork("192.168.88.0/24")!])
    private let utun = NetInterface(
        name: "utun4", kind: .tunnel, addresses: [IPAddress("10.8.0.2")!],
        networks: [IPNetwork("10.8.0.0/24")!])

    private let ruleID = UUID(uuidString: "6F1C2B8E-0D7A-4C55-9E0B-1A2B3C4D5E6F")!
    private var tunnelPath: PathFingerprint { PathFingerprint(hops: [hop("10.8.0.1"), hop("95.1.1.1")]) }
    private var directPath: PathFingerprint { PathFingerprint(hops: [hop("192.168.88.1"), .silent, hop("85.2.2.2")]) }
    private var otherDirectPath: PathFingerprint { PathFingerprint(hops: [hop("192.168.88.1"), hop("85.3.3.3")]) }
    private var tunnelReference: PathKey { PathKey(interface: utun.key, fingerprint: tunnelPath) }

    private func flow(to remote: String, host: String? = nil, hostSource: HostSource? = nil) -> Flow {
        Flow(
            pid: 42, proto: .tcp, local: nil, localPort: 50000, remote: ip(remote), remotePort: 443,
            host: host, hostSource: hostSource)
    }

    private func snapshot(
        enabled: Bool = true, action: RouteLeakAction = .drop, hold: Bool = true,
        routeAllowed: [RouteAllowEntry] = [], processRules: [ProcessRouteRule] = [], ruleEnabled: Bool = true,
        references: [PathKey]? = nil, referenceAllowed: Bool = true, labels: [PathKey: PathLabel] = [:],
        allowed: [RouteAllowEntry] = [], proxyInterfaces: [String: String] = [:],
        fingerprints: [FingerprintKey: FingerprintState] = [:]
    ) -> FilterSnapshot {
        FilterSnapshot(
            enabled: enabled, action: action, hold: hold,
            rules: [AppRule(
                id: ruleID, name: "Telegram", kind: .bundle(path: "/Applications/Telegram.app"),
                enabled: ruleEnabled, routeAllowed: routeAllowed)],
            targets: [42: ruleID],
            context: RouteContext(
                references: references ?? [tunnelReference], referenceAllowed: referenceAllowed, labels: labels,
                allowed: allowed, proxyInterfaces: proxyInterfaces),
            fingerprints: fingerprints, interfaces: [en0, utun], networkID: "gw:192.168.88.1@aa:bb:cc:dd:ee:ff",
            sequence: 7, processRules: processRules)
    }

    private func decide(
        _ flow: Flow, on interface: NetInterface?, rule: UUID?? = nil, routeMatchesFlow: Bool = true,
        snapshot: FilterSnapshot?, appAlive: Bool = true, process: String? = nil
    ) -> FilterDecisionResult {
        filterDecision(
            flow: flow, rule: rule ?? ruleID, interface: interface, routeMatchesFlow: routeMatchesFlow,
            snapshot: snapshot, appAlive: appAlive, process: process)
    }

    /// A flow over the physical interface while the reference goes through a tunnel: an automatic leak.
    private var leakFlow: Flow { flow(to: "85.2.2.2") }
    private func known(_ interface: NetInterface, _ remote: String, _ path: PathFingerprint) -> [FingerprintKey: FingerprintState] {
        [FingerprintKey(interface: interface.key, address: ip(remote)): .known(path)]
    }

    // MARK: - Nothing to decide

    @Test func unprotectedFlowIsAllowedWithoutSnapshot() {
        let full = snapshot(action: .kill)
        #expect(decide(leakFlow, on: en0, rule: .some(nil), snapshot: full) == .allow(nil))
        #expect(decide(leakFlow, on: en0, rule: .some(nil), snapshot: full, appAlive: false) == .allow(nil))
        #expect(decide(leakFlow, on: en0, rule: .some(nil), snapshot: nil) == .allow(nil))
        // A rule the snapshot does not know, or one the user switched off, protects nothing.
        #expect(decide(leakFlow, on: en0, rule: .some(UUID()), snapshot: full) == .allow(nil))
        #expect(decide(leakFlow, on: en0, snapshot: snapshot(action: .kill, ruleEnabled: false)) == .allow(nil))
    }

    @Test func noSnapshotAllowsEverything() {
        #expect(decide(leakFlow, on: en0, snapshot: nil) == .allow(nil))
        #expect(decide(leakFlow, on: en0, snapshot: nil, appAlive: false) == .allow(nil))
        #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: nil, appAlive: false) == .allow(nil))
    }

    @Test func disabledSnapshotAllowsEverything() {
        for action in RouteLeakAction.allCases {
            let off = snapshot(enabled: false, action: action)
            #expect(decide(leakFlow, on: en0, snapshot: off) == .allow(nil))
            #expect(decide(leakFlow, on: en0, snapshot: off, appAlive: false) == .allow(nil))
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: off) == .allow(nil))
        }
    }

    // MARK: - Leaks

    @Test func leakIsDroppedUnderDropBlockKill() {
        for action in [RouteLeakAction.drop, .block, .kill] {
            // The tunnel-reference rule decides without a fingerprint.
            #expect(decide(leakFlow, on: en0, snapshot: snapshot(action: action)) == .drop(.leak(auto: true)))
            // A path the user labelled "direct".
            let labelled = snapshot(
                action: action, labels: [PathKey(interface: en0.key, fingerprint: directPath): .direct],
                fingerprints: known(en0, "85.2.2.2", directPath))
            #expect(decide(leakFlow, on: en0, snapshot: labelled) == .drop(.leak(auto: false)))
        }
        // The fingerprint is looked up by interface and address: another address has none.
        let elsewhere = snapshot(
            labels: [PathKey(interface: en0.key, fingerprint: directPath): .direct],
            fingerprints: known(en0, "85.9.9.9", directPath))
        #expect(decide(leakFlow, on: en0, snapshot: elsewhere) == .hold(ProbeRequest(interface: en0.key, address: ip("85.2.2.2"))))
    }

    @Test func leakIsAllowedUnderWarn() {
        #expect(decide(leakFlow, on: en0, snapshot: snapshot(action: .warn)) == .allow(.leak(auto: true)))
        #expect(decide(leakFlow, on: en0, snapshot: snapshot(action: .off)) == .allow(.leak(auto: true)))
        // Another path and a proxy client only notify, under any action.
        let other = snapshot(action: .kill, fingerprints: known(utun, "95.1.1.1", otherDirectPath))
        #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: other) == .allow(.otherPath))
        let proxy = snapshot(action: .kill, proxyInterfaces: [utun.key: "Hiddify"])
        #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: proxy) == .allow(.proxyClient("Hiddify")))
    }

    // MARK: - Holding

    @Test func checkingIsHeldOnlyWhenHoldAndStopping() {
        let target = flow(to: "95.1.1.1")
        let request = ProbeRequest(interface: utun.key, address: ip("95.1.1.1"))
        for action in [RouteLeakAction.drop, .block, .kill] {
            #expect(decide(target, on: utun, snapshot: snapshot(action: action, hold: true)) == .hold(request))
            #expect(decide(target, on: utun, snapshot: snapshot(action: action, hold: false)) == .allow(.checking))
        }
        for action in [RouteLeakAction.warn, .off] {
            #expect(decide(target, on: utun, snapshot: snapshot(action: action, hold: true)) == .allow(.checking))
        }
        // Paths of the IP check not known yet: checking, but not held (see `noHoldWithoutReference`).
        #expect(decide(target, on: utun, snapshot: snapshot(references: [])) == .allow(.checking))
        // A failed probe is undetermined, never held or dropped.
        let failed = snapshot(fingerprints: [FingerprintKey(interface: utun.key, address: ip("95.1.1.1")): .failed])
        #expect(decide(target, on: utun, snapshot: failed) == .allow(.undetermined))
        // A known fingerprint answers at once.
        let matched = snapshot(fingerprints: known(utun, "95.1.1.1", tunnelPath))
        #expect(decide(target, on: utun, snapshot: matched) == .allow(.asReference))
        // The route for the address is on another interface: undetermined.
        #expect(decide(target, on: utun, routeMatchesFlow: false, snapshot: snapshot()) == .allow(.undetermined))
    }

    /// Without a reference a fingerprint cannot change `checking`: holding would only delay every
    /// new connection by the timeout while the reference is rebuilt.
    @Test func noHoldWithoutReference() {
        for action in [RouteLeakAction.drop, .block, .kill] {
            let rebuilding = snapshot(action: action, hold: true, references: [])
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: rebuilding) == .allow(.checking))
            #expect(decide(leakFlow, on: en0, snapshot: rebuilding) == .allow(.checking))
            // Even with the flow's fingerprint at hand.
            let fingerprinted = snapshot(
                action: action, hold: true, references: [], fingerprints: known(utun, "95.1.1.1", tunnelPath))
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: fingerprinted) == .allow(.checking))
        }
    }

    @Test func heldFlowTimesOutToAllow() {
        let a = ProbeRequest(interface: utun.key, address: ip("95.1.1.1"))
        let b = ProbeRequest(interface: en0.key, address: ip("95.1.1.1"))
        let held = HeldFlows<Int>()
        held.add(1, request: a, at: 100)
        held.add(2, request: b, at: 101)
        held.add(3, request: a, at: 103)
        #expect(held.count == 3)

        #expect(held.expired(now: 104.9).isEmpty)
        #expect(held.expired(now: 105) == [1])
        // Only the flows waiting for this request, in arrival order.
        #expect(held.resolve(a) == [3])
        #expect(held.resolve(a).isEmpty)
        #expect(held.count == 1)
        #expect(held.expired(now: 110, timeout: 10).isEmpty)
        #expect(held.expired(now: 111, timeout: 10) == [2])
        #expect(held.count == 0)

        // Two flows to one address wait for one answer.
        held.add(4, request: b, at: 200)
        held.add(5, request: b, at: 200.5)
        #expect(held.resolve(b) == [4, 5])
        #expect(held.expired(now: 1000).isEmpty)
    }

    // MARK: - Without the app

    @Test func crashedAppWithWarnAllowsEverything() {
        for action in [RouteLeakAction.warn, .off] {
            let s = snapshot(action: action, hold: true)
            #expect(decide(leakFlow, on: en0, snapshot: s, appAlive: false) == .allow(.leak(auto: true)))
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: s, appAlive: false) == .allow(.checking))
            #expect(decide(flow(to: "95.1.1.1"), on: nil, snapshot: s, appAlive: false) == .allow(.undetermined))
        }
    }

    @Test func crashedAppWithStoppingActionDropsUnverified() {
        for action in [RouteLeakAction.drop, .block, .kill] {
            let s = snapshot(action: action, hold: true)
            #expect(decide(leakFlow, on: en0, snapshot: s, appAlive: false) == .drop(.leak(auto: true)))
            // Nobody would answer a probe request: no holding.
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: s, appAlive: false) == .drop(.checking))
            #expect(decide(flow(to: "95.1.1.1"), on: nil, snapshot: s, appAlive: false) == .drop(.undetermined))
            let other = snapshot(action: action, fingerprints: known(utun, "95.1.1.1", otherDirectPath))
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: other, appAlive: false) == .drop(.otherPath))
            let blocked = snapshot(action: action, referenceAllowed: false)
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: blocked, appAlive: false) == .drop(.referenceBlocked))
        }
    }

    @Test func crashedAppKeepsReferenceAndAllowedFlows() {
        for action in [RouteLeakAction.drop, .block, .kill] {
            let reference = snapshot(action: action, fingerprints: known(utun, "95.1.1.1", tunnelPath))
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: reference, appAlive: false) == .allow(.asReference))

            let vpnPath = PathKey(interface: en0.key, fingerprint: directPath)
            let labelled = snapshot(action: action, labels: [vpnPath: .vpn], fingerprints: known(en0, "85.2.2.2", directPath))
            #expect(decide(leakFlow, on: en0, snapshot: labelled, appAlive: false) == .allow(.labeledVPN))

            let byApp = snapshot(action: action, routeAllowed: [RouteAllowEntry(parsing: "85.2.2.0/24")!])
            #expect(decide(leakFlow, on: en0, snapshot: byApp, appAlive: false) == .allow(.allowed))
            let common = snapshot(action: action, allowed: [RouteAllowEntry(parsing: "85.2.2.2")!])
            #expect(decide(leakFlow, on: en0, snapshot: common, appAlive: false) == .allow(.allowed))

            #expect(decide(flow(to: "192.168.88.5"), on: en0, snapshot: snapshot(action: action), appAlive: false) == .allow(.local))

            let proxy = snapshot(action: action, proxyInterfaces: [utun.key: "Hiddify"])
            #expect(decide(flow(to: "95.1.1.1"), on: utun, snapshot: proxy, appAlive: false) == .allow(.proxyClient("Hiddify")))
        }
    }

    private func rule(_ process: String, _ destination: String, _ action: RouteLeakAction) -> ProcessRouteRule {
        ProcessRouteRule(process: process, destination: RouteAllowEntry(parsing: destination)!, action: action)
    }

    /// `glab → gitlab.com: Разрешить`: allowed for glab only; another process of the app to the same name
    /// is dropped by the common rule, and so is a flow whose process is unknown or glab elsewhere.
    @Test func processRuleThatAllows() {
        let gitlab = flow(to: "85.2.2.2", host: "gitlab.com", hostSource: .sni)
        let rules = snapshot(processRules: [rule("glab", "gitlab.com", .off)])
        #expect(decide(gitlab, on: en0, snapshot: rules, process: "glab") == .allow(.allowed))
        #expect(decide(gitlab, on: en0, snapshot: rules, process: "git") == .drop(.leak(auto: true)))
        #expect(decide(gitlab, on: en0, snapshot: rules) == .drop(.leak(auto: true)))
        let github = flow(to: "85.2.2.2", host: "github.com", hostSource: .sni)
        #expect(decide(github, on: en0, snapshot: rules, process: "glab") == .drop(.leak(auto: true)))
    }

    /// A rule's action replaces the common one for its pair, both ways: softer and stricter.
    @Test func processRuleActionReplacesTheCommonOne() {
        let gitlab = flow(to: "85.2.2.2", host: "gitlab.com", hostSource: .sni)
        let softer = snapshot(action: .drop, processRules: [rule("glab", "gitlab.com", .warn)])
        #expect(decide(gitlab, on: en0, snapshot: softer, process: "glab") == .allow(.leak(auto: true)))
        #expect(decide(gitlab, on: en0, snapshot: softer, process: "git") == .drop(.leak(auto: true)))

        let stricter = snapshot(action: .warn, processRules: [rule("glab", "*.gitlab.com", .drop)])
        let registry = flow(to: "85.2.2.2", host: "registry.gitlab.com", hostSource: .sni)
        #expect(decide(registry, on: en0, snapshot: stricter, process: "glab") == .drop(.leak(auto: true)))
        #expect(decide(registry, on: en0, snapshot: stricter, process: "git") == .allow(.leak(auto: true)))
        // With the app gone, the rule's action still decides what passes.
        #expect(decide(registry, on: en0, snapshot: stricter, appAlive: false, process: "glab") == .drop(.leak(auto: true)))
        #expect(decide(registry, on: en0, snapshot: stricter, appAlive: false, process: "git") == .allow(.leak(auto: true)))
    }

    /// The snapshot carries the rules to the extension; one from an older app has none.
    @Test func snapshotCarriesProcessRules() throws {
        let original = snapshot(processRules: [rule("glab", "gitlab.com", .kill)])
        let back = try JSONDecoder().decode(FilterSnapshot.self, from: JSONEncoder().encode(original))
        #expect(back.processRules == original.processRules)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        json["processRules"] = nil
        let older = try JSONDecoder().decode(FilterSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(older.processRules.isEmpty)
    }

    // MARK: - Wire format

    @Test func snapshotRoundTrips() throws {
        let original = snapshot(
            action: .block, hold: true, routeAllowed: [RouteAllowEntry(parsing: "*.yandex.ru")!],
            labels: [PathKey(interface: en0.key, fingerprint: directPath): .direct, tunnelReference: .vpn],
            allowed: [RouteAllowEntry(parsing: "10.20.0.0/16")!], proxyInterfaces: [utun.key: "sing-box"],
            fingerprints: [
                FingerprintKey(interface: en0.key, address: ip("85.2.2.2")): .known(directPath),
                FingerprintKey(interface: utun.key, address: ip("2001:db8::1")): .failed,
                FingerprintKey(interface: utun.key, address: ip("95.1.1.1")): .unknown,
            ])
        #expect(original.version == FilterSnapshot.currentVersion)
        #expect(FilterSnapshot.currentVersion == 1)
        let data = try #require(FilterWire.encode(original))
        #expect(FilterWire.decode(FilterSnapshot.self, from: data) == original)

        // The version travels; a peer that does not send one is version 1.
        var newer = original
        newer.version = 2
        #expect(FilterWire.encode(newer).flatMap { FilterWire.decode(FilterSnapshot.self, from: $0) }?.version == 2)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "version") != nil)
        let unversioned = try JSONSerialization.data(withJSONObject: object)
        #expect(FilterWire.decode(FilterSnapshot.self, from: unversioned) == original)

        // Junk never traps, it just does not decode.
        #expect(FilterWire.decode(FilterSnapshot.self, from: Data("{\"enabled\":true}".utf8)) == nil)
        #expect(FilterWire.decode(FilterSnapshot.self, from: Data([0xFF, 0x00])) == nil)

        // An older peer's context without the optional parts still reads; an allow entry of an
        // unknown kind is skipped instead of costing the whole snapshot.
        let context = try #require(FilterWire.decode(RouteContext.self, from: Data("""
            {"references":[],"referenceAllowed":true,
             "allowed":[{"kind":"future","value":"x"},{"kind":"domain","value":"ya.ru"}]}
            """.utf8)))
        #expect(context.labels.isEmpty && context.proxyInterfaces.isEmpty)
        #expect(context.allowed == [RouteAllowEntry(kind: .domain, value: "ya.ru")])
    }

    @Test func flowEventRoundTrips() throws {
        let statuses: [RouteStatus] = [
            .local, .allowed, .proxyClient("Hiddify"), .referenceBlocked, .checking, .undetermined,
            .asReference, .labeledVPN, .leak(auto: true), .leak(auto: false), .otherPath,
        ]
        for (index, status) in statuses.enumerated() {
            let event = FilterFlowEvent(
                id: UUID(), at: Date(timeIntervalSince1970: 1_800_000_000.25 + Double(index)), pid: 42, rule: ruleID,
                flow: index.isMultiple(of: 2)
                    ? flow(to: "85.2.2.2", host: "mail.yandex.ru", hostSource: .sni)
                    : Flow(pid: 42, proto: .udp, local: ip("fe80::1"), localPort: 5353, remote: ip("2001:db8::1"),
                        remotePort: 443, host: nil, hostSource: nil),
                interface: index.isMultiple(of: 3) ? nil : "utun4", status: status,
                verdict: index.isMultiple(of: 2) ? .allow : .drop, held: index == 4)
            let data = try #require(FilterWire.encode(event))
            #expect(FilterWire.decode(FilterFlowEvent.self, from: data) == event)
        }

        let host = FilterHostEvent(pid: 42, remote: ip("85.2.2.2"), remotePort: 443, host: "mail.yandex.ru", source: .sni)
        #expect(FilterWire.encode(host).flatMap { FilterWire.decode(FilterHostEvent.self, from: $0) } == host)
        let request = ProbeRequest(interface: utun.key, address: ip("95.1.1.1"))
        #expect(FilterWire.encode(request).flatMap { FilterWire.decode(ProbeRequest.self, from: $0) } == request)
        #expect(FilterWire.decode(FilterFlowEvent.self, from: Data("[]".utf8)) == nil)
    }
}
