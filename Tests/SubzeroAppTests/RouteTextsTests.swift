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
        #expect(RouteTexts.filterState(.removedPendingReboot) == "удалено — исчезнет из списка расширений после перезагрузки Mac")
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
        // A tunnel with no current interface is down: only its address is known.
        #expect(RouteTexts.interface("tunnel:10.8.0.2", names: [:]) == "туннель 10.8.0.2 (не подключён)")
        #expect(RouteTexts.interface("if:en0", names: ["if:en0": "en0"]) == "en0")
    }

    @Test func pathTextsExplainTheNotation() {
        #expect(RouteTexts.referenceMark == "путь проверки IP")
        #expect(RouteTexts.referenceHelp.contains("через VPN, если проверка пройдена"))
        for word in ["«Глубина проверки пути»", "«Путь проверки IP»", "Раскройте путь"] {
            #expect(RouteTexts.pathsLegend.contains(word), "\(word)")
        }
        #expect(RouteTexts.pathsLegendLabels.contains("utun"))
        #expect(RouteTexts.pathsLegendLabels.contains("«Напрямую (мимо)»"))
        #expect(RouteTexts.pathsRetention == "Путь остаётся в списке 10 минут после последнего соединения.")
        // Built from the retention itself.
        #expect(KnownPath.retention == 600)
        // The old wording is gone.
        for text in [RouteTexts.referenceMark, RouteTexts.referenceHelp, RouteTexts.pathsLegend, RouteTexts.pathsLegendLabels] {
            #expect(!text.contains("эталон"))
            #expect(!text.contains("тишина"))
        }
    }

    private func path(
        _ interface: String, _ hops: [Hop], label: PathLabel? = nil, reference: Bool = false, autoLeak: Bool = false,
        apps: [String] = []
    ) -> KnownPath {
        KnownPath(
            id: PathKey(interface: interface, fingerprint: PathFingerprint(hops: hops)),
            label: label, isReference: reference, autoLeak: autoLeak, apps: apps
        )
    }

    private func addr(_ s: String) -> Hop { .address(IPAddress(s)!) }

    @Test func hopLinesNameEachKindOfHop() {
        let p = path("if:en0", [addr("192.168.1.1"), addr("10.222.11.254"), addr("8.8.8.8"), .silent, .destination])
        #expect(RouteTexts.hopLines(p, gateway: "192.168.1.1") == [
            "1. 192.168.1.1 — ваш роутер (шлюз этой сети), ответил",
            "2. 10.222.11.254 — узел внутри сети провайдера или VPN, ответил",
            "3. 8.8.8.8 — маршрутизатор в интернете, ответил",
            "4. * — нет ответа (многие маршрутизаторы и VPN не отвечают на проверку — это нормально)",
            "5. сервер — проверка дошла до самого сервера, дальше узлов нет",
        ])
        // Without a matching gateway (another interface's router) the first private hop is a probable router;
        // later private hops are the provider's nodes, CGNAT counts as private.
        let other = path("if:en0", [addr("192.168.1.1"), addr("100.64.1.1"), addr("172.32.0.1")])
        #expect(RouteTexts.hopLines(other, gateway: "192.168.1.2") == [
            "1. 192.168.1.1 — вероятно, ваш роутер, ответил",
            "2. 100.64.1.1 — узел внутри сети провайдера или VPN, ответил",
            "3. 172.32.0.1 — маршрутизатор в интернете, ответил",
        ])
        // The gateway is only the first hop of a physical interface.
        let second = path("if:en0", [addr("10.0.0.1"), addr("192.168.1.1")])
        #expect(RouteTexts.hopLines(second, gateway: "192.168.1.1")[1] == "2. 192.168.1.1 — узел внутри сети провайдера или VPN, ответил")
        let tunnelOwnGateway = path("tunnel:10.8.0.2", [addr("192.168.1.1")])
        #expect(RouteTexts.hopLines(tunnelOwnGateway, gateway: "192.168.1.1") == ["1. 192.168.1.1 — вероятно, сервер VPN или шлюз туннеля"])
    }

    /// A private, CGNAT or link-local first hop of a physical interface is a router; only the gateway's match is certain.
    @Test func firstHopOfAPhysicalInterfaceIsARouter() {
        for first in ["10.0.0.1", "192.168.5.1", "100.64.0.1", "169.254.1.1", "fe80::1", "fd00::1"] {
            let p = path("if:en1", [addr(first), addr("8.8.8.8")])
            #expect(RouteTexts.hopLines(p, gateway: "192.168.1.1")[0] == "1. \(first) — вероятно, ваш роутер, ответил", "\(first)")
            #expect(RouteTexts.hopLines(p, gateway: nil)[0] == "1. \(first) — вероятно, ваш роутер, ответил", "\(first)")
        }
        // The exact gateway keeps the confident wording, IPv6 too.
        let v6 = path("if:en0", [addr("fe80::1"), addr("2001:db8::1")])
        #expect(RouteTexts.hopLines(v6, gateway: "fe80::1")[0] == "1. fe80::1 — ваш роутер (шлюз этой сети), ответил")
        // A public first hop is not a router of the home network.
        let isp = path("if:en1", [addr("203.0.113.1"), addr("8.8.8.8")])
        #expect(RouteTexts.hopLines(isp, gateway: "192.168.1.1")[0] == "1. 203.0.113.1 — маршрутизатор в интернете, ответил")
        // The summary says «роутер» for both.
        let names = ["if:en1": "en1"]
        #expect(RouteTexts.pathSummary(path("if:en1", [addr("192.168.5.1"), addr("8.8.8.8")]), names: names, gateway: "192.168.1.1")
            == "Сеть en1 · роутер → интернет")
    }

    @Test func tunnelFirstHopIsTheTunnelGateway() {
        let p = path("tunnel:10.8.0.2", [addr("10.8.0.1"), addr("203.0.113.5"), .silent])
        #expect(RouteTexts.hopLines(p, gateway: nil) == [
            "1. 10.8.0.1 — вероятно, сервер VPN или шлюз туннеля",
            "2. 203.0.113.5 — маршрутизатор в интернете, ответил",
            "3. * — нет ответа (многие маршрутизаторы и VPN не отвечают на проверку — это нормально)",
        ])
    }

    @Test func allSilentIsOneSentenceByInterfaceKind() {
        let tunnel = path("tunnel:10.8.0.2", [.silent, .silent, .silent])
        #expect(RouteTexts.hopLines(tunnel, gateway: nil)
            == ["Первые 3 узла без ответа. Внутри VPN-туннеля это обычно; путь узнаётся по самому факту молчания на этом интерфейсе."])
        let physical = path("if:en0", [.silent, .silent, .silent, .silent, .silent])
        #expect(RouteTexts.hopLines(physical, gateway: nil) == [
            "Первые 5 узлов без ответа. Так бывает, если узлы закрыты файрволом или трафик перехватывает VPN-клиент или прокси; "
                + "путь узнаётся по самому факту молчания на этом интерфейсе."
        ])
    }

    /// One vocabulary for silence: «без ответа» / «нет ответа».
    @Test func silenceVocabularyIsOne() {
        let texts = [
            RouteTexts.hopLines(path("if:en0", [.silent, .silent]), gateway: nil),
            RouteTexts.hopLines(path("tunnel:10.8.0.2", [.silent, .silent]), gateway: nil),
            RouteTexts.hopLines(path("if:en0", [addr("1.1.1.1"), .silent]), gateway: nil),
            [RouteTexts.pathSummary(path("if:en0", [.silent, .silent]), names: [:], gateway: nil)],
        ].flatMap { $0 }
        for text in texts {
            for old in ["промолч", "не ответил", "нет ответов"] { #expect(!text.contains(old), "\(old) in \(text)") }
        }
    }

    @Test func pathSummaries() {
        let names = ["tunnel:10.8.0.2": "utun10", "if:en0": "en0"]
        #expect(RouteTexts.pathSummary(path("tunnel:10.8.0.2", [.silent, .silent, .silent]), names: names, gateway: nil)
            == "Туннель utun10 · все узлы без ответа")
        #expect(RouteTexts.pathSummary(path("if:en0", [.silent, .silent, .silent, .silent, .silent]), names: names, gateway: nil)
            == "Сеть en0 · все узлы без ответа")
        #expect(RouteTexts.pathSummary(path("if:en0", [addr("192.168.1.1"), addr("10.1.1.1"), addr("8.8.8.8"), .silent]), names: names, gateway: "192.168.1.1")
            == "Сеть en0 · роутер → провайдер → интернет → ещё 1 узел")
        #expect(RouteTexts.pathSummary(path("if:en0", [addr("192.168.1.1"), addr("10.1.1.1"), .silent]), names: names, gateway: "192.168.1.1")
            == "Сеть en0 · роутер → провайдер → без ответа")
        #expect(RouteTexts.pathSummary(path("if:en0", [addr("1.1.1.1"), .destination]), names: names, gateway: nil)
            == "Сеть en0 · проверка дошла до сервера за 2 шага")
        #expect(RouteTexts.pathSummary(path("if:en0", [.destination]), names: names, gateway: nil) == "Сеть en0 · проверка дошла до сервера за 1 шаг")
        // A tunnel that is down is named by its address.
        #expect(RouteTexts.pathSummary(path("tunnel:10.8.0.2", [.silent, .silent]), names: [:], gateway: nil)
            == "Туннель 10.8.0.2 (не подключён) · все узлы без ответа")
        #expect(RouteTexts.pathSummary(path("tunnel:10.8.0.2", [addr("10.8.0.1"), .silent]), names: names, gateway: nil)
            == "Туннель utun10 · шлюз туннеля → без ответа")
    }

    @Test func pathMeaningByState() {
        let hops: [Hop] = [.silent, .silent]
        #expect(RouteTexts.pathMeaning(path("if:en0", hops, reference: true))
            == "Так идёт запрос проверки IP. Соединения по этому пути считаются такими же, как проверка IP.")
        #expect(RouteTexts.pathMeaning(path("if:en0", hops, label: .vpn)).contains("«Через VPN / разрешено»"))
        #expect(RouteTexts.pathMeaning(path("if:en0", hops, label: .direct)).contains("мимо VPN, срабатывает реакция"))
        #expect(RouteTexts.pathMeaning(path("if:en0", hops, autoLeak: true)).contains("ведёт мимо туннеля"))
        #expect(RouteTexts.pathMeaning(path("if:en0", hops)).hasPrefix("Путь не размечен."))
        // A label wins over the automatic verdict.
        #expect(RouteTexts.pathMeaning(path("if:en0", hops, label: .vpn, autoLeak: true)).contains("Вы пометили"))
    }

    @Test func pathInterfaceAndApps() {
        let names = ["tunnel:10.8.0.2": "utun10"]
        #expect(RouteTexts.pathInterfaceLine(path("tunnel:10.8.0.2", []), names: names) == "Через интерфейс: utun10 — туннель (VPN)")
        #expect(RouteTexts.pathInterfaceLine(path("if:en0", []), names: names) == "Через интерфейс: en0 — физическая сеть")
        // A tunnel that is down: the address, with «туннель» said once.
        #expect(RouteTexts.pathInterfaceLine(path("tunnel:10.8.0.2", []), names: [:])
            == "Через интерфейс: 10.8.0.2 (не подключён) — туннель (VPN)")
        #expect(RouteTexts.pathApps(path("if:en0", [])) == nil)
        #expect(RouteTexts.pathApps(path("if:en0", [], apps: ["Cursor", "Safari"])) == "Программы: Cursor, Safari")
    }

    /// A path kept after its connections closed says when it was last used.
    @Test func keptPathLastSeen() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(RouteTexts.lastSeen(now.addingTimeInterval(-300), now: now) == "последний раз 5 мин назад")
        #expect(RouteTexts.lastSeen(now.addingTimeInterval(-10), now: now) == "последний раз только что")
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
        let leak = GuardEvent.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .kill,
            connection: LeakedConnection(rule: UUID(), name: "77.88.55.88", address: "77.88.55.88", port: 443)).notification
        #expect(leak.title.contains("Cursor"))
        #expect(leak.body.contains("77.88.55.88:443"))
        let unknown = GuardEvent.routeUnknownPath(app: "Telegram", path: "en0 · * → *",
            key: PathKey(interface: "if:en0", fingerprint: PathFingerprint(hops: [.silent, .silent]))).notification
        #expect(unknown.title.contains("Telegram"))
        #expect(GuardEvent.proxyClient(name: "Hiddify").notification.body
            == "Subzero не может проверить пути внутри VPN-клиента Hiddify. Проверка IP продолжает работать.")
    }
}
