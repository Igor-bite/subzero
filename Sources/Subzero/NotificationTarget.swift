import Foundation
import SubzeroCore
import SubzeroEngine

/// Where a click on a notification leads. Travels inside the notification, so an old one still works
/// after Subzero was restarted.
enum NotificationTarget: Codable, Equatable, Sendable {
    /// A settings page, nothing on it in particular.
    case page(SettingsPage)
    /// A path under «Сеть».
    case path(PathKey)
    /// The host of a connection around the VPN, in «Домены программ».
    case host(LeakedConnection)
    /// The VPN client warning.
    case proxyClient

    private static let key = "target"

    var page: SettingsPage {
        switch self {
        case .page(let page): page
        case .path, .host, .proxyClient: .routes
        }
    }

    var userInfo: [AnyHashable: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    /// Nil for a notification without a target (posted by an older Subzero).
    init?(userInfo: [AnyHashable: Any]) {
        guard let data = userInfo[Self.key] as? Data,
              let target = try? JSONDecoder().decode(Self.self, from: data)
        else { return nil }
        self = target
    }
}

extension GuardEvent {
    var target: NotificationTarget {
        switch self {
        case .routeLeak(_, _, _, _, let connection): .host(connection)
        case .routeUnknownPath(_, _, let key): .path(key)
        case .proxyClient: .proxyClient
        case .dnsWarning, .servicesDisagreeAllowed: .page(.ipCheck)
        case .blocked, .resumed, .killed, .pauseEnded: .page(.apps)
        }
    }
}

/// A place on the «Мониторинг трафика» page a notification can lead to.
enum RoutePlace: Hashable {
    case proxyClient
    /// The section, for a path that is no longer listed.
    case paths
    case path(PathKey)
    /// The section, for a host of an app without any history.
    case domains
    /// The app's group, for a host that is no longer listed.
    case domainGroup(UUID)
    case domain(app: UUID, name: String)

    /// A whole section is only scrolled to: lighting it up would point at nothing.
    var lightsUp: Bool { self != .paths && self != .domains }

    /// The very row `target` is about; nil when it is not listed (now).
    @MainActor
    static func row(for target: NotificationTarget, in engine: GuardEngine) -> RoutePlace? {
        switch target {
        case .page: nil
        case .proxyClient: engine.proxyClient == nil ? nil : .proxyClient
        case .path(let key): engine.knownPaths.contains { $0.id == key } ? .path(key) : nil
        case .host(let connection): engine.historyDomain(of: connection).map { .domain(app: connection.rule, name: $0) }
        }
    }

    /// The closest place to a row that is not listed.
    @MainActor
    static func fallback(for target: NotificationTarget, in engine: GuardEngine) -> RoutePlace? {
        switch target {
        case .page, .proxyClient: nil
        case .path: .paths
        case .host(let connection):
            engine.domainHistory.apps[connection.rule]?.domains.isEmpty == false ? .domainGroup(connection.rule) : .domains
        }
    }
}
