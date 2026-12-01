# Обновление из приложения и боковая навигация настроек — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Subzero сам находит новую версию в GitHub Releases и ставит её по одной кнопке (из меню-панели или настроек), не перезапускаясь, пока что-то заморожено, и сохраняя паузу. Окно настроек получает боковую панель и меняет размер.

**Architecture:** чистая логика (версии, разбор релиза, запреты, передача паузы) — в `SubzeroCore`. Сеть, проверка подписи и замена бандла — в `SubzeroSystem`, за протоколами. `UpdateModel` (`@MainActor @Observable`, владелец `AppDelegate`) связывает их с `GuardEngine` и интерфейсом. Настройки переходят с `TabView` на `NavigationSplitView`.

**Tech Stack:** Swift 6.2 (swift-tools 6.2, toolchain 6.4), macOS 15+, SwiftUI, Security framework, CryptoKit, `ditto`, Swift Testing. Новых зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-01-in-app-updates-design.md`. Читать вместе с планом: план ссылается на разделы спеки и не повторяет их.

## Global Constraints

- Новых пакетов в `Package.swift` нет.
- `SubzeroCore` не трогает файловую систему и сеть. CryptoKit, Security и `Process` — только в `SubzeroSystem` и приложении.
- Репозиторий: `Igor-bite/subzero`. URL: `https://api.github.com/repos/Igor-bite/subzero/releases/latest`.
- Заголовки запроса: `Accept: application/vnd.github+json`, `User-Agent: Subzero/<CFBundleShortVersionString>`. Других данных о пользователе не передаётся. Таймаут 15 с.
- Файл обновления — строго `Subzero-<X.Y.Z>.zip`. Максимальный размер — 200 000 000 байт.
- Папка загрузок: `~/Library/Caches/com.klyuzhevigor.subzero/Updates/`. Чистится при каждом старте.
- Требование к подписи новой сборки: `(<designated requirement запущенного приложения>) and notarized`.
- Без Team ID у запущенного приложения (ad-hoc, `swift run`) установка запрещена.
- Ключи `UserDefaults`:
  - `autoCheckUpdates` (Bool, по умолчанию `true`);
  - `lastUpdateCheck` (Date);
  - `dismissedUpdateVersion` (String);
  - `updatePauseHandoff` (Data, JSON `PauseHandoff`);
  - `settingsPage` (String).
- Автопроверка: первая через 10 с после запуска, дальше таймер раз в 3600 с. Проверка идёт, если с `lastUpdateCheck` прошло не меньше 86 400 с.
- Передача паузы действует 120 с с момента записи.
- `.frozen` = `engine.phase` равна `.blocked` **или** `engine.frozenAppCount > 0`. Списки ручных заморозок сами по себе не блокируют.
- Тексты интерфейса на русском, ровно как в задачах 7 и 8.
- `Packaging/cask.rb.template` в этой ветке **не меняется**: `auto_updates true` — со следующего релиза после первого с обновлением (см. задачу 9).
- Ветка `feature/in-app-updates` от `main`. Коммит в конце каждой задачи.

## Review Focus

1. **Заморозка во время скачивания:** человек нажал «Обновить», пока IP был в порядке, а к концу проверки всё замёрзло. Ожидается: перезапуска нет, состояние «готово, ждёт разморозки». Тест: `freezeDuringDownloadStopsBeforeInstall` (задача 6).
2. **GitHub недоступен или упёрся в лимит (403/429, офлайн, 5xx):** ожидается текст ошибки в разделе «Обновления», без падения. При автопроверке карточка в меню не появляется. Тесты: `rateLimitedResponseIsReported` (задача 3), `autoCheckFailureStaysOutOfMenu` (задача 6).
3. **На GitHub версия старше, равна текущей или с кривым тегом (`v0.6`, `nightly`):** ожидается «последняя версия», никогда не откат. Тесты: `olderOrEqualReleaseIsNotOffered`, `malformedTagIsRejected` (задача 1).
4. **Замена не удалась (нет прав, диск):** ожидается, что старая версия на месте, приложение не выходит, ошибка видна. Тест: `replaceIntoReadOnlyFolderKeepsOldApp` (задача 5), `installFailureKeepsAppRunning` (задача 6).
5. **Двойное нажатие «Обновить» (в меню и в настройках сразу):** ожидается одно скачивание. Тест: `secondUpdateWhileBusyIsIgnored` (задача 6).

---

### Task 1: Core — версии, релиз, предложение обновления, расписание

**Files:**
- Create: `Sources/SubzeroCore/Update.swift`
- Test: `Tests/SubzeroCoreTests/UpdateTests.swift`

**Interfaces:**
- Produces:
  - `public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible { public let major: Int, minor: Int, patch: Int; public init?(_ text: String) }`. Принимает `1.2.3` и `v1.2.3`, ровно три неотрицательных числа. `description` — `"1.2.3"`.
  - `public struct GitHubRelease: Decodable, Equatable, Sendable`, поля:
    - `tag` ← `tag_name`;
    - `name: String?`;
    - `notes: String?` ← `body`;
    - `pageURL: URL` ← `html_url`;
    - `draft: Bool`;
    - `prerelease: Bool`;
    - `assets: [Asset]`.
  - Вложенный `public struct Asset: Decodable, Equatable, Sendable`, поля:
    - `name`;
    - `size: Int`;
    - `digest: String?`;
    - `downloadURL: URL` ← `browser_download_url`.
  - `public static func decode(_ data: Data) throws -> GitHubRelease`.
  - `public struct UpdateOffer: Equatable, Sendable { public let release: GitHubRelease; public let version: AppVersion; public let asset: GitHubRelease.Asset; public let sha256: String? }`. `sha256` — hex в нижнем регистре из `digest` вида `sha256:<hex>`; иначе `nil`.
  - `public enum UpdateFeedError: Error, Equatable { case malformedTag(String), unpublished, missingAsset(String), assetTooLarge(Int) }`.
  - `public func updateOffer(for release: GitHubRelease, appName: String, current: AppVersion, maxAssetSize: Int = 200_000_000) throws(UpdateFeedError) -> UpdateOffer?`. Возвращает `nil`, если версия релиза ≤ текущей.
  - `public enum UpdateSchedule { public static let interval: TimeInterval = 86_400; public static func isDue(lastCheck: Date?, now: Date) -> Bool }`. Проверка нужна, если `nil` или прошло ≥ `interval`. Если `lastCheck` в будущем (часы перевели), тоже `true`.

- [ ] **Step 1: Создать ветку**

Run: `git switch -c feature/in-app-updates`

- [ ] **Step 2: Написать падающие тесты**

Фикстура — строка с реальным ответом `v0.5.0`: `tag_name "v0.5.0"`, `html_url`, `body "**Full Changelog**: …"`, один asset `Subzero-0.5.0.zip`, `size 3071294`, `digest "sha256:bc5d66965acdf1be47417b9a505b5c1d4d5a741cb7b285fc2b166e3ed55ecc66"`. Тесты:
- `parsesVersions`: `AppVersion("v0.5.0") == AppVersion("0.5.0")`, `AppVersion("0.10.0")! > AppVersion("0.9.9")!`, `description == "0.5.0"`.
- `malformedTagIsRejected`: `AppVersion` для `"0.6"`, `"nightly"`, `"1.2.3.4"`, `"1.-2.3"`, `""` → `nil`. `updateOffer` с тегом `"nightly"` бросает `.malformedTag("nightly")`.
- `decodesRealRelease`: поля фикстуры, `assets.count == 1`.
- `offersNewerRelease`: при `current = 0.4.2` → `version == 0.5.0`, `asset.name == "Subzero-0.5.0.zip"`, `sha256 == "bc5d6696…cc66"`.
- `olderOrEqualReleaseIsNotOffered`: `current = 0.5.0` и `0.6.0` → `nil`.
- `missingOrForeignAssetIsRejected`: только `Subzero-0.5.0.dmg` или `Other-0.5.0.zip` → `.missingAsset("Subzero-0.5.0.zip")`.
- `oversizedAssetIsRejected`: `size 200_000_001` → `.assetTooLarge(200_000_001)`.
- `draftIsRejected`: `draft: true` → `.unpublished`.
- `digestWithoutPrefixIsIgnored`: `digest "md5:abc"` → `sha256 == nil`.
- `scheduleIsDue`: `nil` → `true`; 86 399 с назад → `false`; 86 400 с → `true`; +60 с в будущем → `true`.

- [ ] **Step 3: Убедиться, что тесты падают**

Run: `swift test --filter SubzeroCoreTests.UpdateTests`
Expected: ошибки компиляции, `AppVersion` не найден.

- [ ] **Step 4: Реализовать `Sources/SubzeroCore/Update.swift`**

Только Foundation. `JSONDecoder` с явными `CodingKeys`. Неизвестные поля игнорируются.

- [ ] **Step 5: Тесты зелёные**

Run: `swift test --filter SubzeroCoreTests.UpdateTests`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add Sources/SubzeroCore/Update.swift Tests/SubzeroCoreTests/UpdateTests.swift
git commit -m "Add release parsing and version comparison for in-app updates"
```

---

### Task 2: Core и Engine — запреты установки и пауза через перезапуск

**Files:**
- Create: `Sources/SubzeroCore/UpdateGate.swift`
- Create: `Sources/SubzeroCore/PauseHandoff.swift`
- Modify: `Sources/SubzeroEngine/GuardEngine.swift` (`pause(for:)` около строки 369)
- Test: `Tests/SubzeroCoreTests/UpdateGateTests.swift`, `Tests/SubzeroEngineTests/GuardEngineTests.swift`

**Interfaces:**
- Produces:
  - `public enum UpdateBlock: Equatable, Sendable { case notDeveloperID, notInstalled, notWritable(folder: String), frozen }`.
  - `public struct InstallConditions: Equatable, Sendable { public var hasTeamID: Bool; public var appPath: String; public var volumeIsReadOnly: Bool; public var folderIsWritable: Bool; public var somethingFrozen: Bool }` + memberwise `public init`.
  - `public func updateBlock(_ c: InstallConditions) -> UpdateBlock?`. Порядок важности:
    1. `notDeveloperID`;
    2. `notInstalled` — путь содержит `/AppTranslocation/` или том только для чтения;
    3. `notWritable(folder:)` — папка, содержащая `.app`;
    4. `frozen`.

    Постоянные причины идут раньше временной.
  - `public struct PauseHandoff: Codable, Equatable, Sendable { public var until: Date; public var writtenAt: Date; public static let maxAge: TimeInterval = 120; public func restorableUntil(now: Date) -> Date? }`.
  - `GuardEngine.pause(until: Date)` — публичный. `pause(for:)` вызывает его. Работает и до `start()`.

- [ ] **Step 1: Падающие тесты Core** (`UpdateGateTests.swift`)
  - `allClearAllowsInstall`: всё хорошо → `nil`.
  - `blocksInPriorityOrder`:
    - без Team ID и при заморозке → `.notDeveloperID`;
    - путь `/private/var/folders/x/AppTranslocation/ABC/d/Subzero.app` → `.notInstalled`;
    - `volumeIsReadOnly` → `.notInstalled`;
    - папка не пишется → `.notWritable(folder: "/Applications")` для `/Applications/Subzero.app`;
    - только заморозка → `.frozen`.
  - `handoffRestoresFreshPause`: `writtenAt = now − 30`, `until = now + 600` → `until`.
  - `handoffRestoresEndlessPause`: `until = .distantFuture` переживает JSON-кодирование и восстанавливается.
  - `handoffExpires`:
    - `writtenAt = now − 121` → `nil`;
    - `until = now − 1` → `nil`;
    - `writtenAt = now + 5` (из будущего) → `nil`.

- [ ] **Step 2: Падающий тест движка** (`GuardEngineTests.swift`, рядом с `blockedIPFreezesAppAndItsChildren`)

```swift
@MainActor
@Test func pauseSetBeforeStartKeepsAppsRunningOnForeignIP() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    engine.pause(until: .distantFuture)
    engine.start()
    await engine.checkNow()
    #expect(engine.phase == .paused(until: .distantFuture))
    #expect(processes.pids(sent: SIGSTOP).isEmpty)   // even the fail-closed start freeze is skipped
    engine.shutdown()
}
```

Второй тест, `timedPauseBeforeStartEndsAndFreezes`: `pause(until: Date() + 0.2)`, `start`, ждать 0.4 с, `checkNow` → `.blocked`, `SIGSTOP` отправлен `[9001, 9002]`.

- [ ] **Step 3: Тесты падают**

Run: `swift test --filter "UpdateGateTests|pauseSetBeforeStart|timedPauseBeforeStart"`
Expected: ошибки компиляции.

- [ ] **Step 4: Реализовать** `UpdateGate.swift`, `PauseHandoff.swift` и `GuardEngine.pause(until:)`. Тело — бывшее тело `pause(for:)` с готовой датой.

- [ ] **Step 5: Все тесты зелёные**

Run: `swift test`
Expected: PASS, включая старые тесты движка.

- [ ] **Step 6: Commit**

```bash
git add Sources/SubzeroCore/UpdateGate.swift Sources/SubzeroCore/PauseHandoff.swift Sources/SubzeroEngine/GuardEngine.swift Tests/SubzeroCoreTests/UpdateGateTests.swift Tests/SubzeroEngineTests/GuardEngineTests.swift
git commit -m "Add update install gate and pause handoff across update restarts"
```

---

### Task 3: System — запрос релиза и скачивание

**Files:**
- Create: `Sources/SubzeroSystem/Update/ReleaseFeed.swift`
- Create: `Sources/SubzeroSystem/Update/UpdateDownloader.swift`
- Test: `Tests/SubzeroSystemTests/ReleaseFeedTests.swift`

**Interfaces:**
- Consumes: `GitHubRelease`, `GitHubRelease.Asset` (задача 1).
- Produces:
  - `public protocol ReleaseFetching: Sendable { func latestRelease() async throws -> GitHubRelease }`.
  - `public struct ReleaseFeed: ReleaseFetching { public static let repository = "Igor-bite/subzero"; public init(repository: String = Self.repository, userAgent: String, session: URLSession = .shared) }`.
  - `public enum ReleaseFeedError: Error, Equatable { case rateLimited, http(Int), invalidResponse }`. 403 или 429 с `x-ratelimit-remaining: 0` → `.rateLimited`; прочие не-2xx → `.http(code)`; JSON не разобрался → `.invalidResponse`.
  - `public protocol UpdateDownloading: Sendable { func download(_ asset: GitHubRelease.Asset, into directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL }`.
  - `public struct UpdateDownloader: UpdateDownloading { public init(session: URLSession = .shared) }`. Файл кладётся в `directory/<asset.name>`. Прогресс 0…1 считается от `asset.size`. Если пришло больше `asset.size` байт — `UpdateDownloadError.sizeMismatch`, и при меньшем тоже. Недописанный файл удаляется.
  - `public enum UpdateDownloadError: Error, Equatable { case sizeMismatch(expected: Int, received: Int), http(Int) }`.
  - `public enum UpdateFiles { public static var directory: URL; public static func removeStale() }`. `directory` = Caches/`com.klyuzhevigor.subzero`/Updates. `removeStale` удаляет папку целиком и не бросает.

- [ ] **Step 1: Падающие тесты** через `URLProtocol`-заглушку (`StubProtocol`, своя `URLSessionConfiguration.ephemeral`).
  - `sendsUserAgentAndAccept`: заглушка запоминает запрос → `User-Agent == "Subzero/0.5.0"`, `Accept == "application/vnd.github+json"`, URL — как в Global Constraints.
  - `decodesLatestRelease`: 200 + фикстура задачи 1 → `tag == "v0.5.0"`.
  - `rateLimitedResponseIsReported`: 403 + `x-ratelimit-remaining: 0` → `.rateLimited`.
  - `serverErrorIsReported`: 502 → `.http(502)`.
  - `downloadWritesFileAndReportsProgress`: 1000 байт, `asset.size = 1000` → файл совпадает побайтно, последний прогресс `1.0`.
  - `downloadRejectsSizeMismatch`: 1000 байт при `asset.size = 999` → ошибка, файла нет.

- [ ] **Step 2: Тесты падают**

Run: `swift test --filter SubzeroSystemTests.ReleaseFeedTests`
Expected: ошибки компиляции.

- [ ] **Step 3: Реализовать** оба файла. Скачивание — через `session.bytes(for:)` с записью кусками и подсчётом байтов (так проще ограничить размер, чем с `download`).

- [ ] **Step 4: Тесты зелёные**

Run: `swift test --filter SubzeroSystemTests.ReleaseFeedTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/SubzeroSystem/Update/ReleaseFeed.swift Sources/SubzeroSystem/Update/UpdateDownloader.swift Tests/SubzeroSystemTests/ReleaseFeedTests.swift
git commit -m "Fetch the latest GitHub release and download update archives"
```

---

### Task 4: System — проверка архива и подписи

**Files:**
- Create: `Sources/SubzeroSystem/Update/UpdateVerifier.swift`
- Create: `Sources/SubzeroSystem/Update/CodeIdentity.swift`
- Test: `Tests/SubzeroSystemTests/UpdateVerifierTests.swift`

**Interfaces:**
- Consumes: `UpdateOffer`, `AppVersion` (задача 1).
- Produces:
  - `public struct VerifiedUpdate: Equatable, Sendable { public let appURL: URL; public let version: AppVersion; public let stagingDirectory: URL }`.
  - `public protocol UpdateVerifying: Sendable { func verify(archive: URL, offer: UpdateOffer, installedApp: URL) throws -> VerifiedUpdate }`.
  - `public struct UpdateVerifier: UpdateVerifying { public init(appName: String, bundleIdentifier: String, requirement: String) }`. `requirement` — текст для `SecRequirementCreateWithString`.
  - `public enum UpdateVerifyError: Error, Equatable`, случаи:
    - `checksumMismatch`;
    - `unpackFailed(String)`;
    - `appMissing`;
    - `unexpectedContents([String])`;
    - `wrongBundleID(String?)`;
    - `wrongVersion(String?)`;
    - `signatureRejected(String)`.
  - `public enum CodeIdentity { public static func runningTeamID() -> String?; public static func runningRequirement() -> String? }`. Используются `SecCodeCopySelf`, `SecCodeCopySigningInformation` (`kSecCodeInfoTeamIdentifier`), `SecCodeCopyDesignatedRequirement` и `SecRequirementCopyString`.

Порядок проверок `verify` (каждый шаг до первой ошибки):
1. sha256 файла (CryptoKit, потоково) = `offer.sha256`, если он не `nil`.
2. Распаковка `/usr/bin/ditto -x -k <archive> <staging>`. `staging` = `FileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: installedApp, create: true)`.
3. Верхний уровень `staging` — ровно один элемент `<appName>.app`, иначе `.appMissing` или `.unexpectedContents(имена)`.
4. `CFBundleIdentifier` = `bundleIdentifier`. `CFBundleShortVersionString` = `offer.version.description`.
5. `SecStaticCodeCreateWithPath` + `SecStaticCodeCheckValidityWithErrors` с флагами `kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode` и требованием `requirement`. Текст ошибки `CFError` → `.signatureRejected`.

При любой ошибке `staging` удаляется.

- [ ] **Step 1: Падающие тесты.** Помощник теста собирает фиктивный бандл:
  - `Contents/Info.plist` с `CFBundleIdentifier`, `CFBundleShortVersionString`, `CFBundleExecutable`;
  - `Contents/MacOS/<exe>` — копия `/usr/bin/true`;
  - подпись `codesign --force --sign - <app>`;
  - архив `ditto -c -k --keepParent`.

  Тесты:
  - `acceptsMatchingArchive`: `requirement = "identifier \"com.klyuzhevigor.subzero\""`, верный sha256 → `version == 0.6.0`, `appURL.lastPathComponent == "Subzero.app"`.
  - `rejectsAdHocAgainstDeveloperID`: `requirement = "anchor apple generic and certificate leaf[subject.OU] = \"4D7YJ8BY8H\""` → `.signatureRejected`.
  - `rejectsChecksumMismatch`: `sha256 = String(repeating: "0", count: 64)` → `.checksumMismatch`.
  - `rejectsForeignBundleID`: `com.example.other` → `.wrongBundleID("com.example.other")`.
  - `rejectsVersionMismatch`: в бандле `0.5.9`, в предложении `0.6.0` → `.wrongVersion("0.5.9")`.
  - `rejectsArchiveWithTwoApps`: два `.app` в одном zip → `.unexpectedContents`.
  - `rejectsWrongAppName`: `Other.app` → `.appMissing`.
  - `rejectsTamperedBundle`: после подписи дописать байт в `Info.plist` → `.signatureRejected`.
  - `cleansStagingOnFailure`: после любой ошибки папки staging нет.

- [ ] **Step 2: Тесты падают**

Run: `swift test --filter SubzeroSystemTests.UpdateVerifierTests`
Expected: ошибки компиляции.

- [ ] **Step 3: Реализовать** `UpdateVerifier.swift` и `CodeIdentity.swift`.

- [ ] **Step 4: Тесты зелёные**

Run: `swift test --filter SubzeroSystemTests.UpdateVerifierTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/SubzeroSystem/Update/UpdateVerifier.swift Sources/SubzeroSystem/Update/CodeIdentity.swift Tests/SubzeroSystemTests/UpdateVerifierTests.swift
git commit -m "Verify update archives: checksum, layout, bundle identity and code signature"
```

---

### Task 5: System — замена бандла, перезапуск, место установки

**Files:**
- Create: `Sources/SubzeroSystem/Update/BundleInstaller.swift`
- Test: `Tests/SubzeroSystemTests/BundleInstallerTests.swift`

**Interfaces:**
- Consumes: `InstallConditions` (задача 2), `CodeIdentity.runningTeamID()` (задача 4).
- Produces:
  - `public protocol BundleInstalling: Sendable { func replace(installed: URL, with new: URL) throws; func relaunch(_ app: URL, afterExitOf pid: Int32) throws }`.
  - `public struct BundleInstaller: BundleInstalling { public init() }`.
    - `replace` — `FileManager.replaceItemAt(installed, withItemAt: new, backupItemName: nil, options: [])`. При ошибке `installed` остаётся нетронутым.
    - `relaunch` запускает `/bin/sh -c 'while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2"' sh <pid> <path>` (аргументы позиционные, без подстановки в строку) и не ждёт его.
  - `public enum InstallLocation { public static func conditions(for app: URL, somethingFrozen: Bool) -> InstallConditions }`. Источники полей:
    - `hasTeamID` — `CodeIdentity.runningTeamID() != nil`;
    - `volumeIsReadOnly` — `URLResourceValues.volumeIsReadOnly`;
    - `folderIsWritable` — `FileManager.isWritableFile(atPath:)` для родительской папки.

- [ ] **Step 1: Падающие тесты**
  - `replaceSwapsBundle`: два фиктивных бандла с разными `CFBundleShortVersionString` во временной папке. После `replace` по пути `installed` лежит новая версия, а `new` больше не существует.
  - `replaceIntoReadOnlyFolderKeepsOldApp`: родительская папка `chmod 0555` → `replace` бросает, старый бандл на месте и не изменён. В `defer` вернуть права `0755`.
  - `relaunchWaitsForProcessExit`: запустить `/bin/sleep 1` как «старый процесс». `relaunch` с его pid и «приложением» — исполняемым скриптом, который пишет файл-метку. Через 0.5 с метки нет, через 3 с есть. *(`open` на не-бандл не сработает. Поэтому в тесте `BundleInstaller` получает `launcher: URL = /usr/bin/open` через `init(launcher:)`, тест подставляет `/bin/sh`.)*
  - `locationReadsWritability`: временная папка → `folderIsWritable == true`, `volumeIsReadOnly == false`.

- [ ] **Step 2: Тесты падают**

Run: `swift test --filter SubzeroSystemTests.BundleInstallerTests`
Expected: ошибки компиляции.

- [ ] **Step 3: Реализовать** `BundleInstaller.swift` с `init(launcher: URL = URL(fileURLWithPath: "/usr/bin/open"))`.

- [ ] **Step 4: Тесты зелёные**

Run: `swift test --filter SubzeroSystemTests.BundleInstallerTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/SubzeroSystem/Update/BundleInstaller.swift Tests/SubzeroSystemTests/BundleInstallerTests.swift
git commit -m "Swap the app bundle atomically and relaunch after exit"
```

---

### Task 6: App — `UpdateModel`

**Files:**
- Create: `Sources/Subzero/Updates/UpdateModel.swift`
- Test: `Tests/SubzeroAppTests/UpdateModelTests.swift`

**Interfaces:**
- Consumes: всё из задач 1–5.
- Produces:

```swift
@MainActor @Observable final class UpdateModel {
    enum State: Equatable {
        case idle, checking, upToDate
        case available(UpdateOffer)
        case downloading(UpdateOffer, progress: Double)
        case verifying(UpdateOffer)
        case ready(UpdateOffer, VerifiedUpdate)   // verified, waiting for the block to clear
        case installing(UpdateOffer)
        case failed(String, offer: UpdateOffer?)
    }
    private(set) var state: State
    private(set) var lastCheck: Date?            // mirrors `lastUpdateCheck`
    private(set) var lastCheckError: String?     // auto-check failures land here only
    var autoCheck: Bool                          // `autoCheckUpdates`
    let currentVersion: AppVersion?
    var offer: UpdateOffer? { get }              // from available/downloading/verifying/ready/installing/failed
    var block: UpdateBlock? { get }              // InstallLocation.conditions(...) → updateBlock
    var showsMenuCard: Bool { get }              // offer != nil && offer.version.description != dismissedUpdateVersion
    var isBusy: Bool { get }                     // checking/downloading/verifying/installing

    init(currentVersion: AppVersion?, appURL: URL, appName: String,
         feed: any ReleaseFetching, downloader: any UpdateDownloading,
         verifier: any UpdateVerifying, installer: any BundleInstalling,
         defaults: UserDefaults,
         isFrozen: @escaping @MainActor () -> Bool,
         pausedUntil: @escaping @MainActor () -> Date?,
         location: @escaping @MainActor (URL, Bool) -> InstallConditions = InstallLocation.conditions,
         terminate: @escaping @MainActor () -> Void,
         now: @escaping () -> Date = Date.init)

    func check(userInitiated: Bool) async
    func update() async          // download → verify → install(), or .ready if blocked
    func install()               // only from .ready / end of update(); re-checks `block` first
    func dismiss()               // writes dismissedUpdateVersion = offer.version.description
    func startSchedule()         // 10 s, then every 3600 s: if autoCheck && UpdateSchedule.isDue → check(false)
    static func takePauseHandoff(from defaults: UserDefaults, now: Date) -> Date?  // reads and deletes `updatePauseHandoff`
}
```

Поведение, которое тесты фиксируют:
- `check`:
  - ставит `lastCheck` и пишет его в `defaults`;
  - ошибка при `userInitiated == false` → состояние не меняется, текст в `lastCheckError`;
  - ошибка при `userInitiated == true` → `.failed`.
- `install()` по шагам:
  1. если `block != nil` — остаться/перейти в `.ready`;
  2. иначе, если `pausedUntil()` не `nil`, — записать `PauseHandoff(until:, writtenAt: now())`;
  3. `installer.replace(installed: appURL, with: verified.appURL)`;
  4. `installer.relaunch(appURL, afterExitOf: getpid())`;
  5. `terminate()`.

  Если `replace` бросил — `.failed(…, offer:)`, передача паузы удаляется, `terminate` не вызывается.
- `update()` при `isBusy` ничего не делает.

- [ ] **Step 1: Падающие тесты** с фейками протоколов и `UserDefaults(suiteName: UUID().uuidString)`.
  - `checkFindsNewerRelease`: `0.4.2` против фикстуры `0.5.0` → `.available`, `lastCheck` записан.
  - `checkReportsUpToDate`: `0.5.0` → `.upToDate`.
  - `autoCheckFailureStaysOutOfMenu`: фид бросает `.rateLimited`, `check(userInitiated: false)` → `state == .idle`, `showsMenuCard == false`, `lastCheckError != nil`.
  - `manualCheckFailureIsShown`: то же с `true` → `.failed`.
  - `updateInstallsAndTerminates`: без блокировок → `replace` и `relaunch` вызваны по разу, `terminate` вызван.
  - `freezeDuringDownloadStopsBeforeInstall`: `isFrozen` становится `true` внутри фейкового `download` → итог `.ready`, `replace` не вызван, `terminate` не вызван. Потом `isFrozen = false`, `install()` → `terminate` вызван.
  - `pauseIsHandedOff`: `pausedUntil = now + 600` → после `install()` `takePauseHandoff(now: now + 5) == now + 600`. Повторный вызов → `nil`.
  - `installFailureKeepsAppRunning`: `replace` бросает → `.failed`, `terminate` не вызван, передачи паузы в `defaults` нет.
  - `secondUpdateWhileBusyIsIgnored`: два одновременных `update()` → `download` вызван один раз.
  - `dismissHidesCardForThatVersionOnly`: `dismiss()` → `showsMenuCard == false`. Новая проверка находит `0.6.0` → `true`.

- [ ] **Step 2: Тесты падают**

Run: `swift test --filter SubzeroAppTests.UpdateModelTests`
Expected: ошибки компиляции.

- [ ] **Step 3: Реализовать** `UpdateModel.swift`. Тяжёлые `verify`/`replace` — через `Task.detached` или `nonisolated async`-обёртку, чтобы не держать main actor.

- [ ] **Step 4: Тесты зелёные**

Run: `swift test --filter SubzeroAppTests.UpdateModelTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/Subzero/Updates/UpdateModel.swift Tests/SubzeroAppTests/UpdateModelTests.swift
git commit -m "Add UpdateModel: check, download, verify, gated install with pause handoff"
```

---

### Task 7: App — боковая панель настроек

**Files:**
- Modify: `Sources/Subzero/SettingsView.swift:9-78` (`SettingsView`, `SettingsBanner`)
- Modify: `Sources/Subzero/SubzeroApp.swift` (сцена `Window`, `WindowOpener`)
- Modify: `Sources/Subzero/SnapshotRenderer.swift:199` (размер снимка окна)
- Test: `Tests/SubzeroAppTests/SettingsPageTests.swift`

**Interfaces:**
- Produces:
  - `enum SettingsPage: String, CaseIterable, Identifiable { case apps, allow, behavior, journal, stats, photos }` с `title`, `symbol`, `color`. В задаче 8 добавится `updates`:

| case | title | symbol | color |
|---|---|---|---|
| apps | Программы | `square.stack.3d.up.fill` | `.blue` |
| allow | Разрешено | `globe.europe.africa.fill` | `.teal` |
| behavior | Поведение | `slider.horizontal.3` | `.gray` |
| journal | Журнал | `list.bullet.rectangle.fill` | `.orange` |
| stats | Статистика | `chart.bar.xaxis` | `.purple` |
| photos | Фото | `location.slash.fill` | `.pink` |

  - `@MainActor @Observable final class SettingsNavigation { static let shared: SettingsNavigation; var page: SettingsPage }`. Значение сохраняется в `UserDefaults` под ключом `settingsPage`. Если сохранено неизвестное значение — `.apps`.
  - `WindowOpener.openSettings(page: SettingsPage? = nil)`. Если `page` задан, он выставляется до открытия окна.

Окно:
- `NavigationSplitView`. Боковая панель:
  - `List(selection:)`, `.listStyle(.sidebar)`;
  - строки `Label { Text(title) } icon: { IconTile(symbol:color:) }`;
  - `.navigationSplitViewColumnWidth(210)`.
- Вверху боковой панели заголовок вместо `SettingsBanner`:
  - `SpriteView(…, scale: 2, bob: true)`;
  - `PixelText("SUBZERO", scale: 3, …)`;
  - плашка `engine.statusSummary`, как была в баннере.
- `.toolbar(removing: .sidebarToggle)`. Содержимое страницы: `.frame(minWidth: 540, minHeight: 560)`.
- Сцена: `.windowResizability(.contentMinSize)`, `.defaultSize(width: 860, height: 640)`. Тёмная тема, `Arcade.night` и `tint(Arcade.ice)` сохраняются.

- [ ] **Step 1: Падающий тест** `settingsPageFallsBackToApps`: в `defaults` `settingsPage = "bogus"` → `SettingsNavigation(defaults:).page == .apps`. Значение `"journal"` → `.journal`. Для теста `init(defaults: UserDefaults = .standard)`.

- [ ] **Step 2: Тест падает**

Run: `swift test --filter SubzeroAppTests.SettingsPageTests`
Expected: ошибка компиляции.

- [ ] **Step 3: Реализовать** боковую панель, `SettingsNavigation` и изменения сцены. Удалить `SettingsBanner`.

- [ ] **Step 4: Тест зелёный, сборка и снимки**

Run: `swift test --filter SubzeroAppTests.SettingsPageTests && swift build && .build/debug/Subzero --render-snapshots /tmp/subzero-snap`
Expected:
- PASS;
- `settings-window-dark.png` при 860×640: панель слева, «Программы» выбраны, ничего не обрезано.

Посмотреть снимок глазами.

- [ ] **Step 5: Commit**

```bash
git add Sources/Subzero/SettingsView.swift Sources/Subzero/SubzeroApp.swift Sources/Subzero/SnapshotRenderer.swift Tests/SubzeroAppTests/SettingsPageTests.swift
git commit -m "Move settings navigation to a sidebar and make the window resizable"
```

---

### Task 8: App — интерфейс обновлений и подключение

**Files:**
- Create: `Sources/Subzero/Updates/UpdateTexts.swift`
- Create: `Sources/Subzero/Updates/UpdateCard.swift` (меню)
- Create: `Sources/Subzero/Updates/UpdatesPage.swift` (настройки)
- Modify:
  - `Sources/Subzero/SettingsView.swift` (`SettingsPage.updates`, отметка «●»);
  - `Sources/Subzero/MenuView.swift` (`MenuView(engine:updates:)`, карточка после `SetupHints`, перед `NetworkCard`);
  - `Sources/Subzero/SubzeroApp.swift` (`AppDelegate`, команды, меню Dock);
  - `Sources/Subzero/SnapshotRenderer.swift`.
- Test: `Tests/SubzeroAppTests/UpdateTextsTests.swift`

**Interfaces:**
- Consumes: `UpdateModel` (задача 6), `SettingsPage`, `SettingsNavigation`, `WindowOpener.openSettings(page:)` (задача 7).
- Produces:
  - `extension UpdateBlock { var text: String }`;
  - `func pauseNotice(until: Date) -> String`;
  - `extension UpdateModel.State { var statusText: String }`;
  - `func updateErrorText(_ error: Error) -> String`;
  - `SettingsPage.updates` (title «Обновления», symbol `arrow.down.circle.fill`, color `.green`).

Тексты (ровно так):

| Где | Текст |
|---|---|
| `.notDeveloperID` | `Это сборка для разработки — обновляется только подписанная версия.` |
| `.notInstalled` | `Subzero запущен не из папки «Программы» (из загрузок или с образа диска). Перенесите его в «Программы» и запустите снова.` |
| `.notWritable(folder)` | `Нет прав на запись в папку «\(folder)». Скачайте обновление со страницы релиза.` |
| `.frozen` | `Нельзя обновиться, пока программы заморожены: перезапуск разморозит их.` |
| пауза до времени | `Пауза сохранится и после обновления — до \(HH:mm).` |
| бессрочная пауза | `Пауза сохранится и после обновления — без срока.` |
| `.available` | `Доступна версия \(v)` |
| `.downloading` | `Скачиваю… \(Int(p*100))%` |
| `.verifying` | `Проверяю…` |
| `.ready` (заблокировано) | `Скачано и проверено — поставлю по кнопке, когда можно` |
| `.installing` | `Перезапускаю…` |
| `.upToDate` | `Установлена последняя версия` |
| `.checking` | `Проверяю обновления…` |
| `.failed(msg)` | `Не удалось: \(msg)` |
| ошибки (`updateErrorText`) | sha256 → `архив повреждён`; подпись → `подпись не совпадает с установленной версией`; версия/bundle id/содержимое → `в архиве не та версия Subzero`; `.rateLimited` → `GitHub временно ограничил запросы, попробуйте позже`; прочее сетевое → `нет связи с GitHub` |
| кнопки | `Обновить`, `Обновить и перезапустить`, `Проверить сейчас`, `Открыть страницу релиза` |
| ✕ на карточке, help | `Скрыть до следующей версии` |
| меню приложения и Dock | `Проверить обновления…` |
| переключатель | `Проверять обновления автоматически` |
| подпись раздела | `Раз в сутки Subzero спрашивает у api.github.com, вышла ли новая версия. Кроме номера версии, ничего не передаётся. Обновление ставится только по кнопке и только если подписано тем же разработчиком.` |
| заголовок описания | `Что нового` |
| версия | `Subzero \(CFBundleShortVersionString) (\(CFBundleVersion))` |
| последняя проверка | `Последняя проверка: \(относительное время)` |

Подключение в `AppDelegate`:
1. `let updates: UpdateModel`, создаётся с реальными `ReleaseFeed`, `UpdateDownloader`, `UpdateVerifier` и `BundleInstaller`.
   - `requirement` = `"(\(CodeIdentity.runningRequirement() ?? "never")) and notarized"`.
   - `isFrozen` = правило `.frozen` из Global Constraints.
   - `pausedUntil` = `engine.pausedUntil`, если `engine.phase` — `.paused`.
   - `terminate` = `NSApp.terminate(nil)`.
2. `applicationDidFinishLaunching`, **до** `engine.start()`:
   - `UpdateFiles.removeStale()`;
   - если `UpdateModel.takePauseHandoff(from: .standard, now: Date())` вернул дату — `engine.pause(until:)`.
3. После `engine.start()` — `updates.startSchedule()`.
4. Команды:
   - `CommandGroup(after: .appInfo) { Button("Проверить обновления…") }` открывает настройки на `.updates` и вызывает `check(userInitiated: true)`;
   - тот же пункт в `applicationDockMenu`.

Карточка в меню:
- видна при `updates.showsMenuCard`;
- `Card(tint: .green)`;
- заголовок — `statusText`;
- если есть, строка `block?.text` и строка паузы;
- кнопка `PillButtonStyle(color: Palette.running)`:
  - «Обновить»; в `.ready` — «Обновить и перезапустить»;
  - неактивна при `block == .frozen` или `isBusy`;
  - при постоянном блоке вместо неё «Открыть страницу релиза»;
- `IconButton("xmark")` → `dismiss()`;
- `ProgressView(value:)` при скачивании.

Раздел настроек — `Form`, `.formStyle(.grouped)`:
- секция версии и статуса с кнопками;
- секция «Что нового» с `AttributedString(markdown:, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))`;
- секция с переключателем и подписью.

- [ ] **Step 1: Падающие тесты текстов** (`UpdateTextsTests.swift`): каждая строка таблицы для `UpdateBlock`, `pauseNotice(until: .distantFuture)`, `pauseNotice` для 14:05 (локаль `ru_RU`, формат `HH:mm`), `.downloading(…, progress: 0.426).statusText == "Скачиваю… 42%"`, сопоставление ошибок `updateErrorText`.

- [ ] **Step 2: Тесты падают**

Run: `swift test --filter SubzeroAppTests.UpdateTextsTests`
Expected: ошибка компиляции.

- [ ] **Step 3: Реализовать** тексты, карточку, раздел, подключение и сценарии `SnapshotRenderer`:
  - `menu-update-available`;
  - `menu-update-frozen` (блок `.frozen`);
  - `menu-update-paused` (строка паузы);
  - `settings-updates` (с описанием изменений).

  Для снимков — фейки протоколов из `#if DEBUG`.

- [ ] **Step 4: Тесты, сборка, снимки**

Run: `swift test && swift build && .build/debug/Subzero --render-snapshots /tmp/subzero-snap`
Expected: PASS; четыре новых PNG. Посмотреть их глазами: ничего не обрезано, кнопка неактивна на `menu-update-frozen`.

- [ ] **Step 5: Commit**

```bash
git add Sources/Subzero/Updates Sources/Subzero/SettingsView.swift Sources/Subzero/MenuView.swift Sources/Subzero/SubzeroApp.swift Sources/Subzero/SnapshotRenderer.swift Tests/SubzeroAppTests/UpdateTextsTests.swift
git commit -m "Add update card, Updates settings page and app/Dock menu commands"
```

---

### Task 9: Релиз — DMG, README, заметка про `auto_updates`

**Files:**
- Modify: `Scripts/release.sh` (после `make_zip` и нотаризации zip; итоговая подсказка)
- Modify: `README.md` (установка, обновления)
- Modify: память `/Users/klyuzhev.igor/.claude/projects/-Users-klyuzhev-igor-Documents-Personal-Projects-SubZero/memory/release-process.md`

Изменения в `release.sh`:
- Функция `make_dmg`:
  1. папка `$DIST/dmg-root` с копией застейпленного `Subzero.app` (`ditto`) и ссылкой `Applications -> /Applications`;
  2. `hdiutil create -volname "Subzero" -srcfolder "$DIST/dmg-root" -ov -format UDZO "$DIST/Subzero-$VERSION.dmg"`;
  3. при `SIGNED=1` — `codesign --sign "$APP_IDENTITY" --timestamp` на DMG;
  4. при `NOTARY_PROFILE` — `notarytool submit --wait`, `stapler staple`, `spctl --assess --type open --context context:primary-signature`.
- Вызывается после финального `make_zip`.
- В сводке строка `DMG:`.
- В подсказке `gh release create ${TAG} "${ZIP}" "${DMG}" …`. При `--publish` прикладываются оба файла.
- Cask и updater по-прежнему ссылаются на zip.

- [ ] **Step 1: Прогон без подписи**

Run: `Scripts/release.sh 0.0.1`
Expected: в `dist/` лежат `Subzero-0.0.1.zip` и `Subzero-0.0.1.dmg`. `hdiutil attach -nobrowse -readonly dist/Subzero-0.0.1.dmg` показывает `Subzero.app` и `Applications`. После проверки отмонтировать (`hdiutil detach`).

- [ ] **Step 2: README.** Добавить:
  - в установке — ссылку «скачать DMG» на `https://github.com/Igor-bite/subzero/releases/latest`;
  - раздел «Обновления» по тексту подписи из задачи 8: когда проверяет, что передаёт, что делает при заморозке и паузе, что делать при запуске не из «Программ».
  - Пользователям brew: обычный `brew upgrade` продолжает работать.

- [ ] **Step 3: Память.** В `release-process.md` добавить шаг: «В релизе после первого с встроенным обновлением добавить `auto_updates true` в `Packaging/cask.rb.template` и в cask tap; прикладывать к релизу и zip, и DMG».

- [ ] **Step 4: Commit**

```bash
git add Scripts/release.sh README.md
git commit -m "Ship a notarized DMG alongside the zip and document in-app updates"
```

---

### Task 10: Сквозная проверка на настоящем релизе

Ничего не коммитит. Нужно согласие пользователя: на время проверки рабочий Subzero из `/Applications` придётся закрыть. Только один экземпляр может работать, а при закрытии он размораживает программы.

- [ ] **Step 1:** `swift test` и `node --test Safari/Tests/*.test.cjs`. Ожидается: всё зелёное.
- [ ] **Step 2:** Собрать «старую» подписанную версию в отдельную папку:

  ```bash
  MARKETING_VERSION=0.4.9 APP_IDENTITY="<Developer ID Application из keychain>" Scripts/package_app.sh release
  mkdir -p ~/SubzeroUpdateTest
  ditto Subzero.app ~/SubzeroUpdateTest/Subzero.app
  ```

  Нотаризация не нужна: проверяется подпись *новой* сборки (v0.5.0, она нотаризована).
- [ ] **Step 3:** С разрешения пользователя закрыть Subzero из `/Applications`. Запустить `~/SubzeroUpdateTest/Subzero.app`. Ожидается: через ~10 с в меню карточка «Доступна версия 0.5.0».
- [ ] **Step 4:** Заморозить любую программу вручную. Ожидается: кнопка неактивна, текст `.frozen`. Разморозить, поставить паузу на 15 минут. Ожидается: строка паузы.
- [ ] **Step 5:** «Обновить». Ожидается:
  - перезапуск;
  - `defaults read ~/SubzeroUpdateTest/Subzero.app/Contents/Info.plist CFBundleShortVersionString` → `0.5.0`;
  - `codesign --verify --deep --strict ~/SubzeroUpdateTest/Subzero.app` проходит.

  v0.5.0 не умеет восстанавливать паузу — это проверено тестами задач 2 и 6, а здесь только смотрим, что перезапуск и замена прошли.
- [ ] **Step 6:** Убрать `~/SubzeroUpdateTest`, снова запустить `/Applications/Subzero.app`.
