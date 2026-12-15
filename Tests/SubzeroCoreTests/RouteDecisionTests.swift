import Foundation
import Testing

@testable import SubzeroCore

@Suite struct RouteDecisionTests {
    private func ip(_ s: String) -> IPAddress { IPAddress(s)! }
    private func hop(_ s: String) -> Hop { .address(ip(s)) }

    private let en0 = NetInterface(
        name: "en0", kind: .physical, addresses: [IPAddress("192.168.88.20")!],
        networks: [IPNetwork("192.168.88.0/24")!])
    private let utun = NetInterface(
        name: "utun4", kind: .tunnel, addresses: [IPAddress("10.8.0.2")!],
        networks: [IPNetwork("10.8.0.0/24")!])

    private var tunnelPath: PathFingerprint { PathFingerprint(hops: [hop("10.8.0.1"), hop("95.1.1.1")]) }
    private var directPath: PathFingerprint { PathFingerprint(hops: [hop("192.168.88.1"), .silent, hop("85.2.2.2")]) }

    private var tunnelReference: PathKey { PathKey(interface: utun.key, fingerprint: tunnelPath) }
    private var physicalReference: PathKey { PathKey(interface: en0.key, fingerprint: directPath) }

    private func flow(to remote: String, host: String? = nil, hostSource: HostSource? = nil) -> Flow {
        Flow(
            pid: 42, proto: .tcp, local: nil, localPort: 50000, remote: ip(remote), remotePort: 443,
            host: host, hostSource: hostSource)
    }

    private func context(
        references: [PathKey]? = nil, referenceAllowed: Bool = true, labels: [PathKey: PathLabel] = [:],
        allowed: [RouteAllowEntry] = [], proxyInterfaces: [String: String] = [:]
    ) -> RouteContext {
        RouteContext(
            references: references ?? [tunnelReference], referenceAllowed: referenceAllowed, labels: labels,
            allowed: allowed, proxyInterfaces: proxyInterfaces)
    }

    private func status(
        _ flow: Flow, on interface: NetInterface?, routeMatchesFlow: Bool = true,
        fingerprint: FingerprintState, appAllowed: [RouteAllowEntry] = [], context: RouteContext
    ) -> RouteStatus {
        routeStatus(
            flow: flow, interface: interface, routeMatchesFlow: routeMatchesFlow, fingerprint: fingerprint,
            appAllowed: appAllowed, context: context)
    }

    // MARK: - Ordered checks

    /// Private addresses are local only on the physical interface's own subnet; through a tunnel or
    /// behind the gateway they are judged like any other connection.
    @Test func privateAddressesAreJudgedUnlessOnLink() {
        let ref = context()
        let tunnelKnown = FingerprintState.known(tunnelPath)
        let directKnown = FingerprintState.known(directPath)
        // A private network reached through the VPN tunnel (OpenVPN pushing 192.168.x / 10.x).
        for remote in ["192.168.1.5", "10.20.30.40", "172.16.9.9"] {
            #expect(status(flow(to: remote), on: utun, fingerprint: tunnelKnown, context: ref) == .asReference, "\(remote)")
        }
        // The tunnel's own subnet is not local either.
        #expect(status(flow(to: "10.8.0.1"), on: utun, fingerprint: tunnelKnown, context: ref) == .asReference)
        // Private but behind the gateway on the physical interface: a leak around the VPN.
        #expect(status(flow(to: "192.168.1.5"), on: en0, fingerprint: directKnown, context: ref) == .leak(auto: true))
        #expect(status(flow(to: "10.20.30.40"), on: en0, fingerprint: directKnown, context: ref) == .leak(auto: true))
        // On-link: the attached subnet of the physical interface.
        #expect(status(flow(to: "192.168.88.5"), on: en0, fingerprint: directKnown, context: ref) == .local)
        // Unknown interface: a private address is no longer local.
        #expect(status(flow(to: "192.168.88.5"), on: nil, fingerprint: .unknown, context: ref) == .undetermined)
    }

    @Test func localWins() {
        let everything = RouteAllowEntry(parsing: "0.0.0.0/0")!
        let ctx = context(
            referenceAllowed: false, allowed: [everything], proxyInterfaces: [en0.key: "Hiddify"])
        #expect(
            status(flow(to: "192.168.88.5"), on: en0, routeMatchesFlow: false, fingerprint: .failed,
                appAllowed: [everything], context: ctx) == .local)
        #expect(
            status(flow(to: "169.254.1.1"), on: nil, routeMatchesFlow: false, fingerprint: .failed,
                appAllowed: [everything], context: ctx) == .local)
        // A subnet attached to the interface is local even when publicly routable.
        let office = NetInterface(
            name: "en7", kind: .physical, addresses: [ip("85.10.0.20")], networks: [IPNetwork("85.10.0.0/24")!])
        #expect(status(flow(to: "85.10.0.99"), on: office, fingerprint: .unknown, context: context()) == .local)
        #expect(status(flow(to: "85.10.0.99"), on: nil, fingerprint: .unknown, context: context()) == .undetermined)
    }

    @Test func allowListBeatsLeak() {
        let leak = flow(to: "85.2.2.2", host: "mail.yandex.ru", hostSource: .sni)
        let known = FingerprintState.known(directPath)
        #expect(status(leak, on: en0, fingerprint: known, context: context()) == .leak(auto: true))

        let byApp = RouteAllowEntry(parsing: "*.yandex.ru")!
        #expect(status(leak, on: en0, fingerprint: known, appAllowed: [byApp], context: context()) == .allowed)

        let common = RouteAllowEntry(parsing: "85.2.2.0/24")!
        #expect(status(leak, on: en0, fingerprint: known, context: context(allowed: [common])) == .allowed)

        // Allowed beats a proxy client and an undetermined route too.
        #expect(
            status(flow(to: "198.18.0.7"), on: utun, routeMatchesFlow: false, fingerprint: .failed,
                context: context(allowed: [RouteAllowEntry(parsing: "198.18.0.7")!])) == .allowed)

        // PTR names do not satisfy domain entries.
        let ptr = flow(to: "85.2.2.2", host: "mail.yandex.ru", hostSource: .ptr)
        #expect(status(ptr, on: en0, fingerprint: known, appAllowed: [byApp], context: context()) == .leak(auto: true))
    }

    @Test func fakeIPIsProxyClient() {
        #expect(
            status(flow(to: "198.18.0.7"), on: utun, fingerprint: .unknown, context: context())
                == .proxyClient("VPN-клиент"))
        #expect(
            status(flow(to: "198.19.255.1"), on: nil, routeMatchesFlow: false, fingerprint: .failed,
                context: context(referenceAllowed: false)) == .proxyClient("VPN-клиент"))
        #expect(
            status(flow(to: "198.18.0.7"), on: utun, fingerprint: .unknown,
                context: context(proxyInterfaces: [utun.key: "Hiddify"])) == .proxyClient("Hiddify"))
        // Outside fake-IP, a recognised proxy interface still decides.
        #expect(
            status(flow(to: "85.2.2.2"), on: utun, fingerprint: .known(directPath),
                context: context(proxyInterfaces: [utun.key: "sing-box"])) == .proxyClient("sing-box"))
        // A proxy on another interface does not affect this one.
        #expect(
            status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(directPath),
                context: context(proxyInterfaces: [utun.key: "sing-box"])) == .leak(auto: true))
        #expect(status(flow(to: "198.20.0.1"), on: utun, fingerprint: .unknown, context: context()) == .checking)
    }

    @Test func routeMismatchIsUndetermined() {
        let target = flow(to: "85.2.2.2")
        #expect(status(target, on: nil, fingerprint: .known(directPath), context: context()) == .undetermined)
        #expect(
            status(target, on: en0, routeMatchesFlow: false, fingerprint: .known(directPath), context: context())
                == .undetermined)
        // Comes before the reference check.
        #expect(
            status(target, on: nil, fingerprint: .unknown, context: context(referenceAllowed: false))
                == .undetermined)
    }

    @Test func noReactionWithoutAllowedReference() {
        let target = flow(to: "85.2.2.2")
        let blocked = status(
            target, on: en0, fingerprint: .known(directPath),
            context: context(referenceAllowed: false, labels: [PathKey(interface: en0.key, fingerprint: directPath): .direct]))
        #expect(blocked == .referenceBlocked)
        #expect(
            status(target, on: en0, fingerprint: .unknown, context: context(references: [], referenceAllowed: false))
                == .referenceBlocked)
        for action in RouteLeakAction.allCases {
            #expect(routeReaction(blocked, action: action, canDrop: true) == .none)
        }
    }

    /// The IP check passed, the reference is still being built: the path is being checked, not failed.
    @Test func noReferenceYetIsChecking() {
        let target = flow(to: "85.2.2.2")
        let direct = PathKey(interface: en0.key, fingerprint: directPath)
        for fingerprint in [FingerprintState.unknown, .failed, .known(directPath)] {
            let checking = status(target, on: en0, fingerprint: fingerprint, context: context(references: [], labels: [direct: .direct]))
            #expect(checking == .checking)
            for action in RouteLeakAction.allCases {
                #expect(routeReaction(checking, action: action, canDrop: true) == .none)
            }
        }
    }

    @Test func probeFailureIsUndetermined() {
        // Not covered by the automatic rule: a tunnel connection, a physical reference, a label on the interface.
        let target = flow(to: "85.2.2.2")
        #expect(status(target, on: utun, fingerprint: .failed, context: context()) == .undetermined)
        #expect(
            status(target, on: en0, fingerprint: .failed,
                context: context(references: [tunnelReference, physicalReference])) == .undetermined)
        let labels = [PathKey(interface: en0.key, fingerprint: directPath): PathLabel.vpn]
        #expect(status(target, on: en0, fingerprint: .failed, context: context(labels: labels)) == .undetermined)
    }

    @Test func probeFailureKeepsAutomaticLeak() {
        // A failing probe must not switch the tunnel-reference rule off.
        let target = flow(to: "85.2.2.2")
        #expect(status(target, on: en0, fingerprint: .failed, context: context()) == .leak(auto: true))
        let otherLabel = [PathKey(interface: "if:en5", fingerprint: directPath): PathLabel.vpn]
        #expect(status(target, on: en0, fingerprint: .failed, context: context(labels: otherLabel)) == .leak(auto: true))
    }

    @Test func ipv6ProbeFailureIsUndetermined() {
        let en0v6 = NetInterface(
            name: "en0", kind: .physical, addresses: [ip("2001:db8:1::20")], networks: [IPNetwork("2001:db8:1::/64")!])
        let target = flow(to: "2a00:1450:4010::65")
        let labels = [PathKey(interface: en0v6.key, fingerprint: directPath): PathLabel.vpn]
        #expect(status(target, on: en0v6, fingerprint: .failed, context: context(labels: labels)) == .undetermined)
        #expect(status(target, on: en0v6, fingerprint: .failed, context: context()) == .leak(auto: true))
        #expect(status(target, on: utun, fingerprint: .failed, context: context()) == .undetermined)
    }

    @Test func physicalWhileReferenceTunnelIsLeakWithoutWaiting() {
        let target = flow(to: "85.2.2.2")
        // A label on another interface does not count.
        let otherLabel = [PathKey(interface: "if:en5", fingerprint: directPath): PathLabel.vpn]
        #expect(status(target, on: en0, fingerprint: .unknown, context: context()) == .leak(auto: true))
        #expect(
            status(target, on: en0, fingerprint: .unknown, context: context(labels: otherLabel)) == .leak(auto: true))
        // Not auto when the connection is on a tunnel, or a reference is physical.
        #expect(status(target, on: utun, fingerprint: .unknown, context: context()) == .checking)
        #expect(
            status(target, on: en0, fingerprint: .unknown,
                context: context(references: [tunnelReference, physicalReference])) == .checking)
    }

    @Test func labelsOnInterfaceForceWaitingForFingerprint() {
        let somePath = PathFingerprint(hops: [hop("192.168.88.1"), hop("10.0.0.1")])
        let labels = [PathKey(interface: en0.key, fingerprint: somePath): PathLabel.vpn]
        #expect(status(flow(to: "85.2.2.2"), on: en0, fingerprint: .unknown, context: context(labels: labels)) == .checking)
    }

    @Test func directLabelIsLeak() {
        let ctx = context(
            references: [physicalReference], labels: [PathKey(interface: en0.key, fingerprint: directPath): .direct])
        #expect(status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(directPath), context: ctx) == .leak(auto: false))
        // A direct label even overrides being the reference path.
        let both = context(
            references: [physicalReference], labels: [physicalReference: .direct])
        #expect(status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(directPath), context: both) == .leak(auto: false))
    }

    @Test func vpnLabelBeatsAutoLeak() {
        let ctx = context(labels: [PathKey(interface: en0.key, fingerprint: directPath): .vpn])
        #expect(status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(directPath), context: ctx) == .labeledVPN)
        // The label is for the exact path only.
        let otherPath = PathFingerprint(hops: [hop("192.168.88.1"), hop("85.9.9.9")])
        #expect(status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(otherPath), context: ctx) == .leak(auto: true))
    }

    @Test func sameAsReference() {
        #expect(status(flow(to: "85.2.2.2"), on: utun, fingerprint: .known(tunnelPath), context: context()) == .asReference)
        #expect(
            status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(directPath),
                context: context(references: [physicalReference])) == .asReference)
    }

    @Test func otherPathWhenReferencePhysical() {
        let otherPath = PathFingerprint(hops: [hop("192.168.88.1"), hop("85.9.9.9")])
        #expect(
            status(flow(to: "85.2.2.2"), on: en0, fingerprint: .known(otherPath),
                context: context(references: [physicalReference])) == .otherPath)
        // A tunnel connection on an unlabeled, non-reference path is also just another path.
        #expect(status(flow(to: "85.2.2.2"), on: utun, fingerprint: .known(otherPath), context: context()) == .otherPath)
    }

    // MARK: - Reaction

    @Test func reactionTable() {
        for leak in [RouteStatus.leak(auto: true), .leak(auto: false)] {
            #expect(routeReaction(leak, action: .off, canDrop: true) == .none)
            #expect(routeReaction(leak, action: .warn, canDrop: true) == .notify)
            #expect(routeReaction(leak, action: .drop, canDrop: true) == .drop)
            #expect(routeReaction(leak, action: .drop, canDrop: false) == .notify)
            #expect(routeReaction(leak, action: .block, canDrop: true) == .freeze)
            #expect(routeReaction(leak, action: .block, canDrop: false) == .freeze)
            #expect(routeReaction(leak, action: .kill, canDrop: true) == .kill)
            #expect(routeReaction(leak, action: .kill, canDrop: false) == .kill)
        }
        for canDrop in [true, false] {
            for status in [RouteStatus.otherPath, .proxyClient("Hiddify")] {
                #expect(routeReaction(status, action: .off, canDrop: canDrop) == .none)
                for action in RouteLeakAction.allCases where action != .off {
                    #expect(routeReaction(status, action: action, canDrop: canDrop) == .notify)
                }
            }
            let quiet: [RouteStatus] = [
                .local, .allowed, .referenceBlocked, .checking, .undetermined, .asReference, .labeledVPN,
            ]
            for status in quiet {
                for action in RouteLeakAction.allCases {
                    #expect(routeReaction(status, action: action, canDrop: canDrop) == .none)
                }
            }
        }
        #expect(RouteLeakAction.allCases.filter(\.stopsTraffic) == [.drop, .block, .kill])
    }

    // MARK: - Proxy clients

    @Test func knownClientMatchesProcess() {
        let hiddify = ProcessRecord(pid: 10, ppid: 1, name: "Hiddify", path: "/Applications/Hiddify.app/Contents/MacOS/Hiddify")
        let safari = ProcessRecord(
            pid: 11, ppid: 1, name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari")
        #expect(ProxyClients.runningClient(in: [safari, hiddify], extra: []) == "Hiddify")
        #expect(ProxyClients.runningClient(in: [safari], extra: []) == nil)

        // By bundle name, case-insensitively.
        let verge = ProcessRecord(
            pid: 12, ppid: 1, name: "clash-verge", path: "/Applications/clash verge.app/Contents/MacOS/clash-verge")
        #expect(ProxyClients.runningClient(in: [verge], extra: []) == "Clash Verge")

        // By executable name, case-insensitively.
        let singbox = ProcessRecord(pid: 13, ppid: 1, name: "sing-box", path: "/opt/homebrew/bin/SING-BOX")
        #expect(ProxyClients.runningClient(in: [singbox], extra: []) == "sing-box")

        // A substring is not a match.
        let lookalike = ProcessRecord(pid: 14, ppid: 1, name: "clashy", path: "/usr/local/bin/clashy")
        #expect(ProxyClients.runningClient(in: [lookalike], extra: []) == nil)

        let mine = ProcessRecord(pid: 15, ppid: 1, name: "MyProxy", path: "/usr/local/bin/MyProxy")
        #expect(ProxyClients.runningClient(in: [safari, mine], extra: ["myproxy"]) == "myproxy")
        #expect(ProxyClients.runningClient(in: [mine], extra: []) == nil)
    }

    @Test func knownNamesFromSpec() {
        #expect(ProxyClients.knownNames == [
            "sing-box", "mihomo", "clash", "clash-meta", "verge-mihomo", "ClashX", "Clash Verge", "Hiddify",
            "HiddifyCli", "V2Box", "V2rayU", "FoXray", "Stash", "Surge", "Shadowrocket", "Karing", "Streisand",
        ])
        #expect(ProxyClients.fakeIP.contains(ip("198.18.0.0")))
        #expect(ProxyClients.fakeIP.contains(ip("198.19.255.255")))
        #expect(!ProxyClients.fakeIP.contains(ip("198.20.0.0")))
        #expect(!ProxyClients.fakeIP.contains(ip("198.17.255.255")))
    }

    @Test func echoAtFirstHopLooksUserspace() {
        #expect(ProxyClients.looksLikeUserspaceStack(PathFingerprint(hops: [.destination])))
        #expect(!ProxyClients.looksLikeUserspaceStack(PathFingerprint(hops: [hop("10.8.0.1"), .destination])))
        #expect(!ProxyClients.looksLikeUserspaceStack(PathFingerprint(hops: [.silent, .destination])))
        #expect(!ProxyClients.looksLikeUserspaceStack(PathFingerprint(hops: [])))
    }
}
