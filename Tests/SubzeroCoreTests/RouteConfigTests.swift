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
                           routeAllowed: [RouteAllowEntry(kind: .network, value: "10.0.0.0/8")])]
    config.routeProcessRules = [ProcessRouteRule(
        process: "glab", destination: RouteAllowEntry(kind: .domain, value: "gitlab.com"), action: .drop)]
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

/// 0.10.0 kept process entries in each app's rule: they become rules that let the connection
/// through, once per pair, beside rules already in the new list; an unreadable one is skipped.
@Test func legacyProcessEntriesBecomeRules() throws {
    let json = #"{"routeProcessRules":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964F0","process":"git","destination":{"kind":"domain","value":"github.com"},"action":"drop"},{"process":"x"}],"apps":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Terminal","kind":{"bundle":{"path":"/System/Applications/Utilities/Terminal.app"}},"enabled":true,"routeProcessAllowed":[{"process":"glab","entry":{"kind":"domain","value":"gitlab.com"}},{"process":"git","entry":{"kind":"domain","value":"github.com"}},{"process":"x","entry":{"kind":"regex","value":".*"}}]}]}"#
    let config = try JSONDecoder().decode(GuardConfig.self, from: Data(json.utf8))
    #expect(config.apps.count == 1)
    #expect(config.routeProcessRules.map { "\($0.process) \($0.destination.value) \($0.action)" } == [
        "git github.com drop", "glab gitlab.com off",
    ])
    // Written back without the old key.
    let written = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
    #expect(!written.contains("routeProcessAllowed"))
    #expect(try JSONDecoder().decode(GuardConfig.self, from: Data(written.utf8)) == config)
}
