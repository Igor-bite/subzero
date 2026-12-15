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
        sources: Set<HostSource> = [.sni], wentAround: Bool = false, local: Bool = false, connections: Int = 1
    ) -> DomainRecord {
        DomainRecord(firstSeen: t0, lastSeen: t0, connections: connections, sources: sources, wentAround: wentAround, local: local)
    }

    @Test func sectionTexts() {
        #expect(RouteTexts.domainsTitle == "Домены программ")
        #expect(RouteTexts.domainsEmpty == "Пока ни одного домена.")
        #expect(RouteTexts.domainsNoMatch == "Ничего не найдено.")
        #expect(RouteTexts.domainsCaption(filter: .running, monitor: true) == nil)
        #expect(RouteTexts.domainsCaption(filter: .off, monitor: true)
            == "Домены собираются, пока работает сетевое расширение. Без него видны только имена из обратного DNS (PTR) и адреса локальной сети.")
        #expect(RouteTexts.domainsCaption(filter: .unavailable, monitor: true) == RouteTexts.domainsCaption(filter: .off, monitor: true))
        #expect(RouteTexts.domainsCaption(filter: .running, monitor: false) == "Монитор маршрутов выключен: новые домены не записываются.")
        #expect(RouteTexts.wentAroundMark == "мимо VPN")
        #expect(RouteTexts.localMark == "локальная сеть")
        #expect(RouteTexts.clearDomainsTitle(app: "Cursor") == "Очистить домены «Cursor»?")
        #expect(RouteTexts.clearAllDomainsTitle == "Очистить всю историю доменов?")
        #expect(RouteTexts.clearDomainsMessage == "Отменить нельзя.")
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
        func add(_ app: UUID, _ name: String, _ domain: String, at offset: TimeInterval) {
            history.record(
                app: app, name: name, entry: .init(name: domain, source: .sni, local: false),
                newConnection: true, wentAround: false, at: t0 + offset
            )
        }
        add(removed, "Telegram", "telegram.org", at: 0)
        add(chrome.id, "Chrome", "google.com", at: 0)
        add(cursor.id, "Cursor", "api2.cursor.sh", at: 0)
        add(cursor.id, "Cursor", "github.com", at: 10)

        let groups = DomainHistoryList.groups(history, rules: [cursor, chrome], query: "")
        #expect(groups.map(\.id) == [cursor.id, chrome.id, removed])
        // A rule's current name wins over the stored one; a removed rule keeps the stored one.
        #expect(groups.map(\.title) == ["Cursor — 2 домена", "Google Chrome — 1 домен", "Telegram (удалена) — 1 домен"])
        #expect(groups[0].rows.map(\.domain) == ["github.com", "api2.cursor.sh"])
        #expect(groups[0].name == "Cursor")
        #expect(groups[2].name == "Telegram")

        let found = DomainHistoryList.groups(history, rules: [cursor, chrome], query: "GOO")
        #expect(found.map(\.id) == [chrome.id])
        #expect(found[0].rows.map(\.domain) == ["google.com"])
        #expect(DomainHistoryList.groups(history, rules: [cursor, chrome], query: "nothing").isEmpty)

        // A group without domains is not shown.
        history.apps[chrome.id]?.domains = [:]
        #expect(DomainHistoryList.groups(history, rules: [cursor, chrome], query: "").map(\.id) == [cursor.id, removed])
    }

    @Test func copiedDomainsOnePerLine() {
        var history = DomainHistory()
        for (domain, offset) in [("api2.cursor.sh", 0.0), ("github.com", 10)] {
            history.record(
                app: cursor.id, name: "Cursor", entry: .init(name: domain, source: .sni, local: false),
                newConnection: true, wentAround: false, at: t0 + offset
            )
        }
        let group = DomainHistoryList.groups(history, rules: [cursor], query: "")[0]
        #expect(RouteTexts.copiedDomains(group.rows) == "github.com\napi2.cursor.sh")
    }
}
