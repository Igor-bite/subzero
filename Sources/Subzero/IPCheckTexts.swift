import Foundation
import SubzeroCore

/// Texts for the IP check: services that disagree, per-service results.
enum IPCheckTexts {
    /// "185.10.10.10 (NL), 185.20.20.20 (DE)"; an address without a known country has no parentheses.
    static func addresses(_ ips: [String], countries: [String?]) -> String {
        ips.enumerated().map { index, ip in
            let country = index < countries.count ? countries[index] : nil
            return country.map { "\(ip) (\($0))" } ?? ip
        }
        .joined(separator: ", ")
    }

    static func addresses(_ warning: IPDisagreement) -> String {
        addresses(warning.addresses.map(\.description), countries: warning.addresses.map { warning.countries[$0] })
    }

    /// «Сервисы видят разные IP: A (NL), B (DE). Все они разрешены, поэтому программы не замораживаются.»
    /// Without the lead the text starts at the addresses (the title already says it).
    static func allowedDisagreement(_ warning: IPDisagreement, lead: Bool = true) -> String {
        (lead ? "Сервисы видят разные IP: " : "") + addresses(warning) + ". Все они разрешены, поэтому программы не замораживаются."
    }
}

extension IPCheckTexts {
    /// Short line under the IP rows of the menu panel.
    static let menuWarning = "Сервисы видят разные IP — все разрешены, программы работают"

    static func failure(_ failure: ServiceAnswer.Failure) -> String {
        switch failure {
        case .timeout: return "нет ответа вовремя"
        case .http(let status): return "ошибка HTTP \(status)"
        case .notAnIP: return "ответ — не IP-адрес"
        case .wrongFamily(let ip): return "адрес другого типа: \(ip)"
        case .network(let code):
            switch URLError.Code(rawValue: code) {
            case .cannotFindHost, .dnsLookupFailed: return "хост не найден"
            case .notConnectedToInternet: return "нет интернета"
            case .cannotConnectToHost: return "не удалось подключиться"
            case .networkConnectionLost: return "соединение прервано"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
                return "ошибка TLS"
            default: return "ошибка сети (\(code))"
            }
        }
    }

    static func milliseconds(_ seconds: TimeInterval) -> String {
        "\(Int((seconds * 1000).rounded())) мс"
    }

    /// One service's answer, ready to show.
    struct ServiceRow: Identifiable, Equatable {
        let id: String
        let service: String
        /// "IPv4" or "IPv6".
        let family: String
        /// The address, or why there is none.
        let value: String
        let failed: Bool
        let country: String?
        /// Whether the address is allowed; nil without an address.
        let allowed: Bool?
        /// The address is not the one most services of its family named.
        let differs: Bool
        let duration: String
    }

    static func rows(_ snapshot: NetworkSnapshot, rules: AllowRules) -> [ServiceRow] {
        snapshot.services.enumerated().map { index, answer in
            let consensus = answer.family == .v4 ? snapshot.ipv4 : snapshot.ipv6
            let country = answer.ip.flatMap { snapshot.countries[$0] }
            var differs = false
            // On a tie there is no majority to differ from.
            if let ip = answer.ip, case .disagreement = consensus, !consensus.isTie { differs = ip != consensus.primaryIP }
            return ServiceRow(
                id: "\(index) \(answer.service)",
                service: answer.service,
                family: answer.family == .v4 ? "IPv4" : "IPv6",
                value: answer.ip?.description ?? answer.failure.map(failure) ?? "нет ответа",
                failed: answer.ip == nil,
                country: country,
                allowed: answer.ip.map { rules.allows($0, country: country) },
                differs: differs,
                duration: milliseconds(answer.duration)
            )
        }
    }

    /// «IPv4: голоса разделились — большинства нет.» for each family whose services split evenly.
    static func tieNotes(_ snapshot: NetworkSnapshot, checkIPv6: Bool) -> [String] {
        var notes: [String] = []
        if snapshot.ipv4.isTie { notes.append("IPv4: голоса разделились — большинства нет.") }
        if checkIPv6, snapshot.ipv6.isTie { notes.append("IPv6: голоса разделились — большинства нет.") }
        return notes
    }

    /// The verdict in words.
    static func verdict(_ verdict: Verdict?, countries: [IPAddress: String]) -> String {
        switch verdict {
        case nil:
            return "Проверки ещё не было."
        case .allowed(let ip?):
            let place = countries[ip].map { " (\($0))" } ?? ""
            return "IP \(ip)\(place) разрешён — программы работают."
        case .allowed(nil):
            return "Сервисы IP не ответили; программы работают, так как блокировка без интернета выключена."
        case .blocked(let reason):
            return "Блокировка: " + reason.text
        }
    }

    /// Answered addresses that are not allowed, each with the services that named it.
    static func culprits(_ snapshot: NetworkSnapshot, rules: AllowRules, checkIPv6: Bool) -> [String] {
        let addresses = snapshot.ipv4.addresses + (checkIPv6 ? snapshot.ipv6.addresses : [])
        return addresses.compactMap { ip in
            let country = snapshot.countries[ip]
            guard !rules.allows(ip, country: country) else { return nil }
            let place = " (\(country ?? "страна не определена"))"
            let services = snapshot.services.filter { $0.ip == ip }.map(\.service)
            guard !services.isEmpty else { return "\(ip)\(place) не разрешён." }
            let verb = services.count == 1 ? "назвал" : "назвали"
            return "\(ip)\(place) не разрешён — его \(verb) \(services.joined(separator: ", "))."
        }
    }

    /// What the DNS check found, for the resolver row.
    static func dnsStatus(checked: Bool, resolver: IPAddress?, country: String?, finding: DNSFinding?) -> String {
        guard checked else { return "не проверяется" }
        guard resolver != nil else { return "резолвер не определён" }
        switch finding?.action {
        case nil, .off: return country == nil ? "страна резолвера не определена" : "в порядке"
        case .warn: return "утечка: только предупреждение"
        case .block: return "утечка: программы заморожены"
        case .kill: return "утечка: программы закрыты"
        }
    }
}
