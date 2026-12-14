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
