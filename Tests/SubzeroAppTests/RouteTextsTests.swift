import Foundation
import SubzeroCore
import SubzeroEngine
import Testing
@testable import Subzero

@MainActor
struct RouteTextsTests {
    private func status(host: String? = nil, source: HostSource? = nil, ptr: String? = nil) -> FlowStatus {
        let flow = Flow(
            pid: 42, proto: .tcp, local: IPAddress("192.168.1.10"), localPort: 50000,
            remote: IPAddress("104.18.32.47")!, remotePort: 443, host: host, hostSource: source
        )
        return FlowStatus(id: "f", flow: flow, interface: "en0", key: nil, status: .otherPath, ptrName: ptr)
    }

    @Test func routeStatusTexts() {
        #expect(RouteTexts.status(.local) == "локальная сеть")
        #expect(RouteTexts.status(.allowed) == "разрешено напрямую")
        #expect(RouteTexts.status(.proxyClient("Hiddify")) == "решает Hiddify")
        #expect(RouteTexts.status(.referenceBlocked) == "проверка IP не пройдена")
        #expect(RouteTexts.status(.checking) == "проверяется…")
        #expect(RouteTexts.status(.undetermined) == "не определено")
        #expect(RouteTexts.status(.asReference) == "как проверка IP")
        #expect(RouteTexts.status(.labeledVPN) == "через VPN")
        #expect(RouteTexts.status(.leak(auto: false)) == "мимо")
        #expect(RouteTexts.status(.leak(auto: true)) == "мимо")
        #expect(RouteTexts.status(.otherPath) == "другой путь")
    }

    @Test func routeActionTexts() {
        #expect(RouteLeakAction.allCases.map(RouteTexts.action) == [
            "Выкл", "Предупреждать", "Сбросить соединение", "Заморозить программу", "Закрыть программу",
        ])
    }

    @Test func ptrHostIsMarked() {
        #expect(RouteTexts.host(status(ptr: "edge-1.example.net")) == "edge-1.example.net (PTR)")
        #expect(RouteTexts.isHint(status(ptr: "edge-1.example.net")))
        #expect(RouteTexts.host(status(host: "api2.cursor.sh", source: .system, ptr: "edge-1.example.net")) == "api2.cursor.sh")
        #expect(!RouteTexts.isHint(status(host: "api2.cursor.sh", source: .system)))
        #expect(RouteTexts.host(status(host: "mc.yandex.ru", source: .dns)) == "mc.yandex.ru (DNS)")
        #expect(RouteTexts.host(status(host: "github.com", source: .sni)) == "github.com (SNI)")
        #expect(RouteTexts.host(status(host: "x.example.net", source: .ptr)) == "x.example.net (PTR)")
        #expect(RouteTexts.isHint(status(host: "x.example.net", source: .ptr)))
        #expect(RouteTexts.host(status()) == "")
    }

    @Test func filterStateTexts() {
        #expect(RouteTexts.filterState(.unavailable) == "нет в этой сборке (домены и сброс недоступны)")
        #expect(RouteTexts.filterState(.off) == "выключено")
        #expect(RouteTexts.filterState(.notInApplications) == "перенесите Subzero в Программы")
        #expect(RouteTexts.filterState(.needsApproval) == "одобрите в Системных настройках → Основные → Объекты входа и расширения")
        #expect(RouteTexts.filterState(.needsFilterPermission) == "разрешите фильтрацию контента")
        #expect(RouteTexts.filterState(.disabledInSettings) == "выключено в Системных настройках → Сеть → Фильтры")
        #expect(RouteTexts.filterState(.starting) == "запускается…")
        #expect(RouteTexts.filterState(.running) == "работает ✓")
        #expect(RouteTexts.filterState(.waitingForApp) == "ждёт Subzero")
        // The reason already reads as an instruction («перезагрузите Mac…»): shown as is.
        #expect(RouteTexts.filterState(.failed("перезагрузите Mac и включите снова")) == "перезагрузите Mac и включите снова")

        #expect(RouteTexts.filterSettingsURL(.needsApproval)?.absoluteString
            == "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        #expect(RouteTexts.filterSettingsURL(.disabledInSettings)?.absoluteString
            == "x-apple.systempreferences:com.apple.Network-Settings.extension")
        for state: FilterLinkState in [.unavailable, .off, .notInApplications, .needsFilterPermission, .starting, .running, .waitingForApp, .failed("x")] {
            #expect(RouteTexts.filterSettingsURL(state) == nil, "\(state)")
        }

        #expect(!RouteTexts.canEnableFilter(.running))
        #expect(!RouteTexts.canEnableFilter(.unavailable))
        #expect(RouteTexts.canEnableFilter(.off))
        #expect(RouteTexts.canEnableFilter(.failed("x")))
        #expect(!RouteTexts.canUninstallFilter(.unavailable))
        #expect(RouteTexts.canUninstallFilter(.running))
        #expect(RouteTexts.canUninstallFilter(.off))
    }

    @Test func hostSourceMarks() {
        #expect(RouteTexts.host(status(host: "api2.cursor.sh", source: .system)) == "api2.cursor.sh")
        #expect(RouteTexts.host(status(host: "github.com", source: .sni)) == "github.com (SNI)")
        #expect(RouteTexts.host(status(host: "mc.yandex.ru", source: .dns)) == "mc.yandex.ru (DNS)")
        #expect(RouteTexts.host(status(host: "x.example.net", source: .ptr)) == "x.example.net (PTR)")

        let flow = status().flow
        func row(dropped: Bool, recent: Bool) -> FlowStatus {
            FlowStatus(id: "f", flow: flow, interface: "en0", key: nil, status: .leak(auto: false), ptrName: nil, dropped: dropped, recent: recent)
        }
        #expect(RouteTexts.mark(row(dropped: false, recent: false)) == nil)
        #expect(RouteTexts.mark(row(dropped: false, recent: true)) == "недавнее")
        #expect(RouteTexts.mark(row(dropped: true, recent: true)) == "сброшено")
        #expect(RouteTexts.statusLine(row(dropped: true, recent: true)) == "мимо · сброшено")
        #expect(RouteTexts.statusLine(row(dropped: false, recent: true)) == "мимо · недавнее")
        #expect(RouteTexts.statusLine(row(dropped: false, recent: false)) == "мимо")
    }

    @Test func routeDroppedJournalText() {
        let event = JournalEvent.routeDropped(target: "Cursor", host: "mc.yandex.ru", count: 7)
        #expect(event.title == "Сброшено соединений мимо VPN: 7")
        #expect(event.detail == "Cursor → mc.yandex.ru")
    }

    @Test func holdCaption() {
        #expect(RouteTexts.holdCaption(.running) == nil)
        for state: FilterLinkState in [.unavailable, .off, .needsApproval, .starting, .waitingForApp, .failed("x")] {
            #expect(RouteTexts.holdCaption(state) == "появится, когда расширение работает", "\(state)")
        }

        // «Сбросить соединение» falls back to a warning only without a running extension.
        #expect(RouteTexts.actionCaption(.drop, filter: .off) == "Без расширения работает как «Предупреждать»: соединение не сбрасывается, приходит уведомление.")
        #expect(RouteTexts.actionCaption(.drop, filter: .running) == nil)
        // A freeze that rests on dropped connections ends a minute after the last try.
        #expect(RouteTexts.actionCaption(.block, filter: .running) == "Если фильтр сбросил соединение мимо VPN, заморозка снимается через минуту после последней попытки.")
        #expect(RouteTexts.actionCaption(.block, filter: .off) == nil)
        #expect(RouteTexts.actionCaption(.warn, filter: .running) == nil)
        #expect(RouteTexts.actionCaption(.kill, filter: .off) == nil)
    }

    @Test func remoteAndNetworkTexts() {
        #expect(RouteTexts.remote(status().flow) == "104.18.32.47:443")
        let v6 = Flow(pid: 1, proto: .udp, local: nil, localPort: 1, remote: IPAddress("2001:db8::1")!, remotePort: 443, host: nil, hostSource: nil)
        #expect(RouteTexts.remote(v6) == "[2001:db8::1]:443")
        #expect(RouteTexts.network(NetworkKey(gateway: "192.168.88.1", gatewayMAC: "AA:BB:CC:DD:EE:FF")) == "шлюз 192.168.88.1 (aa:bb:cc:dd:ee:ff)")
        #expect(RouteTexts.network(NetworkKey(gateway: "192.168.88.1", gatewayMAC: nil)) == "шлюз 192.168.88.1")
        #expect(RouteTexts.network(NetworkKey(gateway: nil, gatewayMAC: nil)) == "без шлюза")
    }

    @Test func interfaceNamesFallBackToKey() {
        #expect(RouteTexts.interface("tunnel:10.8.0.2", names: ["tunnel:10.8.0.2": "utun10"]) == "utun10")
        #expect(RouteTexts.interface("if:en0", names: [:]) == "en0")
        #expect(RouteTexts.interface("tunnel:10.8.0.2", names: [:]) == "туннель 10.8.0.2")
    }

    @Test func pathLabelTexts() {
        let key = PathKey(interface: "if:en0", fingerprint: PathFingerprint(hops: [.silent, .silent]))
        #expect(RouteTexts.label(KnownPath(id: key, label: .vpn, isReference: false, autoLeak: false, apps: [])) == "Через VPN")
        #expect(RouteTexts.label(KnownPath(id: key, label: .direct, isReference: false, autoLeak: false, apps: [])) == "Мимо")
        #expect(RouteTexts.label(KnownPath(id: key, label: nil, isReference: false, autoLeak: true, apps: [])) == "Мимо (авто)")
        #expect(RouteTexts.label(KnownPath(id: key, label: nil, isReference: false, autoLeak: false, apps: [])) == "Не размечен")
    }

    @Test func allowEntryTexts() {
        #expect(RouteTexts.entry(RouteAllowEntry(parsing: "*.yandex.ru")!) == "*.yandex.ru")
        #expect(RouteTexts.entry(RouteAllowEntry(parsing: "github.com")!) == "github.com")
        #expect(RouteTexts.entry(RouteAllowEntry(parsing: "10.0.0.0/8")!) == "10.0.0.0/8")
    }

    @Test func allowSubnetIsMasked() {
        #expect(RouteAllowOptions.subnet(around: IPAddress("104.18.32.47")!) == RouteAllowEntry(kind: .network, value: "104.18.32.0/24"))
        #expect(RouteAllowOptions.subnet(around: IPAddress("2a00:1450:4010:c05::64")!) == RouteAllowEntry(kind: .network, value: "2a00:1450:4010::/48"))
    }

    @Test func allowDomainSkipsPTR() {
        #expect(RouteAllowOptions.domain(for: status(host: "github.com", source: .sni).flow) == RouteAllowEntry(kind: .domain, value: "github.com"))
        #expect(RouteAllowOptions.domain(for: status(host: "x.example.net", source: .ptr).flow) == nil)
        #expect(RouteAllowOptions.domain(for: status().flow) == nil)
    }

    @Test func similarLabeledPathHint() {
        let near = PathFingerprint(hops: [.address(IPAddress("192.168.88.1")!), .silent, .silent])
        let labelled = PathFingerprint(hops: [.address(IPAddress("192.168.88.1")!), .address(IPAddress("10.0.0.1")!), .silent])
        let far = PathFingerprint(hops: [.address(IPAddress("192.168.1.1")!), .address(IPAddress("10.9.9.9")!), .silent])
        let paths = [
            KnownPath(id: PathKey(interface: "if:en0", fingerprint: labelled), label: .vpn, isReference: false, autoLeak: false, apps: []),
            KnownPath(id: PathKey(interface: "if:en1", fingerprint: near), label: .direct, isReference: false, autoLeak: false, apps: []),
        ]
        let match = RouteTexts.similarLabeledPath(to: PathKey(interface: "if:en0", fingerprint: near), in: paths)
        #expect(match?.id.fingerprint == labelled)
        #expect(RouteTexts.similarLabeledPath(to: PathKey(interface: "if:en0", fingerprint: far), in: paths) == nil)
        #expect(RouteTexts.similarLabeledPath(to: PathKey(interface: "if:en0", fingerprint: labelled), in: paths) == nil)
    }

    @Test func routeJournalTexts() {
        let leak = JournalEvent.routeLeak(target: "Cursor", host: "mc.yandex.ru", remote: "77.88.55.88:443", path: "en0 · 192.168.88.1 → * → *", action: .block)
        #expect(leak.title.contains("Cursor"))
        #expect(leak.detail?.contains("mc.yandex.ru") == true)
        let unknown = JournalEvent.routeUnknown(target: "Telegram", path: "en0 · 192.168.88.1 → * → *")
        #expect(unknown.title.contains("Telegram"))
        #expect(unknown.detail?.isEmpty == false)
        #expect(JournalEvent.proxyClient(name: "Hiddify").detail?.isEmpty == false)
    }

    /// A client seen by its signs only has no name of its own: no «VPN-клиент VPN-клиент».
    @Test func unnamedProxyClientTexts() {
        let unnamed = ProxyClients.unnamed
        #expect(RouteTexts.proxyClient(unnamed) == "Subzero не может проверить пути внутри VPN-клиента. Проверка IP продолжает работать.")
        #expect(GuardEvent.proxyClient(name: unnamed).notification.title == "VPN-клиент")
        #expect(JournalEvent.proxyClient(name: unnamed).title == "VPN-клиент")
        #expect(GuardEvent.proxyClient(name: "Hiddify").notification.title == "VPN-клиент Hiddify")
        #expect(JournalEvent.proxyClient(name: "Hiddify").title == "VPN-клиент: Hiddify")
    }

    /// «Заморозить» holds until one of the real release conditions, not «while the connection goes around».
    @Test func blockOutcomeNamesReleaseConditions() {
        let text = RouteTexts.outcome(.block)
        #expect(text?.contains("пока соединение идёт мимо VPN") == false)
        for condition in ["вручную", "смен", "через VPN", "разреш", "пауз"] {
            #expect(text?.contains(condition) == true, "\(condition)")
        }
    }

    @Test func routeFreezeJournalTexts() {
        #expect(JournalEvent.frozen(targets: ["Cursor"], manual: false, reason: .route).detail == "Мимо VPN")
        #expect(JournalEvent.thawed(targets: ["Cursor"], manual: false, reason: .route).detail == "Соединение больше не идёт мимо VPN")
        #expect(JournalEvent.frozen(targets: ["Cursor"], manual: false).detail == "Из-за IP")
        #expect(JournalEvent.thawed(targets: ["Cursor"], manual: false).detail == "IP снова в порядке")
        #expect(JournalEvent.thawed(targets: ["Cursor"], manual: true, reason: .route).detail == "Вручную")
    }

    @Test func overrideHints() {
        func app(route: Bool) -> ControlledApp {
            ControlledApp(
                id: UUID(), name: "Cursor", kind: .bundle(path: "/Applications/Cursor.app"), isProtected: true,
                state: .running, isManuallyFrozen: false, isOverridden: true, isRouteOverridden: route
            )
        }
        #expect(app(route: false).overrideHint == "Разморожено вручную и работает при чужом IP до конца блокировки")
        #expect(app(route: true).overrideHint == "Разморожено вручную: работает, хотя соединение шло мимо VPN, пока не сменится сеть")
    }

    @Test func routeNotifications() {
        let leak = GuardEvent.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .kill).notification
        #expect(leak.title.contains("Cursor"))
        #expect(leak.body.contains("77.88.55.88:443"))
        let unknown = GuardEvent.routeUnknownPath(app: "Telegram", path: "en0 · * → *").notification
        #expect(unknown.title.contains("Telegram"))
        #expect(GuardEvent.proxyClient(name: "Hiddify").notification.body
            == "Subzero не может проверить пути внутри VPN-клиента Hiddify. Проверка IP продолжает работать.")
    }
}
