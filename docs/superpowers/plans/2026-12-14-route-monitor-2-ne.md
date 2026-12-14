# Монитор маршрутов, часть 2: Network Extension — план

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** сетевой фильтр (`NEFilterDataProvider` в system extension) видит каждое новое соединение защищаемых программ в момент открытия, сообщает домен (системное имя → SNI → DNS), умеет сбросить соединение «мимо» и придержать его до проверки пути. Без расширения всё работает как в части 1.

**Architecture:**
- Чистая логика (разбор SNI и DNS, сообщения XPC, решение фильтра) — в `SubzeroCore`.
- Расширение — новый executable-таргет `SubzeroFilter` (`SubzeroCore` + `SubzeroSystem`), упаковывается скриптом в `Contents/Library/SystemExtensions/<filter-id>.systemextension`.
- Приложение активирует расширение, настраивает `NEFilterManager` и говорит с ним по XPC (`FilterLink` в `SubzeroSystem`).
- Движок (`RouteMonitor`) отдаёт расширению снимок правил и путей, отвечает на запросы проб, принимает события соединений. Список живых соединений по-прежнему строит libproc, расширение добавляет домены, короткие соединения и сбросы.

**Tech Stack:** Swift 6.2, macOS 15+, NetworkExtension, SystemExtensions, `NSXPCConnection` (Mach service), Swift Testing. Новых пакетов нет.

**Spec:** `docs/superpowers/specs/2026-12-14-route-monitor-design.md` — разделы «Части», «Включение», «Связь приложения и расширения», «Решение по соединению», «Домены», «Реакция», «Хранение», «Ограничения». Читать вместе с планом.

## Global Constraints

- Этап 0 (прототип) не делается отдельно: пользователь попросил сразу финальную реализацию и проверит её сам (решение пользователя 2026-12-14). Его вопросы закрываются так: (1) сборка расширения проверяется `codesign`/`spctl` и нотаризацией, (2)–(5) — диагностикой в UI и `os.Logger` (subsystem = bundle id, category `filter`), чтобы ручная проверка пользователя дала ответы.
- Приложение не запускается и вручную не тестируется исполнителями (инструкция пользователя). Только `swift build`, `swift test`, скрипты сборки, `codesign`, `spctl`.
- Идентификаторы задаются переменными, без хардкода:
  - `BUNDLE_ID` (по умолчанию `com.klyuzhevigor.subzero`);
  - `FILTER_BUNDLE_ID` (по умолчанию `${BUNDLE_ID}.filter`);
  - `TEAM_ID` (из `APP_IDENTITY`, `4D7YJ8BY8H`);
  - app group `${TEAM_ID}.${BUNDLE_ID}`;
  - Mach-сервис `${TEAM_ID}.${BUNDLE_ID}.filter.xpc` (имя начинается с app group).
  Приложение читает имя сервиса и id расширения из своего Info.plist (ключи `SubzeroFilterBundleID`, `SubzeroFilterMachService`), чтобы не расходиться со сборкой.
- Профили: `APP_PROFILE`, `FILTER_PROFILE` (пути к `.provisionprofile`). Есть у пользователя: `~/Developer/Profiles/subzero-spike-app.provisionprofile` (`com.klyuzhevigor.subzero.spike`) и `~/Developer/Profiles/subzero-spike-filter.provisionprofile` (`com.klyuzhevigor.subzero.spike.filter`), app group `4D7YJ8BY8H.*`, NE включает `content-filter-provider-systemextension`.
- Без профилей или без `APP_IDENTITY` расширение не встраивается, entitlements приложения прежние, монитор работает на libproc (часть 1).
- Entitlements: приложение — `com.apple.developer.system-extension.install`, `com.apple.developer.networking.networkextension` = [`content-filter-provider-systemextension`], `com.apple.security.application-groups` = [app group]; расширение — те же NE и app group. Hardened runtime, timestamp, подпись расширения раньше приложения.
- Активация только из `/Applications` (иначе `unsupportedParentBundleLocation`): UI показывает «перенесите Subzero в Программы».
- Фильтр: `filterSockets = true`, `filterPackets = false`. `NEFilterSettings(rules: [], defaultAction: .filterData)`.
- Незащищаемые программы — `.allow()` сразу, без XPC и проб. Исключение: DNS-ответы `mDNSResponder` (порт 53 UDP/TCP) — вердикт с подглядыванием входящих данных, всегда «пропустить».
- Ошибка внутри фильтра → «пропустить», кроме соединения защищаемой программы в останавливающем режиме при отсутствии приложения (heartbeat).
- Heartbeat: приложение шлёт снимок при изменениях и не реже раза в 3 с; таймаут 15 с по монотонным часам без сна (`DispatchTime`/`mach_absolute_time`); после пробуждения расширение даёт 15 с.
- Без приложения: упало посреди работы (снимок был, heartbeat пропал) и реакция останавливающая (`drop/block/kill`) → соединения защищаемых программ со статусом не `asReference/labeledVPN/allowed/local` сбрасываются; при `warn/off` всё пропускается. Стартовало без снимка → пропускает всё. Корректный выход → снимок с `enabled = false`.
- «Придерживать»: `pause()`, запрос пробы у приложения вне очереди, `resumeFlow` с вердиктом; нет ответа за 5 с → «не определено» → пропустить.
- SNI: подглядывание первых 2048 байт исходящих данных TCP:443, вердикт по данным всегда «пропустить».
- DNS-кэш расширения: адрес → имя, срок = TTL записи, но не больше 3600 с, не больше 4096 записей, только в памяти.
- Сброшенные соединения: в журнал агрегированно — одна запись на (программа, домен или адрес) за минуту со счётчиком.
- Cask: `zap` (не `uninstall`: его директивы Homebrew выполняет и при `brew upgrade`) деактивирует расширение и удаляет конфигурацию фильтра через `Subzero --deactivate-filter` после `quit`; вызов обёрнут в `/bin/sh`, чтобы отсутствие приложения не роняло `zap`. Простой `brew uninstall` оставляет расширение включённым (без Subzero оно пропускает весь трафик).
- Тексты на русском, по образцу существующих.
- Ветка `feature/route-monitor` (продолжение). Коммит в конце каждой задачи.

## Review Focus

1. **Subzero упал, а реакция «предупреждать»:** интернет у защищаемых программ не ломается. Тест `crashedAppWithWarnAllowsEverything` (задача 2).
2. **Расширение стартовало после перезагрузки раньше приложения:** пропускает всё, ничего не сбрасывает. Тест `noSnapshotAllowsEverything` (задача 2).
3. **Придержанное соединение, а приложение не отвечает:** через 5 с соединение пропускается со статусом «не определено». Тест `heldFlowTimesOutToAllow` (задача 2, на уровне контроллера придержанных соединений в Core).
4. **Обрезанный или мусорный ClientHello/DNS-ответ:** парсер возвращает nil, без падения. Тесты `sniSurvivesTruncation`, `dnsSurvivesTruncation` (задача 1).
5. **Локальная ad-hoc сборка:** расширение не встраивается, приложение собирается и работает на libproc, раздел «Маршруты» говорит «сборка без расширения». Тест `filterUnavailableWithoutEmbeddedExtension` (задача 4) и проверка скрипта (задача 7).

---

### Task 1: Core — разбор SNI и DNS-ответов

**Files:**
- Create: `Sources/SubzeroCore/Routes/TLSClientHello.swift`, `Sources/SubzeroCore/Routes/DNSMessage.swift`
- Test: `Tests/SubzeroCoreTests/TLSClientHelloTests.swift`, `Tests/SubzeroCoreTests/DNSMessageTests.swift`

**Interfaces:**
- Produces:
  - `enum TLSClientHello { static func serverName(in bytes: [UInt8]) -> String? }` — первая запись TLS handshake, ClientHello, расширение `server_name` (type 0), host_name (type 0); имя в нижнем регистре; запись, разрезанная на несколько TCP-сегментов в пределах 2048 байт, допускается, если ClientHello помещается.
  - `struct DNSAnswer: Equatable, Sendable { name: String; address: IPAddress; ttl: UInt32 }`, `enum DNSMessage { static func answers(in bytes: [UInt8], overTCP: Bool) -> [DNSAnswer] }` — только ответы (QR=1), RCODE=0, записи A и AAAA; имя — из QNAME вопроса, а CNAME-цепочка сворачивается к имени вопроса; сжатие имён с защитой от циклов; для TCP первые 2 байта — длина.

- [ ] **Step 1: Тесты** (фикстуры — байты в коде теста, собраны вручную по RFC 8446 / RFC 1035, имена `example.com`, адреса 192.0.2.x / 2001:db8::x):
  - `sniFromClientHello`, `sniLowercased`, `sniAbsentGivesNil`, `notHandshakeGivesNil`, `sniSurvivesTruncation` (все префиксы фикстуры → nil или верное имя, без падения).
  - `dnsAAnswer`, `dnsAAAAAnswer`, `dnsCNAMEChainUsesQuestionName`, `dnsOverTCPLengthPrefix`, `dnsQueryIsIgnored`, `dnsErrorRcodeIsIgnored`, `dnsCompressionLoopIsRejected`, `dnsSurvivesTruncation`.
- [ ] **Step 2:** `swift test --filter "TLSClientHelloTests|DNSMessageTests"` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** Тот же запуск → PASS.
- [ ] **Step 5:** Commit `Filter: SNI and DNS answer parsers`.

### Task 2: Core — сообщения XPC и решение фильтра

**Files:**
- Create: `Sources/SubzeroCore/Routes/FilterMessages.swift`, `Sources/SubzeroCore/Routes/FilterDecision.swift`, `Sources/SubzeroCore/Routes/HeldFlows.swift`
- Test: `Tests/SubzeroCoreTests/FilterDecisionTests.swift`

**Interfaces:**
- Consumes: `routeStatus`, `routeReaction`, `RouteContext`, `RouteLeakAction`, `AppRule`, `ProcessMatcher`, `ProcessRecord`, `Flow`, `NetInterface`, `PathKey`, `FingerprintState`.
- Produces:
  - `struct FilterSnapshot: Codable, Equatable, Sendable { enabled: Bool; action: RouteLeakAction; hold: Bool; rules: [AppRule]; targets: [Int32: UUID]; context: RouteContext; fingerprints: [FingerprintKey: FingerprintState]; interfaces: [NetInterface]; networkID: String; sequence: UInt64 }`; `struct FingerprintKey: Codable, Hashable, Sendable { interface: String; address: IPAddress }` (сделать `RouteContext`, `NetInterface`, `FingerprintState` Codable, если ещё нет).
  - `struct FilterFlowEvent: Codable, Equatable, Sendable { id: UUID; at: Date; pid: Int32; rule: UUID; flow: Flow; interface: String?; status: RouteStatus; verdict: FilterVerdict; held: Bool }` (`RouteStatus` Codable), `enum FilterVerdict: String, Codable, Sendable { case allow, drop }`.
  - `struct FilterHostEvent: Codable, Equatable, Sendable { pid: Int32; remote: IPAddress; remotePort: UInt16; host: String; source: HostSource }` — домен, узнанный после решения (SNI).
  - `struct ProbeRequest: Codable, Hashable, Sendable { interface: String; address: IPAddress }`.
  - `enum FilterLinkState: Equatable, Sendable { case unavailable, notInApplications, needsApproval, needsFilterPermission, starting, running, waitingForApp, failed(String) }`.
  - `func filterDecision(flow: Flow, rule: UUID?, interface: NetInterface?, routeMatchesFlow: Bool, snapshot: FilterSnapshot?, appAlive: Bool) -> FilterDecisionResult` с `enum FilterDecisionResult: Equatable { case allow(RouteStatus?), drop(RouteStatus), hold(ProbeRequest) }`.
    - `rule == nil` или `snapshot == nil` или `!snapshot.enabled` → `.allow(nil)`.
    - Иначе статус через `routeStatus` (fingerprint из `snapshot.fingerprints`, иначе `.unknown`).
    - `appAlive == false`: если `snapshot.action.stopsTraffic` и статус не `asReference/labeledVPN/allowed/local/proxyClient` → `.drop`, иначе `.allow`.
    - `checking` и `hold && action.stopsTraffic` → `.hold(ProbeRequest)`; иначе `.allow(status)`.
    - `leak`: `routeReaction(status, action:, canDrop: true)` — `drop/freeze/kill` → `.drop(status)`; `notify`/`none` → `.allow(status)`.
  - `final class HeldFlows<Token: Sendable>` (не `Sendable`, используется на одной очереди расширения): `add(_ token: Token, request: ProbeRequest, at: TimeInterval)`, `resolve(_ request: ProbeRequest) -> [Token]`, `expired(now: TimeInterval, timeout: TimeInterval = 5) -> [Token]`.

- [ ] **Step 1: Тесты:** `unprotectedFlowIsAllowedWithoutSnapshot`, `noSnapshotAllowsEverything`, `disabledSnapshotAllowsEverything`, `leakIsDroppedUnderDropBlockKill`, `leakIsAllowedUnderWarn`, `checkingIsHeldOnlyWhenHoldAndStopping`, `crashedAppWithWarnAllowsEverything`, `crashedAppWithStoppingActionDropsUnverified`, `crashedAppKeepsReferenceAndAllowedFlows`, `heldFlowTimesOutToAllow` (HeldFlows: expired после 5 с, resolve возвращает только свои), `snapshotRoundTrips`, `flowEventRoundTrips`.
- [ ] **Step 2:** `swift test --filter FilterDecisionTests` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** → PASS; полный `swift test` зелёный.
- [ ] **Step 5:** Commit `Filter: XPC messages and filter decision`.

### Task 3: Расширение `SubzeroFilter`

**Files:**
- Modify: `Package.swift` (executable-таргет `SubzeroFilter`, путь `Sources/SubzeroFilter`, зависимости `SubzeroCore`, `SubzeroSystem`; продукт `SubzeroFilter`)
- Create: `Sources/SubzeroFilter/main.swift`, `FilterProvider.swift`, `FilterService.swift` (XPC), `ProcessAttribution.swift`, `HostNames.swift`
- Create: `Sources/SubzeroCore/Routes/FilterXPC.swift` — `@objc protocol SubzeroFilterXPC { func update(_ snapshot: Data); func probeResult(_ result: Data) }` и `@objc protocol SubzeroFilterClientXPC { func flowEvents(_ events: Data); func hostEvents(_ events: Data); func probeRequest(_ request: Data) }` (`Data` = JSON из задачи 2). Если `@objc` в `SubzeroCore` неуместен — положить протоколы в `SubzeroSystem`, отметить в отчёте.

**Поведение:**
- `main.swift`: `autoreleasepool { NEProvider.startSystemExtensionMode() }; dispatchMain()`.
- `FilterProvider: NEFilterDataProvider`: `startFilter` применяет настройки из Global Constraints и поднимает XPC-листенер (`NSXPCListener(machServiceName:)` из Info.plist расширения `NetworkExtension.NEMachServiceName`). Вся изменяемая логика — на одной серийной очереди.
- `handleNewFlow`: только `NEFilterSocketFlow`; pid из `sourceProcessAuditToken` (иначе `sourceAppAuditToken`) через `audit_token_to_pid`; адреса из `remoteFlowEndpoint`/`localFlowEndpoint` (без deprecated API); `remoteHostname` → `host`/`.system`, иначе DNS-кэш → `.dns`.
- `ProcessAttribution`: pid → rule: `snapshot.targets[pid]`, иначе подъём по родителям (`sysctl KERN_PROC_PID`, до 64 шагов) до pid из `targets`, иначе `ProcessMatcher` по `ProcessRecord` (путь `proc_pidpath`, аргументы через `ProcessScanner.arguments` для интерпретаторов). Кэш pid → rule? на 30 с, сбрасывается новым снимком.
- Решение — `filterDecision` (задача 2). Интерфейс — `RouteLookup.interfaceName(for:in: snapshot.interfaces)`; `routeMatchesFlow` = интерфейс локального адреса совпадает, если локальный адрес известен, иначе `true`.
- `.allow` для TCP:443 → `filterDataVerdict(withFilterInbound: false, peekInboundBytes: 0, filterOutbound: true, peekOutboundBytes: 2048)`; в `handleOutboundData` SNI → `FilterHostEvent`, вердикт `.allow()`.
- DNS `mDNSResponder` (путь `/usr/sbin/mDNSResponder`, удалённый порт 53): `filterDataVerdict(withFilterInbound: true, peekInboundBytes: 4096, filterOutbound: false, peekOutboundBytes: 0)`; в `handleInboundData` — `DNSMessage.answers` в кэш (константы из Global Constraints); вердикт `.allow()`.
- `.hold` → `.pause()`, `HeldFlows.add`, `probeRequest` приложению (если подключено; иначе сразу `.allow`); таймер раз в 1 с: `expired` → `resumeFlow(flow, with: .allow())`. `probeResult` → обновить fingerprints, пересчитать решение для придержанных, `resumeFlow` с `.allow()`/`.drop()`.
- События соединений защищаемых программ (`FilterFlowEvent`) копятся и отправляются пачкой раз в 0.5 с; без клиента — отбрасываются.
- Heartbeat: `appAlive` = последний снимок моложе 15 с по монотонным часам.
- Логи: `Logger(subsystem: <filter bundle id>, category: "filter")` — старт, применение настроек, подключение клиента, решения (без адресов незащищаемых программ).

- [ ] **Step 1:** Тестируемая логика уже в Core (задачи 1–2). Здесь: `swift build --product SubzeroFilter` без предупреждений.
- [ ] **Step 2:** Полный `swift test` зелёный.
- [ ] **Step 3:** Commit `Filter: system extension provider`.

### Task 4: System — `FilterLink` (активация, NEFilterManager, XPC-клиент)

**Files:**
- Create: `Sources/SubzeroSystem/Filter/FilterLink.swift`, `Sources/SubzeroSystem/Filter/FilterActivation.swift`
- Modify: `Sources/Subzero/SubzeroApp.swift` (аргумент `--deactivate-filter`: деактивировать расширение, удалить конфигурацию фильтра, выйти с кодом 0/1)
- Test: `Tests/SubzeroSystemTests/FilterLinkTests.swift`

**Interfaces:**
- Produces:
  - `struct FilterConfiguration: Sendable { filterBundleID: String; machService: String; static func fromMainBundle() -> FilterConfiguration? }` (nil — расширение не встроено: нет ключей в Info.plist или нет `Contents/Library/SystemExtensions/<id>.systemextension`).
  - `@MainActor final class FilterLink` с `state: FilterLinkState` (наблюдаемое через колбэк `onStateChange`), `func enable()`, `func disable()` (фильтр `isEnabled = false`, расширение остаётся), `func uninstall() async` (деактивация + `removeFromPreferences`), `func send(_ snapshot: FilterSnapshot)`, `func sendProbeResult(_ request: ProbeRequest, _ state: FingerprintState)`, колбэки `onFlowEvents`, `onHostEvents`, `onProbeRequest`.
  - Проверка `/Applications`: `Bundle.main.bundleURL` начинается с `/Applications/` → иначе `.notInApplications`.
  - Делегат `OSSystemExtensionRequestDelegate`: `actionForReplacingExtension` → `.replace`; `requestNeedsUserApproval` → `.needsApproval`; успех → настроить `NEFilterManager.shared()` (`localizedDescription` = "Subzero", `providerConfiguration` с `filterSockets = true`, `filterPackets = false`, `isEnabled = true`, `saveToPreferences`), ошибка сохранения из-за отказа пользователя → `.needsFilterPermission`.
  - XPC: `NSXPCConnection(machServiceName:options: [])`, `exportedInterface`/`remoteObjectInterface` из протоколов задачи 3, переподключение при `invalidationHandler` (с паузой 2 с), пока фильтр включён.
- [ ] **Step 1: Тесты** (без системных вызовов NE): `filterUnavailableWithoutEmbeddedExtension` (`FilterConfiguration.fromMainBundle()` в тестовом бандле → nil, `FilterLink` стартует в `.unavailable`), `notInApplicationsDetected` (функция-предикат по URL), `snapshotEncodingIsStable`.
- [ ] **Step 2–4:** FAIL → реализовать → PASS; полный `swift test` и `swift build`.
- [ ] **Step 5:** Commit `Filter: activation and XPC link`.

### Task 5: Engine — расширение в `RouteMonitor`

**Files:**
- Modify: `Sources/SubzeroEngine/RouteDependencies.swift` (протокол `FilterControlling` с методами/колбэками `FilterLink`; `RouteDependencies.filter: (any FilterControlling)?`, в `.system` — `FilterLink`, если `FilterConfiguration.fromMainBundle() != nil`), `Sources/SubzeroEngine/RouteMonitor.swift`, `Sources/SubzeroEngine/GuardEngine.swift`
- Modify: `Sources/SubzeroCore/Journal.swift` (`.routeDropped(target: String, host: String, count: Int)`), `Sources/Subzero/JournalTexts.swift` (временный текст, финальный в задаче 6)
- Test: `Tests/SubzeroEngineTests/RouteFilterTests.swift`

**Поведение:**
- `GuardEngine.filterState: FilterLinkState` (наблюдаемое); `GuardEngine.enableFilter()`, `disableFilter()`, `uninstallFilter()`.
- Монитор включён и фильтр есть → `filter.enable()`; монитор выключен → `filter.disable()`; выход из приложения → снимок `enabled = false`.
- После каждого `evaluate` и не реже раза в 3 с → `filter.send(FilterSnapshot)` (из текущих правил, `targets` из `appProcesses`, `RouteContext`, кэша отпечатков, интерфейсов, ключа сети); `enabled = routeMonitor && !paused && referenceReady`.
- `onProbeRequest` → проба вне очереди (обходит `Limiter` ожидающих, но не более 4 одновременно в сумме), результат → `sendProbeResult` и в кэш.
- `onFlowEvents`: события добавляются в `appFlows` как «недавние» на 60 с, если такого соединения нет в последнем скане; `verdict == .drop` → `FlowStatus` с пометкой «сброшено» (новое поле `dropped: Bool`), агрегирование в журнал `.routeDropped` раз в минуту на (программа, домен или адрес); реакции `block/kill` — существующим механизмом (событие считается соединением со статусом `leak`).
- `onHostEvents` и `host` из `FilterFlowEvent`: домен с источником сохраняется по (pid, адрес, порт) на 10 минут и подставляется в соответствующие `Flow` libproc-скана (`host`, `hostSource`); разрешённые домены (`RouteAllowEntry`) учитывают эти имена.
- `canDrop = filterState == .running`; при `.running` реакция `drop` работает, «придерживать» действует.
- [ ] **Step 1: Тесты** (подменный `FilterControlling`): `snapshotSentAfterEvaluate`, `snapshotDisabledWhilePaused`, `probeRequestAnsweredAndCached`, `droppedFlowsAggregatedPerMinute`, `filterHostFillsScannedFlow`, `allowListMatchesFilterHost`, `shortFlowFromFilterShownForAMinute`, `dropActsAsWarnWithoutRunningFilter`, `monitorOffDisablesFilter`, `quitSendsDisabledSnapshot`.
- [ ] **Step 2–4:** FAIL → реализовать → PASS; полный `swift test`.
- [ ] **Step 5:** Commit `Routes: drive the network filter from the engine`.

### Task 6: UI — состояние расширения, придерживание, домены

**Files:**
- Modify: `Sources/Subzero/RoutesTab.swift`, `Sources/Subzero/FlowList.swift`, `Sources/Subzero/RouteTexts.swift`, `Sources/Subzero/JournalTexts.swift`, `Sources/Subzero/Texts.swift`
- Test: `Tests/SubzeroAppTests/RouteTextsTests.swift`

**Тексты:**
- Строка «Расширение»: `.unavailable` — «нет в этой сборке (домены и сброс недоступны)»; `.notInApplications` — «перенесите Subzero в Программы»; `.needsApproval` — «одобрите в Системных настройках → Основные → Объекты входа и расширения» с кнопкой «Открыть настройки» (`x-apple.systempreferences:com.apple.LoginItems-Settings.extension`); `.needsFilterPermission` — «разрешите фильтрацию контента»; `.starting` — «запускается…»; `.running` — «работает ✓»; `.waitingForApp` — «ждёт Subzero»; `.failed(msg)` — «ошибка: \(msg)». Кнопки «Включить расширение» (если не `.running`/`.unavailable`) и «Удалить расширение» (если не `.unavailable`).
- «Придерживать соединение до проверки пути» активно при `.running`; иначе подпись «появится, когда расширение работает».
- Подпись у «Сбросить соединение» без работающего расширения — прежняя («работает как «Предупреждать»»); при `.running` — нет.
- `FlowList`: источник домена — `(SNI)`, `(DNS)`, `(PTR)`; системное имя без пометки; «сброшено» у сброшенных; «недавнее» у соединений из событий фильтра, которых нет в скане.
- Журнал `.routeDropped`: «Сброшено соединений мимо VPN: \(count)» / «\(target) → \(host)».
- [ ] **Step 1: Тесты:** `filterStateTexts` (все состояния), `hostSourceMarks`, `routeDroppedJournalText`, `holdCaption`.
- [ ] **Step 2–4:** FAIL → реализовать → PASS; `swift build`, полный `swift test`.
- [ ] **Step 5:** Commit `Routes: extension status, holding and domains in the UI`.

### Task 7: Сборка, нотаризация, cask, README

**Files:**
- Modify: `Scripts/package_app.sh`, `Scripts/release.sh`, `Packaging/cask.rb.template`, `README.md`

**Поведение:**
- `package_app.sh`: если заданы `APP_IDENTITY`, `APP_PROFILE`, `FILTER_PROFILE` — собрать `SubzeroFilter` (те же архитектуры), бандл `Contents/Library/SystemExtensions/${FILTER_BUNDLE_ID}.systemextension` (`Contents/MacOS/${FILTER_BUNDLE_ID}`, Info.plist: `CFBundleIdentifier`, `CFBundlePackageType = SYSX`, `CFBundleExecutable`, версии как у приложения, `LSMinimumSystemVersion`, `NSSystemExtensionUsageDescription`, `NetworkExtension` → `NEMachServiceName`, `NEProviderClasses` → `com.apple.networkextension.filter-data` = `SubzeroFilter.FilterProvider` (имя класса проверить по фактическому модулю)); `embedded.provisionprofile` в оба бандла; entitlements из Global Constraints; ключи `SubzeroFilterBundleID`, `SubzeroFilterMachService` в Info.plist приложения; подпись расширения до приложения. Проверка в конце: `codesign --verify --deep --strict`, `codesign -d --entitlements -` для обоих, сверка `application-identifier` профилей с bundle id (ошибка, если не совпадает). Без профилей — сообщение «Network Extension skipped» и прежняя сборка.
- `APP_NAME` ≠ `Subzero` работает: исполняемый файл и пути выводятся из `APP_NAME`.
- `release.sh` пробрасывает `APP_PROFILE`, `FILTER_PROFILE`, `BUNDLE_ID`, `FILTER_BUNDLE_ID`; нотаризация покрывает расширение (оно внутри zip).
- `cask.rb.template`: `uninstall script: { executable: "#{appdir}/@APP_NAME@.app/Contents/MacOS/@APP_NAME@", args: ["--deactivate-filter"], must_succeed: false }, quit: "@BUNDLE_ID@"`.
- README: что даёт расширение, как его одобрить, как удалить; сборка с профилями (переменные окружения); что без профилей расширения нет.
- [ ] **Step 1:** Ad-hoc сборка `Scripts/package_app.sh` — проходит, расширения нет, «Network Extension skipped».
- [ ] **Step 2:** Подписанная сборка с профилями пользователя (переменные из Global Constraints, `BUNDLE_ID=com.klyuzhevigor.subzero.spike`, `FILTER_BUNDLE_ID=com.klyuzhevigor.subzero.spike.filter`, `APP_NAME=SubzeroDev`) — проходит, проверки `codesign` зелёные, `spctl -a -vv` для приложения (до нотаризации ожидаемо «Unnotarized», зафиксировать вывод).
- [ ] **Step 3:** Commit `Packaging: embed the network filter extension`.
