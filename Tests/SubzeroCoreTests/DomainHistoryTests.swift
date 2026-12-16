import Foundation
import Testing

@testable import SubzeroCore

struct DomainHistoryTests {
    private let cursor = UUID()
    private let chrome = UUID()
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func flow(_ remote: String, host: String? = nil, source: HostSource? = nil) -> Flow {
        Flow(
            pid: 42, proto: .tcp, local: IPAddress("192.168.1.10"), localPort: 50_000,
            remote: IPAddress(remote)!, remotePort: 443, host: host, hostSource: source
        )
    }

    @Test func domainNamesAreNormalized() {
        #expect(DomainHistory.domain("API.GitHub.com.") == "api.github.com")
        #expect(DomainHistory.domain("  mc.yandex.ru  ") == "mc.yandex.ru")
        #expect(DomainHistory.domain("example.org") == "example.org")
        // Addresses and empty names are not domains.
        #expect(DomainHistory.domain("104.18.32.47") == nil)
        #expect(DomainHistory.domain("2001:db8::1") == nil)
        #expect(DomainHistory.domain("[2001:db8::1]") == nil)
        #expect(DomainHistory.domain("") == nil)
        #expect(DomainHistory.domain(".") == nil)
    }

    @Test func entryOfAFlow() {
        // Remote: the name the app asked for.
        #expect(DomainHistory.entry(for: flow("140.82.112.21", host: "GitHub.com", source: .sni), ptr: nil, local: false)
            == DomainHistory.Entry(name: "github.com", source: .sni, local: false))
        // No name at all: not recorded.
        #expect(DomainHistory.entry(for: flow("140.82.112.21"), ptr: nil, local: false) == nil)
        #expect(DomainHistory.entry(for: flow("140.82.112.21", host: "104.18.32.47", source: .system), ptr: nil, local: false) == nil)
        // Only a reverse DNS name: recorded as one, from the filter or from the monitor's own lookup.
        #expect(DomainHistory.entry(for: flow("140.82.112.21", host: "x.example.net", source: .ptr), ptr: nil, local: false)
            == DomainHistory.Entry(name: "x.example.net", source: .ptr, local: false))
        #expect(DomainHistory.entry(for: flow("140.82.112.21"), ptr: "lb-140-82-112-21.github.com.", local: false)
            == DomainHistory.Entry(name: "lb-140-82-112-21.github.com", source: .ptr, local: false))
        // A better name wins over the reverse DNS one: only one name per connection.
        #expect(DomainHistory.entry(for: flow("140.82.112.21", host: "github.com", source: .sni), ptr: "lb.github.com", local: false)
            == DomainHistory.Entry(name: "github.com", source: .sni, local: false))
        // Local network: by name when one is known, by address otherwise.
        #expect(DomainHistory.entry(for: flow("192.168.1.1", host: "router.lan.", source: .dns), ptr: nil, local: true)
            == DomainHistory.Entry(name: "router.lan", source: .dns, local: true))
        #expect(DomainHistory.entry(for: flow("192.168.1.1"), ptr: nil, local: true)
            == DomainHistory.Entry(name: "192.168.1.1", source: nil, local: true))
        #expect(DomainHistory.entry(for: flow("192.168.1.1"), ptr: "printer.home", local: true)
            == DomainHistory.Entry(name: "printer.home", source: .ptr, local: true))
        #expect(DomainHistory.entry(for: flow("fe80::1"), ptr: nil, local: true)
            == DomainHistory.Entry(name: "fe80::1", source: nil, local: true))
        // Around the VPN without a name: by address, so the leak notified by address is in the history too.
        #expect(DomainHistory.entry(for: flow("10.52.10.28"), ptr: nil, local: false, wentAround: true)
            == DomainHistory.Entry(name: "10.52.10.28", source: nil, local: false))
        // A name still wins.
        #expect(DomainHistory.entry(for: flow("10.52.10.28"), ptr: "git.corp.example", local: false, wentAround: true)
            == DomainHistory.Entry(name: "git.corp.example", source: .ptr, local: false))
    }

    @Test func onlyReverseDNSNameIsAHint() {
        let ptrOnly = DomainRecord(firstSeen: t0, lastSeen: t0, connections: 1, sources: [.ptr], wentAround: false, local: false)
        #expect(ptrOnly.isHint)
        var named = ptrOnly
        named.sources = [.ptr, .sni]
        #expect(!named.isHint)
        named.sources = []
        #expect(!named.isHint)
    }

    @Test func firstSightingCreatesARecord() throws {
        var history = DomainHistory()
        let changed = history.record(
            app: cursor, name: "Cursor", entry: .init(name: "api2.cursor.sh", source: .system, local: false),
            newConnection: true, wentAround: false, at: t0
        )
        #expect(changed == .content)
        let app = try #require(history.apps[cursor])
        #expect(app.name == "Cursor")
        #expect(app.domains["api2.cursor.sh"] == DomainRecord(
            firstSeen: t0, lastSeen: t0, connections: 1, sources: [.system], wentAround: false, local: false
        ))
    }

    @Test func connectionsSourcesAndWentAroundAccumulate() throws {
        var history = DomainHistory()
        let entry = DomainHistory.Entry(name: "github.com", source: .sni, local: false)
        history.record(app: cursor, name: "Cursor", entry: entry, newConnection: true, wentAround: false, at: t0)

        // The same connection seen again a moment later: nothing new.
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: false, wentAround: false, at: t0 + 5); #expect(changed == .none) }
        // Another connection counts and moves lastSeen.
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: true, wentAround: false, at: t0 + 10); #expect(changed == .content) }
        // A new source and going around the VPN are news.
        let dns = DomainHistory.Entry(name: "github.com", source: .dns, local: false)
        do { let changed = history.record(app: cursor, name: "Cursor", entry: dns, newConnection: false, wentAround: false, at: t0 + 20); #expect(changed == .content) }
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: false, wentAround: true, at: t0 + 30); #expect(changed == .content) }
        // Once around stays around.
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: false, wentAround: false, at: t0 + 35); #expect(changed == .none) }

        let record = try #require(history.apps[cursor]?.domains["github.com"])
        #expect(record.firstSeen == t0)
        #expect(record.lastSeen == t0 + 30)
        #expect(record.connections == 2)
        #expect(record.sources == [.sni, .dns])
        #expect(record.wentAround)
    }

    /// A long connection moves lastSeen once a minute, not on every look.
    @Test func lastSeenMovesInSteps() throws {
        var history = DomainHistory()
        let entry = DomainHistory.Entry(name: "github.com", source: .sni, local: false)
        history.record(app: cursor, name: "Cursor", entry: entry, newConnection: true, wentAround: false, at: t0)
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: false, wentAround: false, at: t0 + 59); #expect(changed == .none) }
        #expect(history.apps[cursor]?.domains["github.com"]?.lastSeen == t0)
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: false, wentAround: false, at: t0 + 60); #expect(changed == .lastSeen) }
        #expect(history.apps[cursor]?.domains["github.com"]?.lastSeen == t0 + 60)
        // A clock that went back never moves it back.
        do { let changed = history.record(app: cursor, name: "Cursor", entry: entry, newConnection: true, wentAround: false, at: t0 - 600); #expect(changed == .content) }
        #expect(history.apps[cursor]?.domains["github.com"]?.lastSeen == t0 + 60)
        #expect(history.apps[cursor]?.domains["github.com"]?.connections == 2)
    }

    @Test func renamedRuleKeepsItsGroupUnderTheNewName() {
        var history = DomainHistory()
        let entry = DomainHistory.Entry(name: "github.com", source: .sni, local: false)
        history.record(app: cursor, name: "Cursor", entry: entry, newConnection: true, wentAround: false, at: t0)
        do { let changed = history.record(app: cursor, name: "Cursor IDE", entry: entry, newConnection: false, wentAround: false, at: t0 + 1); #expect(changed == .content) }
        #expect(history.apps[cursor]?.name == "Cursor IDE")
        #expect(history.apps.count == 1)
    }

    @Test func localFlagSticks() {
        var history = DomainHistory()
        history.record(
            app: cursor, name: "Cursor", entry: .init(name: "192.168.1.1", source: nil, local: true),
            newConnection: true, wentAround: false, at: t0
        )
        let record = history.apps[cursor]?.domains["192.168.1.1"]
        #expect(record?.local == true)
        #expect(record?.sources == [])
    }

    @Test func clearOneAppOrAll() {
        var history = DomainHistory()
        let entry = DomainHistory.Entry(name: "github.com", source: .sni, local: false)
        history.record(app: cursor, name: "Cursor", entry: entry, newConnection: true, wentAround: false, at: t0)
        history.record(app: chrome, name: "Chrome", entry: entry, newConnection: true, wentAround: false, at: t0)
        do { let changed = history.clear(app: cursor); #expect(changed) }
        #expect(history.apps.keys.sorted() == [chrome])
        do { let changed = history.clear(app: cursor); #expect(!changed) }
        do { let changed = history.clear(app: nil); #expect(changed) }
        #expect(history.isEmpty)
        do { let changed = history.clear(app: nil); #expect(!changed) }
    }

    @Test func rowsSortedByLastSeenAndFiltered() {
        var history = DomainHistory()
        func add(_ name: String, at offset: TimeInterval) {
            history.record(
                app: cursor, name: "Cursor", entry: .init(name: name, source: .sni, local: false),
                newConnection: true, wentAround: false, at: t0 + offset
            )
        }
        add("api2.cursor.sh", at: 0)
        add("github.com", at: 100)
        add("api.github.com", at: 100)
        add("sentry.io", at: 50)
        let app = history.apps[cursor]!
        #expect(app.rows().map(\.domain) == ["api.github.com", "github.com", "sentry.io", "api2.cursor.sh"])
        #expect(app.rows(matching: "GITHUB").map(\.domain) == ["api.github.com", "github.com"])
        #expect(app.rows(matching: "  ").count == 4)
        #expect(app.rows(matching: "nothing").isEmpty)
    }

    @Test func historyRoundTripsThroughJSON() throws {
        var history = DomainHistory()
        history.record(
            app: cursor, name: "Cursor", entry: .init(name: "github.com", source: .sni, local: false),
            newConnection: true, wentAround: true, at: t0
        )
        history.record(
            app: chrome, name: "Chrome", entry: .init(name: "192.168.1.1", source: nil, local: true),
            newConnection: true, wentAround: false, at: t0
        )
        let data = try JSONEncoder().encode(history)
        #expect(try JSONDecoder().decode(DomainHistory.self, from: data) == history)
    }

    /// A file written by a newer Subzero is not read as an empty or partial history.
    @Test func newerVersionDoesNotDecode() throws {
        let json = #"{"version": 99, "apps": []}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(DomainHistory.self, from: Data(json.utf8)) }
    }

    /// `change` predicts `record` without touching the history.
    @Test func changePredictsRecord() {
        var history = DomainHistory()
        let entry = DomainHistory.Entry(name: "github.com", source: .sni, local: false)
        let cases: [(name: String, entry: DomainHistory.Entry, new: Bool, around: Bool, at: TimeInterval)] = [
            ("Cursor", entry, true, false, 0),
            ("Cursor", entry, false, false, 5),
            ("Cursor", entry, false, false, 70),
            ("Cursor", .init(name: "github.com", source: .dns, local: false), false, false, 80),
            ("Cursor", entry, false, true, 90),
            ("Cursor IDE", entry, false, false, 95),
            ("Cursor IDE", entry, true, false, 96),
        ]
        for item in cases {
            let before = history
            let predicted = history.change(
                app: cursor, name: item.name, entry: item.entry, newConnection: item.new, wentAround: item.around, at: t0 + item.at
            )
            #expect(history == before)
            let actual = history.record(
                app: cursor, name: item.name, entry: item.entry, newConnection: item.new, wentAround: item.around, at: t0 + item.at
            )
            #expect(predicted == actual, "\(item)")
        }
    }

    /// Sightings made before the saved history was read are added to it, not lost.
    @Test func mergeAddsNewerSightings() {
        var saved = DomainHistory()
        saved.record(app: cursor, name: "Cursor", entry: .init(name: "github.com", source: .sni, local: false),
                     newConnection: true, wentAround: false, at: t0)
        saved.record(app: cursor, name: "Cursor", entry: .init(name: "old.example", source: .dns, local: false),
                     newConnection: true, wentAround: false, at: t0)
        var fresh = DomainHistory()
        fresh.record(app: cursor, name: "Cursor IDE", entry: .init(name: "github.com", source: .dns, local: false),
                     newConnection: true, wentAround: true, at: t0 + 100)
        fresh.record(app: chrome, name: "Chrome", entry: .init(name: "google.com", source: .sni, local: false),
                     newConnection: true, wentAround: false, at: t0 + 100)

        saved.merge(fresh)
        #expect(saved.apps[cursor]?.name == "Cursor IDE")
        #expect(saved.apps[cursor]?.domains["old.example"]?.connections == 1)
        #expect(saved.apps[cursor]?.domains["github.com"] == DomainRecord(
            firstSeen: t0, lastSeen: t0 + 100, connections: 2, sources: [.sni, .dns], wentAround: true, local: false,
            aroundProcesses: [DomainRecord.unknownProcess]
        ))
        #expect(saved.apps[chrome] == fresh.apps[chrome])
    }

    /// A source only a newer Subzero knows is skipped, the record is kept.
    @Test func unknownSourceIsSkipped() throws {
        let id = UUID()
        let json = """
            {"version": 1, "apps": [{"id": "\(id.uuidString)", "name": "Cursor", "domains": {"github.com":
            {"firstSeen": 0, "lastSeen": 10, "connections": 2, "sources": ["sni", "quic"], "wentAround": false, "local": false}}}]}
            """
        let history = try JSONDecoder().decode(DomainHistory.self, from: Data(json.utf8))
        #expect(history.apps[id]?.domains["github.com"]?.sources == [.sni])
        #expect(history.apps[id]?.domains["github.com"]?.connections == 2)
    }

    @Test func onlyAFileThisRunUnderstandsIsWritten() {
        #expect(DomainHistoryLoad(status: .loaded).writable)
        #expect(DomainHistoryLoad(status: .missing).writable)
        #expect(DomainHistoryLoad(status: .movedAside("domain-history.corrupt-1.json")).writable)
        #expect(!DomainHistoryLoad(status: .newer).writable)
        #expect(!DomainHistoryLoad(status: .unreadable).writable)
        #expect(!DomainHistoryLoad(status: .corruptKept).writable)
    }

    // MARK: Interfaces

    @Test func entryCarriesTheInterface() {
        let named = DomainHistory.entry(for: flow("140.82.112.21", host: "github.com", source: .sni), ptr: nil, local: false, interface: "utun10")
        #expect(named?.interface == "utun10")
        let reverse = DomainHistory.entry(for: flow("140.82.112.21"), ptr: "lb.github.com", local: false, interface: "en0")
        #expect(reverse?.interface == "en0")
        let local = DomainHistory.entry(for: flow("192.168.1.1"), ptr: nil, local: true, interface: "en0")
        #expect(local?.interface == "en0")
        #expect(DomainHistory.entry(for: flow("140.82.112.21", host: "github.com", source: .sni), ptr: nil, local: false)?.interface == nil)
    }

    @Test func interfacesAreRecordedAndAnInterfaceIsContent() {
        var history = DomainHistory()
        func entry(_ interface: String?) -> DomainHistory.Entry {
            .init(name: "github.com", source: .sni, local: false, interface: interface)
        }
        history.record(app: cursor, name: "Cursor", entry: entry("utun10"), newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.domains["github.com"]?.interfaces == ["utun10"])
        // A known interface changes nothing, a new one is content.
        #expect(history.change(app: cursor, name: "Cursor", entry: entry("utun10"), newConnection: false, wentAround: false, at: t0 + 1) == .none)
        #expect(history.change(app: cursor, name: "Cursor", entry: entry(nil), newConnection: false, wentAround: false, at: t0 + 1) == .none)
        let predicted = history.change(app: cursor, name: "Cursor", entry: entry("en0"), newConnection: false, wentAround: false, at: t0 + 1)
        #expect(predicted == .content)
        #expect(history.record(app: cursor, name: "Cursor", entry: entry("en0"), newConnection: false, wentAround: false, at: t0 + 1) == .content)
        #expect(history.apps[cursor]?.domains["github.com"]?.interfaces == ["utun10", "en0"])
    }

    @Test func tunnelsAreKeptAsOneToken() {
        #expect(DomainRecord.tunnelToken == "tunnel")
        for name in ["utun4", "utun10", "ipsec0", "ppp0", "tun1", "tap0"] {
            #expect(DomainRecord.interfaceToken(forBSDName: name) == "tunnel", "\(name)")
        }
        for name in ["en0", "en1", "bridge0"] {
            #expect(DomainRecord.interfaceToken(forBSDName: name) == name, "\(name)")
        }
    }

    @Test func mergeUnionsInterfaces() {
        var saved = DomainHistory()
        saved.record(app: cursor, name: "Cursor", entry: .init(name: "github.com", source: .sni, local: false, interface: "utun10"),
                     newConnection: true, wentAround: false, at: t0)
        var fresh = DomainHistory()
        fresh.record(app: cursor, name: "Cursor", entry: .init(name: "github.com", source: .sni, local: false, interface: "en0"),
                     newConnection: true, wentAround: false, at: t0 + 10)
        saved.merge(fresh)
        #expect(saved.apps[cursor]?.domains["github.com"]?.interfaces == ["utun10", "en0"])
    }

    @Test func interfacesRoundTripAndOldFilesDecodeWithoutThem() throws {
        var history = DomainHistory()
        history.record(app: cursor, name: "Cursor", entry: .init(name: "github.com", source: .sni, local: false, interface: "utun10"),
                       newConnection: true, wentAround: false, at: t0)
        let data = try JSONEncoder().encode(history)
        #expect(try JSONDecoder().decode(DomainHistory.self, from: data) == history)

        let id = UUID()
        let old = """
            {"version": 1, "apps": [{"id": "\(id.uuidString)", "name": "Cursor", "domains": {"github.com":
            {"firstSeen": 0, "lastSeen": 10, "connections": 2, "sources": ["sni"], "wentAround": true, "local": false}}}]}
            """
        let decoded = try JSONDecoder().decode(DomainHistory.self, from: Data(old.utf8))
        #expect(decoded.apps[id]?.domains["github.com"]?.interfaces == [])
        #expect(decoded.apps[id]?.domains["github.com"]?.wentAround == true)
    }

    @Test func appWentAroundWhenAnyDomainDid() {
        var history = DomainHistory()
        history.record(app: cursor, name: "Cursor", entry: .init(name: "github.com", source: .sni, local: false),
                       newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.wentAround == false)
        history.record(app: cursor, name: "Cursor", entry: .init(name: "sentry.io", source: .sni, local: false),
                       newConnection: true, wentAround: true, at: t0)
        #expect(history.apps[cursor]?.wentAround == true)
        #expect(AppDomains(name: "Empty").wentAround == false)
    }

    // MARK: Processes

    private func entry(process: String, main: Bool, domain: String = "github.com") -> DomainHistory.Entry {
        .init(name: domain, source: .sni, local: false, process: .init(name: process, main: main))
    }

    @Test func processesAreRecordedAndMainOnesHidden() {
        var history = DomainHistory()
        history.record(app: cursor, name: "Cursor", entry: entry(process: "Cursor", main: true),
                       newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.mainProcesses == ["Cursor"])
        #expect(history.apps[cursor]?.domains["github.com"]?.processes == ["Cursor"])
        // Only the main process connected: nothing to show.
        #expect(history.apps[cursor]?.rows().first?.processes == [])

        // A helper joins: a change worth writing, and both are shown, the main one first.
        let helper = entry(process: "Cursor Helper (Plugin)", main: false)
        #expect(history.change(app: cursor, name: "Cursor", entry: helper, newConnection: false, wentAround: false, at: t0 + 1) == .content)
        #expect(history.record(app: cursor, name: "Cursor", entry: helper, newConnection: false, wentAround: false, at: t0 + 1) == .content)
        #expect(history.apps[cursor]?.rows().first?.processes == ["Cursor", "Cursor Helper (Plugin)"])
        // Seen again: nothing new.
        #expect(history.change(app: cursor, name: "Cursor", entry: helper, newConnection: false, wentAround: false, at: t0 + 2) == .none)
    }

    @Test func aHelperAloneIsShown() {
        var history = DomainHistory()
        history.record(app: cursor, name: "Cursor", entry: entry(process: "node server.js", main: false),
                       newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.rows().first?.processes == ["node server.js"])
        // A name once seen as main is main for every domain, even when a short-lived process came without the flag.
        history.record(app: cursor, name: "Cursor", entry: entry(process: "Cursor", main: true, domain: "cursor.sh"),
                       newConnection: true, wentAround: false, at: t0)
        history.record(app: cursor, name: "Cursor", entry: entry(process: "Cursor", main: false, domain: "sentry.io"),
                       newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.rows(matching: "sentry").first?.processes == [])
    }

    @Test func searchFindsShownProcesses() {
        var history = DomainHistory()
        history.record(app: cursor, name: "Cursor", entry: entry(process: "Cursor", main: true, domain: "cursor.sh"),
                       newConnection: true, wentAround: false, at: t0)
        history.record(app: cursor, name: "Cursor", entry: entry(process: "Code Helper (Plugin)", main: false),
                       newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.rows(matching: "plugin").map(\.domain) == ["github.com"])
        // A main process alone is not shown, so it is not searched either.
        #expect(history.apps[cursor]?.rows(matching: "cursor").map(\.domain) == ["cursor.sh"])
    }

    @Test func processesAreCapped() {
        var history = DomainHistory()
        for n in 0..<(DomainRecord.maxProcesses + 5) {
            history.record(app: cursor, name: "Cursor", entry: entry(process: "helper \(n)", main: false),
                           newConnection: false, wentAround: false, at: t0)
        }
        #expect(history.apps[cursor]?.domains["github.com"]?.processes.count == DomainRecord.maxProcesses)
    }

    @Test func mergeUnionsProcesses() {
        var saved = DomainHistory()
        saved.record(app: cursor, name: "Cursor", entry: entry(process: "Cursor", main: true),
                     newConnection: true, wentAround: false, at: t0)
        var fresh = DomainHistory()
        fresh.record(app: cursor, name: "Cursor", entry: entry(process: "git", main: false),
                     newConnection: true, wentAround: false, at: t0 + 10)
        saved.merge(fresh)
        #expect(saved.apps[cursor]?.domains["github.com"]?.processes == ["Cursor", "git"])
        #expect(saved.apps[cursor]?.mainProcesses == ["Cursor"])
    }

    @Test func processesRoundTripAndOldFilesDecodeWithoutThem() throws {
        var history = DomainHistory()
        history.record(app: cursor, name: "Cursor", entry: entry(process: "Cursor", main: true),
                       newConnection: true, wentAround: false, at: t0)
        history.record(app: cursor, name: "Cursor", entry: entry(process: "git", main: false),
                       newConnection: true, wentAround: false, at: t0)
        let data = try JSONEncoder().encode(history)
        #expect(try JSONDecoder().decode(DomainHistory.self, from: data) == history)

        let id = UUID()
        let old = """
            {"version": 1, "apps": [{"id": "\(id.uuidString)", "name": "Cursor", "domains": {"github.com":
            {"firstSeen": 0, "lastSeen": 10, "connections": 2, "sources": ["sni"], "wentAround": false, "local": false}}}]}
            """
        let decoded = try JSONDecoder().decode(DomainHistory.self, from: Data(old.utf8))
        #expect(decoded.apps[id]?.mainProcesses == [])
        #expect(decoded.apps[id]?.domains["github.com"]?.processes == [])
    }

    // MARK: Around the VPN, and what is allowed

    private func rule(_ process: String, _ destination: String, _ action: RouteLeakAction = .off) -> ProcessRouteRule {
        ProcessRouteRule(process: process, destination: RouteAllowEntry(parsing: destination)!, action: action)
    }

    /// The history keeps which processes went around the VPN, not only that something did.
    @Test func aroundProcessesAreRecorded() {
        var history = DomainHistory()
        history.record(app: cursor, name: "Terminal", entry: entry(process: "git", main: false, domain: "gitlab.com"),
                       newConnection: true, wentAround: false, at: t0)
        #expect(history.apps[cursor]?.domains["gitlab.com"]?.aroundProcesses == [])
        #expect(history.record(app: cursor, name: "Terminal", entry: entry(process: "glab", main: false, domain: "gitlab.com"),
                               newConnection: true, wentAround: true, at: t0 + 1) == .content)
        let record = history.apps[cursor]?.domains["gitlab.com"]
        #expect(record?.processes == ["git", "glab"])
        #expect(record?.aroundProcesses == ["glab"])
        // Unnamed process: kept as unknown, so no process rule covers it.
        history.record(app: cursor, name: "Terminal", entry: .init(name: "gitlab.com", source: .sni, local: false),
                       newConnection: true, wentAround: true, at: t0 + 2)
        #expect(history.apps[cursor]?.domains["gitlab.com"]?.aroundProcesses == ["glab", DomainRecord.unknownProcess])
    }

    /// ⚠️ only while something around the VPN is not allowed: a «Разрешить» rule for every process that
    /// went around, or an allow-list entry, clears it; a rule of another action, process or domain does not.
    @Test func wentAroundBeyondWhatIsAllowed() {
        var history = DomainHistory()
        history.record(app: cursor, name: "Terminal", entry: entry(process: "git", main: false, domain: "gitlab.com"),
                       newConnection: true, wentAround: false, at: t0)
        history.record(app: cursor, name: "Terminal", entry: entry(process: "glab", main: false, domain: "gitlab.com"),
                       newConnection: true, wentAround: true, at: t0 + 1)
        let app = history.apps[cursor]!
        #expect(app.wentAround)
        #expect(app.wentAround(beyond: nil))
        #expect(app.wentAround(beyond: AroundAllowance(allowed: [], processRules: [])))
        #expect(!app.wentAround(beyond: AroundAllowance(allowed: [], processRules: [rule("glab", "gitlab.com")])))
        #expect(!app.wentAround(beyond: AroundAllowance(allowed: [], processRules: [rule("glab", "*.gitlab.com")])))
        #expect(app.wentAround(beyond: AroundAllowance(allowed: [], processRules: [rule("glab", "gitlab.com", .warn)])))
        #expect(app.wentAround(beyond: AroundAllowance(allowed: [], processRules: [rule("git", "gitlab.com")])))
        #expect(app.wentAround(beyond: AroundAllowance(allowed: [], processRules: [rule("glab", "github.com")])))
        #expect(!app.wentAround(beyond: AroundAllowance(allowed: [RouteAllowEntry(parsing: "gitlab.com")!], processRules: [])))
        // A network entry says nothing about a name.
        #expect(app.wentAround(beyond: AroundAllowance(allowed: [RouteAllowEntry(parsing: "0.0.0.0/0")!], processRules: [])))
    }

    /// A record from before the processes around the VPN were kept: any of its processes may have gone
    /// around, so a rule must cover them all; once a new trip around is recorded, that is what counts.
    @Test func olderRecordsCountEveryProcess() throws {
        let json = #"{"firstSeen":0,"lastSeen":0,"connections":2,"sources":["sni"],"wentAround":true,"local":false,"processes":["git","glab"]}"#
        var record = try JSONDecoder().decode(DomainRecord.self, from: Data(json.utf8))
        #expect(record.aroundProcesses == nil)
        #expect(record.knownAroundProcesses == ["git", "glab"])
        let glabOnly = AroundAllowance(allowed: [], processRules: [rule("glab", "gitlab.com")])
        #expect(record.wentAround(beyond: glabOnly, name: "gitlab.com"))
        let both = AroundAllowance(allowed: [], processRules: [rule("glab", "gitlab.com"), rule("git", "gitlab.com")])
        #expect(!record.wentAround(beyond: both, name: "gitlab.com"))

        var history = DomainHistory(apps: [cursor: AppDomains(name: "Terminal", domains: ["gitlab.com": record])])
        history.record(app: cursor, name: "Terminal", entry: entry(process: "glab", main: false, domain: "gitlab.com"),
                       newConnection: false, wentAround: true, at: t0)
        record = history.apps[cursor]!.domains["gitlab.com"]!
        #expect(record.aroundProcesses == ["git", "glab"])
        // Without process names at all: only an allow-list covers it.
        let bare = DomainRecord(firstSeen: t0, lastSeen: t0, connections: 1, sources: [.sni], wentAround: true, local: false,
                                aroundProcesses: nil)
        #expect(bare.wentAround(beyond: glabOnly, name: "gitlab.com"))
        #expect(!bare.wentAround(beyond: AroundAllowance(allowed: [RouteAllowEntry(parsing: "*.gitlab.com")!], processRules: []),
                                 name: "gitlab.com"))
    }

    /// Merging histories joins what went around, an older side counting all of its processes.
    @Test func mergeJoinsAroundProcesses() {
        let old = DomainRecord(firstSeen: t0, lastSeen: t0, connections: 1, sources: [.sni], wentAround: true, local: false,
                               processes: ["git"], aroundProcesses: nil)
        let new = DomainRecord(firstSeen: t0, lastSeen: t0 + 1, connections: 1, sources: [.sni], wentAround: true, local: false,
                               processes: ["glab"], aroundProcesses: ["glab"])
        var history = DomainHistory(apps: [cursor: AppDomains(name: "T", domains: ["gitlab.com": old])])
        history.merge(DomainHistory(apps: [cursor: AppDomains(name: "T", domains: ["gitlab.com": new])]))
        #expect(history.apps[cursor]?.domains["gitlab.com"]?.aroundProcesses == ["git", "glab"])
    }
}
