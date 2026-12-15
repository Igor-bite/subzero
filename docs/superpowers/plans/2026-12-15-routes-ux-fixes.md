# Routes UX fixes and permissions window — plan

Date: 2026-12-15. UI language: Russian. Code comments: English, in the project's existing style
(short doc comments that say *why*). Swift 6, SwiftUI, macOS 15+. Build: `swift build`. Tests: `swift test`.
**Never launch Subzero.app** (no `Scripts/compile_and_run.sh`, no `open`): build and test only.

## Items

1. **Close the menu-bar panel when settings open.** `MenuView.openSettings()` (Sources/Subzero/MenuView.swift:57)
   opens the settings window but the `MenuBarExtra(.window)` panel stays. Use `@Environment(\.dismiss)` in
   `MenuView` and call it after `openWindow` and `NSApp.activate()` (dismissing first can tear the view down
   before `openWindow` runs). Same for the new permissions window (item 9).

2. **Interface per domain in «Домены программ».** `DomainRecord` (SubzeroCore/Routes/DomainHistory.swift) gets
   `interfaces: Set<String>` — a physical interface by its BSD name (`en0`), any tunnel as the fixed token
   `DomainRecord.tunnelToken` (`"tunnel"`): `utunN` changes on every reconnect and would pile up in the file
   (`InterfaceKind.of(name:)` decides, in `DomainRecorder.note`). Decoded with
   `decodeIfPresent ?? []` (old files keep working; `currentVersion` stays 1). `DomainHistory.Entry` gets
   `interface: String?`; `entry(for:ptr:local:)` gets an `interface:` parameter. `updated` inserts it
   (new interface = `.content` change); `merge` unions. `DomainRecorder.note` gets `interface: String?`;
   `RouteMonitor.judge` passes `interfaceName`. UI: `DomainRow.details` adds `через en0, utun10`
   (`localizedStandardCompare`, the token last as «VPN-туннель») — `через en0, VPN-туннель`, text helper
   `RouteTexts.domainInterfaces(_:)`.

3. **«тишина» / «назначение» are unclear.** `PathFingerprint.display`: all-silent → `«нет ответа»`,
   `.destination` → `«сервер»`. Footer of the network section explains the notation:
   path = first N traceroute hops (N = «Глубина проверки пути»); address = router that answered;
   `*` = router did not answer; «сервер» = the probe reached the server itself within N hops;
   «нет ответа» = no router answered within N hops.

4. **«эталон проверки IP» is unclear.** Badge text → `«путь проверки IP»` with `.help`: the request
   that checks your IP went this way; apps' connections on the same path count as going like the IP check
   (through the VPN if the IP check passed). Footer text mentions it too.

5. **Sometimes `utun10`, sometimes «туннель 10.8.0.2».** Cause: `NetworkPathsSection.interfaceNames`
   (RoutesTab.swift) is built only from live app flows; a path whose interface has no live flow (the IP-check
   reference, labelled paths) falls back to `RouteTexts.interface` → «туннель <addr>». Fix: `RouteMonitor`
   publishes its own `interfaceNames: [String: String]` (key → BSD name, filled from every scan) as an
   observable property updated only when it changes (the private dict is mutated every scan — do not make
   *it* observable). `GuardEngine.interfaceNames` forwards. UI uses it. Fallback for a tunnel key with no
   current interface (tunnel down): `«туннель 10.8.0.2 (не подключён)»`. Footer: a tunnel is remembered by
   its address because the `utunN` number changes on reconnect.

6. **⚠️ on apps with a domain that went around the VPN.** `AppDomains.wentAround: Bool`
   (any record `wentAround`). In «Программы» (`RuleRow`, SettingsView.swift) and in the menu-bar
   `AppsCard` (MenuView.swift), after the name: `Text("⚠️")` with `.help` «Хотя бы один домен этой программы
   шёл мимо VPN — см. «Маршруты» → «Домены программ». Отметка уходит после очистки истории доменов.»
   Data: `engine.domainHistory.apps[rule.id]?.wentAround == true`.

7. **How the local network is decided.** `RouteAddress.isLocal(_:via:)`; text `RouteTexts.localExplanation`.
   Local is: loopback (127.0.0.0/8, ::1), link-local (169.254.0.0/16, fe80::/10) and multicast — always;
   and the on-link subnet of the physical interface the connection goes through (no gateway). Private
   ranges alone (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, fc00::/7) are not local: such an address can
   lie behind a gateway or in a VPN tunnel, where it is judged like any other connection. Local connections
   are not judged against the VPN. Used as `.help` on the «локальная сеть» badge (DomainHistorySection)
   and on the flow status when `.local` (FlowList), and in the domains footer.

8. **Network paths list changes too fast.** `RouteMonitor` rebuilds `knownPaths` each ~1.9 s scan from live
   flows only, so a path vanishes the moment its connections close. Keep each path seen in the current
   network for `pathRetention = 600` s after it was last seen, with the apps seen on it (union) and
   `autoLeak` (or). `KnownPath` gets `lastSeen: Date?` (nil = never seen with apps: reference / label only)
   and `isActive: Bool` (seen in this evaluation). Retained sightings are cleared wherever the network
   changes / the monitor stops (where `knownPaths = []` and `recentFlows = [:]` are reset). UI: an inactive
   path is drawn at reduced opacity with `последний раз N мин назад` (reuse `RouteTexts.lastSeen`).

9. **Permissions window.** New `Window("Subzero — разрешения", id: PermissionsView.windowID)` in
   SubzeroApp.swift (`.defaultLaunchBehavior(.suppressed)`, resizable by content, ~520×520). New file
   Sources/Subzero/PermissionsView.swift (+ text helpers in `PermissionTexts` enum, unit-testable).
   Rows, each: status icon (green check / orange warning / grey question), title, one-line state, an action
   button when there is something to do; «Обновить» button; refresh on appear and every 2 s while visible:
   - Subzero в «Программах» (`Bundle.main.bundleURL.path` under `/Applications/`) — needed by the extension.
   - Монитор маршрутов включён (`engine.config.routeMonitor`, toggle-able from the row).
   - Сетевое расширение — `engine.filterState` via `RouteTexts.filterState`, buttons as in Routes
     (`RouteTexts.canEnableFilter`, `filterSettingsURL`, `engine.enableFilter()`).
   - Уведомления — `UNUserNotificationCenter.current().notificationSettings().authorizationStatus`
     (guard: only inside a .app bundle, like `Notifier.available`), button opens
     `x-apple.systempreferences:com.apple.Notifications-Settings.extension`.
   - Расширение Safari — `SafariExtension.shared` (`refresh()`, `isEnabled`, `problem(engine)`,
     `openSafariSettings()`).
   Opened from: menu-bar FooterBar (new IconButton, closes the panel first), Dock menu item
   «Разрешения…», app menu command «Проверить разрешения…», and a «Проверить разрешения…» button in
   Routes' extension row. `WindowOpener` gets `openPermissions()`.

## Split

- **Agent A — data (Core/Engine):** items 2 (model + recorder + monitor), 3 (display strings), 5 (published
  names), 6 (`AppDomains.wentAround`), 8 (retention, `KnownPath`). Files: SubzeroCore/Routes/DomainHistory.swift,
  SubzeroCore/Routes/PathFingerprint.swift, SubzeroEngine/DomainRecorder.swift, SubzeroEngine/RouteMonitor.swift,
  SubzeroEngine/GuardEngine.swift, their tests. Keep UI files compiling (adapt call sites minimally only if
  a signature change breaks them).
- **Agent B1 — windows (worktree):** items 1, 6 (UI only), 9. Files: SubzeroApp.swift, MenuView.swift,
  SettingsView.swift, new PermissionsView.swift, Tests/SubzeroAppTests/PermissionTextsTests.swift.
  Does not touch RoutesTab/RouteTexts/FlowList/DomainHistorySection. Item 6 compiles against
  `AppDomains.wentAround`: B1 adds a local fallback (`domains.values.contains(where: \.wentAround)`) inline.
- **Agent B2 — routes UI (after A and B1 merged):** items 2–5, 7, 8 UI + the «Проверить разрешения…» button.
  Files: RouteTexts.swift, RoutesTab.swift, DomainHistorySection.swift, FlowList.swift, app tests.
