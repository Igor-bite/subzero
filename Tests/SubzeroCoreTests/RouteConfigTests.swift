import Foundation
import Testing
import SubzeroCore

@Test func oldConfigDecodesWithRouteDefaults() throws {
    let json = #"{"allowedCountries":["NL"],"apps":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Cursor","kind":{"bundle":{"path":"/Applications/Cursor.app"}},"enabled":true}]}"#
    let config = try JSONDecoder().decode(GuardConfig.self, from: Data(json.utf8))
    #expect(config.routeMonitor == false)
    #expect(config.routeLeakAction == .warn)
    #expect(config.routeHoldUntilKnown == true)
    #expect(config.routeProbeDepth == 3)
    #expect(config.routeAllowed.isEmpty)
    #expect(config.routeProxyClients.isEmpty)
    #expect(config.apps.count == 1)
    #expect(config.apps[0].routeAllowed == [])
}

@Test func routeConfigRoundTrips() throws {
    var config = GuardConfig()
    config.routeMonitor = true
    config.routeLeakAction = .kill
    config.routeHoldUntilKnown = false
    config.routeProbeDepth = 5
    config.routeAllowed = [RouteAllowEntry(kind: .domainSuffix, value: "example.com")]
    config.routeProxyClients = ["Clash"]
    config.apps = [AppRule(name: "Cursor", kind: .bundle(path: "/Applications/Cursor.app"),
                           routeAllowed: [RouteAllowEntry(kind: .network, value: "10.0.0.0/8")],
                           routeProcessAllowed: [ProcessRouteAllowEntry(
                               process: "glab", entry: RouteAllowEntry(kind: .domain, value: "gitlab.com"))])]
    let back = try JSONDecoder().decode(GuardConfig.self, from: JSONEncoder().encode(config))
    #expect(back == config)
}

@Test func probeDepthIsClamped() throws {
    func depth(_ value: Int) throws -> Int {
        try JSONDecoder().decode(GuardConfig.self, from: Data(#"{"routeProbeDepth":\#(value)}"#.utf8)).routeProbeDepth
    }
    #expect(try depth(1) == 2)
    #expect(try depth(9) == 6)
    #expect(try depth(4) == 4)
}

/// One unreadable allow-list entry (a newer kind, a hand edit) never costs the rest of the config.
@Test func badRouteAllowEntriesAreSkipped() throws {
    let json = #"""
    {"allowedCountries":["NL"],"routeMonitor":true,
     "routeAllowed":[{"kind":"domainSuffix","value":"example.com"},{"kind":"regex","value":".*"},42],
     "apps":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Cursor","kind":{"bundle":{"path":"/Applications/Cursor.app"}},
              "enabled":true,"routeAllowed":[{"kind":"network"},{"kind":"network","value":"10.0.0.0/8"}]}]}
    """#
    let config = try JSONDecoder().decode(GuardConfig.self, from: Data(json.utf8))
    #expect(config.allowedCountries == ["NL"])
    #expect(config.routeMonitor)
    #expect(config.routeAllowed == [RouteAllowEntry(kind: .domainSuffix, value: "example.com")])
    #expect(config.apps.count == 1)
    #expect(config.apps[0].routeAllowed == [RouteAllowEntry(kind: .network, value: "10.0.0.0/8")])
}

@Test func malformedRouteAllowListFallsBackToEmpty() throws {
    let json = #"{"allowedCountries":["NL"],"routeAllowed":"nope","apps":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Cursor","kind":{"bundle":{"path":"/Applications/Cursor.app"}},"enabled":true,"routeAllowed":{}}]}"#
    let config = try JSONDecoder().decode(GuardConfig.self, from: Data(json.utf8))
    #expect(config.allowedCountries == ["NL"])
    #expect(config.routeAllowed.isEmpty)
    #expect(config.apps.count == 1)
    #expect(config.apps[0].routeAllowed.isEmpty)
}

/// One unreadable process entry is skipped, the rest of the list stays; an older config has none.
@Test func processBoundEntriesDecodeLossily() throws {
    let json = #"{"apps":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Terminal","kind":{"bundle":{"path":"/System/Applications/Utilities/Terminal.app"}},"enabled":true,"routeProcessAllowed":[{"process":"glab","entry":{"kind":"domain","value":"gitlab.com"}},{"process":"x","entry":{"kind":"regex","value":".*"}},{"entry":{"kind":"domain","value":"a.b"}}]}]}"#
    let config = try JSONDecoder().decode(GuardConfig.self, from: Data(json.utf8))
    #expect(config.apps[0].routeProcessAllowed == [
        ProcessRouteAllowEntry(process: "glab", entry: RouteAllowEntry(kind: .domain, value: "gitlab.com")),
    ])
    #expect(config.apps[0].routeAllowed(forProcess: "glab") == [RouteAllowEntry(kind: .domain, value: "gitlab.com")])
    #expect(config.apps[0].routeAllowed(forProcess: "git").isEmpty)
    #expect(config.apps[0].routeAllowed(forProcess: nil).isEmpty)

    let older = #"{"apps":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Terminal","kind":{"bundle":{"path":"/System/Applications/Utilities/Terminal.app"}},"enabled":true}]}"#
    #expect(try JSONDecoder().decode(GuardConfig.self, from: Data(older.utf8)).apps[0].routeProcessAllowed.isEmpty)
}
