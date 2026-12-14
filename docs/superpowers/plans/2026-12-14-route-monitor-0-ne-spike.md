# Монитор маршрутов, этап 0: прототип Network Extension — план

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** на подписанной сборке, запущенной из `/Applications`, проверить пять рискованных мест из раздела «Этап 0» спеки и записать результаты. Код прототипа выбрасывается.

**Architecture:** отдельная ветка `spike/ne-filter`. Крошечное приложение `SubzeroSpike.app` (SwiftUI, кнопки и лог) и system extension `SubzeroSpikeFilter` (`NEFilterDataProvider`, который только логирует и по флагу придерживает или сбрасывает соединения). Оба собираются SwiftPM-таргетами, бандлы собирает скрипт. Основной Subzero не трогается.

**Tech Stack:** Swift 6.2, macOS 15+, NetworkExtension, SystemExtensions, XPC (`NSXPCConnection` на Mach-сервисе), `os.Logger`.

**Spec:** `docs/superpowers/specs/2026-12-14-route-monitor-design.md`, раздел «Этап 0: прототип (на выброс)».

## Global Constraints

- Прототип живёт только в ветке `spike/ne-filter` и в `main` не сливается. В `main` попадает только файл результатов `docs/superpowers/specs/2026-12-14-route-monitor-spike-results.md`.
- Отдельные идентификаторы, чтобы установленный Subzero не пострадал *(моё решение)*: приложение `com.klyuzhevigor.subzero.spike`, расширение `com.klyuzhevigor.subzero.spike.filter`, app group `4D7YJ8BY8H.com.klyuzhevigor.subzero.spike`, Mach-сервис `4D7YJ8BY8H.com.klyuzhevigor.subzero.spike.filter.xpc`.
- Подпись: `Developer ID Application (4D7YJ8BY8H)`, hardened runtime, timestamp. Значение NE-entitlement: `content-filter-provider-systemextension`.
- Запуск только из `/Applications/SubzeroSpike.app`.
- TDD не нужен (прототип). Проверка — ручной прогон и лог.

## Review Focus

Для прототипа не нужен: его задача — ответить на вопросы, а не выпустить поведение. Ответы проверяются по файлу результатов (задача 3).

---

### Task 0: Ручные шаги пользователя (developer.apple.com)

Делает пользователь, исполнитель ждёт.

- [ ] **Step 1:** Identifiers → два App ID:
  - `com.klyuzhevigor.subzero.spike` с возможностями **Network Extensions**, **System Extension**, **App Groups**;
  - `com.klyuzhevigor.subzero.spike.filter` с возможностями **Network Extensions** и **App Groups**.
- [ ] **Step 2:** Profiles → два профиля типа **Developer ID** (macOS), по одному на каждый App ID, сертификат Developer ID Application.
- [ ] **Step 3:** Скачать профили в `~/Developer/Profiles/subzero-spike-app.provisionprofile` и `~/Developer/Profiles/subzero-spike-filter.provisionprofile`. Пути передаются в скрипт как `SPIKE_APP_PROFILE` и `SPIKE_FILTER_PROFILE`.

### Task 1: Сборка и активация

**Files (ветка `spike/ne-filter`):**
- Modify: `Package.swift` — два executable-таргета `SubzeroSpike` (`Spikes/App`) и `SubzeroSpikeFilter` (`Spikes/Filter`).
- Create: `Spikes/App/SpikeApp.swift`, `Spikes/Filter/main.swift`, `Spikes/Filter/FilterProvider.swift`, `Spikes/Shared/SpikeXPC.swift`.
- Create: `Scripts/spike_filter.sh`.

- [ ] **Step 1: Расширение.** `main.swift`: `autoreleasepool { NEProvider.startSystemExtensionMode() }; dispatchMain()`. `FilterProvider: NEFilterDataProvider`: `startFilter` применяет `NEFilterSettings(rules: [], defaultAction: .filterData)`, а `handleNewFlow` пока логирует и возвращает `.allow()`.
- [ ] **Step 2: Приложение.** Окно с кнопками «Активировать» (`OSSystemExtensionRequest.activationRequest`, делегат отвечает `.replace` на замену), «Включить фильтр» (`NEFilterManager.shared()`, `NEFilterProviderConfiguration` с `filterSockets = true`, `filterPackets = false`, `isEnabled = true`, `saveToPreferences`), «Выключить фильтр», «Деактивировать» и список событий из XPC.
- [ ] **Step 3: Скрипт `spike_filter.sh`.** Собирает оба таргета (`swift build -c release`) и бандл:
  - `SubzeroSpike.app/Contents/Library/SystemExtensions/com.klyuzhevigor.subzero.spike.filter.systemextension`;
  - Info.plist расширения с `CFBundlePackageType = SYSX`, `NetworkExtension` → `NEMachServiceName` (см. Global Constraints) и `NEProviderClasses` → `com.apple.networkextension.filter-data` = `SubzeroSpikeFilter.FilterProvider`;
  - `embedded.provisionprofile` в оба бандла;
  - entitlements: у расширения `com.apple.developer.networking.networkextension`, `com.apple.security.application-groups`; у приложения те же плюс `com.apple.developer.system-extension.install`;
  - подпись: сначала расширение, потом приложение;
  - копирование в `/Applications/SubzeroSpike.app`.
- [ ] **Step 4: Проверка.** `APP_IDENTITY=… SPIKE_APP_PROFILE=… SPIKE_FILTER_PROFILE=… Scripts/spike_filter.sh`, затем `codesign -dv --entitlements - /Applications/SubzeroSpike.app` и то же для `.systemextension`. Ожидается: entitlements на месте, `spctl -a -vv` принимает приложение. Запустить, «Активировать», одобрить в Системных настройках → `systemextensionsctl list` показывает `activated enabled`. «Включить фильтр», разрешить → в `log stream --predicate 'subsystem == "com.klyuzhevigor.subzero.spike"'` идут события `handleNewFlow`.
- [ ] **Step 5:** Commit в `spike/ne-filter`.

### Task 2: Пять проверок

**Files:** `Spikes/Filter/FilterProvider.swift`, `Spikes/App/SpikeApp.swift`, `Spikes/Shared/SpikeXPC.swift`.

- [ ] **Step 1: XPC (проверка 5).** Расширение слушает `NSXPCListener(machServiceName:)`, приложение подключается `NSXPCConnection(machServiceName:options: [])`. Расширение шлёт в приложение событие на каждое соединение. Ожидается: события видны в окне. Ещё проверить переподключение после перезапуска приложения.
- [ ] **Step 2: Процесс и адреса (проверка 2).** В событие пишутся:
  - `audit_token_to_pid` для `sourceAppAuditToken` и `sourceProcessAuditToken`;
  - `proc_pidpath` обоих;
  - `remoteFlowEndpoint` и `localFlowEndpoint` в `handleNewFlow`;
  - `localFlowEndpoint` ещё раз в `handleOutboundData` (вердикт `filterDataVerdict(withFilterInbound: false, peekInboundBytes: 0, filterOutbound: true, peekOutboundBytes: 2048)`).

  Записать, где локальный адрес известен.
- [ ] **Step 3: Домены (проверка 3).** В событие пишутся `remoteHostname` и SNI из первых исходящих байтов TCP:443 (быстрый разбор ClientHello прямо в прототипе). Кроме того, по флагу приложения подсматриваются входящие данные UDP/TCP 53 у `mDNSResponder` и логируются имена из ответов. Прогнать на Cursor, Claude Desktop, Telegram, `curl https://example.com`, Safari. Для каждой программы посчитать долю соединений, у которых есть имя от системы, по SNI и по DNS.
- [ ] **Step 4: Придержать соединение (проверка 4).** Флаг «придерживать `curl`»: `handleNewFlow` возвращает `.pause()`, через N секунд вызывается `resumeFlow(flow, with: .allow())` или `.drop()`. Прогнать N = 1, 3, 5, 10. Ожидается: `curl` ждёт и проходит. Записать, на каком N система обрывает соединение сама.
- [ ] **Step 5: Совпадение интерфейса.** Для соединений через `en0` и `utun*` сравнить интерфейс локального адреса (если он известен) с интерфейсом из `RouteLookup` (UDP `connect()` и `getsockname()` к удалённому адресу).
- [ ] **Step 6: Удаление.** Проверить, что после `rm -rf /Applications/SubzeroSpike.app` расширение остаётся (`systemextensionsctl list`), и найти способ удалить его без Finder (деактивация из приложения перед удалением или `systemextensionsctl uninstall 4D7YJ8BY8H com.klyuzhevigor.subzero.spike.filter`). Нужно для `uninstall` в cask.
- [ ] **Step 7:** Commit в `spike/ne-filter`.

### Task 3: Результаты

**Files:**
- Create (в `main`): `docs/superpowers/specs/2026-12-14-route-monitor-spike-results.md`

- [ ] **Step 1:** Для каждой из пяти проверок спеки и шагов 5–6 задачи 2 записать «да / нет / частично», цифры и что из этого следует для плана 3 (Network Extension). Особенно:
  - в каком колбэке известен локальный адрес;
  - доли доменов по программам и источникам;
  - максимальное N для `pause()`;
  - работающий способ удаления.
- [ ] **Step 2:** Если проверки 1 или 5 провалились, записать «функция строится на libproc» (запасной путь спеки). Если провалилась 4, записать «настройка „придерживать“ недоступна».
- [ ] **Step 3:** Деактивировать прототип («Деактивировать», затем удалить `/Applications/SubzeroSpike.app`) и убедиться по `systemextensionsctl list`, что расширения нет.
- [ ] **Step 4:** Commit файла результатов в `main`.
