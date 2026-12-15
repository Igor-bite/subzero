import Foundation
import Synchronization
import Testing
import SubzeroCore
@testable import SubzeroSystem

/// Serves canned answers or errors by full URL. Tests use their own hosts, so parallel runs do not clash.
private final class IPStubProtocol: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case body(String, status: Int = 200)
        case error(URLError.Code)
    }

    private static let routes = Mutex<[String: Reply]>([:])

    static func serve(_ url: String, _ reply: Reply) { routes.withLock { $0[url] = reply } }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IPStubProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        switch Self.routes.withLock({ $0[url.absoluteString] }) {
        case .body(let text, let status)?:
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .error(let code)?:
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        }
    }

    override func stopLoading() {}
}

private func service(_ name: String) -> String { "https://\(name)-\(UUID().uuidString.prefix(8).lowercased()).test" }

@Test func serviceAnswersSayWhatEachServiceDid() async throws {
    let ok = service("ok"), slow = service("slow"), html = service("html"), down = service("down")
    let v6 = service("v6"), refused = service("refused")
    IPStubProtocol.serve(ok, .body("185.10.10.10\n"))
    IPStubProtocol.serve(slow, .error(.timedOut))
    IPStubProtocol.serve(html, .body("<html>hello</html>"))
    IPStubProtocol.serve(down, .body("Service Unavailable", status: 503))
    IPStubProtocol.serve(v6, .body("2a02:6b8::1"))
    IPStubProtocol.serve(refused, .error(.cannotConnectToHost))

    let urls = [ok, slow, html, down, v6, refused].map { URL(string: $0)! }
    let session = IPStubProtocol.makeSession()
    let answers = await IPProbe.fetchAll(urls, family: .v4, session: session)

    // One answer per service, in the order of the list.
    #expect(answers.map(\.service) == urls.map { $0.host()! })
    #expect(answers.allSatisfy { $0.family == .v4 && $0.duration >= 0 })
    #expect(answers[0].ip == IPAddress("185.10.10.10") && answers[0].failure == nil)
    #expect(answers[1].ip == nil && answers[1].failure == .timeout)
    #expect(answers[2].ip == nil && answers[2].failure == .notAnIP)
    #expect(answers[3].ip == nil && answers[3].failure == .http(503))
    #expect(answers[4].ip == nil && answers[4].failure == .wrongFamily(IPAddress("2a02:6b8::1")!))
    #expect(answers[5].ip == nil && answers[5].failure == .network(code: URLError.Code.cannotConnectToHost.rawValue))
}

@Test func snapshotKeepsEveryServiceAndCountriesOfEveryAddress() async throws {
    // Addresses unique to this test: the country stubs are keyed by the real lookup URLs.
    let a = "203.0.113.71", b = "203.0.113.72", c6 = "2001:db8::71"
    let one = service("one"), two = service("two"), three = service("three"), six = service("six")
    IPStubProtocol.serve(one, .body(a))
    IPStubProtocol.serve(two, .body(b))
    IPStubProtocol.serve(three, .body(a))
    IPStubProtocol.serve(six, .body(c6))
    IPStubProtocol.serve("https://ipinfo.io/\(a)/country", .body("NL\n"))
    IPStubProtocol.serve("https://ipinfo.io/\(b)/country", .body("DE\n"))
    IPStubProtocol.serve("https://ipinfo.io/\(c6)/country", .body("NL\n"))

    let probe = IPProbe(
        ipv4Services: [one, two, three].map { URL(string: $0)! },
        ipv6Services: [URL(string: six)!],
        makeSession: IPStubProtocol.makeSession
    )
    let snap = await probe.snapshot(includeIPv6: true, includeDNS: false)

    let ipA = IPAddress(a)!, ipB = IPAddress(b)!, ipC = IPAddress(c6)!
    #expect(snap.ipv4 == .disagreement([ipA: 2, ipB: 1]))
    #expect(snap.ipv6 == .agreed(ipC, votes: 1))
    #expect(snap.countries == [ipA: "NL", ipB: "DE", ipC: "NL"])
    #expect(snap.services.map(\.family) == [.v4, .v4, .v4, .v6])
    #expect(snap.services.map(\.ip) == [ipA, ipB, ipA, ipC])
    #expect(snap.dnsResolver == nil)

    let v4Only = await probe.snapshot(includeIPv6: false, includeDNS: false)
    #expect(v4Only.services.map(\.family) == [.v4, .v4, .v4])
    #expect(v4Only.ipv6 == .none)
}

@Test func realServiceListsStayAsTheRouteMonitorExpects() {
    #expect(IPProbe.ipv4Services.compactMap { $0.host() } == ["api.ipify.org", "ipv4.icanhazip.com", "v4.ident.me", "checkip.amazonaws.com"])
    #expect(IPProbe.ipv6Services.count == 3)
}
