import Darwin
import Foundation
import Testing
import SubzeroCore
@testable import SubzeroSystem

@Suite struct RouteSystemTests {
    private func ip(_ s: String) -> IPAddress { IPAddress(s)! }

    private func arpFixture() throws -> [UInt8] {
        let url = try #require(Bundle.module.url(forResource: "arp-dump", withExtension: "bin", subdirectory: "Fixtures"))
        return [UInt8](try Data(contentsOf: url))
    }

    @Test func loopbackIsFound() throws {
        let interfaces = InterfaceTable.current()
        let lo0 = try #require(interfaces.first { $0.name == "lo0" })
        #expect(lo0.kind == .physical)
        #expect(lo0.addresses.contains(ip("127.0.0.1")))
        #expect(lo0.networks.contains { $0.contains(ip("127.0.0.42")) })
        #expect(Set(interfaces.map(\.name)).count == interfaces.count)
    }

    @Test func interfaceOwningLocalAddress() {
        let en0 = NetInterface(
            name: "en0", kind: .physical, addresses: [ip("192.0.2.20"), ip("2001:db8::20")],
            networks: [IPNetwork("192.0.2.0/24")!])
        let utun = NetInterface(
            name: "utun4", kind: .tunnel, addresses: [ip("10.8.0.2")], networks: [IPNetwork("10.8.0.0/24")!])
        #expect(InterfaceTable.interface(owning: ip("10.8.0.2"), in: [en0, utun])?.name == "utun4")
        #expect(InterfaceTable.interface(owning: ip("2001:db8::20"), in: [en0, utun])?.name == "en0")
        #expect(InterfaceTable.interface(owning: ip("192.0.2.21"), in: [en0, utun]) == nil)
    }

    @Test func routeLookupForLoopback() {
        #expect(RouteLookup.interfaceName(for: ip("127.0.0.1")) == "lo0")
    }

    /// A scan passes its own interface table: no getifaddrs per address.
    @Test func routeLookupUsesGivenInterfaces() {
        let loopback = NetInterface(name: "lo-scan", kind: .physical, addresses: [ip("127.0.0.1")], networks: [])
        #expect(RouteLookup.interfaceName(for: ip("127.0.0.1"), in: [loopback]) == "lo-scan")
        #expect(RouteLookup.interfaceName(for: ip("127.0.0.1"), in: []) == nil)
    }

    @Test func routeLookupForIPv6Loopback() {
        #expect(RouteLookup.interfaceName(for: ip("::1")) == "lo0")
    }

    @Test func arpParsingFixture() throws {
        let buffer = try arpFixture()
        #expect(NetworkIdentity.parseARP(buffer, gateway: ip("192.0.2.1")) == "aa:bb:cc:dd:ee:ff")
        #expect(NetworkIdentity.parseARP(buffer, gateway: ip("192.0.2.3")) == "02:00:00:00:00:01")
        #expect(NetworkIdentity.parseARP(buffer, gateway: ip("198.51.100.1")) == nil)
        #expect(NetworkIdentity.parseARP(buffer, gateway: ip("2001:db8::1")) == nil)
    }

    @Test func arpParsingSurvivesTruncation() throws {
        let buffer = try arpFixture()
        for length in 0..<buffer.count {
            let mac = NetworkIdentity.parseARP(Array(buffer.prefix(length)), gateway: ip("192.0.2.1"))
            #expect(mac == nil || mac == "aa:bb:cc:dd:ee:ff")
        }
    }

    // MARK: - Default gateway from a synthetic NET_RT_DUMP

    private static let interfaceNames: [UInt16: String] = [4: "en0", 20: "utun10"]

    private func isPhysical(_ index: UInt16) -> Bool {
        Self.interfaceNames[index].map { InterfaceKind.of(name: $0) == .physical } ?? false
    }

    private func sockaddrIn(_ address: String) -> [UInt8] {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: ip(address).bytes) }
        return withUnsafeBytes(of: &sin) { Array($0) }
    }

    private enum Mask {
        case absent
        case empty            // sa_len 0, as the kernel reports a default route's mask
        case address(String)
    }

    /// One `rt_msghdr` with DST, GATEWAY and optionally NETMASK, laid out as the kernel does.
    private func route(
        dst: String, gateway: String, mask: Mask = .empty, interface: UInt16, scoped: Bool = false
    ) -> [UInt8] {
        var addrs = RTA_DST | RTA_GATEWAY
        var body = sockaddrIn(dst) + sockaddrIn(gateway)
        switch mask {
        case .absent:
            break
        case .empty:
            addrs |= RTA_NETMASK
            body += [0, 0, 0, 0]
        case .address(let m):
            addrs |= RTA_NETMASK
            body += sockaddrIn(m)
        }
        var header = rt_msghdr()
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_index = interface
        header.rtm_flags = RTF_UP | RTF_GATEWAY | RTF_STATIC | (scoped ? RTF_IFSCOPE : 0)
        header.rtm_addrs = addrs
        return withUnsafeBytes(of: &header) { Array($0) } + body
    }

    private func gateway(_ routes: [[UInt8]]) -> IPAddress? {
        NetworkIdentity.parseDefaultGateway(routes.flatMap { $0 }, isPhysical: isPhysical)
    }

    @Test func defaultGatewayPlain() {
        let routes = [
            route(dst: "192.0.2.0", gateway: "192.0.2.20", mask: .address("255.255.255.0"), interface: 4),
            route(dst: "0.0.0.0", gateway: "192.0.2.1", interface: 4),
        ]
        #expect(gateway(routes) == ip("192.0.2.1"))
    }

    @Test func defaultGatewayWithSplitTunnelRoutes() {
        let routes = [
            route(dst: "0.0.0.0", gateway: "203.0.113.1", mask: .address("128.0.0.0"), interface: 20),
            route(dst: "128.0.0.0", gateway: "203.0.113.1", mask: .address("128.0.0.0"), interface: 20),
            route(dst: "0.0.0.0", gateway: "192.0.2.1", mask: .absent, interface: 4),
        ]
        #expect(gateway(routes) == ip("192.0.2.1"))
    }

    @Test func defaultGatewayScopedWhenTunnelOwnsDefault() {
        let routes = [
            route(dst: "0.0.0.0", gateway: "203.0.113.1", interface: 20),
            route(dst: "0.0.0.0", gateway: "192.0.2.1", interface: 4, scoped: true),
        ]
        #expect(gateway(routes) == ip("192.0.2.1"))
        // An unscoped physical default wins over a scoped one, in any order.
        let both = routes + [route(dst: "0.0.0.0", gateway: "192.0.2.254", interface: 4)]
        #expect(gateway(both) == ip("192.0.2.254"))
    }

    @Test func zeroDestinationWithNonZeroMaskIsNotDefault() {
        let routes = [route(dst: "0.0.0.0", gateway: "192.0.2.1", mask: .address("128.0.0.0"), interface: 4)]
        #expect(gateway(routes) == nil)
    }

    @Test func onlyTunnelRoutesGiveNoGateway() {
        let routes = [
            route(dst: "0.0.0.0", gateway: "203.0.113.1", interface: 20),
            route(dst: "0.0.0.0", gateway: "203.0.113.1", mask: .address("128.0.0.0"), interface: 20),
        ]
        #expect(gateway(routes) == nil)
    }

    /// The interface name lookup is a syscall: only default-route candidates get one, not every route.
    @Test func interfaceAskedOnlyForDefaultRoutes() {
        let routes = (0..<50).map { route(dst: "198.51.100.\($0)", gateway: "192.0.2.20", mask: .address("255.255.255.255"), interface: 4) }
            + [route(dst: "0.0.0.0", gateway: "192.0.2.1", interface: 4)]
        var asked = 0
        let found = NetworkIdentity.parseDefaultGateway(routes.flatMap { $0 }) { index in
            asked += 1
            return isPhysical(index)
        }
        #expect(found == ip("192.0.2.1"))
        #expect(asked == 1)
    }

    @Test func networkKeyMACIsLowercase() {
        let upper = NetworkKey(gateway: "192.0.2.1", gatewayMAC: "AA:BB:CC:DD:EE:FF")
        #expect(upper.gatewayMAC == "aa:bb:cc:dd:ee:ff")
        #expect(upper == NetworkKey(gateway: "192.0.2.1", gatewayMAC: "aa:bb:cc:dd:ee:ff"))
    }

    @Test func networkKeyIDIsStable() throws {
        let a = NetworkKey(gateway: "192.0.2.1", gatewayMAC: "aa:bb:cc:dd:ee:ff")
        let b = NetworkKey(gateway: "192.0.2.1", gatewayMAC: "aa:bb:cc:dd:ee:ff")
        #expect(a.id == b.id)
        #expect(a.id == "gw:192.0.2.1@aa:bb:cc:dd:ee:ff")
        #expect(NetworkKey(gateway: "192.0.2.1", gatewayMAC: "AA:BB:CC:DD:EE:FF").id == a.id)
        #expect(NetworkKey(gateway: "192.0.2.1", gatewayMAC: nil).id == "gw:192.0.2.1")
        #expect(NetworkKey(gateway: nil, gatewayMAC: nil).id == "none")
        #expect(NetworkKey(gateway: nil, gatewayMAC: "aa:bb:cc:dd:ee:ff").id == "none")

        let decoded = try JSONDecoder().decode(NetworkKey.self, from: JSONEncoder().encode(a))
        #expect(decoded == a)
    }

    @Test func currentNetworkKeyIsWellFormed() {
        let key = NetworkIdentity.current()
        if key.gateway == nil {
            #expect(key.id == "none")
        } else {
            #expect(key.id.hasPrefix("gw:"))
        }
    }
}
