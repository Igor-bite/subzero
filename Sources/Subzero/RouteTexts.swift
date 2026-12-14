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
