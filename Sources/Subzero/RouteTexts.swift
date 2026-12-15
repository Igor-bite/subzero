import Foundation
import SubzeroCore
import SubzeroEngine

// User-facing text for the route monitor: connection statuses, leak actions, paths and allowed destinations.

enum RouteTexts {
    static func status(_ s: RouteStatus) -> String {
        switch s {
        case .local: "локальная сеть"
        case .allowed: "разрешено напрямую"
        case .proxyClient(let name): "решает \(name)"
        case .referenceBlocked: "проверка IP не пройдена"
        case .checking: "проверяется…"
        case .undetermined: "не определено"
        case .asReference: "как проверка IP"
        case .labeledVPN: "через VPN"
        case .leak: "мимо"
        case .otherPath: "другой путь"
        }
    }

    static func action(_ a: RouteLeakAction) -> String {
        switch a {
        case .off: "Выкл"
        case .warn: "Предупреждать"
        case .drop: "Сбросить соединение"
        case .block: "Заморозить программу"
        case .kill: "Закрыть программу"
        }
    }

    /// The connection's domain with its source when it is not the system's (`(SNI)`, `(DNS)`, `(PTR)`);
    /// the reverse DNS name as a `(PTR)` hint; empty when there is no name.
    static func host(_ f: FlowStatus) -> String {
        if let host = f.flow.host {
            switch f.flow.hostSource {
            case .sni: return "\(host) (SNI)"
            case .dns: return "\(host) (DNS)"
            case .ptr: return "\(host) (PTR)"
            case .system, nil: return host
            }
        }
        return f.ptrName.map { "\($0) (PTR)" } ?? ""
    }

    /// What the filter did with the connection: dropped it, or only saw it (it is not in the socket scan).
    static func mark(_ f: FlowStatus) -> String? {
        if f.dropped { return "сброшено" }
        return f.recent ? "недавнее" : nil
    }

    /// `мимо · сброшено`: the status with the filter's mark.
    static func statusLine(_ f: FlowStatus) -> String {
        [status(f.status), mark(f)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The name is only a reverse DNS hint (shown in gray): the owner of the address picks it.
    static func isHint(_ f: FlowStatus) -> Bool {
        f.flow.host == nil ? f.ptrName != nil : f.flow.hostSource == .ptr
    }

    /// `104.18.32.47:443`, `[2001:db8::1]:443`
    static func remote(_ flow: Flow) -> String {
        flow.remote.isV4 ? "\(flow.remote):\(flow.remotePort)" : "[\(flow.remote)]:\(flow.remotePort)"
    }

    static func network(_ key: NetworkKey) -> String {
        guard let gateway = key.gateway else { return "без шлюза" }
        guard let mac = key.gatewayMAC else { return "шлюз \(gateway)" }
        return "шлюз \(gateway) (\(mac.lowercased()))"
    }

    /// BSD name of an interface key (`if:en0`, `tunnel:10.8.0.2`), from the connections seen on it if possible.
    static func interface(_ key: String, names: [String: String]) -> String {
        if let name = names[key] { return name }
        if key.hasPrefix("if:") { return String(key.dropFirst(3)) }
        if key.hasPrefix("tunnel:") { return "туннель " + key.dropFirst(7) }
        return key
    }

    /// What the path's menu says about it now.
    static func label(_ path: KnownPath) -> String {
        switch path.label {
        case .vpn: "Через VPN"
        case .direct: "Мимо"
        case nil: path.autoLeak ? "Мимо (авто)" : "Не размечен"
        }
    }

    static let labelVPN = "Через VPN / разрешено"
    static let labelDirect = "Напрямую (мимо)"
    static let labelRemove = "Снять пометку"

    static func entry(_ e: RouteAllowEntry) -> String {
        switch e.kind {
        case .domainSuffix: "*." + e.value
        case .domain, .network: e.value
        }
    }

    /// A labelled path of the same interface that differs from `key` in one position: a hint, never a label.
    static func similarLabeledPath(to key: PathKey, in paths: [KnownPath]) -> KnownPath? {
        paths.first {
            $0.label != nil && $0.id.interface == key.interface && $0.id != key
                && $0.id.fingerprint.nearlyMatches(key.fingerprint)
        }
    }

    /// Without the network extension nothing can drop a connection.
    static let dropWithoutExtension = "Без расширения работает как «Предупреждать»: соединение не сбрасывается, приходит уведомление."

    /// What the chosen reaction does that its name does not say, given the extension's state.
    static func actionCaption(_ a: RouteLeakAction, filter: FilterLinkState) -> String? {
        switch a {
        case .drop: filter == .running ? nil : dropWithoutExtension
        case .block: filter == .running ? "Если фильтр сбросил соединение мимо VPN, заморозка снимается через минуту после последней попытки." : nil
        case .off, .warn, .kill: nil
        }
    }

    /// Holding a connection until its path is known needs the running extension.
    static func holdCaption(_ filter: FilterLinkState) -> String? {
        filter == .running ? nil : "появится, когда расширение работает"
    }

    /// The «Расширение» row. A failure's reason is shown as is: it already says what to do.
    static func filterState(_ s: FilterLinkState) -> String {
        switch s {
        case .unavailable: "нет в этой сборке (домены и сброс недоступны)"
        case .off: "выключено"
        case .notInApplications: "перенесите Subzero в Программы"
        case .needsApproval: "одобрите в Системных настройках → Основные → Объекты входа и расширения"
        case .needsFilterPermission: "разрешите фильтрацию контента"
        case .disabledInSettings: "выключено в Системных настройках → Сеть → Фильтры"
        case .starting: "запускается…"
        case .running: "работает ✓"
        case .waitingForApp: "ждёт Subzero"
        case .failed(let message): message
        }
    }

    /// The System Settings pane where the user fixes the state, for «Открыть настройки».
    static func filterSettingsURL(_ s: FilterLinkState) -> URL? {
        switch s {
        case .needsApproval: URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        case .disabledInSettings: URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension")
        default: nil
        }
    }

    /// «Включить расширение»: whenever it is not already running and the build has it.
    static func canEnableFilter(_ s: FilterLinkState) -> Bool {
        s != .running && s != .unavailable
    }

    /// «Удалить расширение»: whenever the build has it.
    static func canUninstallFilter(_ s: FilterLinkState) -> Bool {
        s != .unavailable
    }

    static func proxyClient(_ name: String) -> String {
        let client = name == ProxyClients.unnamed ? "VPN-клиента" : "VPN-клиента \(name)"
        return "Subzero не может проверить пути внутри \(client). Проверка IP продолжает работать."
    }

    /// `VPN-клиент Hiddify`; just `VPN-клиент` for one known by its signs only.
    static func proxyClientTitle(_ name: String, separator: String = " ") -> String {
        name == ProxyClients.unnamed ? name : "VPN-клиент\(separator)\(name)"
    }

    /// What was done about a leak, for the journal and notifications. Nil when nothing was.
    static func outcome(_ a: RouteLeakAction) -> String? {
        switch a {
        case .off: nil
        case .warn: "Программа работает — разметьте путь в «Маршрутах» или разрешите назначение."
        case .drop: "Соединение сброшено."
        case .block: "Программа заморожена. Разморозится вручную, при смене сети, пометке пути «через VPN», разрешении назначения или паузе."
        case .kill: "Программа закрыта."
        }
    }
}

// MARK: Domain history

extension RouteTexts {
    static let domainsTitle = "Домены программ"
    static let domainsEmpty = "Пока ни одного домена."
    static let domainsNoMatch = "Ничего не найдено."
    static let wentAroundMark = "мимо VPN"
    static let localMark = "локальная сеть"
    static let clearAllDomainsTitle = "Очистить всю историю доменов?"
    static let clearDomainsMessage = "Отменить нельзя."

    static func clearDomainsTitle(app: String) -> String {
        "Очистить домены «\(app)»?"
    }

    /// Why the list may be short: nothing new while the monitor is off; without the extension only
    /// reverse DNS names and local addresses are known.
    static func domainsCaption(filter: FilterLinkState, monitor: Bool) -> String? {
        if !monitor { return "Монитор маршрутов выключен: новые домены не записываются." }
        guard filter != .running else { return nil }
        return "Домены собираются, пока работает сетевое расширение. Без него видны только имена из обратного DNS (PTR) и адреса локальной сети."
    }

    /// `Cursor — 3 домена`; a removed rule's group keeps its name with «(удалена)».
    static func domainGroupTitle(_ name: String, count: Int, removed: Bool) -> String {
        "\(name)\(removed ? " (удалена)" : "") — \(count) \(plural(count, "домен", "домена", "доменов"))"
    }

    /// The name, marked `(PTR)` when only the reverse DNS knows it (a hint, as in the connection list).
    static func domainName(_ domain: String, _ record: DomainRecord) -> String {
        record.isHint ? "\(domain) (PTR)" : domain
    }

    /// `системное · SNI · DNS`: where the app's own name came from (a reverse DNS name is marked on the name).
    static func domainSources(_ record: DomainRecord) -> String {
        let marks: [(HostSource, String)] = [(.system, "системное"), (.sni, "SNI"), (.dns, "DNS")]
        return marks.filter { record.sources.contains($0.0) }.map(\.1).joined(separator: " · ")
    }

    static func connections(_ n: Int) -> String {
        "\(n) \(plural(n, "соединение", "соединения", "соединений"))"
    }

    /// `последний раз 5 мин назад`; a day or more ago, the date.
    static func lastSeen(_ date: Date, now: Date) -> String {
        let elapsed = now.timeIntervalSince(date)
        let when: String
        if elapsed < 60 {
            when = "только что"
        } else if elapsed < 3600 {
            when = "\(Int(elapsed / 60)) мин назад"
        } else if elapsed < 86_400 {
            when = "\(Int(elapsed / 3600)) ч назад"
        } else {
            let sameYear = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
            when = date.formatted(sameYear ? dayMonth : dayMonthYear)
        }
        return "последний раз \(when)"
    }

    /// `2 декабря`, `8 марта 2025`: made once, used for every row.
    private static let dayMonth = Date.VerbatimFormatStyle(
        format: "\(day: .defaultDigits) \(month: .wide)", locale: Locale(identifier: "ru_RU"),
        timeZone: .autoupdatingCurrent, calendar: .autoupdatingCurrent
    )
    private static let dayMonthYear = Date.VerbatimFormatStyle(
        format: "\(day: .defaultDigits) \(month: .wide) \(year: .defaultDigits)", locale: Locale(identifier: "ru_RU"),
        timeZone: .autoupdatingCurrent, calendar: .autoupdatingCurrent
    )

    /// What became of the history file, when the user should know: this run may not be keeping it.
    static func domainsFileNotice(_ status: DomainHistoryLoad.Status?) -> String? {
        switch status {
        case .newer: "История доменов записана более новой версией Subzero — эта версия её не изменяет."
        case .unreadable: "Не удалось прочитать файл истории доменов — изменения не сохраняются."
        case .corruptKept: "Файл истории доменов повреждён и не перемещается — изменения не сохраняются."
        case .movedAside(let name): "Файл истории доменов был повреждён: он сохранён как \(name), история начата заново."
        case .loaded, .missing, nil: nil
        }
    }

    /// «Скопировать»: the names, one per line, in the order shown.
    static func copiedDomains(_ rows: [AppDomains.Row]) -> String {
        rows.map(\.domain).joined(separator: "\n")
    }
}

/// Entries the «Разрешить…» choice can add for a connection.
enum RouteAllowOptions {
    /// The connection's domain. A reverse DNS name never allows anything, so it is not offered.
    static func domain(for flow: Flow) -> RouteAllowEntry? {
        guard let host = flow.host, flow.hostSource != .ptr else { return nil }
        return RouteAllowEntry(parsing: host)
    }

    /// The /24 (IPv4) or /48 (IPv6) around the address.
    static func subnet(around ip: IPAddress) -> RouteAllowEntry? {
        let prefix = ip.isV4 ? 24 : 48
        let keep = prefix / 8
        let bytes = ip.bytes.enumerated().map { $0.offset < keep ? $0.element : 0 }
        guard let base = IPAddress(bytes: bytes) else { return nil }
        return RouteAllowEntry(parsing: "\(base)/\(prefix)")
    }
}
