import Foundation
import SubzeroCore
import SubzeroEngine
import Testing
@testable import Subzero

@MainActor
struct IPCheckTextsTests {
    @Test func journalEntryForAllowedDisagreement() {
        let event = JournalEvent.servicesDisagreed(ips: ["185.10.10.10", "185.20.20.20"], countries: ["NL", nil])
        #expect(event.title == "Сервисы видят разные IP")
        #expect(event.detail == "185.10.10.10 (NL), 185.20.20.20. Все они разрешены, программы не замораживались.")
        #expect(event.symbol == "exclamationmark.triangle.fill")
        #expect(!event.isAboutTargets)
    }

    @Test func blockTextsSayAnAddressIsNotAllowed() {
        let ips = [IPAddress("95.10.10.10")!, IPAddress("185.10.10.10")!]
        #expect(BlockReason.servicesDisagree(ips).text
            == "Сервисы видят разные IP (95.10.10.10, 185.10.10.10), и не все они разрешены — похоже на утечку.")
        #expect(JournalBlock(.servicesDisagree(ips)).text
            == "Сервисы видят разные IP (95.10.10.10, 185.10.10.10), и не все они разрешены — похоже на утечку.")
        #expect(BlockReason.ipv6Disagree(ips).text == "Сервисы IPv6 видят разные адреса, и не все они разрешены — похоже на утечку.")
    }

    private let nl = IPAddress("185.10.10.10")!
    private let de = IPAddress("185.20.20.20")!
    private let odd = IPAddress("203.0.113.9")!

    @Test func allowedDisagreementWarningAndNotification() {
        let warning = IPDisagreement(addresses: [nl, de], countries: [nl: "NL", de: "DE"])
        #expect(IPCheckTexts.allowedDisagreement(warning)
            == "Сервисы видят разные IP: 185.10.10.10 (NL), 185.20.20.20 (DE). Все они разрешены, поэтому программы не замораживаются.")
        let note = GuardEvent.servicesDisagreeAllowed(warning).notification
        #expect(note.title == "Сервисы видят разные IP")
        #expect(note.body == "185.10.10.10 (NL), 185.20.20.20 (DE). Все они разрешены, поэтому программы не замораживаются.")
        // An address allowed by its network may have no known country.
        let unknown = IPDisagreement(addresses: [nl, odd], countries: [nl: "NL"])
        #expect(IPCheckTexts.addresses(unknown) == "185.10.10.10 (NL), 203.0.113.9")
    }

    // MARK: Page rows

    private let ru = IPAddress("95.10.10.10")!
    private let v6 = IPAddress("2a02:6b8::1")!
    private let rulesNLDE = AllowRules(countries: ["NL", "DE"], networks: [])

    private func answer(_ host: String, _ ip: IPAddress?, failure: ServiceAnswer.Failure? = nil, ms: Double = 120, family: IPFamily = .v4) -> ServiceAnswer {
        ServiceAnswer(service: host, family: family, ip: ip, failure: failure, duration: ms / 1000)
    }

    @Test func failureTexts() {
        #expect(IPCheckTexts.failure(.timeout) == "нет ответа вовремя")
        #expect(IPCheckTexts.failure(.http(503)) == "ошибка HTTP 503")
        #expect(IPCheckTexts.failure(.notAnIP) == "ответ — не IP-адрес")
        #expect(IPCheckTexts.failure(.wrongFamily(v6)) == "адрес другого типа: 2a02:6b8::1")
        #expect(IPCheckTexts.failure(.network(code: URLError.Code.cannotFindHost.rawValue)) == "хост не найден")
        #expect(IPCheckTexts.failure(.network(code: URLError.Code.notConnectedToInternet.rawValue)) == "нет интернета")
        #expect(IPCheckTexts.failure(.network(code: URLError.Code.cannotConnectToHost.rawValue)) == "не удалось подключиться")
        #expect(IPCheckTexts.failure(.network(code: URLError.Code.secureConnectionFailed.rawValue)) == "ошибка TLS")
        #expect(IPCheckTexts.failure(.network(code: -1)) == "ошибка сети (-1)")
        #expect(IPCheckTexts.milliseconds(0.1234) == "123 мс")
        #expect(IPCheckTexts.milliseconds(0) == "0 мс")
    }

    @Test func rowsMarkAllowedAndOddAddresses() {
        let snap = NetworkSnapshot(
            ipv4: .disagreement([nl: 2, ru: 1]), ipv6: .agreed(v6, votes: 1), countries: [nl: "NL", ru: "RU", v6: "NL"],
            services: [
                answer("api.ipify.org", nl, ms: 85),
                answer("ipv4.icanhazip.com", ru, ms: 240.4),
                answer("v4.ident.me", nl),
                answer("checkip.amazonaws.com", nil, failure: .timeout, ms: 6000),
                answer("api6.ipify.org", v6, family: .v6),
            ]
        )
        let rows = IPCheckTexts.rows(snap, rules: rulesNLDE)
        #expect(rows.map(\.service) == ["api.ipify.org", "ipv4.icanhazip.com", "v4.ident.me", "checkip.amazonaws.com", "api6.ipify.org"])
        #expect(rows.map(\.family) == ["IPv4", "IPv4", "IPv4", "IPv4", "IPv6"])
        #expect(rows.map(\.value) == ["185.10.10.10", "95.10.10.10", "185.10.10.10", "нет ответа вовремя", "2a02:6b8::1"])
        #expect(rows.map(\.failed) == [false, false, false, true, false])
        #expect(rows.map(\.country) == ["NL", "RU", "NL", nil, "NL"])
        #expect(rows.map(\.allowed) == [true, false, true, nil, true])
        #expect(rows.map(\.differs) == [false, true, false, false, false])
        #expect(rows.map(\.duration) == ["85 мс", "240 мс", "120 мс", "6000 мс", "120 мс"])
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test func tieMarksNoAddressAsOdd() {
        let snap = NetworkSnapshot(
            ipv4: .disagreement([nl: 1, de: 1]), ipv6: .disagreement([v6: 2, IPAddress("2a02:6b8::2")!: 1]),
            countries: [nl: "NL", de: "DE", v6: "NL"],
            services: [answer("api.ipify.org", nl), answer("v4.ident.me", de), answer("checkip.amazonaws.com", nil, failure: .timeout)]
        )
        let rows = IPCheckTexts.rows(snap, rules: rulesNLDE)
        #expect(rows.map(\.differs) == [false, false, false])
        #expect(IPCheckTexts.tieNotes(snap, checkIPv6: true) == ["IPv4: голоса разделились — большинства нет."])
        let agreed = NetworkSnapshot(ipv4: .agreed(nl, votes: 2), ipv6: .none, countries: [nl: "NL"])
        #expect(IPCheckTexts.tieNotes(agreed, checkIPv6: true).isEmpty)
        let tie6 = NetworkSnapshot(ipv4: .agreed(nl, votes: 2), ipv6: .disagreement([v6: 1, IPAddress("2a02:6b8::2")!: 1]), countries: [:])
        #expect(IPCheckTexts.tieNotes(tie6, checkIPv6: true) == ["IPv6: голоса разделились — большинства нет."])
        #expect(IPCheckTexts.tieNotes(tie6, checkIPv6: false).isEmpty)
    }

    @Test func verdictInWords() {
        #expect(IPCheckTexts.verdict(nil, countries: [:]) == "Проверки ещё не было.")
        #expect(IPCheckTexts.verdict(.allowed(nl), countries: [nl: "NL"]) == "IP 185.10.10.10 (NL) разрешён — программы работают.")
        #expect(IPCheckTexts.verdict(.allowed(nil), countries: [:]) == "Сервисы IP не ответили; программы работают, так как блокировка без интернета выключена.")
        #expect(IPCheckTexts.verdict(.blocked(.notAllowed(ru, country: "RU")), countries: [:])
            == "Блокировка: " + BlockReason.notAllowed(ru, country: "RU").text)
    }

    @Test func culpritsNameTheAddressAndItsServices() {
        let snap = NetworkSnapshot(
            ipv4: .disagreement([nl: 2, ru: 1]), ipv6: .none, countries: [nl: "NL", ru: "RU"],
            services: [answer("api.ipify.org", nl), answer("v4.ident.me", ru), answer("ipv4.icanhazip.com", nl)]
        )
        #expect(IPCheckTexts.culprits(snap, rules: rulesNLDE, checkIPv6: true) == ["95.10.10.10 (RU) не разрешён — его назвал v4.ident.me."])

        let unknown = NetworkSnapshot(
            ipv4: .agreed(odd, votes: 2), ipv6: .none, countries: [:],
            services: [answer("api.ipify.org", odd), answer("v4.ident.me", odd)]
        )
        #expect(IPCheckTexts.culprits(unknown, rules: rulesNLDE, checkIPv6: true)
            == ["203.0.113.9 (страна не определена) не разрешён — его назвали api.ipify.org, v4.ident.me."])

        // IPv6 addresses count only when IPv6 is checked.
        let leak = NetworkSnapshot(
            ipv4: .agreed(nl, votes: 1), ipv6: .agreed(v6, votes: 1), countries: [nl: "NL", v6: "RU"],
            services: [answer("api.ipify.org", nl), answer("api6.ipify.org", v6, family: .v6)]
        )
        #expect(IPCheckTexts.culprits(leak, rules: rulesNLDE, checkIPv6: false).isEmpty)
        #expect(IPCheckTexts.culprits(leak, rules: rulesNLDE, checkIPv6: true) == ["2a02:6b8::1 (RU) не разрешён — его назвал api6.ipify.org."])
    }

    @Test func dnsLine() {
        let resolver = IPAddress("77.88.8.8")!
        let leak = DNSFinding(leak: DNSLeak(resolver: resolver, country: "RU"), action: .warn)
        #expect(IPCheckTexts.dnsStatus(checked: false, resolver: nil, country: nil, finding: nil) == "не проверяется")
        #expect(IPCheckTexts.dnsStatus(checked: true, resolver: nil, country: nil, finding: nil) == "резолвер не определён")
        #expect(IPCheckTexts.dnsStatus(checked: true, resolver: resolver, country: nil, finding: nil) == "страна резолвера не определена")
        #expect(IPCheckTexts.dnsStatus(checked: true, resolver: resolver, country: "NL", finding: nil) == "в порядке")
        #expect(IPCheckTexts.dnsStatus(checked: true, resolver: resolver, country: "RU", finding: leak) == "утечка: только предупреждение")
        #expect(IPCheckTexts.dnsStatus(checked: true, resolver: resolver, country: "RU", finding: DNSFinding(leak: leak.leak, action: .block))
            == "утечка: программы заморожены")
        #expect(IPCheckTexts.dnsStatus(checked: true, resolver: resolver, country: "RU", finding: DNSFinding(leak: leak.leak, action: .kill))
            == "утечка: программы закрыты")
    }

    @Test func menuWarningLine() {
        #expect(IPCheckTexts.menuWarning == "Сервисы видят разные IP — все разрешены, программы работают")
    }
}
