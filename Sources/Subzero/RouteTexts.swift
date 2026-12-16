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

    /// BSD name of an interface key (`if:en0`, `tunnel:10.8.0.2`) from the monitor's scans. A tunnel without
    /// a current interface is down: its address is all that is left.
    static func interface(_ key: String, names: [String: String]) -> String {
        if let name = names[key] { return name }
        if key.hasPrefix("if:") { return String(key.dropFirst(3)) }
        if key.hasPrefix("tunnel:") { return "туннель \(key.dropFirst(7)) (не подключён)" }
        return key
    }

    // MARK: Path explanation

    /// What a hop is, as far as its address and place in the path tell. Nothing proves who a router is.
    private enum HopRole { case gateway, probableRouter, tunnelGateway, provider, internet, silent, destination }

    private static let privateNetworks: [IPNetwork] = [
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16", "fc00::/7", "fe80::/10",
    ].compactMap { IPNetwork($0) }

    private static func isTunnel(_ path: KnownPath) -> Bool { path.id.interface.hasPrefix("tunnel:") }

    private static func role(of hop: Hop, at index: Int, tunnel: Bool, gateway: String?) -> HopRole {
        switch hop {
        case .silent: return .silent
        case .destination: return .destination
        case .address(let ip):
            if index == 0, tunnel { return .tunnelGateway }
            if index == 0, !tunnel, let gateway, ip.description == gateway { return .gateway }
            let isPrivate = privateNetworks.contains { $0.contains(ip) }
            // The gateway is the default network's: another physical interface (en1) has its own router.
            if index == 0, !tunnel, isPrivate { return .probableRouter }
            return isPrivate ? .provider : .internet
        }
    }

    /// The address of a tunnel that is down: `10.8.0.2 (не подключён)`.
    private static func downTunnel(_ key: String) -> String { "\(key.dropFirst(7)) (не подключён)" }

    /// `Туннель utun10 · все узлы без ответа`, `Сеть en0 · роутер → провайдер → ещё 1 узел`,
    /// `Сеть en0 · проверка дошла до сервера за 2 шага`: the path for a human, instead of its hop list.
    static func pathSummary(_ path: KnownPath, names: [String: String], gateway: String?) -> String {
        let key = path.id.interface
        let tunnel = isTunnel(path)
        let title: String
        if tunnel {
            title = "Туннель " + (names[key] ?? downTunnel(key))
        } else {
            title = "Сеть " + interface(key, names: names)
        }
        let hops = path.id.fingerprint.hops
        guard !hops.isEmpty else { return title }
        let body: String
        if path.id.fingerprint.isSilent {
            body = "все узлы без ответа"
        } else if hops.last == .destination {
            body = "проверка дошла до сервера за \(hops.count) \(plural(hops.count, "шаг", "шага", "шагов"))"
        } else {
            let roles = hops.enumerated().map { role(of: $1, at: $0, tunnel: tunnel, gateway: gateway) }
            let shown = roles.prefix(3).map { r -> String in
                switch r {
                case .gateway, .probableRouter: "роутер"
                case .tunnelGateway: "шлюз туннеля"
                case .provider: "провайдер"
                case .internet: "интернет"
                case .silent: "без ответа"
                case .destination: "сервер"
                }
            }
            let more = roles.count - shown.count
            body = (shown + (more > 0 ? ["ещё \(more) \(plural(more, "узел", "узла", "узлов"))"] : [])).joined(separator: " → ")
        }
        return "\(title) · \(body)"
    }

    /// One line per hop for the expanded path; one sentence when nothing answered.
    static func hopLines(_ path: KnownPath, gateway: String?) -> [String] {
        let hops = path.id.fingerprint.hops
        if path.id.fingerprint.isSilent {
            let first = "Первые \(hops.count) \(plural(hops.count, "узел", "узла", "узлов")) без ответа."
            let why = isTunnel(path)
                ? "Внутри VPN-туннеля это обычно"
                : "Так бывает, если узлы закрыты файрволом или трафик перехватывает VPN-клиент или прокси"
            return ["\(first) \(why); путь узнаётся по самому факту молчания на этом интерфейсе."]
        }
        let tunnel = isTunnel(path)
        return hops.enumerated().map { index, hop in
            let n = index + 1
            switch (role(of: hop, at: index, tunnel: tunnel, gateway: gateway), hop) {
            case (.gateway, .address(let ip)): return "\(n). \(ip) — ваш роутер (шлюз этой сети), ответил"
            case (.tunnelGateway, .address(let ip)): return "\(n). \(ip) — вероятно, сервер VPN или шлюз туннеля"
            case (.probableRouter, .address(let ip)): return "\(n). \(ip) — вероятно, ваш роутер, ответил"
            case (.provider, .address(let ip)): return "\(n). \(ip) — узел внутри сети провайдера или VPN, ответил"
            case (_, .address(let ip)): return "\(n). \(ip) — маршрутизатор в интернете, ответил"
            case (_, .destination): return "\(n). сервер — проверка дошла до самого сервера, дальше узлов нет"
            case (_, .silent): return "\(n). * — нет ответа (многие маршрутизаторы и VPN не отвечают на проверку — это нормально)"
            }
        }
    }

    /// What the path's state means for the apps' connections on it.
    static func pathMeaning(_ path: KnownPath) -> String {
        if path.isReference {
            return "Так идёт запрос проверки IP. Соединения по этому пути считаются такими же, как проверка IP."
        }
        switch path.label {
        case .vpn: return "Вы пометили путь «\(labelVPN)»: соединения по нему считаются в порядке, реакции нет."
        case .direct: return "Вы пометили путь «\(labelDirect)»: соединения по нему идут мимо VPN, срабатывает реакция."
        case nil:
            if path.autoLeak {
                return "Путь не размечен, но он ведёт мимо туннеля, поэтому соединения по нему считаются идущими мимо VPN. Если это не так, пометьте его «\(labelVPN)»."
            }
            return "Путь не размечен. Пометка «\(labelVPN)» разрешает соединения по нему, «\(labelDirect)» включает реакцию."
        }
    }

    /// `Через интерфейс: utun10 — туннель (VPN)`
    static func pathInterfaceLine(_ path: KnownPath, names: [String: String]) -> String {
        let kind = isTunnel(path) ? "туннель (VPN)" : "физическая сеть"
        let key = path.id.interface
        // A tunnel that is down is already said to be a tunnel by the kind: its address alone.
        let name = isTunnel(path) && names[key] == nil ? downTunnel(key) : interface(key, names: names)
        return "Через интерфейс: \(name) — \(kind)"
    }

    /// `Программы: Cursor, Safari`; nil when none was seen on the path.
    static func pathApps(_ path: KnownPath) -> String? {
        path.apps.isEmpty ? nil : "Программы: " + path.apps.joined(separator: ", ")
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

    static let referenceMark = "путь проверки IP"
    static let referenceHelp = "По этому пути ушёл запрос проверки IP. Соединения программ по тому же пути считаются идущими так же, как проверка IP — через VPN, если проверка пройдена."

    /// The network section's legend: the details are in each path's expanded view.
    static let pathsLegend = "Раскройте путь, чтобы увидеть его узлы: это первые узлы по дороге к серверу (их число — «Глубина проверки пути»). «Путь проверки IP» — путь запроса, проверяющего ваш IP."
    static let pathsLegendLabels = "Туннель запоминается по адресу: номер utun меняется при переподключении. Пометки хранятся для каждой сети отдельно: «Через VPN / разрешено» — путь в порядке, «Напрямую (мимо)» — соединения по нему идут мимо VPN и срабатывает реакция."
    static let pathsRetention: String = {
        let minutes = Int(KnownPath.retention / 60)
        return "Путь остаётся в списке \(minutes) \(plural(minutes, "минуту", "минуты", "минут")) после последнего соединения."
    }()

    static let checkPermissions = "Проверить разрешения…"

    static func entry(_ e: RouteAllowEntry) -> String {
        switch e.kind {
        case .domainSuffix: "*." + e.value
        case .domain, .network: e.value
        }
    }

    /// A process rule's action in its picker: `.off` lets the connection through.
    static func ruleAction(_ a: RouteLeakAction) -> String {
        a == .off ? "Разрешить" : action(a)
    }

    static let processRulesTitle = "Правила для процессов"

    static let processRulesEmpty = "Правил нет. Добавьте ниже или кнопкой «Правило» у домена в «Доменах программ»."

    static let processRulesFooter = "Своё действие для соединений одного процесса защищаемой программы с одним назначением, если они идут мимо VPN: например, разрешить glab ходить на gitlab.com, а остальное из терминала сбрасывать. Все остальные соединения — по общему правилу «Если соединение идёт мимо VPN» выше. Имя процесса — как под доменом в «Доменах программ» («процесс: …»)."

    /// The domain row's button: «Правило», or what the rules for this domain say.
    static func domainRuleLabel(_ rules: [ProcessRouteRule]) -> String {
        guard let first = rules.first else { return "Правило" }
        if rules.count > 1 { return "Правил: \(rules.count)" }
        return "\(first.process): \(ruleAction(first.action).lowercased())"
    }

    static func domainRuleHelp(domain: String) -> String {
        "Своё правило для \(domain) и процесса, который к нему ходил: что делать, если соединение пойдёт мимо VPN. Остальные процессы — по общему правилу. Все правила — в разделе «\(processRulesTitle)» выше."
    }

    static let domainRuleMenuTitle = "Если соединение пойдёт мимо VPN:"

    static let commonRuleChoice = "По общему правилу"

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
        case .removedPendingReboot: "удалено — исчезнет из списка расширений после перезагрузки Mac"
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
        case .warn: "Программа работает — разметьте путь в «Мониторинге трафика» или разрешите назначение."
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
    static let wentAroundAllowedMark = "мимо VPN, разрешено"
    static let wentAroundAllowedHelp = "Соединения шли мимо VPN, но теперь всё это разрешено: общим списком, списком программы или правилом «Разрешить» для процесса. Поэтому у программы нет ⚠️."
    static let localMark = "локальная сеть"
    /// Mirrors `RouteAddress.isLocal`.
    static let localExplanation = "Локальная сеть — соединения, которые не уходят дальше вашей сети: этот Mac (127.0.0.0/8, ::1), локальные адреса канала (169.254.0.0/16, fe80::/10), многоадресные, а также адреса подсети, подключённой к Wi-Fi или Ethernet напрямую, без шлюза. Частные адреса (10.x, 192.168.x…) за шлюзом или через VPN-туннель локальными не считаются и проверяются как обычные соединения."
    static let localExplanationHint = "Что считается локальной сетью — в подсказке к метке «локальная сеть»."
    static let clearAllDomainsTitle = "Очистить всю историю доменов?"
    static let clearDomainsMessage = "Отменить нельзя."

    static func clearDomainsTitle(app: String) -> String {
        "Очистить домены «\(app)»?"
    }

    /// Why the list may be short: nothing new while the monitor is off; without the extension only
    /// reverse DNS names and local addresses are known.
    static func domainsCaption(filter: FilterLinkState, monitor: Bool) -> String? {
        if !monitor { return "Мониторинг трафика выключен: новые домены не записываются." }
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

    /// `через en0, VPN-туннель`: the interfaces the connections went through (a tunnel is one token, last);
    /// nil when none is known.
    static func domainInterfaces(_ record: DomainRecord) -> String? {
        // A BSD tunnel name from a history file of an older version counts as the token.
        let names = Set(record.interfaces.map(DomainRecord.interfaceToken(forBSDName:)))
        guard !names.isEmpty else { return nil }
        var parts = names.subtracting([DomainRecord.tunnelToken]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if names.contains(DomainRecord.tunnelToken) { parts.append("VPN-туннель") }
        return "через " + parts.joined(separator: ", ")
    }

    /// `процессы: Cursor, Cursor Helper (Plugin)`: who made the connections; nil when nothing is worth showing
    /// (`AppDomains.Row.processes` is empty when only the app's main process connected).
    static func domainProcesses(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        return (names.count == 1 ? "процесс: " : "процессы: ") + names.joined(separator: ", ")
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
