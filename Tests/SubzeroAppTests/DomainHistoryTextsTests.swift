import Foundation
import SubzeroCore
import SubzeroEngine
import Testing
@testable import Subzero

@MainActor
struct DomainHistoryTextsTests {
    private let cursor = AppRule(name: "Cursor", kind: .bundle(path: "/Applications/Cursor.app"))
    private let chrome = AppRule(name: "Google Chrome", kind: .bundle(path: "/Applications/Google Chrome.app"))
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(
        sources: Set<HostSource> = [.sni], wentAround: Bool = false, local: Bool = false, connections: Int = 1,
        interfaces: Set<String> = []
    ) -> DomainRecord {
        DomainRecord(
            firstSeen: t0, lastSeen: t0, connections: connections, sources: sources, wentAround: wentAround, local: local,
            interfaces: interfaces
        )
    }

    @Test func processesLine() {
        #expect(RouteTexts.domainProcesses([]) == nil)
        #expect(RouteTexts.domainProcesses(["git"]) == "процесс: git")
        #expect(RouteTexts.domainProcesses(["Cursor", "git"]) == "процессы: Cursor, git")
    }

    @Test func processRuleTexts() {
        let gitlab = RouteAllowEntry(parsing: "gitlab.com")!
        #expect(RouteTexts.ruleAction(.off) == "Разрешить")
        #expect(RouteTexts.ruleAction(.drop) == "Сбросить соединение")
        #expect(RouteTexts.domainRuleLabel([]) == "Правило")
        #expect(RouteTexts.domainRuleLabel([ProcessRouteRule(process: "glab", destination: gitlab, action: .off)]) == "glab: разрешить")
        #expect(RouteTexts.domainRuleLabel([
            ProcessRouteRule(process: "glab", destination: gitlab, action: .off),
            ProcessRouteRule(process: "git", destination: gitlab, action: .drop),
        ]) == "Правил: 2")
    }

    /// The domain's button covers each process that connected to it, by name; an address around the VPN
    /// as itself; nothing for a PTR hint, a local address, or a row without process names.
    @Test func ruleTargetOfARow() throws {
        func row(_ domain: String, sources: Set<HostSource> = [.sni], local: Bool = false, processes: Set<String>) -> AppDomains.Row {
            var r = record(sources: sources, local: local)
            r.processes = processes
            return AppDomains(name: "Terminal", domains: [domain: r]).rows()[0]
        }
        let target = try #require(DomainHistoryList.ruleTarget(row("gitlab.com", processes: ["glab", "git"])))
        #expect(target.destination == RouteAllowEntry(kind: .domain, value: "gitlab.com"))
        #expect(target.processes == ["git", "glab"])
        #expect(DomainHistoryList.ruleTarget(row("gitlab.com", processes: [])) == nil)
        #expect(DomainHistoryList.ruleTarget(row("host.example.net", sources: [.ptr], processes: ["glab"])) == nil)
        #expect(DomainHistoryList.ruleTarget(row("192.168.1.5", sources: [], local: true, processes: ["glab"])) == nil)
        let address = try #require(DomainHistoryList.ruleTarget(row("10.52.10.28", sources: [], processes: ["ssh"])))
        #expect(address.destination == RouteAllowEntry(parsing: "10.52.10.28"))
        #expect(address.destination.matches(name: "10.52.10.28"))
        #expect(address.processes == ["ssh"])
    }

    /// The group's ⚠️ follows the config: gone once a «Разрешить» rule covers every trip around the VPN;
    /// a removed rule's group keeps it.
    @Test func groupMarkFollowsWhatIsAllowed() {
        var config = GuardConfig()
        config.apps = [cursor]
        var history = DomainHistory()
        history.record(
            app: cursor.id, name: "Cursor",
            entry: .init(name: "gitlab.com", source: .sni, local: false, process: .init(name: "glab", main: false)),
            newConnection: true, wentAround: true, at: t0)
        history.record(
            app: chrome.id, name: "Chrome",
            entry: .init(name: "gitlab.com", source: .sni, local: false, process: .init(name: "glab", main: false)),
            newConnection: true, wentAround: true, at: t0)
        func marks() -> [String: Bool] {
            Dictionary(uniqueKeysWithValues: DomainHistoryList.groups(
                history, rules: config.apps, query: "", expanded: [], allowance: { config.aroundAllowance(app: $0) }
            ).map { ($0.name, $0.wentAround) })
        }
        #expect(marks() == ["Cursor": true, "Chrome": true])
        config.routeProcessRules = [ProcessRouteRule(process: "glab", destination: RouteAllowEntry(parsing: "gitlab.com")!, action: .off)]
        #expect(marks() == ["Cursor": false, "Chrome": true])
        config.routeProcessRules[0].action = .warn
        #expect(marks() == ["Cursor": true, "Chrome": true])
        config.routeProcessRules = []
        config.apps[0].routeAllowed = [RouteAllowEntry(parsing: "*.gitlab.com")!]
        #expect(marks() == ["Cursor": false, "Chrome": true])
    }

    @Test func interfacesAreSortedAndOptional() {
        #expect(RouteTexts.domainInterfaces(record()) == nil)
        #expect(RouteTexts.domainInterfaces(record(interfaces: ["en0"])) == "через en0")
        #expect(RouteTexts.domainInterfaces(record(interfaces: ["tunnel", "en0"])) == "через en0, VPN-туннель")
        #expect(RouteTexts.domainInterfaces(record(interfaces: ["tunnel"])) == "через VPN-туннель")
        // Natural order (en2 before en10), the tunnel last; a tunnel name from an older history file joins the token.
        #expect(RouteTexts.domainInterfaces(record(interfaces: ["en10", "tunnel", "en2"])) == "через en2, en10, VPN-туннель")
        #expect(RouteTexts.domainInterfaces(record(interfaces: ["utun4", "utun7", "en0"])) == "через en0, VPN-туннель")
    }

    /// The hint names the ranges `RouteAddress` really treats as local, and says private ones are not.
    @Test func localExplanationMatchesTheRule() {
        let text = RouteTexts.localExplanation
        for range in ["127.0.0.0/8", "::1", "169.254.0.0/16", "fe80::/10"] {
            #expect(text.contains(range), "\(range)")
        }
        #expect(text.contains("без шлюза"))
        #expect(text.contains("Частные адреса (10.x, 192.168.x…)"))
        #expect(text.contains("не считаются"))
        for sample in ["127.0.0.1", "169.254.9.9", "224.0.0.251", "::1", "fe80::1", "ff02::1"] {
            #expect(RouteAddress.isLocal(IPAddress(sample)!, via: nil), "\(sample)")
        }
        // Private ranges are not local on their own (not through a tunnel, not behind the gateway).
        for sample in ["10.1.2.3", "172.16.5.5", "172.31.255.255", "192.168.1.1", "fd00::1", "172.32.0.1"] {
            #expect(!RouteAddress.isLocal(IPAddress(sample)!, via: nil), "\(sample)")
        }
        let en0 = NetInterface(
            name: "en0", kind: .physical, addresses: [], networks: [IPNetwork("192.168.1.0/24")!])
        #expect(RouteAddress.isLocal(IPAddress("192.168.1.9")!, via: en0))
        #expect(!RouteAddress.isLocal(IPAddress("192.168.2.9")!, via: en0))
        #expect(RouteTexts.localExplanationHint.contains("«локальная сеть»"))
    }

    @Test func sectionTexts() {
        #expect(RouteTexts.domainsTitle == "Домены программ")
        #expect(RouteTexts.domainsEmpty == "Пока ни одного домена.")
        #expect(RouteTexts.domainsNoMatch == "Ничего не найдено.")
        #expect(RouteTexts.domainsCaption(filter: .running, monitor: true) == nil)
        #expect(RouteTexts.domainsCaption(filter: .off, monitor: true)
            == "Домены собираются, пока работает сетевое расширение. Без него видны только имена из обратного DNS (PTR) и адреса локальной сети.")
        #expect(RouteTexts.domainsCaption(filter: .unavailable, monitor: true) == RouteTexts.domainsCaption(filter: .off, monitor: true))
        #expect(RouteTexts.domainsCaption(filter: .running, monitor: false) == "Мониторинг трафика выключен: новые домены не записываются.")
        #expect(RouteTexts.wentAroundMark == "мимо VPN")
        #expect(RouteTexts.localMark == "локальная сеть")
        #expect(RouteTexts.clearDomainsTitle(app: "Cursor") == "Очистить домены «Cursor»?")
        #expect(RouteTexts.clearAllDomainsTitle == "Очистить всю историю доменов?")
        #expect(RouteTexts.clearDomainsMessage == "Отменить нельзя.")
    }

    /// When the file is not this run's to write, or was broken, the section says so.
    @Test func fileNotices() {
        #expect(RouteTexts.domainsFileNotice(nil) == nil)
        #expect(RouteTexts.domainsFileNotice(.loaded) == nil)
        #expect(RouteTexts.domainsFileNotice(.missing) == nil)
        #expect(RouteTexts.domainsFileNotice(.newer)
            == "История доменов записана более новой версией Subzero — эта версия её не изменяет.")
        #expect(RouteTexts.domainsFileNotice(.unreadable)
            == "Не удалось прочитать файл истории доменов — изменения не сохраняются.")
        #expect(RouteTexts.domainsFileNotice(.corruptKept)
            == "Файл истории доменов повреждён и не перемещается — изменения не сохраняются.")
        #expect(RouteTexts.domainsFileNotice(.movedAside("domain-history.corrupt-1800000000.json"))
            == "Файл истории доменов был повреждён: он сохранён как domain-history.corrupt-1800000000.json, история начата заново.")
    }

    @Test func groupTitleCountsDomains() {
        #expect(RouteTexts.domainGroupTitle("Cursor", count: 1, removed: false) == "Cursor — 1 домен")
        #expect(RouteTexts.domainGroupTitle("Cursor", count: 3, removed: false) == "Cursor — 3 домена")
        #expect(RouteTexts.domainGroupTitle("Cursor", count: 5, removed: false) == "Cursor — 5 доменов")
        #expect(RouteTexts.domainGroupTitle("Cursor", count: 11, removed: false) == "Cursor — 11 доменов")
        #expect(RouteTexts.domainGroupTitle("Cursor", count: 21, removed: false) == "Cursor — 21 домен")
        #expect(RouteTexts.domainGroupTitle("Telegram", count: 2, removed: true) == "Telegram (удалена) — 2 домена")
    }

    @Test func rowTexts() {
        #expect(RouteTexts.domainName("github.com", record()) == "github.com")
        #expect(RouteTexts.domainName("lb.github.com", record(sources: [.ptr])) == "lb.github.com (PTR)")
        #expect(RouteTexts.domainName("lb.github.com", record(sources: [.ptr, .sni])) == "lb.github.com")
        #expect(RouteTexts.domainSources(record(sources: [.dns, .system, .sni, .ptr])) == "системное · SNI · DNS")
        #expect(RouteTexts.domainSources(record(sources: [.ptr])) == "")
        #expect(RouteTexts.domainSources(record(sources: [])) == "")
        #expect(RouteTexts.connections(1) == "1 соединение")
        #expect(RouteTexts.connections(2) == "2 соединения")
        #expect(RouteTexts.connections(12) == "12 соединений")
        #expect(RouteTexts.connections(102) == "102 соединения")
    }

    @Test func lastSeenIsRelative() throws {
        let now = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 18)))
        #expect(RouteTexts.lastSeen(now.addingTimeInterval(-20), now: now) == "последний раз только что")
        #expect(RouteTexts.lastSeen(now.addingTimeInterval(-5 * 60), now: now) == "последний раз 5 мин назад")
        #expect(RouteTexts.lastSeen(now.addingTimeInterval(-3 * 3600 - 59), now: now) == "последний раз 3 ч назад")
        let earlier = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 9)))
        #expect(RouteTexts.lastSeen(earlier, now: now) == "последний раз 2 декабря")
        let lastYear = try #require(Calendar.current.date(from: DateComponents(year: 2025, month: 3, day: 8, hour: 9)))
        #expect(RouteTexts.lastSeen(lastYear, now: now) == "последний раз 8 марта 2025")
        // A clock that went back: not «через».
        #expect(RouteTexts.lastSeen(now.addingTimeInterval(120), now: now) == "последний раз только что")
    }

    @Test func groupsFollowTheRulesThenRemovedOnes() {
        var history = DomainHistory()
        let removed = UUID()
        func add(_ app: UUID, _ name: String, _ domain: String, at offset: TimeInterval, wentAround: Bool = false) {
            history.record(
                app: app, name: name, entry: .init(name: domain, source: .sni, local: false),
                newConnection: true, wentAround: wentAround, at: t0 + offset
            )
        }
        add(removed, "Telegram", "telegram.org", at: 0, wentAround: true)
        add(chrome.id, "Chrome", "google.com", at: 0)
        add(cursor.id, "Cursor", "api2.cursor.sh", at: 0)
        add(cursor.id, "Cursor", "github.com", at: 10)

        let groups = DomainHistoryList.groups(history, rules: [cursor, chrome], query: "", expanded: [cursor.id])
        #expect(groups.map(\.id) == [cursor.id, chrome.id, removed])
        // A rule's current name wins over the stored one; a removed rule keeps the stored one.
        #expect(groups.map(\.title) == ["Cursor — 2 домена", "Google Chrome — 1 домен", "Telegram (удалена) — 1 домен"])
        #expect(groups[0].rows.map(\.domain) == ["github.com", "api2.cursor.sh"])
        // Rows are only sorted out for an open group.
        #expect(groups[1].rows.isEmpty)
        #expect(groups[2].rows.isEmpty)
        #expect(groups[0].name == "Cursor")
        #expect(groups[2].name == "Telegram")
        // The group is marked when any of its domains went around the VPN, open or not.
        #expect(groups.map(\.wentAround) == [false, false, true])

        // A search opens every group it finds something in.
        let found = DomainHistoryList.groups(history, rules: [cursor, chrome], query: "GOO", expanded: [])
        #expect(found.map(\.id) == [chrome.id])
        #expect(found[0].rows.map(\.domain) == ["google.com"])
        #expect(DomainHistoryList.groups(history, rules: [cursor, chrome], query: "nothing", expanded: []).isEmpty)

        // A group without domains is not shown.
        history.apps[chrome.id]?.domains = [:]
        #expect(DomainHistoryList.groups(history, rules: [cursor, chrome], query: "", expanded: []).map(\.id) == [cursor.id, removed])
    }

    @Test func copiedDomainsOnePerLine() {
        var history = DomainHistory()
        for (domain, offset) in [("api2.cursor.sh", 0.0), ("github.com", 10)] {
            history.record(
                app: cursor.id, name: "Cursor", entry: .init(name: domain, source: .sni, local: false),
                newConnection: true, wentAround: false, at: t0 + offset
            )
        }
        // Copied from the whole group, open or not.
        let rows = history.apps[cursor.id]?.rows() ?? []
        #expect(RouteTexts.copiedDomains(rows) == "github.com\napi2.cursor.sh")
    }
}
