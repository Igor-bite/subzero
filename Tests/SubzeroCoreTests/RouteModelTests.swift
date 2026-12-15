import Testing

@testable import SubzeroCore

struct RouteModelTests {
    @Test func mappedAddressesUnmapToIPv4() throws {
        func ip(_ text: String) throws -> IPAddress { try #require(IPAddress(text)) }
        #expect(try ip("::ffff:192.0.2.7").unmapped == ip("192.0.2.7"))
        #expect(try ip("::ffff:192.0.2.7").unmapped.isV4)
        #expect(try ip("::ffff:0.0.0.0").unmapped.bytes == [0, 0, 0, 0])
        #expect(try ip("2001:db8::1").unmapped == ip("2001:db8::1"))
        #expect(try ip("::1").unmapped == ip("::1"))
        #expect(try ip("::").unmapped == ip("::"))
        #expect(try ip("10.0.0.1").unmapped == ip("10.0.0.1"))
        // IPv4-compatible (deprecated, no ffff) and NAT64 are not mapped addresses.
        #expect(try ip("::c000:207").unmapped == ip("::c000:207"))
        #expect(try ip("64:ff9b::c000:207").unmapped == ip("64:ff9b::c000:207"))
    }

    @Test func interfaceKindByName() {
        for name in ["utun10", "ipsec0", "ppp0", "tun3", "tap1"] {
            #expect(InterfaceKind.of(name: name) == .tunnel, "\(name)")
        }
        for name in ["en0", "bridge100"] {
            #expect(InterfaceKind.of(name: name) == .physical, "\(name)")
        }
    }

    @Test func tunnelKeySurvivesInterfaceRename() throws {
        let ip = try #require(IPAddress("10.8.1.2"))
        let a = NetInterface(name: "utun10", kind: .tunnel, addresses: [ip], networks: [])
        let b = NetInterface(name: "utun12", kind: .tunnel, addresses: [ip], networks: [])
        #expect(a.key == "tunnel:10.8.1.2")
        #expect(a.key == b.key)
        let en0 = NetInterface(name: "en0", kind: .physical, addresses: [ip], networks: [])
        #expect(en0.key == "if:en0")
        let bare = NetInterface(name: "utun3", kind: .tunnel, addresses: [], networks: [])
        #expect(bare.key == "tunnel:utun3")
    }

    private func net(_ name: String, _ kind: InterfaceKind, _ networks: [String]) -> NetInterface {
        NetInterface(name: name, kind: kind, addresses: [], networks: networks.compactMap { IPNetwork($0) })
    }

    @Test func alwaysLocalRangesNeedNoInterface() throws {
        let tunnel = net("utun4", .tunnel, ["10.8.0.0/24"])
        let physical = net("en0", .physical, ["192.168.1.0/24"])
        for text in ["127.0.0.1", "127.9.9.9", "169.254.1.1", "224.0.0.251", "239.1.2.3", "::1", "fe80::1", "ff02::1"] {
            let ip = try #require(IPAddress(text))
            #expect(RouteAddress.isLocal(ip, via: nil), "\(text)")
            #expect(RouteAddress.isLocal(ip, via: tunnel), "\(text) via tunnel")
            #expect(RouteAddress.isLocal(ip, via: physical), "\(text) via physical")
        }
    }

    @Test func privateRangesAloneAreNotLocal() throws {
        let tunnel = net("utun4", .tunnel, [])
        let physical = net("en0", .physical, [])
        for text in ["192.168.1.5", "10.0.0.1", "172.16.0.1", "172.31.255.255", "fd00::1"] {
            let ip = try #require(IPAddress(text))
            #expect(!RouteAddress.isLocal(ip, via: nil), "\(text)")
            #expect(!RouteAddress.isLocal(ip, via: tunnel), "\(text) via tunnel")
            #expect(!RouteAddress.isLocal(ip, via: physical), "\(text) via physical")
        }
    }

    @Test func attachedSubnetIsLocalOnlyOnPhysicalInterface() throws {
        let physical = net("en0", .physical, ["192.168.1.0/24", "fd12::/64"])
        let inside = try #require(IPAddress("192.168.1.77"))
        let outside = try #require(IPAddress("192.168.2.77"))
        let inside6 = try #require(IPAddress("fd12::5"))
        #expect(RouteAddress.isLocal(inside, via: physical))
        #expect(RouteAddress.isLocal(inside6, via: physical))
        // Private, but behind the gateway: not on this link.
        #expect(!RouteAddress.isLocal(outside, via: physical))
        #expect(!RouteAddress.isLocal(inside, via: nil))
        // A publicly routable subnet attached directly counts too.
        let office = net("en7", .physical, ["85.10.0.0/24"])
        #expect(RouteAddress.isLocal(try #require(IPAddress("85.10.0.99")), via: office))
        // The tunnel's own subnet is not local: it is judged like any other connection.
        let tunnel = net("utun4", .tunnel, ["10.8.0.0/24"])
        #expect(!RouteAddress.isLocal(try #require(IPAddress("10.8.0.1")), via: tunnel))
        let custom = net("utun5", .tunnel, ["100.64.0.0/10"])
        #expect(!RouteAddress.isLocal(try #require(IPAddress("100.64.3.4")), via: custom))
    }

    @Test func publicAddressesAreNotLocal() throws {
        let physical = net("en0", .physical, ["192.168.1.0/24"])
        for text in ["77.88.55.88", "198.18.0.5", "2a00:1450::1"] {
            let ip = try #require(IPAddress(text))
            #expect(!RouteAddress.isLocal(ip, via: nil), "\(text)")
            #expect(!RouteAddress.isLocal(ip, via: physical), "\(text)")
        }
    }

    @Test func allowEntryParsing() throws {
        let suffix = try #require(RouteAllowEntry(parsing: "*.yandex.ru"))
        #expect(suffix == RouteAllowEntry(kind: .domainSuffix, value: "yandex.ru"))
        let domain = try #require(RouteAllowEntry(parsing: "Mail.RU"))
        #expect(domain == RouteAllowEntry(kind: .domain, value: "mail.ru"))
        let net = try #require(RouteAllowEntry(parsing: "77.88.0.0/16"))
        #expect(net == RouteAllowEntry(kind: .network, value: "77.88.0.0/16"))
        for bad in ["", "*.", "a b"] {
            #expect(RouteAllowEntry(parsing: bad) == nil, "\(bad)")
        }
    }

    @Test func allowEntryMatching() throws {
        let ip = try #require(IPAddress("77.88.55.88"))
        let suffix = RouteAllowEntry(kind: .domainSuffix, value: "yandex.ru")
        #expect(suffix.matches(host: "yandex.ru", hostSource: .sni, ip: ip))
        #expect(suffix.matches(host: "mc.yandex.ru", hostSource: .sni, ip: ip))
        #expect(suffix.matches(host: "MC.Yandex.RU.", hostSource: .dns, ip: ip))
        #expect(!suffix.matches(host: "notyandex.ru", hostSource: .sni, ip: ip))
        #expect(!suffix.matches(host: "mc.yandex.ru", hostSource: .ptr, ip: ip))
        #expect(!suffix.matches(host: nil, hostSource: nil, ip: ip))

        let domain = RouteAllowEntry(kind: .domain, value: "mail.ru")
        #expect(domain.matches(host: "mail.ru", hostSource: .system, ip: ip))
        #expect(!domain.matches(host: "a.mail.ru", hostSource: .system, ip: ip))

        let net = try #require(RouteAllowEntry(parsing: "77.88.0.0/16"))
        #expect(net.matches(host: nil, hostSource: nil, ip: ip))
        #expect(net.matches(host: "other.example", hostSource: .ptr, ip: ip))
        let outside = try #require(IPAddress("8.8.8.8"))
        #expect(!net.matches(host: "yandex.ru", hostSource: .sni, ip: outside))
    }
}
