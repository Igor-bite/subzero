# Монитор маршрутов, часть 1: ядро, пробы, libproc и UI — план

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** монитор маршрутов полностью работает без Network Extension. Видны соединения защищаемых программ (через libproc) и путь каждого из них: эталон проверки IP, пометки, автоматическое «мимо», разрешённые назначения, прокси-клиенты. Реакции `warn`/`block`/`kill` работают, журнал и раздел «Маршруты» на месте. Network Extension (домены по SNI/DNS, `drop`, «придерживать») — часть 2, отдельный план после прототипа.

**Architecture:**
- **`SubzeroCore`:** чистые модели и функция решения.
- **`SubzeroSystem`:** адаптеры за протоколами (интерфейсы, маршрут, шлюз, ICMP-пробы, сокеты, PTR, хранение пометок).
- **`RouteMonitor`** в `SubzeroEngine` собирает их вместе. `GuardEngine` вызывает его после проверки IP и на каденсе `reconcile`, а заморозки по маршруту добавляет в декларативный набор `desired`.

**Tech Stack:** Swift 6.2, macOS 15+, SwiftUI, Darwin (libproc, sysctl, ICMP-сокеты), Swift Testing. Новых зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-route-monitor-design.md`. Читать вместе с планом: план ссылается на разделы спеки и не повторяет их.

## Global Constraints

- Новых пакетов в `Package.swift` нет. `SubzeroCore` не трогает сеть и файловую систему.
- Значения по умолчанию в `GuardConfig`:
  - `routeMonitor = false`;
  - `routeLeakAction = .warn`;
  - `routeHoldUntilKnown = true`;
  - `routeProbeDepth = 3` (ограничение 2…6);
  - `routeAllowed = []`;
  - `routeProxyClients = []`.

  Старые конфиги читаются: декодер терпит отсутствующие ключи. То же для нового поля `AppRule.routeAllowed`.
- Туннельные интерфейсы — имена с префиксами `utun`, `ipsec`, `ppp`, `tun`, `tap`. Ключ туннеля — `tunnel:<первый адрес интерфейса>`, ключ физического — `if:<имя>`.
- Пробы:
  - таймаут на узел 1 с;
  - 2 снятия с паузой 1 с, при расхождении третье и позиционное большинство;
  - кэш отпечатка 600 с по (ключ сети, ключ интерфейса, адрес), сброс при смене сети;
  - не больше 4 адресов параллельно.
- Эталон обновляется после каждой успешной проверки IP, если с прошлого снятия прошло не меньше 600 с или сменилась сеть.
- Fake-IP диапазон прокси-клиентов: `198.18.0.0/15`.
- Без Network Extension реакция `drop` ведёт себя как `warn`, а «придерживать» ни на что не влияет.
- `block` замораживает только программу-нарушителя и не закрывает её через grace. Условия снятия заморозки — из спеки, раздел «Реакция».
- Сканирование сокетов, пробы и PTR не выполняются на главном потоке.
- Тексты на русском, по образцу существующих в `Texts.swift` и `JournalTexts.swift`.
- Ветка `feature/route-monitor` от `main`. Коммит в конце каждой задачи.

## Review Focus

1. **Смена сети, пока идёт проба:** отпечаток со старой сети не должен лечь в кэш новой. Тест `fingerprintFromOldNetworkIsDiscarded` (задача 8).
2. **Программа с сотнями соединений на разные адреса (Electron, браузерный движок):** очередь проб ограничена, не больше 4 параллельно, один адрес — одна проба за кэш-период. Тесты `manyDestinationsProbeAtMostFourAtOnce`, `sameDestinationProbedOncePerCachePeriod` (задача 8).
3. **VPN переподключился, `utun10` стал `utun12`:** пометки туннельного пути сохраняются. Тест `tunnelKeySurvivesInterfaceRename` (задача 1).
4. **Первые секунды после запуска или неудачная проверка IP:** эталона нет или он «заблокирован», значит ни реакций, ни уведомлений. Тест `noReactionWithoutAllowedReference` (задача 3).
5. **Пользователь разморозил программу, замороженную из-за маршрута, а соединение всё ещё висит:** программа остаётся размороженной до смены сети. Тест `manualUnfreezeOverridesRouteFreezeUntilNetworkChange` (задача 8).

---

### Task 1: Core — модели путей, классификация адресов, разрешённые назначения

**Files:**
- Create: `Sources/SubzeroCore/Routes/RouteModels.swift`, `Sources/SubzeroCore/Routes/RouteAllow.swift`
- Test: `Tests/SubzeroCoreTests/RouteModelTests.swift`

**Interfaces:**
- Produces:
  - `enum InterfaceKind: String, Codable, Sendable { case tunnel, physical }`, `static func of(name: String) -> InterfaceKind`.
  - `struct NetInterface: Hashable, Sendable { name: String; kind: InterfaceKind; addresses: [IPAddress]; networks: [IPNetwork]; var key: String }`.
  - `enum FlowProtocol: String, Codable, Sendable { case tcp, udp }`.
  - `enum HostSource: String, Codable, Sendable { case system, sni, dns, ptr }`.
  - `struct Flow: Hashable, Sendable { pid: Int32; proto: FlowProtocol; local: IPAddress?; localPort: UInt16; remote: IPAddress; remotePort: UInt16; host: String?; hostSource: HostSource? }`.
  - `enum RouteAddress { static func isLocal(_ ip: IPAddress, interfaceNetworks: [IPNetwork]) -> Bool }`.
  - `struct RouteAllowEntry: Codable, Hashable, Sendable { enum Kind: String, Codable { case domainSuffix, domain, network }; kind: Kind; value: String; init?(parsing: String); func matches(host: String?, hostSource: HostSource?, ip: IPAddress) -> Bool }`.

- [ ] **Step 1: Тесты**
  - `interfaceKindByName`: `utun10`, `ipsec0`, `ppp0`, `tun3`, `tap1` дают `.tunnel`; `en0`, `bridge100` дают `.physical`.
  - `tunnelKeySurvivesInterfaceRename`: `NetInterface(name: "utun10", kind: .tunnel, addresses: [10.8.1.2]…).key == NetInterface(name: "utun12", …тот же адрес).key == "tunnel:10.8.1.2"`; `en0` даёт `"if:en0"`.
  - `localAddresses`:
    - `isLocal` истинно для `192.168.1.5`, `10.0.0.1`, `172.16.0.1`, `169.254.1.1`, `127.0.0.1`, `224.0.0.251`, `fe80::1`, `::1`, `fd00::1` и для адреса из переданной подсети интерфейса;
    - ложно для `77.88.55.88`, `198.18.0.5`, `2a00:1450::1`.
  - `allowEntryParsing`:
    - `"*.yandex.ru"` → `.domainSuffix("yandex.ru")`;
    - `"Mail.RU"` → `.domain("mail.ru")`;
    - `"77.88.0.0/16"` → `.network`;
    - `""`, `"*."`, `"a b"` → `nil`.
  - `allowEntryMatching`:
    - `*.yandex.ru` совпадает с `yandex.ru` и `mc.yandex.ru` (источник `.sni`), не совпадает с `notyandex.ru` и ни с чем при `hostSource == .ptr`;
    - подсеть совпадает по `ip` независимо от `host`.
- [ ] **Step 2:** `swift test --filter RouteModelTests` → FAIL (типов нет).
- [ ] **Step 3:** Реализовать. Домены сравниваются в нижнем регистре, без точки в конце. Подсеть — через существующий `IPNetwork`.
- [ ] **Step 4:** `swift test --filter RouteModelTests` → PASS.
- [ ] **Step 5:** Commit `Routes: interface, flow and allow-list models`.

### Task 2: Core — отпечаток пути

**Files:**
- Create: `Sources/SubzeroCore/Routes/PathFingerprint.swift`
- Test: `Tests/SubzeroCoreTests/PathFingerprintTests.swift`

**Interfaces:**
- Produces:
  - `enum Hop: Hashable, Codable, Sendable { case silent, address(IPAddress), destination }`.
  - `struct PathFingerprint: Hashable, Codable, Sendable { hops: [Hop]; var isSilent: Bool; static func stabilized(_ a: [Hop], _ b: [Hop]) -> PathFingerprint?; static func majority(_ passes: [[Hop]]) -> PathFingerprint; func nearlyMatches(_ other: PathFingerprint) -> Bool; var display: String }`.
  - `struct PathKey: Hashable, Codable, Sendable { interface: String; fingerprint: PathFingerprint }`.
  - `enum PathLabel: String, Codable, Sendable { case vpn, direct }`.
  - `enum FingerprintState: Equatable, Sendable { case unknown, failed, known(PathFingerprint) }`.

- [ ] **Step 1: Тесты**
  - `silenceIsAValue`: `[gw, .silent, .silent] != [gw, 10.222.11.254, 10.11.12.163]`.
  - `stableWhenPassesAgree`: `stabilized(a, a) == PathFingerprint(hops: a)`; `stabilized(a, b) == nil`, если различаются.
  - `majorityPerPosition`:
    - `majority([[g, x, y], [g, .silent, y], [g, x, y]]).hops == [g, x, y]`;
    - при трёх разных значениях на позиции → `.silent`.
  - `destinationEndsPath`: в отпечатке после `.destination` позиций нет (`hops` обрезаются по первому `.destination`).
  - `nearlyMatchesOnePosition`: отличие в одной позиции даёт `true`, в двух — `false`, разная длина — `false`.
  - `display`: `"192.168.88.1 → * → 10.11.12.163"`, полностью молчащий — `"тишина"`.
- [ ] **Step 2:** `swift test --filter PathFingerprintTests` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** `swift test --filter PathFingerprintTests` → PASS.
- [ ] **Step 5:** Commit `Routes: path fingerprints`.

### Task 3: Core — функция решения, прокси-клиенты, реакция

**Files:**
- Create: `Sources/SubzeroCore/Routes/RouteDecision.swift`, `Sources/SubzeroCore/Routes/ProxyClients.swift`
- Test: `Tests/SubzeroCoreTests/RouteDecisionTests.swift`

**Interfaces:**
- Consumes: типы задач 1–2.
- Produces:
  - `enum RouteStatus: Equatable, Sendable { case local, allowed, proxyClient(String), referenceBlocked, checking, undetermined, asReference, labeledVPN, leak(auto: Bool), otherPath }`.
  - `struct RouteContext: Sendable { references: [PathKey]; referenceAllowed: Bool; labels: [PathKey: PathLabel]; allowed: [RouteAllowEntry]; proxyInterfaces: [String: String] }` (ключ интерфейса → имя клиента).
  - `func routeStatus(flow: Flow, interface: NetInterface?, routeMatchesFlow: Bool, fingerprint: FingerprintState, appAllowed: [RouteAllowEntry], context: RouteContext) -> RouteStatus`.
  - `enum RouteLeakAction: String, Codable, Sendable, CaseIterable { case off, warn, drop, block, kill; var stopsTraffic: Bool }`.
  - `enum RouteReaction: Equatable, Sendable { case none, notify, drop, freeze, kill }`.
  - `func routeReaction(_ status: RouteStatus, action: RouteLeakAction, canDrop: Bool) -> RouteReaction`.
  - `enum ProxyClients { static let fakeIP: IPNetwork /* 198.18.0.0/15 */; static let knownNames: [String]; static func runningClient(in processes: [ProcessRecord], extra: [String]) -> String?; static func looksLikeUserspaceStack(_ fingerprint: PathFingerprint) -> Bool }`.

**Порядок проверок в `routeStatus`** (первое сработавшее):
1. `local`: `RouteAddress.isLocal`.
2. `allowed`: совпадение с `appAllowed` или `context.allowed`.
3. `proxyClient`: адрес в `fakeIP` или интерфейс в `proxyInterfaces`.
4. `undetermined`: `interface == nil` или `!routeMatchesFlow`.
5. `referenceBlocked`: `!context.referenceAllowed` или эталонов нет.
6. Отпечаток:
   - `.failed` → `undetermined`;
   - `.unknown` → `leak(auto: true)`, если все эталоны на туннелях, интерфейс соединения физический и у этого интерфейса в текущей сети нет ни одной пометки; иначе `checking`.
7. Пометка точного `PathKey`:
   - `.vpn` → `labeledVPN`;
   - `.direct` → `leak(auto: false)`.
8. `asReference`: `PathKey` совпадает с одним из эталонов.
9. `leak(auto: true)`: правило авто-«мимо» (все эталоны на туннелях, соединение на физическом).
10. Иначе `otherPath`.

`knownNames` *(список из спеки, моё решение)*: `sing-box`, `mihomo`, `clash`, `clash-meta`, `verge-mihomo`, `ClashX`, `Clash Verge`, `Hiddify`, `HiddifyCli`, `V2Box`, `V2rayU`, `FoXray`, `Stash`, `Surge`, `Shadowrocket`, `Karing`, `Streisand`. Сравнение по имени исполняемого файла или имени бандла без учёта регистра. `looksLikeUserspaceStack` истинно, если `hops.first == .destination`.

`routeReaction` срабатывает только на `leak`:
- `off` → `none`;
- `warn` → `notify`;
- `drop` → `drop` при `canDrop`, иначе `notify`;
- `block` → `freeze`;
- `kill` → `kill`.

`otherPath` и `proxyClient` дают `notify` при любом `action != .off`. Остальные статусы — `none`.

- [ ] **Step 1: Тесты**
  - По тесту на каждую ветку порядка: `localWins`, `allowListBeatsLeak`, `fakeIPIsProxyClient`, `routeMismatchIsUndetermined`, `noReactionWithoutAllowedReference`, `probeFailureIsUndetermined`, `ipv6ProbeFailureIsUndetermined`.
  - `physicalWhileReferenceTunnelIsLeakWithoutWaiting`: `.unknown` и нет пометок → `leak(auto: true)`.
  - `labelsOnInterfaceForceWaitingForFingerprint`: `.unknown` и есть пометка на `if:en0` → `checking`.
  - `directLabelIsLeak`, `vpnLabelBeatsAutoLeak`, `sameAsReference`, `otherPathWhenReferencePhysical`.
  - `reactionTable`: все пары статус × действие из таблицы выше, включая `drop` без `canDrop` → `notify`.
  - `knownClientMatchesProcess`: процесс `/Applications/Hiddify.app/Contents/MacOS/Hiddify` → `"Hiddify"`; `extra: ["myproxy"]` находит `myproxy`.
  - `echoAtFirstHopLooksUserspace`.
- [ ] **Step 2:** `swift test --filter RouteDecisionTests` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** `swift test --filter RouteDecisionTests` → PASS.
- [ ] **Step 5:** Commit `Routes: decision function, proxy clients, reactions`.

### Task 4: Core — конфиг и журнал

**Files:**
- Modify: `Sources/SubzeroCore/Config.swift` (поля `GuardConfig`, `AppRule.routeAllowed`, декодеры)
- Modify: `Sources/SubzeroCore/Journal.swift` (события, причина), `Sources/SubzeroCore/JournalStats.swift` (исчерпывающие `switch`)
- Test: `Tests/SubzeroCoreTests/RouteConfigTests.swift`, `Tests/SubzeroCoreTests/JournalTests.swift`

**Interfaces:**
- Produces:
  - `GuardConfig.routeMonitor: Bool`, `routeLeakAction: RouteLeakAction`, `routeHoldUntilKnown: Bool`, `routeProbeDepth: Int`, `routeAllowed: [RouteAllowEntry]`, `routeProxyClients: [String]`.
  - `AppRule.routeAllowed: [RouteAllowEntry]` (в `init` с параметром по умолчанию `[]`).
  - `JournalEvent.routeLeak(target: String, host: String?, remote: String, path: String, action: RouteLeakAction)`, `JournalEvent.routeUnknown(target: String, path: String)`, `JournalEvent.proxyClient(name: String)`, `JournalEvent.referenceSplit(paths: [String])` (эталоны сервисов проверки разошлись), `JournalKillCause.routeLeak`.
  - `routeLeak` и `routeUnknown` входят в `targets` (это события о программах).

- [ ] **Step 1: Тесты**
  - `oldConfigDecodesWithRouteDefaults`: JSON без новых ключей → значения по умолчанию из Global Constraints, `apps[0].routeAllowed == []`.
  - `routeConfigRoundTrips`.
  - `probeDepthIsClamped`: `routeProbeDepth` 1 → 2, 9 → 6 при декодировании.
  - `routeEventsRoundTripAndHaveTargets`.
- [ ] **Step 2:** `swift test --filter "RouteConfigTests|JournalTests"` → FAIL.
- [ ] **Step 3:** Реализовать. `AppRule` получает ручной `init(from:)` с `decodeIfPresent` для `routeAllowed`.
- [ ] **Step 4:** `swift test` → PASS. Компилируются и исчерпывающие `switch` в `Sources/Subzero` (`JournalTexts`, `JournalTab`): новые события пока возвращают временный текст, финальный — в задаче 9.
- [ ] **Step 5:** Commit `Routes: config fields and journal events`.

### Task 5: System — интерфейсы, маршрут, шлюз

**Files:**
- Create: `Sources/SubzeroSystem/Routes/InterfaceTable.swift`, `Sources/SubzeroSystem/Routes/RouteLookup.swift`, `Sources/SubzeroSystem/Routes/NetworkIdentity.swift`
- Modify: `Sources/SubzeroCore/Routes/RouteModels.swift` (`NetworkKey`)
- Test: `Tests/SubzeroSystemTests/RouteSystemTests.swift`

**Interfaces:**
- Produces:
  - `enum InterfaceTable { static func current() -> [NetInterface]; static func interface(owning local: IPAddress, in: [NetInterface]) -> NetInterface? }` (`getifaddrs`, только интерфейсы с `IFF_UP`).
  - `enum RouteLookup { static func interfaceName(for remote: IPAddress) -> String? }` (UDP-сокет, `connect()`, `getsockname()`, затем поиск интерфейса по локальному адресу; пакеты не отправляются).
  - `struct NetworkKey: Hashable, Codable, Sendable { gateway: String?; gatewayMAC: String?; var id: String }`. Объявляется в `SubzeroCore/Routes/RouteModels.swift`.
  - `enum NetworkIdentity { static func current() -> NetworkKey; static func parseARP(_ sysctlBuffer: [UInt8], gateway: IPAddress) -> String? }`. Шлюз — `RTF_GATEWAY` маршрута по умолчанию для физического интерфейса из `sysctl NET_RT_DUMP`. MAC — `sysctl NET_RT_FLAGS` с `RTF_LLINFO`.

- [ ] **Step 1: Тесты**
  - `loopbackIsFound`: `InterfaceTable.current()` содержит `lo0` с `127.0.0.1`.
  - `routeLookupForLoopback`: `RouteLookup.interfaceName(for: 127.0.0.1) == "lo0"`.
  - `arpParsingFixture`: буфер из `Tests/SubzeroSystemTests/Fixtures/arp-dump.bin` (снять `sysctl` на машине разработчика, MAC заменить на `aa:bb:cc:dd:ee:ff`) даёт `"aa:bb:cc:dd:ee:ff"` для шлюза фикстуры.
  - `networkKeyIDIsStable`: одинаковые шлюз и MAC дают одинаковый `id`, без MAC — `"gw:<ip>"`, без шлюза — `"none"`.
- [ ] **Step 2:** `swift test --filter RouteSystemTests` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** `swift test --filter RouteSystemTests` → PASS.
- [ ] **Step 5:** Commit `Routes: interfaces, route lookup, network identity`.

### Task 6: System — ICMP-пробы

**Files:**
- Create: `Sources/SubzeroSystem/Routes/HopProber.swift`, `Sources/SubzeroSystem/Routes/ICMPPacket.swift`
- Test: `Tests/SubzeroSystemTests/HopProberTests.swift`, фикстуры `Tests/SubzeroSystemTests/Fixtures/icmp-*.bin`

**Interfaces:**
- Produces:
  - `enum ICMPPacket { static func echoRequest(id: UInt16, sequence: UInt16, v6: Bool) -> [UInt8]; static func parseReply(_ bytes: [UInt8], v6: Bool, id: UInt16, sequence: UInt16) -> Hop? }`. Ответ «Time exceeded» даёт `.address(отправитель)`, «Echo reply» — `.destination`, чужой id/seq — `nil`. Принимает ответы с IP-заголовком и без него.
  - `struct HopProber: Sendable { init(); func fingerprint(to: IPAddress, depth: Int) async -> FingerprintState }`. Протокол `PathProbing` и `extension HopProber: PathProbing {}` появляются в задаче 8 в `SubzeroEngine`, как `NetworkProbing` для `IPProbe`: `SubzeroSystem` не зависит от движка. `SOCK_DGRAM` + `IPPROTO_ICMP` (`IPPROTO_ICMPV6`), `IP_TTL` (`IPV6_UNICAST_HOPS`), таймаут на узел 1 с, два снятия с паузой 1 с, `PathFingerprint.stabilized`, иначе третье снятие и `majority`. Сокет не открылся → `.failed`.

- [ ] **Step 1: Тесты**
  - `parsesTimeExceededWithIPHeader`, `parsesTimeExceededWithoutIPHeader`, `parsesEchoReply`, `ignoresForeignID`, `parsesICMPv6TimeExceeded`: на фикстурах. Фикстуры снять `tcpdump -w` во время `ping -m 2 <адрес>` и вырезать ICMP-часть, адреса заменить на 203.0.113.x / 2001:db8::x.
  - `echoRequestChecksum`: контрольная сумма запроса IPv4 корректна (пересчёт по RFC 1071 даёт 0).
  - `probingLoopbackReachesDestination`: `HopProber().fingerprint(to: 127.0.0.1, depth: 3)` → `.known` с `hops == [.destination]`.
- [ ] **Step 2:** `swift test --filter HopProberTests` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** `swift test --filter HopProberTests` → PASS.
- [ ] **Step 5:** Commit `Routes: ICMP hop prober`.

### Task 7: System — сокеты процессов, PTR, хранение пометок

**Files:**
- Create: `Sources/SubzeroSystem/Routes/SocketScanner.swift`, `Sources/SubzeroSystem/Routes/ReverseDNS.swift`, `Sources/SubzeroSystem/Routes/PathLabelStore.swift`
- Modify: `Sources/SubzeroCore/Routes/RouteModels.swift` (`PathLabelBook`)
- Test: `Tests/SubzeroSystemTests/SocketScannerTests.swift`, `Tests/SubzeroSystemTests/PathLabelStoreTests.swift`

**Interfaces:**
- Produces:
  - `struct SocketScanner: Sendable { init(); func flows(for pids: Set<Int32>) async -> [Flow] }` (протокол `FlowSource` и конформанс — в задаче 8): `proc_pidinfo(PROC_PIDLISTFDS)`, `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)`. TCP в `SYN_SENT`, `ESTABLISHED`, `CLOSE_WAIT`, `FIN_WAIT_1`, `FIN_WAIT_2`. UDP с ненулевым удалённым адресом. `host` и `hostSource` равны `nil`.
  - `enum ReverseDNS { static func name(for ip: IPAddress, timeout: TimeInterval) async -> String? }` (`getnameinfo` с `NI_NAMEREQD`, обёртка с таймаутом как `IPProbe.resolveIPv4`).
  - `struct PathLabelBook: Codable, Equatable, Sendable { var networks: [String: [PathKey: PathLabel]] }`. Объявляется в `SubzeroCore/Routes/RouteModels.swift`.
  - `final class PathLabelStore: Sendable { init(url: URL = <Application Support>/Subzero/path-labels.json); func load() -> PathLabelBook; func save(_ book: PathLabelBook) throws }`. Запись атомарная, как в `JournalStore`.

- [ ] **Step 1: Тесты**
  - `scannerSeesOwnTCPConnection`: тест поднимает `NWListener` на 127.0.0.1, подключается к нему. `SocketScanner().flows(for: [getpid()])` содержит `Flow` с `proto == .tcp`, `remote == 127.0.0.1` и портом слушателя.
  - `scannerSkipsListeningSockets`: слушающий сокет не попадает в список.
  - `scannerSeesConnectedUDP`.
  - `labelBookRoundTrips`, `missingLabelFileIsEmptyBook`, `corruptLabelFileIsEmptyBook`.
- [ ] **Step 2:** `swift test --filter "SocketScannerTests|PathLabelStoreTests"` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** Тот же запуск → PASS.
- [ ] **Step 5:** Commit `Routes: socket scanner, reverse DNS, label store`.

### Task 8: Engine — `RouteMonitor` и встраивание в `GuardEngine`

**Files:**
- Create: `Sources/SubzeroEngine/RouteDependencies.swift`, `Sources/SubzeroEngine/RouteMonitor.swift`
- Modify: `Sources/SubzeroEngine/GuardEngine.swift` (init, `performCheck`, `reconcile`, `networkChanged`, `pause`, `unfreeze`, `configChanged`), `Sources/SubzeroEngine/Models.swift` (`GuardEvent`, `KillCause`)
- Test: `Tests/SubzeroEngineTests/RouteMonitorTests.swift`

**Interfaces:**
- Consumes: задачи 1–7.
- Produces:
  - `protocol FlowSource: Sendable { func flows(for pids: Set<Int32>) async -> [Flow] }`, `protocol PathProbing: Sendable { func fingerprint(to: IPAddress, depth: Int) async -> FingerprintState }`, плюс `extension SocketScanner: FlowSource {}` и `extension HopProber: PathProbing {}`.
  - `protocol RouteEnvironment: Sendable { func interfaces() -> [NetInterface]; func routeInterface(for: IPAddress) -> String?; func networkKey() -> NetworkKey; func resolve(_ host: String) async -> [IPAddress]; func reverseName(_ ip: IPAddress) async -> String? }`, `struct SystemRouteEnvironment: RouteEnvironment`.
  - `struct RouteDependencies: Sendable { flows: any FlowSource; prober: any PathProbing; environment: any RouteEnvironment; labels: PathLabelStore?; static var system: RouteDependencies }`.
  - Новый параметр `GuardEngine.init(…, routes: RouteDependencies = .system)`. Тесты передают подмены.
  - `struct FlowStatus: Identifiable, Equatable, Sendable { id: String; flow: Flow; interface: String?; key: PathKey?; status: RouteStatus; ptrName: String? }`.
  - `struct KnownPath: Identifiable, Equatable, Sendable { id: PathKey; label: PathLabel?; isReference: Bool; autoLeak: Bool; apps: [String] }`.
  - Новые поля `GuardEngine` (наблюдаемые):
    - `appFlows: [UUID: [Int32: [FlowStatus]]]` (по программе и pid);
    - `knownPaths: [KnownPath]`;
    - `routeFrozenRuleIDs: Set<UUID>`;
    - `proxyClient: String?`;
    - `networkKey: NetworkKey?`.
  - Новые методы:
    - `GuardEngine.label(_ key: PathKey, as label: PathLabel?)`;
    - `GuardEngine.forgetLabelsOfCurrentNetwork()`;
    - `GuardEngine.allowDestination(_ entry: RouteAllowEntry, for app: UUID?)` (`nil` — общий список).
  - `GuardEvent.routeLeak(app: String, host: String?, remote: String, action: RouteLeakAction)`, `GuardEvent.routeUnknownPath(app: String, path: String)`, `GuardEvent.proxyClient(name: String)`. `KillCause.routeLeak`.

**Поведение (детали в спеке, разделы «Реакция», «Эталонный путь», «Пробы»):**
- Всё выключено при `config.routeMonitor == false`: поля пустые, проб нет.
- **После `performCheck`:**
  - если вердикт `.allowed` и эталон устарел или сменилась сеть, резолвятся хосты `IPProbe.ipv4Services`, для каждого адреса берутся `routeInterface` и `fingerprint`, и всё это становится `references`;
  - расхождение эталонов: `journal.record(.referenceSplit(paths:))` один раз на сеть.
- **На каденсе `reconcile`** (не чаще раза в 1.9 с): фоновый `flows(for:)` по pid из `appProcesses`, затем `routeStatus` по каждому соединению. Адресам со статусом `checking` ставится проба в очередь (до 4 одновременно, кэш 600 с). PTR запрашивается для адресов без `host`, тоже из кэша.
- **Уведомления и журнал** один раз на (программа, `PathKey` или адрес для `leak(auto)` без отпечатка, `NetworkKey.id`).
- **`freeze`:** правило попадает в `routeFrozenRuleIDs`, его pid добавляются в `desired`, кроме тех, что в `overrides`.
- **`kill`:** `SIGKILL` pid правила, `journal.record(.killed(targets:, cause: .routeLeak))`, `emit(.killed(apps:, cause: .routeLeak))`.
- **`routeFrozenRuleIDs` и связанные `overrides` очищаются,** когда:
  - сменилась сеть;
  - путь перепомечен `.vpn`;
  - `routeLeakAction` стал не `.block`;
  - включена пауза.

  `unfreeze` правила добавляет его в `overrides` до смены сети.
- **Прокси-клиент:** если `ProxyClients.runningClient` вернул имя или `looksLikeUserspaceStack(эталон)`, его ключи туннелей попадают в `proxyInterfaces`, `proxyClient` выставляется, событие уходит один раз на сеть.
- **Результат пробы, начатой до смены сети, отбрасывается** (сравнение `NetworkKey.id` при запуске пробы и при завершении).

- [ ] **Step 1: Тесты** (подмены `FlowSource`, `PathProbing`, `RouteEnvironment`, по образцу `FakeProbe`/`FakeProcesses` в `GuardEngineTests.swift`; эталон — туннель `utun10` 10.8.1.2):
  - `monitorOffDoesNothing`.
  - `referenceBuiltAfterAllowedCheck`.
  - `leakOnPhysicalInterfaceWarnsOnce`: два тика, одно событие `.routeLeak` и одна запись журнала.
  - `blockFreezesOnlyOffendingApp`: две программы, мимо ходит одна, `SIGSTOP` только её pid, `phase` остаётся `.protected`.
  - `killKillsOffendingAppWithRouteCause`.
  - `routeFreezeReleasedOnNetworkChange`, `routeFreezeReleasedWhenPathLabelledVPN`, `routeFreezeReleasedWhenActionChangesToWarn`, `routeFreezeReleasedOnPause`.
  - `manualUnfreezeOverridesRouteFreezeUntilNetworkChange`.
  - `allowListedDestinationDoesNotReact`.
  - `fingerprintFromOldNetworkIsDiscarded`.
  - `manyDestinationsProbeAtMostFourAtOnce`: 50 адресов, подменённая проба считает одновременные вызовы, максимум 4.
  - `sameDestinationProbedOncePerCachePeriod`.
  - `proxyClientDetectedFromProcessList`: в процессах `sing-box`, статусы `proxyClient`, реакции нет.
  - `dropWithoutFilterActsAsWarn`.
  - `existingIPBlockUnaffected`: при чужом IP поведение как в существующем тесте блокировки, монитор ничего не добавляет.
- [ ] **Step 2:** `swift test --filter RouteMonitorTests` → FAIL.
- [ ] **Step 3:** Реализовать. `RouteMonitor` — `@MainActor`-класс, который `GuardEngine` создаёт при инициализации. Сканирование, пробы и PTR идут в `Task.detached` или в actor, результат применяется на main.
- [ ] **Step 4:** `swift test` (все тесты) → PASS.
- [ ] **Step 5:** Commit `Routes: route monitor in the engine`.

### Task 9: UI — соединения, раздел «Маршруты», журнал, уведомления

**Files:**
- Create: `Sources/Subzero/RoutesTab.swift`, `Sources/Subzero/FlowList.swift`, `Sources/Subzero/RouteTexts.swift`
- Modify:
  - `Sources/Subzero/SettingsView.swift` (`SettingsPage.routes`: заголовок «Маршруты», значок `point.3.connected.trianglepath.dotted`, цвет `.indigo`; список разрешённых назначений в карточке программы; `AppProcesses.list` показывает `FlowList` под процессами);
  - `Sources/Subzero/MenuView.swift` (`FlowList` под процессами в раскрытом списке);
  - `Sources/Subzero/JournalTexts.swift`, `Sources/Subzero/Texts.swift` (тексты событий, `GuardEvent.notification`);
  - `Sources/Subzero/SnapshotRenderer.swift` (состояние с соединениями для снимков).
- Test: `Tests/SubzeroAppTests/RouteTextsTests.swift`, `Tests/SubzeroAppTests/SettingsPageTests.swift`

**Interfaces:**
- Consumes: `GuardEngine.appFlows`, `knownPaths`, `proxyClient`, `networkKey`, `label(_:as:)`, `forgetLabelsOfCurrentNetwork()`, `allowDestination(_:for:)`, поля `GuardConfig` из задачи 4.
- Produces:
  - `enum RouteTexts { static func status(_ s: RouteStatus) -> String; static func action(_ a: RouteLeakAction) -> String; static func host(_ f: FlowStatus) -> String }`.

**Тексты:**
- статусы:
  - `local` — «локальная сеть»;
  - `allowed` — «разрешено напрямую»;
  - `proxyClient(n)` — «решает \(n)»;
  - `referenceBlocked` — «проверка IP не пройдена»;
  - `checking` — «проверяется…»;
  - `undetermined` — «не определено»;
  - `asReference` — «как проверка IP»;
  - `labeledVPN` — «через VPN»;
  - `leak` — «мимо»;
  - `otherPath` — «другой путь»;
- действия: «Выкл», «Предупреждать», «Сбросить соединение», «Заморозить программу», «Закрыть программу»;
- `host`: домен, если есть; PTR — серым с пометкой «(PTR)»; иначе пусто.

Подписи в «Маршрутах» по макету спеки:
- «Монитор маршрутов»;
- «Если соединение идёт мимо VPN»;
- «Придерживать соединение до проверки пути» (пока неактивно с подписью «нужно расширение»);
- «Глубина проверки пути»;
- «Забыть пометки этой сети»;
- «Subzero не может проверить пути внутри VPN-клиента \(имя). Проверка IP продолжает работать.»

- [ ] **Step 1: Тесты**
  - `routeStatusTexts`: все случаи `RouteStatus` дают ровно тексты выше.
  - `routeActionTexts`.
  - `ptrHostIsMarked`.
  - `routesPageInSidebar`: `SettingsPage.allCases` содержит `.routes` между `.behavior` и `.journal`.
  - `routeJournalTexts`: `.routeLeak` и `.routeUnknown` дают непустые тексты с именем программы.
- [ ] **Step 2:** `swift test --filter "RouteTextsTests|SettingsPageTests"` → FAIL.
- [ ] **Step 3:** Реализовать. Строка соединения: домен или PTR, `адрес:порт`, протокол, интерфейс, статус со значком (`checkmark`, `exclamationmark.triangle`, `questionmark`). Если у `otherPath` отпечаток `nearlyMatches` размеченный путь, под строкой подсказка «Похоже на путь \(display) — разметить так же?» с кнопкой. У `leak`/`otherPath` кнопки «Разметить…» (меню `PathLabel`) и «Разрешить…» (лист: «для всех программ / только для этой», «домен / подсеть /24 (IPv4) или /48 (IPv6)»). Раздел «Маршруты» — по макету спеки, в стиле `BehaviorTab`.
- [ ] **Step 4:** `swift test` → PASS. `Scripts/compile_and_run.sh`: включить монитор, раскрыть программу с сетью и проверить, что соединения видны и статусы меняются. Пометить путь и разрешить домен: изменения сохраняются после перезапуска.
- [ ] **Step 5:** Commit `Routes: connections list and routes settings`.

### Task 10: README

**Files:**
- Modify: `README.md`

- [ ] **Step 1:** Раздел о мониторе маршрутов:
  - что видно;
  - как определяется путь (эталон, пометки, автоматическое «мимо»);
  - разрешённые назначения;
  - прокси-клиенты с TUN и почему их не проверить;
  - ограничения без расширения (нет доменов, кроме PTR; нет сброса; соединения короче ~2 с не видны).
- [ ] **Step 2:** Строки новых файлов в таблице «Как устроено».
- [ ] **Step 3:** Commit `README: route monitor`.
