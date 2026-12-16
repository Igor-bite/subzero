import Foundation

public struct AppRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: AppRuleKind
    public var enabled: Bool
    /// Route allow-list entries that apply to this app only.
    public var routeAllowed: [RouteAllowEntry]

    public init(id: UUID = UUID(), name: String, kind: AppRuleKind, enabled: Bool = true, routeAllowed: [RouteAllowEntry] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.enabled = enabled
        self.routeAllowed = routeAllowed
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, enabled, routeAllowed
    }

    // Tolerates a missing `routeAllowed` so older config files keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(AppRuleKind.self, forKey: .kind)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        routeAllowed = RouteAllowEntry.lossyList(in: c, forKey: .routeAllowed)
    }
}

/// 0.10.0 kept process-bound allow entries in each app's rule (`routeProcessAllowed`); read once
/// to become `GuardConfig.routeProcessRules` that let the connection through.
private struct LegacyProcessAllowed: Decodable {
    struct Entry: Decodable {
        let process: String
        let entry: RouteAllowEntry
    }

    let entries: [Entry]

    private enum CodingKeys: String, CodingKey { case routeProcessAllowed }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = Entry.lossyList(in: c, forKey: .routeProcessAllowed)
    }
}

extension Decodable {
    /// The entries under `key` that read; unreadable ones (a newer kind, a hand edit) are skipped,
    /// and a list that is not a list counts as empty, so one bad entry never costs the whole config.
    static func lossyList<Key: CodingKey>(in container: KeyedDecodingContainer<Key>, forKey key: Key) -> [Self] {
        guard let items = try? container.decodeIfPresent([Lossy<Self>].self, forKey: key) else { return [] }
        return items.compactMap(\.value)
    }
}

/// A value that may fail to decode without failing the list around it.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// What to show next to the menu bar icon.
public enum MenuBarText: String, Codable, Sendable, CaseIterable {
    case icon
    case country
    case ip
}

public struct GuardConfig: Codable, Equatable, Sendable {
    /// ISO country codes where protected apps may run.
    public var allowedCountries: [String] = []
    /// Explicit addresses or CIDR blocks that are always fine.
    public var allowedNetworks: [String] = []
    /// What to protect.
    public var apps: [AppRule] = []
    /// Ids of `SafariSite.catalog` sites protected in Safari (through the extension).
    public var safariSites: [String] = SafariSite.catalog.map(\.id)

    /// Seconds between checks while everything is fine.
    public var checkInterval: TimeInterval = 30
    /// Kill protected apps if no allowed IP returns within `grace`.
    public var killAfterGrace: Bool = true
    public var grace: TimeInterval = 300
    /// How many IP services must name the same address.
    public var minAgree: Int = 2
    public var checkIPv6: Bool = true
    public var freezeOnNetworkChange: Bool = true
    public var blockWhenOffline: Bool = true
    /// DNS leak behavior for countries without an explicit rule.
    public var dnsCheck: DNSCheckMode = .warn
    /// Explicit DNS leak behavior by resolver country.
    public var dnsCountryRules: [DNSCountryRule] = []
    public var notifications: Bool = true
    public var menuBarText: MenuBarText = .country
    /// How many days the journal keeps.
    public var journalDays: Int = 30

    /// Watch which network path each protected app's connections take.
    public var routeMonitor: Bool = false
    /// What to do with a connection that bypasses the VPN.
    public var routeLeakAction: RouteLeakAction = .warn
    /// Hold new connections until their path is known.
    public var routeHoldUntilKnown: Bool = true
    /// How many hops deep the path probe goes (2...6).
    public var routeProbeDepth: Int = 3
    /// Destinations that may go outside the VPN for every app.
    public var routeAllowed: [RouteAllowEntry] = []
    /// Names of VPN/proxy clients whose own traffic is not judged.
    public var routeProxyClients: [String] = []
    /// The user's rules for one process and one destination, in place of `routeLeakAction`.
    public var routeProcessRules: [ProcessRouteRule] = []

    public init() {}

    public var allowRules: AllowRules {
        AllowRules(countries: allowedCountries, networks: allowedNetworks)
    }

    public var policySettings: PolicySettings {
        PolicySettings(
            minAgree: minAgree, checkIPv6: checkIPv6, blockWhenOffline: blockWhenOffline,
            dnsCheck: dnsCheck,
            dnsCountries: Dictionary(dnsCountryRules.map { ($0.country.uppercased(), $0.action) }, uniquingKeysWith: { first, _ in first })
        )
    }
}

extension GuardConfig {
    /// What app `id` may send around the VPN: the common list, its own list and the process rules that let it through.
    public func aroundAllowance(app id: UUID) -> AroundAllowance {
        let own = apps.first { $0.id == id }?.routeAllowed ?? []
        return AroundAllowance(allowed: routeAllowed + own, processRules: routeProcessRules)
    }
}

extension GuardConfig {
    // Tolerates missing keys so older config files keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GuardConfig()
        allowedCountries = try c.decodeIfPresent([String].self, forKey: .allowedCountries) ?? d.allowedCountries
        allowedNetworks = try c.decodeIfPresent([String].self, forKey: .allowedNetworks) ?? d.allowedNetworks
        apps = try c.decodeIfPresent([AppRule].self, forKey: .apps) ?? d.apps
        safariSites = (try? c.decodeIfPresent([String].self, forKey: .safariSites)) ?? d.safariSites
        checkInterval = try c.decodeIfPresent(TimeInterval.self, forKey: .checkInterval) ?? d.checkInterval
        killAfterGrace = try c.decodeIfPresent(Bool.self, forKey: .killAfterGrace) ?? d.killAfterGrace
        grace = try c.decodeIfPresent(TimeInterval.self, forKey: .grace) ?? d.grace
        minAgree = try c.decodeIfPresent(Int.self, forKey: .minAgree) ?? d.minAgree
        checkIPv6 = try c.decodeIfPresent(Bool.self, forKey: .checkIPv6) ?? d.checkIPv6
        freezeOnNetworkChange = try c.decodeIfPresent(Bool.self, forKey: .freezeOnNetworkChange) ?? d.freezeOnNetworkChange
        blockWhenOffline = try c.decodeIfPresent(Bool.self, forKey: .blockWhenOffline) ?? d.blockWhenOffline
        dnsCheck = (try? c.decodeIfPresent(DNSCheckMode.self, forKey: .dnsCheck)) ?? d.dnsCheck
        dnsCountryRules = (try? c.decodeIfPresent([DNSCountryRule].self, forKey: .dnsCountryRules)) ?? d.dnsCountryRules
        notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications) ?? d.notifications
        menuBarText = (try? c.decodeIfPresent(MenuBarText.self, forKey: .menuBarText)) ?? d.menuBarText
        journalDays = (try? c.decodeIfPresent(Int.self, forKey: .journalDays)) ?? d.journalDays
        routeMonitor = try c.decodeIfPresent(Bool.self, forKey: .routeMonitor) ?? d.routeMonitor
        routeLeakAction = (try? c.decodeIfPresent(RouteLeakAction.self, forKey: .routeLeakAction)) ?? d.routeLeakAction
        routeHoldUntilKnown = try c.decodeIfPresent(Bool.self, forKey: .routeHoldUntilKnown) ?? d.routeHoldUntilKnown
        routeProbeDepth = min(6, max(2, try c.decodeIfPresent(Int.self, forKey: .routeProbeDepth) ?? d.routeProbeDepth))
        routeAllowed = RouteAllowEntry.lossyList(in: c, forKey: .routeAllowed)
        routeProxyClients = try c.decodeIfPresent([String].self, forKey: .routeProxyClients) ?? d.routeProxyClients
        var rules = ProcessRouteRule.lossyList(in: c, forKey: .routeProcessRules)
        let legacy = (try? c.decodeIfPresent([Lossy<LegacyProcessAllowed>].self, forKey: .apps)) ?? []
        for item in legacy.compactMap(\.value).flatMap(\.entries) {
            let rule = ProcessRouteRule(process: item.process, destination: item.entry, action: .off)
            if !rules.contains(where: { $0.samePair(rule) }) { rules.append(rule) }
        }
        routeProcessRules = rules
    }
}

public enum CountryInfo {
    public static func flag(_ code: String) -> String {
        let upper = code.uppercased()
        guard upper.count == 2, upper.allSatisfy({ $0.isASCII && $0.isLetter }) else { return "" }
        return String(String.UnicodeScalarView(upper.unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }))
    }

    public static func name(_ code: String, locale: Locale = Locale(identifier: "ru_RU")) -> String {
        locale.localizedString(forRegionCode: code.uppercased()) ?? code.uppercased()
    }

    /// All two-letter ISO regions, sorted by localized name.
    public static func allCodes(locale: Locale = Locale(identifier: "ru_RU")) -> [String] {
        Locale.Region.isoRegions
            .map(\.identifier)
            .filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
            .sorted { name($0, locale: locale).localizedCompare(name($1, locale: locale)) == .orderedAscending }
    }
}
