import Testing

@testable import SubzeroCore

struct RouteModelTests {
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

    @Test func localAddresses() throws {
        let local = ["192.168.1.5", "10.0.0.1", "172.16.0.1", "169.254.1.1", "127.0.0.1",
                     "224.0.0.251", "fe80::1", "::1", "fd00::1"]
        for text in local {
            let ip = try #require(IPAddress(text))
            #expect(RouteAddress.isLocal(ip, interfaceNetworks: []), "\(text)")
        }
        let custom = try #require(IPNetwork("100.64.0.0/10"))
        let inside = try #require(IPAddress("100.64.3.4"))
        #expect(RouteAddress.isLocal(inside, interfaceNetworks: [custom]))
        #expect(!RouteAddress.isLocal(inside, interfaceNetworks: []))
        for text in ["77.88.55.88", "198.18.0.5", "2a00:1450::1"] {
            let ip = try #require(IPAddress(text))
            #expect(!RouteAddress.isLocal(ip, interfaceNetworks: []), "\(text)")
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
