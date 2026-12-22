import Foundation
import SubzeroCore
import SubzeroEngine
import SubzeroSystem
import Testing
@testable import Subzero

@MainActor
struct NotificationTargetTests {
    private let app = UUID()
    private let path = PathKey(interface: "if:en0", fingerprint: PathFingerprint(hops: [.address(IPAddress("192.168.1.1")!), .silent]))

    private func leak(_ name: String) -> LeakedConnection {
        LeakedConnection(rule: app, name: name, address: "77.88.55.88", port: 443)
    }

    private func navigation() -> SettingsNavigation {
        SettingsNavigation(defaults: UserDefaults(suiteName: "subzero-tests-\(UUID().uuidString)")!)
    }

    private func engine(domains: [String] = [], paths: [PathKey] = [], proxyClient: String? = nil) -> GuardEngine {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-target-\(UUID()).json")
        var routes = RouteDependencies.system
        routes.domains = nil
        let engine = GuardEngine(store: ConfigStore(url: url), defaults: nil, safari: nil, journal: nil, routes: routes)
        engine.debugApplyRoutes(
            appFlows: [:],
            knownPaths: paths.map { KnownPath(id: $0, label: nil, isReference: false, autoLeak: false, apps: ["Cursor"]) },
            proxyClient: proxyClient, networkKey: nil
        )
        let record = DomainRecord(firstSeen: Date(), lastSeen: Date(), connections: 1, sources: [.sni], wentAround: true, local: false)
        let known = Dictionary(uniqueKeysWithValues: domains.map { ($0, record) })
        engine.debugApplyDomainHistory(DomainHistory(apps: [app: AppDomains(name: "Cursor", domains: known)]))
        return engine
    }

    @Test func targetSurvivesTheNotification() {
        for target in [NotificationTarget.page(.ipCheck), .path(path), .host(leak("mc.yandex.ru")), .proxyClient] {
            #expect(NotificationTarget(userInfo: target.userInfo) == target)
        }
        #expect(NotificationTarget(userInfo: [:]) == nil)
        #expect(NotificationTarget(userInfo: ["target": Data("bogus".utf8)]) == nil)
    }

    @Test func eventsLeadToTheirPages() {
        let leaked = GuardEvent.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .warn, connection: leak("77.88.55.88"))
        #expect(leaked.target == .host(leak("77.88.55.88")))
        #expect(leaked.target.page == .routes)
        #expect(GuardEvent.routeUnknownPath(app: "Cursor", path: "en0", key: path).target == .path(path))
        #expect(GuardEvent.proxyClient(name: "sing-box").target.page == .routes)
        #expect(GuardEvent.blocked(.offline, apps: ["Cursor"]).target == .page(.apps))
        #expect(GuardEvent.pauseEnded.target == .page(.apps))
        #expect(GuardEvent.dnsWarning(DNSLeak(resolver: IPAddress("77.88.8.8")!, country: "RU")).target == .page(.ipCheck))
    }

    @Test func pageTakesItsTargetOnce() {
        let navigation = navigation()
        #expect(navigation.takeTarget() == nil)
        navigation.show(.path(path))
        #expect(navigation.page == .routes)
        #expect(navigation.targetCue == 1)
        #expect(navigation.takeTarget() == .path(path))
        #expect(navigation.takeTarget() == nil)
        // The same notification again: the page has to notice.
        navigation.show(.path(path))
        #expect(navigation.targetCue == 2)
    }

    @Test func rowForAListedPlace() {
        let engine = engine(domains: ["mc.yandex.ru"], paths: [path], proxyClient: "sing-box")
        #expect(RoutePlace.row(for: .path(path), in: engine) == .path(path))
        #expect(RoutePlace.row(for: .host(leak("mc.yandex.ru")), in: engine) == .domain(app: app, name: "mc.yandex.ru"))
        #expect(RoutePlace.row(for: .proxyClient, in: engine) == .proxyClient)
        #expect(RoutePlace.row(for: .page(.apps), in: engine) == nil)
    }

    @Test func closestPlaceForAGoneRow() {
        let other = engine(domains: ["github.com"])
        #expect(RoutePlace.row(for: .path(path), in: other) == nil)
        #expect(RoutePlace.fallback(for: .path(path), in: other) == .paths)
        #expect(RoutePlace.row(for: .host(leak("mc.yandex.ru")), in: other) == nil)
        #expect(RoutePlace.fallback(for: .host(leak("mc.yandex.ru")), in: other) == .domainGroup(app))
        #expect(RoutePlace.fallback(for: .host(leak("mc.yandex.ru")), in: engine()) == .domains)
        #expect(RoutePlace.row(for: .proxyClient, in: other) == nil)
        #expect(!RoutePlace.paths.lightsUp && !RoutePlace.domains.lightsUp)
        #expect(RoutePlace.domainGroup(app).lightsUp)
    }
}
