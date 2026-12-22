import SubzeroCore
import SubzeroEngine

// User-facing text for engine values. The engine itself has no strings.

extension BlockReason {
    var text: String {
        switch self {
        case .offline:
            return "Сервисы IP не отвечают: нет интернета или запросы блокируются."
        case .servicesDisagree(let ips):
            return "Сервисы видят разные IP (\(ips.map(\.description).joined(separator: ", "))), и не все они разрешены — похоже на утечку."
        case .notEnoughAnswers(let got, let need):
            return "IP подтвердили \(got) из \(need) нужных сервисов."
        case .countryUnknown(let ip):
            return "Не удалось определить страну для \(ip)."
        case .notAllowed(let ip, let country):
            return "IP \(ip)\(country.map { " (\(CountryInfo.flag($0)) \(CountryInfo.name($0)))" } ?? "") не разрешён."
        case .ipv6Leak(let ip, let country):
            return "Утечка IPv6: \(ip)\(country.map { " (\(CountryInfo.flag($0)) \($0))" } ?? "") идёт мимо VPN."
        case .ipv6Disagree:
            return "Сервисы IPv6 видят разные адреса, и не все они разрешены — похоже на утечку."
        case .dnsLeak(let resolver, let country):
            return "Утечка DNS: запросы идут через резолвер \(resolver) в \(CountryInfo.flag(country)) \(CountryInfo.name(country))."
        }
    }
}

extension ControlledApp {
    /// What «отпущено» means for this app: until the IP block ends, or until the network changes.
    var overrideHint: String {
        isRouteOverridden
            ? "Разморожено вручную: работает, хотя соединение шло мимо VPN, пока не сменится сеть"
            : "Разморожено вручную и работает при чужом IP до конца блокировки"
    }

    static let routeFrozenHint = "Заморожено: соединение программы шло мимо VPN. "
        + "Разморозится вручную, при смене сети, пометке пути «через VPN», разрешении назначения или паузе."
}

extension GuardEvent {
    /// Title and body of the system notification for this event.
    var notification: (title: String, body: String) {
        switch self {
        case .blocked(let reason, let apps):
            return ("Программы заморожены: \(apps.joined(separator: ", "))", reason.text)
        case .resumed(let ip, let country):
            guard let ip else { return ("Программы снова работают", "IP в порядке") }
            let place = country.map { " \(CountryInfo.flag($0)) \($0)" } ?? ""
            return ("Программы снова работают", "IP \(ip)\(place)")
        case .killed(let apps, let cause):
            let why = switch cause {
            case .dnsLeak: "Утечка DNS"
            case .graceExpired: "Разрешённый IP не вернулся"
            case .routeLeak: "Соединение мимо VPN"
            }
            return ("K.O. — программы закрыты", "\(why): \(apps.joined(separator: ", "))")
        case .pauseEnded:
            return ("Пауза закончилась", "Проверяю IP и снова защищаю программы.")
        case .dnsWarning(let leak):
            return (
                "Возможна утечка DNS",
                "DNS-запросы идут через резолвер в \(CountryInfo.flag(leak.country)) \(CountryInfo.name(leak.country)), а не через страну VPN."
            )
        case .servicesDisagreeAllowed(let warning):
            return ("Сервисы видят разные IP", IPCheckTexts.allowedDisagreement(warning, lead: false))
        case .routeLeak(let app, let host, let remote, let action, _):
            let what = host.map { "\($0) (\(remote))" } ?? remote
            let outcome = RouteTexts.outcome(action).map { " \($0)" } ?? ""
            return ("Мимо VPN: \(app)", "Соединение с \(what) идёт мимо VPN.\(outcome)")
        case .routeUnknownPath(let app, let path, _):
            return ("Новый путь: \(app)", "\(path) — не как у проверки IP и не размечен. Разметьте его в «Мониторинге трафика».")
        case .proxyClient(let name):
            return (RouteTexts.proxyClientTitle(name), RouteTexts.proxyClient(name))
        }
    }
}
