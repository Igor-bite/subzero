# Фото без GPS — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** вкладка «Фото» в настройках Subzero: показывает, есть ли в фото координаты, и сохраняет проверенные копии без GPS для файлов и папок.

**Architecture:** свой побайтовый чистильщик (`SubzeroCore/PhotoGPS`, чистые функции над байтами) затирает GPS в EXIF/TIFF и XMP прямо на месте. ImageIO-маршрут (`SubzeroSystem/PhotoGPS`) переписывает метаданные без GPS для JPEG, HEIC, TIFF и PSD. Каждая копия перепроверяется через ImageIO и свой детектор; при провале ImageIO-маршрута срабатывает запасной путь. Вкладка — SwiftUI с моделью `@MainActor @Observable`, тяжёлая работа вне main actor.

**Tech Stack:** Swift 6.2 (swift-tools 6.2, toolchain 6.4), macOS 15+, SwiftUI, ImageIO, Compression (Brotli), Swift Testing.

**Spec:** `docs/superpowers/specs/2026-11-30-photo-gps-strip-design.md`. Читать вместе с планом: план ссылается на разделы спеки и не повторяет их.

## Global Constraints

- Оригиналы никогда не изменяются: ни байты, ни дата модификации. Запись только в новые файлы, без перезаписи существующих (`renamex_np(..., RENAME_EXCL)`).
- Перекодирования нет: свой чистильщик не сдвигает байты, кроме двух случаев — CRC у PNG (длина та же) и замены `brob` на несжатый бокс в JPEG XL.
- Перепроверку копии нельзя отключить. Копия с найденными координатами не сохраняется.
- `SubzeroCore` не трогает файловую систему. Из Apple-фреймворков, кроме Foundation, допускается только `Compression`.
- Суффикс копии — ` (без GPS)` (с пробелом перед скобкой): `IMG_1234 (без GPS).HEIC`, папка `Отпуск (без GPS)`. Конфликт имён решается добавлением ` 2`, ` 3`, …
- Маршруты: ImageIO — `public.jpeg`, `public.heic`, `public.heif`, `public.tiff` (у этих есть запасной путь), `com.adobe.photoshop-image` (без запасного пути). Свой чистильщик — `public.png`, `org.webmproject.webp`, `public.avif`, `public.jpeg-xl`, `com.compuserve.gif`, `public.mpo-image` и любой тип, соответствующий `UTType.rawImage`, если `GPSScrubber.container(of:) != nil`. Всё прочее — «не поддерживается».
- GPS-тег по имени: локальное имя без учёта регистра начинается с `gps` или равно `latitude`/`longitude`.
- Тексты интерфейса на русском, ровно как в задаче 8.
- `GuardEngine`, журнал и статистика не меняются.
- Работа в ветке `feature/photo-gps`. Коммит в конце каждой задачи.

## Review Focus

1. **Реальные HEIC и JPEG с iPhone (HDR gain map, глубина Portrait):** ImageIO может молча потерять вспомогательные данные. Ожидается: потеря замечена и сработал запасной путь, а не сохранена урезанная копия. Тест: `cleanKeepsHEICDisparity` (задача 6) и ручная проверка (задача 9).
2. **Big-endian EXIF (`MM`) — RAW Canon и Nikon, многие JPEG:** ожидается та же очистка, что для `II`. Тест: `wipesBigEndianGPS` (задача 1).
3. **Обрезанные и битые файлы, циклические IFD, смещения за границей:** ожидается ошибка в строке файла, а не падение и не зависание. Тесты: `rejectsCyclicIFD`, `rejectsOutOfBoundsGPSValue` (задача 1), `truncatedPNGIsMalformed` (задача 3), `cleanFailsOnTruncatedJPEG` (задача 6).
4. **RAW, который ImageIO по содержимому называет `public.tiff`:** ожидается маршрут «свой чистильщик», а не перезапись в TIFF через ImageIO. Тест: `rawExtensionRoutesToScrubber` (задача 5).
5. **Пересекающийся выбор, скрытые файлы, пакеты, кириллица и конфликты имён:** файл внутри выбранной папки учитывается один раз, `.DS_Store` и `.photoslibrary` пропускаются, существующая копия не перезаписывается. Тесты: `itemsDedupeFileInsideSelectedFolder`, `itemsSkipHiddenAndPackages`, `copyURLAvoidsCollisions`, `writeFailsInReadOnlyFolder` (задача 7).

---

### Task 1: Байтовые помощники и чистка GPS в TIFF

**Files:**
- Create: `Sources/SubzeroCore/PhotoGPS/Bytes.swift`
- Create: `Sources/SubzeroCore/PhotoGPS/TIFFGPS.swift`
- Create: `Tests/SubzeroCoreTests/PhotoFixtures.swift`
- Test: `Tests/SubzeroCoreTests/TIFFGPSTests.swift`

**Interfaces:**
- Produces (internal, тесты через `@testable import SubzeroCore`):
  - `struct ByteOrder { static let little, big }` и в `Bytes.swift` методы на `[UInt8]`: `func u16(at: Int, _ o: ByteOrder) throws -> UInt16`, `u32(at:_:)`, `u32BE(at:)`, `u64BE(at:)`, `mutating func setU16(_:at:_:)`, `setU32(_:at:_:)`, `mutating func zero(_ range: Range<Int>) throws`. За границей — `GPSScrubError.malformed("…")`.
  - `public enum GPSScrubError: Error, Equatable, Sendable { case unsupported; case malformed(String); case compressedMetadata }` — объявить здесь, это публичный API задачи 3.
  - `enum TIFFGPS { static func wipe(_ bytes: inout [UInt8], tiff start: Int, end: Int, ifd0IsGPS: Bool = false) throws -> [Int] }` — возвращает абсолютные смещения затёртых GPS IFD (пусто, если GPS нет или GPS IFD уже пуст). Принимает магию `II*\0`, `MM\0*`, `IIRO`, `IIRS`, `MMOR`, `IIU\0`. BigTIFF (магия 43) → `.unsupported`.
  - Фикстуры (`enum Fix` в `PhotoFixtures.swift`, используются и задачами 2–4): `static func tiff(bigEndian: Bool = false, magic: UInt16 = 42, gps: Bool = true, nextIFDLoopsToSelf: Bool = false) -> [UInt8]`. Раскладка: заголовок; IFD0 со смещения 8 с записями `0x0110 Model ASCII "Cam\0"` (inline) и `0x8825 LONG → GPS IFD`; GPS IFD с `1 LatRef "N\0"`, `2 Lat RATIONAL×3` (вне записи), `3 LonRef "E\0"`, `4 Lon RATIONAL×3` (вне записи); затем 48 байт рационалей. `static let modelOffset: Int` — где лежит `"Cam"`.

Алгоритм — спека, раздел «Свой чистильщик», п. 1. Обход: цепочка IFD0 → next (не больше 16, множество посещённых смещений, повтор → `.malformed`), в каждом IFD также SubIFDs `0x014A` (тип LONG или IFD, на один уровень). Размеры типов: 1, 2, 6, 7 → 1; 3, 8 → 2; 4, 9, 11, 13 → 4; 5, 10, 12 → 8; неизвестный тип → `.malformed`. Внешнее значение (размер > 4) зануляется; затем зануляются счётчик, записи и next-указатель GPS IFD. Указатель `0x8825` остаётся.

- [ ] **Step 1: Создать ветку**

Run: `git switch -c feature/photo-gps`
Expected: `Switched to a new branch 'feature/photo-gps'`

- [ ] **Step 2: Написать падающие тесты**

```swift
@Test func wipesLittleEndianGPS() throws {
    var b = Fix.tiff()
    let before = b
    let wiped = try TIFFGPS.wipe(&b, tiff: 0, end: b.count)
    #expect(wiped.count == 1)
    #expect(b.count == before.count)
    #expect(Array(b[Fix.modelOffset..<Fix.modelOffset + 3]) == Array("Cam".utf8))
    #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)   // second pass finds nothing
}
@Test func wipesBigEndianGPS()            // Fix.tiff(bigEndian: true): wiped.count == 1, second pass empty
@Test func acceptsRawMagics()             // magic 0x4F52 (ORF), 0x0055 (RW2): wiped.count == 1
@Test func noGPSReturnsEmptyAndLeavesBytes() // Fix.tiff(gps: false): wiped.isEmpty, b == before
@Test func rejectsCyclicIFD()             // nextIFDLoopsToSelf: #expect(throws: GPSScrubError.self)
@Test func rejectsOutOfBoundsGPSValue()   // GPS Lat value offset patched to 0xFFFF_FF00: throws .malformed
@Test func wipesIFD0WhenItIsGPS()         // ifd0IsGPS: true on a TIFF whose IFD0 holds GPS tags: wiped == [8]
@Test func rejectsBigTIFF()               // magic 43: throws .unsupported
```

- [ ] **Step 3: Запустить — убедиться, что падают**

Run: `swift test --filter TIFFGPSTests`
Expected: ошибка компиляции «cannot find 'TIFFGPS' in scope».

- [ ] **Step 4: Реализовать `Bytes.swift` и `TIFFGPS.wipe`** по интерфейсу выше.

- [ ] **Step 5: Запустить тесты**

Run: `swift test --filter TIFFGPSTests`
Expected: все 8 PASS.

- [ ] **Step 6: Коммит**

```bash
git add Sources/SubzeroCore/PhotoGPS Tests/SubzeroCoreTests/PhotoFixtures.swift Tests/SubzeroCoreTests/TIFFGPSTests.swift
git commit -m "Add in-place GPS IFD wiper for TIFF structures"
```

### Task 2: Чистка GPS в XMP

**Files:**
- Create: `Sources/SubzeroCore/PhotoGPS/XMPGPS.swift`
- Modify: `Tests/SubzeroCoreTests/PhotoFixtures.swift` (добавить `Fix.xmp`)
- Test: `Tests/SubzeroCoreTests/XMPGPSTests.swift`

**Interfaces:**
- Produces: `enum XMPGPS { static func wipe(_ bytes: inout [UInt8], in range: Range<Int>) -> [Int] }` — находит в `range` все несжатые пакеты от `<x:xmpmeta` / `<x:xapmeta` до соответствующего закрывающего тега и затирает пробелами (0x20) GPS-свойства. Возвращает абсолютные смещения начала каждого затёртого свойства. Не бросает: битый или незакрытый пакет пропускается.
- Produces (public): `public enum GPSTagName { public static func matches(_ localName: some StringProtocol) -> Bool }` — правило из Global Constraints. Его используют `XMPGPS` и задача 5; второй копии правила быть не должно.
- `Fix.xmp: String` — пакет с атрибутом `exif:GPSLatitude="55,45.348N"`, элементом `<exif:GPSLongitude>37,37.038E</exif:GPSLongitude>`, атрибутом `drone-dji:GpsLatitude="+55.7558"`, самозакрывающимся `<exif:GPSVersionID/>`, элементом с атрибутами `<exif:GPSAltitude rdf:datatype="x">150/1</exif:GPSAltitude>` и не-GPS `dc:title`/`xmp:CreateDate`.

Затирается атрибут целиком (`имя="значение"` или `'значение'`) и элемент целиком — от `<` открывающего до `>` закрывающего тега, включая вложенное.

- [ ] **Step 1: Написать падающие тесты**

```swift
@Test func wipesAttributeAndElementGPS() {
    var b = Array(Fix.xmp.utf8); let n = b.count
    let wiped = XMPGPS.wipe(&b, in: 0..<n)
    let text = String(decoding: b, as: UTF8.self)
    #expect(wiped.count == 5)
    #expect(b.count == n)
    #expect(!text.localizedCaseInsensitiveContains("gps"))
    #expect(text.contains("xmp:CreateDate") && text.contains("dc:title"))
    #expect(XMPGPS.wipe(&b, in: 0..<n).isEmpty)
}
@Test func gpsNameRule()   // GPSTagName.matches: "GPSLatitude", "GpsLongitude", "Latitude" → true; "GPano", "CreateDate", "Make" → false
@Test func findsPacketInsideLargerBuffer()   // 100 bytes of 0xAB + Fix.xmp + 100 bytes: wiped.count == 5, padding untouched
@Test func ignoresUnterminatedPacket()       // "<x:xmpmeta ... exif:GPSLatitude=\"1\"" without closing tag: wiped.isEmpty, bytes unchanged
```

- [ ] **Step 2: Запустить — убедиться, что падают**

Run: `swift test --filter XMPGPSTests`
Expected: ошибка компиляции «cannot find 'XMPGPS' in scope».

- [ ] **Step 3: Реализовать `XMPGPS`.**

- [ ] **Step 4: Запустить тесты**

Run: `swift test --filter XMPGPSTests`
Expected: 4 PASS.

- [ ] **Step 5: Коммит**

```bash
git add Sources/SubzeroCore/PhotoGPS/XMPGPS.swift Tests/SubzeroCoreTests
git commit -m "Blank GPS properties in uncompressed XMP packets"
```

### Task 3: Публичный `GPSScrubber`, JPEG, PNG, WebP, GIF, TIFF/RAW, RAF

**Files:**
- Create: `Sources/SubzeroCore/PhotoGPS/GPSScrubber.swift`
- Create: `Sources/SubzeroCore/PhotoGPS/EmbeddedExif.swift`
- Create: `Sources/SubzeroCore/PhotoGPS/PNGChunks.swift`
- Create: `Sources/SubzeroCore/PhotoGPS/WebPChunks.swift`
- Modify: `Tests/SubzeroCoreTests/PhotoFixtures.swift` (добавить `jpeg`, `png`, `webp`, `gif`)
- Test: `Tests/SubzeroCoreTests/GPSScrubberTests.swift`

**Interfaces:**
- Consumes: `TIFFGPS.wipe`, `XMPGPS.wipe`, `GPSScrubError` (задачи 1–2).
- Produces (public, используется задачами 5–6):

```swift
public struct GPSFinding: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case exif, xmp }
    public let kind: Kind
    public let offset: Int
}
public struct GPSScrubResult: Equatable, Sendable {
    public let data: Data
    public let findings: [GPSFinding]   // empty → data == input
}
public enum PhotoContainer: Equatable, Sendable { case jpeg, png, webp, gif, tiff, raf, isobmff, jxlContainer, jxlCodestream }
public enum GPSScrubber {
    public static func container(of data: Data) -> PhotoContainer?
    public static func scrub(_ data: Data) throws -> GPSScrubResult      // throws GPSScrubError
    public static func detect(_ data: Data) throws -> [GPSFinding]       // == scrub(data).findings
}
```

- Internal: `enum EmbeddedExif { static func wipeAll(_ bytes: inout [UInt8]) -> [Int] }` — проход 2 из спеки. Ошибки разбора внутри найденного блока проглатываются (возможна ложная сигнатура; промах поймает перепроверка). `enum PNGChunks { static func scrub(_ bytes: inout [UInt8]) throws -> [GPSFinding]; static func crc32<C: Collection>(_ bytes: C) -> UInt32 where C.Element == UInt8 }`. `enum WebPChunks { static func scrub(_ bytes: inout [UInt8]) throws -> [GPSFinding] }`.
- Сигнатуры для `container(of:)`: `FF D8 FF` → jpeg; `89 50 4E 47 0D 0A 1A 0A` → png; `RIFF????WEBP` → webp; `GIF87a`/`GIF89a` → gif; TIFF-магии из задачи 1 → tiff; `FUJIFILMCCD-RAW` → raf; байты 4..<8 == `ftyp` → isobmff; `00 00 00 0C 4A 58 4C 20 0D 0A 87 0A` → jxlContainer; `FF 0A` → jxlCodestream; иначе nil.
- Разбор по контейнерам — спека, п. 4. В этой задаче: jpeg (EmbeddedExif + XMP), png (`eXIf` → TIFF, `iTXt` с ключом `XML:com.adobe.xmp` без сжатия → XMP, CRC изменённых чанков пересчитывается; сжатые чанки не трогаются и не бросают), webp (`EXIF` с префиксом `Exif\0\0` или без, `XMP ` → XMP), gif (XMP), tiff (TIFFGPS на весь файл; его ошибки пробрасываются; затем EmbeddedExif и XMP), raf (EmbeddedExif и XMP). `isobmff`, `jxlContainer` пока → `throw .unsupported` (задача 4), `jxlCodestream` → пустые находки. nil → `.unsupported`.

- [ ] **Step 1: Написать падающие тесты**

```swift
@Test func sniffsContainers()   // container(of:) for each Fix.* builder and for "hello" → nil
@Test func scrubsJPEGExifAndXMP() throws {
    let src = Data(Fix.jpeg(exif: Fix.tiff(), xmp: Fix.xmp))
    let r = try GPSScrubber.scrub(src)
    #expect(r.findings.filter { $0.kind == .exif }.count == 1)
    #expect(r.findings.filter { $0.kind == .xmp }.count == 5)
    #expect(r.data.count == src.count)
    #expect(try GPSScrubber.detect(r.data).isEmpty)
}
@Test func scrubsPNGAndFixesCRC()      // Fix.png(exif:xmp:): findings 6; every chunk CRC in result == PNGChunks.crc32(type+data)
@Test func truncatedPNGIsMalformed()   // Fix.png(...) dropping last 20 bytes: #expect(throws: GPSScrubError.self)
@Test func scrubsWebPWithAndWithoutExifPrefix()  // both variants: exif finding 1, detect(result) empty, same length
@Test func scrubsTIFFBasedRaw()        // Data(Fix.tiff(bigEndian: true)): findings 1
@Test func scrubsEmbeddedPreviewExif() // Fix.tiff() + appended Fix.jpeg(exif: Fix.tiff(), xmp: nil): findings.count == 2
@Test func cleanFileIsUnchanged()      // Fix.jpeg(exif: Fix.tiff(gps: false), xmp: nil): findings empty, data == input
@Test func unknownDataIsUnsupported()  // Data("hello".utf8): throws .unsupported
```

- [ ] **Step 2: Запустить — убедиться, что падают**

Run: `swift test --filter GPSScrubberTests`
Expected: ошибка компиляции «cannot find 'GPSScrubber' in scope».

- [ ] **Step 3: Реализовать `GPSScrubber`, `EmbeddedExif`, `PNGChunks`, `WebPChunks`.**

- [ ] **Step 4: Запустить тесты Core целиком**

Run: `swift test --filter SubzeroCoreTests`
Expected: всё PASS, включая старые тесты.

- [ ] **Step 5: Коммит**

```bash
git add Sources/SubzeroCore/PhotoGPS Tests/SubzeroCoreTests
git commit -m "Add GPSScrubber for JPEG, PNG, WebP, GIF, TIFF-based RAW and RAF"
```

### Task 4: ISOBMFF (AVIF/HEIF, CR3) и JPEG XL

**Files:**
- Create: `Sources/SubzeroCore/PhotoGPS/ISOBMFF.swift`
- Create: `Sources/SubzeroCore/PhotoGPS/JXLBoxes.swift`
- Modify: `Sources/SubzeroCore/PhotoGPS/GPSScrubber.swift` (ветки `isobmff`, `jxlContainer`)
- Modify: `Tests/SubzeroCoreTests/PhotoFixtures.swift` (добавить `heif`, `cr3`, `jxl`)
- Test: `Tests/SubzeroCoreTests/ISOBMFFTests.swift`

**Interfaces:**
- Consumes: `TIFFGPS.wipe`, `XMPGPS.wipe`, `GPSFinding`.
- Produces (internal): `enum ISOBMFF { struct Box { let type: String; let start: Int; let payload: Int; let end: Int }; static func boxes(_ b: [UInt8], in range: Range<Int>) throws -> [Box]; static func scrubHEIF(_ b: inout [UInt8]) throws -> [GPSFinding]; static func scrubCR3(_ b: inout [UInt8]) throws -> [GPSFinding] }`; `enum JXLBoxes { static func scrub(_ b: [UInt8]) throws -> (bytes: [UInt8], findings: [GPSFinding]) }`.
- Размер бокса: `u32BE`; 1 → `u64BE` после типа; 0 → до конца диапазона. `ftyp` major brand `crx ` → CR3, иначе HEIF/AVIF.
- HEIF: `meta` (FullBox, 4 байта version/flags) → `iinf` (v0: count u16, иначе u32; `infe` v2: item_ID u16, v3: u32; затем protection u16 и item_type) → ID элементов `Exif`; `iloc` (offset_size, length_size, base_offset_size, index_size по 4 бита; item_count u16 при v<2, иначе u32; при v1/v2 — construction_method в младших 4 битах u16; data_reference_index u16; base_offset; extent_count u16; экстенты: index (если v1/v2 и index_size > 0), offset, length). construction_method 0 — смещение в файле, 1 — от начала полезной нагрузки `idat`. Больше одного экстента у Exif → `.unsupported`. Полезная нагрузка Exif: `u32BE` смещение TIFF-заголовка, затем TIFF → `TIFFGPS.wipe`.
- CR3: `moov` → `uuid` с usertype `85c0b687-820f-11e0-8111-f4ce462b6a48` (дочерние боксы после 16 байт usertype) → `CMT4` → `TIFFGPS.wipe(ifd0IsGPS: true)`.
- JXL: верхнеуровневые боксы. `Exif` → `u32BE` смещение + TIFF → wipe на месте. `brob`: первые 4 байта — внутренний тип; для `Exif` и `xml ` распаковать Brotli (`compression_stream` с `COMPRESSION_BROTLI`, буфер растёт), почистить; если нашлось — заменить весь бокс на `size(8 + n) | внутренний тип | распакованное`; если нет — бокс не трогать. Ошибка распаковки → `.compressedMetadata`. Остальные боксы копируются как есть.
- Фикстуры: `Fix.heif(exif: [UInt8], inIdat: Bool, ilocVersion: UInt8) -> [UInt8]` (ftyp `avif` + meta(hdlr `pict`, iinf(infe v2 'Exif'), iloc, [idat]) + mdat); `Fix.cr3(gpsIFD: [UInt8]) -> [UInt8]`; `Fix.jxl(exif: [UInt8], brotli: Bool) -> [UInt8]` (для `brotli: true` полезная нагрузка кодируется `compression_encode_buffer(..., COMPRESSION_BROTLI)` — кодирование на этой системе работает).

- [ ] **Step 1: Написать падающие тесты**

```swift
@Test func scrubsHEIFExifInMdat()       // Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 0): findings 1, same length, detect(result) empty
@Test func scrubsHEIFExifInIdatV1()     // inIdat: true, ilocVersion: 1: findings 1
@Test func scrubsCR3CMT4()              // Fix.cr3(gpsIFD:): findings 1
@Test func scrubsJXLPlainExif()         // Fix.jxl(exif: Fix.tiff(), brotli: false): findings 1, same length
@Test func scrubsJXLBrotliExif() throws {
    let r = try GPSScrubber.scrub(Data(Fix.jxl(exif: Fix.tiff(), brotli: true)))
    #expect(r.findings.count == 1)
    #expect(try GPSScrubber.detect(r.data).isEmpty)
    #expect(r.data.range(of: Data("brob".utf8)) == nil)   // replaced by plain Exif box
}
@Test func jxlBrokenBrotliIsCompressedMetadata()  // brob payload of garbage: throws .compressedMetadata
@Test func truncatedBoxIsMalformed()              // heif with meta size beyond file end: throws .malformed
```

- [ ] **Step 2: Запустить — убедиться, что падают**

Run: `swift test --filter ISOBMFFTests`
Expected: ошибка компиляции или `.unsupported` от заглушек задачи 3.

- [ ] **Step 3: Реализовать `ISOBMFF`, `JXLBoxes`, подключить в `GPSScrubber.scrub`** (после разбора контейнера — XMP-проход по всему файлу, как у остальных).

- [ ] **Step 4: Запустить тесты Core**

Run: `swift test --filter SubzeroCoreTests`
Expected: всё PASS.

- [ ] **Step 5: Коммит**

```bash
git add Sources/SubzeroCore/PhotoGPS Tests/SubzeroCoreTests
git commit -m "Scrub GPS from HEIF/AVIF, CR3 and JPEG XL containers"
```

### Task 5: Чтение через ImageIO, маршрутизация, ImageIO-маршрут

**Files:**
- Create: `Sources/SubzeroSystem/PhotoGPS/PhotoInspector.swift`
- Create: `Sources/SubzeroSystem/PhotoGPS/PhotoRouting.swift`
- Create: `Sources/SubzeroSystem/PhotoGPS/ImageIOGPSRemover.swift`
- Create: `Tests/SubzeroSystemTests/PhotoSamples.swift`
- Test: `Tests/SubzeroSystemTests/PhotoInspectorTests.swift`

**Interfaces:**
- Consumes: `GPSScrubber.container(of:)`, `GPSTagName.matches`. Тесты задач 5–6 используют `@testable import SubzeroSystem` (для internal `ImageIOGPSRemover`).
- Produces (public):

```swift
public struct PhotoCoordinate: Equatable, Sendable { public let latitude: Double; public let longitude: Double }
public struct PhotoInfo: Equatable, Sendable {
    public let typeIdentifier: String
    public let imageCount: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let hasGPS: Bool                 // any index: {GPS} dictionary or a GPS-named metadata tag
    public let coordinate: PhotoCoordinate? // first index with latitude and longitude; S and W negative
    public let auxiliaryTypes: Set<String>  // index 0: depth, disparity, portrait matte, HDR gain map, ISO gain map
    public let metadataPaths: Set<String>   // index 0: CGImageMetadata tag paths, GPS-named excluded
    public let propertyGroups: Set<String>  // index 0: top-level property keys except "{GPS}"
}
public enum PhotoInspector {
    public static func inspect(_ data: Data, fileExtension: String?) -> PhotoInfo?   // nil = ImageIO can't open
}
public enum PhotoRoute: Equatable, Sendable { case imageIO(fallback: Bool), scrubber, unsupported }
public enum PhotoRouting {
    public static func route(typeIdentifier: String, fileExtension: String?, data: Data) -> PhotoRoute
}
```

- Internal: `enum ImageIOGPSRemover { static func strip(_ data: Data, typeIdentifier: String) throws -> Data }`.
- `inspect` передаёт `kCGImageSourceTypeIdentifierHint` из `UTType(filenameExtension:)`. `route`: если расширение соответствует `UTType.rawImage` → `.scrubber` при `container != nil`, иначе `.unsupported` — **до** проверки `typeIdentifier`. Остальное — по таблице Global Constraints.
- `strip` — вариант из recon (спека, таблица): `CGImageMetadataCreateMutableCopy`, удалить все теги с GPS-именем (`CGImageMetadataEnumerateTagsUsingBlock` с `kCGImageMetadataEnumerateRecursively`, затем `CGImageMetadataRemoveTagWithPath`), `CGImageDestinationCopyImageSource` в `CFMutableData` с `kCGImageDestinationMetadata` и `kCGImageDestinationMergeMetadata: false`. `kCGImageMetadataShouldExcludeGPS` **не использовать**.
- `PhotoSamples.make(_ type: UTType, gps: Bool = true, disparity: Bool = false) -> Data` — картинка 64×48 через ImageIO с `{GPS}` (55.7558 N, 37.6173 E, высота 150) и `{Exif}` (`UserComment "hello"`, `DateTimeOriginal "2026:01:02 03:04:05"`); при `disparity` — вспомогательные данные `kCGImageAuxiliaryDataTypeDisparity` 16×12, `kCVPixelFormatType_DisparityFloat16` (рабочий код — recon-скрипт `aux.swift`, логику повторить).

- [ ] **Step 1: Написать падающие тесты**

```swift
@Test func inspectReadsCoordinates() throws {
    let info = try #require(PhotoInspector.inspect(PhotoSamples.make(.jpeg), fileExtension: "jpg"))
    #expect(info.hasGPS)
    #expect(abs(info.coordinate!.latitude - 55.7558) < 1e-4 && abs(info.coordinate!.longitude - 37.6173) < 1e-4)
}
@Test func inspectWithoutGPS()             // make(.png, gps: false): hasGPS false, coordinate nil
@Test func inspectNonImageIsNil()          // Data("hello".utf8): nil
@Test func routesByType()                  // jpeg/heic/tiff → .imageIO(fallback: true); psd → .imageIO(fallback: false); png/avif/gif → .scrubber; "com.microsoft.bmp" → .unsupported
@Test func rawExtensionRoutesToScrubber()  // TIFF bytes with fileExtension "nef" and typeIdentifier "public.tiff" → .scrubber
@Test func stripRemovesGPSKeepsExif()      // for .jpeg, .heic, .tiff, PSD: strip → inspect: hasGPS false, metadataPaths ⊇ original.metadataPaths, imageCount equal
```

- [ ] **Step 2: Запустить — убедиться, что падают**

Run: `swift test --filter PhotoInspectorTests`
Expected: ошибка компиляции «cannot find 'PhotoInspector' in scope».

- [ ] **Step 3: Реализовать `PhotoInspector`, `PhotoRouting`, `ImageIOGPSRemover`, `PhotoSamples`.**

- [ ] **Step 4: Запустить тесты**

Run: `swift test --filter PhotoInspectorTests`
Expected: 6 PASS.

- [ ] **Step 5: Коммит**

```bash
git add Sources/SubzeroSystem/PhotoGPS Tests/SubzeroSystemTests
git commit -m "Inspect photo GPS with ImageIO and route formats"
```

### Task 6: `PhotoCleaner`: проверка, очистка, перепроверка, запасной путь

**Files:**
- Create: `Sources/SubzeroSystem/PhotoGPS/PhotoCleaner.swift`
- Create: `Scripts/make_photo_fixtures.sh`
- Create: `Tests/SubzeroSystemTests/Fixtures/gps.webp`, `Tests/SubzeroSystemTests/Fixtures/gps.jxl` (генерирует скрипт)
- Modify: `Package.swift` (у `SubzeroSystemTests` добавить `resources: [.copy("Fixtures")]`)
- Test: `Tests/SubzeroSystemTests/PhotoCleanerTests.swift`

**Interfaces:**
- Consumes: `PhotoInspector.inspect`, `PhotoRouting.route`, `ImageIOGPSRemover.strip`, `GPSScrubber.scrub/detect`.
- Produces (public):

```swift
public struct PhotoCheck: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case gps(PhotoCoordinate?), noGPS, notImage }
    public let kind: Kind
    public let supported: Bool          // route != .unsupported
}
public enum PhotoCleanError: Error, Equatable, Sendable {
    case unsupportedFormat
    case notAnImage
    case gpsRemains
    case metadataLost([String])
    case imageChanged(String)
    case scrubFailed(String)
}
public enum PhotoCleaner {
    public static func check(_ data: Data, fileExtension: String?) -> PhotoCheck
    public static func clean(_ data: Data, fileExtension: String?) throws -> Data   // throws PhotoCleanError
}
```

- `check`: `inspect` nil → `.notImage`; GPS есть, если `info.hasGPS` или `(try? GPSScrubber.detect(data))` не пуст (детектор вызывается только при `container != nil`); `coordinate` берётся из `info`.
- `clean`: нет GPS → вернуть `data` без изменений. `.unsupported` → `.unsupportedFormat`. `.imageIO` → `strip`, затем `verify(strict: true)`; при ошибке и `fallback` → путь `.scrubber`, иначе пробросить ошибку. `.scrubber` → `scrub`, затем `verify(strict: false)`. Ошибки `GPSScrubError` → `.scrubFailed(описание)`.
- `verify(original:copy:fileExtension:strict:)` (private), спека, раздел «Перепроверка копии»: копия открывается (иначе `.imageChanged`); `!copy.hasGPS` и детектор пуст (иначе `.gpsRemains`); `imageCount` равен (иначе `.imageChanged`); при `strict` — размеры и `auxiliaryTypes` равны (`.imageChanged`), `original.metadataPaths ⊆ copy.metadataPaths` и `original.propertyGroups ⊆ copy.propertyGroups` (иначе `.metadataLost(недостающие)`).
- `Scripts/make_photo_fixtures.sh`: собирает через `swift -` JPEG 64×48 с GPS (как в `PhotoSamples`) во временный файл, затем `cwebp -quiet -metadata exif,xmp in.jpg -o Tests/SubzeroSystemTests/Fixtures/gps.webp` и `cjxl --quiet --lossless_jpeg=1 in.jpg Tests/SubzeroSystemTests/Fixtures/gps.jxl`. Результат — несколько КБ, коммитится. В шапке скрипта: «нужны `brew install webp jpeg-xl`».

- [ ] **Step 1: Сгенерировать фикстуры**

Run: `bash Scripts/make_photo_fixtures.sh && ls -l Tests/SubzeroSystemTests/Fixtures`
Expected: `gps.webp` и `gps.jxl`, каждый меньше 10 КБ.

- [ ] **Step 2: Написать падающие тесты**

```swift
@Test(arguments: [("jpg", UTType.jpeg), ("heic", .heic), ("tiff", .tiff), ("png", .png), ("avif", UTType("public.avif")!), ("gif", .gif), ("psd", UTType("com.adobe.photoshop-image")!)])
func cleanRemovesGPS(ext: String, type: UTType) throws {
    let src = PhotoSamples.make(type)
    #expect(PhotoCleaner.check(src, fileExtension: ext).kind != .noGPS)
    let out = try PhotoCleaner.clean(src, fileExtension: ext)
    #expect(PhotoCleaner.check(out, fileExtension: ext).kind == .noGPS)
    let info = try #require(PhotoInspector.inspect(out, fileExtension: ext))
    #expect(info.metadataPaths.contains { $0.contains("DateTimeOriginal") })
}
@Test(arguments: ["webp", "jxl"]) func cleanFixtureRemovesGPS(ext: String)  // Bundle.module fixture: check → .gps, clean → check .noGPS
@Test func cleanKeepsHEICDisparity()     // make(.heic, disparity: true): clean → auxiliaryTypes contains disparity
@Test func cleanWithoutGPSReturnsSameBytes()   // make(.jpeg, gps: false): clean(data) == data
@Test func cleanFailsOnTruncatedJPEG()   // first 200 bytes of make(.jpeg): #expect(throws: PhotoCleanError.self)
@Test func bmpIsUnsupported()            // make(.bmp, gps: false): check → kind .noGPS, supported == false; clean(data) == data
@Test func notImageCheck()               // Data("hello".utf8): check.kind == .notImage
```

- [ ] **Step 3: Запустить — убедиться, что падают**

Run: `swift test --filter PhotoCleanerTests`
Expected: ошибка компиляции «cannot find 'PhotoCleaner' in scope».

- [ ] **Step 4: Реализовать `PhotoCleaner`, поправить `Package.swift`.**

- [ ] **Step 5: Запустить все тесты**

Run: `swift test`
Expected: всё PASS. Если какой-то формат ImageIO-маршрута уходит в запасной путь на синтетических образцах — записать это в отчёт задачи (спека требует не молчать).

- [ ] **Step 6: Коммит**

```bash
git add Package.swift Scripts/make_photo_fixtures.sh Sources/SubzeroSystem/PhotoGPS Tests/SubzeroSystemTests
git commit -m "Clean and verify photo copies with ImageIO and scrubber fallback"
```

### Task 7: Обход папок, имена копий, запись

**Files:**
- Create: `Sources/SubzeroSystem/PhotoGPS/PhotoBatch.swift`
- Create: `Sources/SubzeroSystem/PhotoGPS/PhotoFiles.swift`
- Test: `Tests/SubzeroSystemTests/PhotoBatchTests.swift`

**Interfaces:**
- Produces (public):

```swift
public struct PhotoItem: Equatable, Hashable, Sendable, Identifiable {
    public var id: URL { source }
    public let source: URL
    public let folder: URL?               // selected folder this file came from; nil for a loose file
    public let relativeDirectory: String  // path inside `folder` without file name; "" at the root or for a loose file
}
public enum PhotoBatch {
    public static func items(from urls: [URL]) -> [PhotoItem]   // recursive, sorted by path, deduplicated
    public static func isVideo(_ url: URL) -> Bool              // UTType(filenameExtension:) conforms to .audiovisualContent
    public static func destination(for item: PhotoItem, mirrorRoot: URL?) -> URL
}
public enum PhotoFiles {
    public static let suffix = " (без GPS)"
    public static func uniqueURL(_ url: URL) -> URL      // url, then "name 2.ext", "name 3.ext"… (folders: "Name 2")
    public static func copyURL(forFile url: URL) -> URL  // uniqueURL(dir/"name (без GPS).ext")
    public static func mirrorURL(forFolder url: URL) -> URL  // uniqueURL(parent/"Name (без GPS)")
    public static func write(_ data: Data, to destination: URL, datesFrom source: URL) throws
}
```

- `items`: `FileManager.enumerator(at:includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])`; сами пакеты (`.photoslibrary`, `.app`) не выдаются. Файл, лежащий внутри выбранной папки, и вложенная выбранная папка поглощаются внешней папкой. Порядок — `localizedStandardCompare` по пути.
- `destination`: loose → `copyURL(forFile:)`; в папке → `mirrorRoot/relativeDirectory/имя` (имя файла не меняется).
- `write`: создать промежуточные папки; записать во временный `.<имя>.subzero-<UUID>` в той же папке; `renamex_np(tmp, dest, RENAME_EXCL)`; при ошибке удалить временный файл и бросить; после переименования выставить `.creationDate` и `.modificationDate` источника через `FileManager.setAttributes`.

- [ ] **Step 1: Написать падающие тесты** (каждый во временной папке `FileManager.default.temporaryDirectory/subzero-photos-<UUID>`)

```swift
@Test func itemsRecurseWithRelativeDirectories()  // Отпуск/a.jpg, Отпуск/день 1/b.heic → relativeDirectory "", "день 1"; folder == Отпуск
@Test func itemsDedupeFileInsideSelectedFolder()  // items(from: [Отпуск, Отпуск/a.jpg]).count == 1 and its folder != nil
@Test func itemsSkipHiddenAndPackages()           // .DS_Store, x.photoslibrary/originals/c.jpg → not listed
@Test func copyURLAvoidsCollisions() {
    // "IMG 1.jpg" exists and "IMG 1 (без GPS).jpg" exists → "IMG 1 (без GPS) 2.jpg"
}
@Test func mirrorURLAvoidsCollisions()            // "Отпуск (без GPS)" exists → "Отпуск (без GPS) 2"
@Test func writeKeepsDatesAndRefusesOverwrite()   // dates equal to source; second write to same URL throws; existing file bytes unchanged
@Test func writeFailsInReadOnlyFolder()           // chmod 0o555 on dir: throws; no temp files left (restore 0o755 in defer)
@Test func videoDetection()                       // isVideo("a.MOV"), isVideo("b.mp4") true; "c.jpg" false
```

- [ ] **Step 2: Запустить — убедиться, что падают**

Run: `swift test --filter PhotoBatchTests`
Expected: ошибка компиляции «cannot find 'PhotoBatch' in scope».

- [ ] **Step 3: Реализовать `PhotoBatch` и `PhotoFiles`.**

- [ ] **Step 4: Запустить тесты**

Run: `swift test --filter PhotoBatchTests`
Expected: 8 PASS.

- [ ] **Step 5: Коммит**

```bash
git add Sources/SubzeroSystem/PhotoGPS Tests/SubzeroSystemTests/PhotoBatchTests.swift
git commit -m "Expand photo folders, name GPS-free copies and write them atomically"
```

### Task 8: Вкладка «Фото»

**Files:**
- Create: `Sources/Subzero/PhotoCleanModel.swift`
- Create: `Sources/Subzero/PhotosTab.swift`
- Modify: `Sources/Subzero/SettingsView.swift:25-36` (шестая вкладка)
- Modify: `Sources/Subzero/SnapshotRenderer.swift` (снимки вкладки рядом со снимками журнала, ~строки 206–212)
- Modify: `README.md` (раздел `## Фото без GPS` после `## Журнал и статистика`)

**Interfaces:**
- Consumes: `PhotoBatch`, `PhotoFiles`, `PhotoCleaner`, `PhotoCoordinate`, `PhotoItem` (задачи 5–7).
- Produces:

```swift
@MainActor @Observable final class PhotoCleanModel {
    enum Status: Equatable { case checking, gps(PhotoCoordinate?), noGPS, unsupported, notPhoto, video, saved(URL), copied(URL), failed(String) }
    struct Row: Identifiable, Equatable { let item: PhotoItem; var status: Status; var id: URL { item.source } }
    enum Filter: CaseIterable, Identifiable { case all, gps, noGPS, problems }
    enum Activity: Equatable { case idle, checking(done: Int, total: Int), saving(done: Int, total: Int) }
    struct Summary: Equatable { var saved = 0, copied = 0, videos = 0, notPhotos = 0, unsupported = 0, stopped = false; var failed: [(name: String, reason: String)]; var revealURL: URL? }
    private(set) var rows: [Row]
    private(set) var activity: Activity
    private(set) var summary: Summary?
    var filter: Filter
    var savableCount: Int { get }   // rows with .gps (supported), plus folder rows with .noGPS (supported)
    func add(_ urls: [URL])
    func save()
    func stop()
    func clear()
    #if DEBUG
    init(previewRows: [Row], summary: Summary?)
    #endif
}
```
(`Summary.failed` с кортежами не Equatable — использовать маленький `struct Failure: Equatable { name, reason }`.)

Поведение:
- `add`: `PhotoBatch.items`, новые строки со статусом `.checking` (уже добавленные источники пропускаются); видео сразу `.video`. Файлы из папок со статусом `.video` или `.notPhoto` в список не попадают (строка убирается после проверки), а считаются в `private(set) var skippedVideos: Int` и `skippedOther: Int`; выбранные явно остаются строками. Счётчик справа сверху: «\(n) фото, \(k) с GPS», при пропусках добавляется « · пропущено \(s)». Проверка в `Task.detached`, до 4 файлов параллельно (`withTaskGroup`), чтение `Data(contentsOf:options: .mappedIfSafe)`, результат `PhotoCleaner.check` → статус: `.gps` при `supported`, иначе `.unsupported`; `.noGPS` → `.noGPS`, но для файла из папки при `!supported` → `.unsupported`; `.notImage` → `.notPhoto`. Прогресс `activity = .checking(done:total:)`.
- `save`: для каждой папки один `mirrorRoot = PhotoFiles.mirrorURL(forFolder:)`. Строка `.gps` → `PhotoCleaner.clean` → `PhotoFiles.write` → `.saved(dest)`. Строка `.noGPS` из папки → те же байты → `.copied(dest)`. Ошибка → `.failed(текст)`. Свободные `.noGPS` не пишутся. Итог — в `summary`, `revealURL` — зеркальная папка (если она одна) или первая копия.
- `stop`: отменяет текущую задачу; уже записанное остаётся, `summary.stopped = true`.
- Тексты ошибок (`PhotoCleanError` → строка, расширение в `PhotosTab.swift`): `.gpsRemains` «координаты остались после очистки», `.metadataLost(x)` «пропали бы метаданные: \(x.joined(", "))», `.imageChanged(x)` «изменилось бы изображение: \(x)», `.scrubFailed(x)` «файл не разобран: \(x)», `.unsupportedFormat` «формат не поддерживается», `.notAnImage` «не фото»; ошибка записи — `localizedDescription`.

Тексты UI (точно):
- Вкладка: `Label("Фото", systemImage: "location.slash.fill")`, последняя.
- Пусто: заголовок «Перетащите сюда фото или папки», описание «JPEG, HEIC, PNG, WebP, AVIF, JPEG XL, GIF, PSD, DNG и RAW. Оригиналы не меняются: рядом появятся копии без координат. Из «Фото» сначала экспортируйте снимки.»
- Фильтр (segmented): «Все», «С GPS», «Без GPS», «Проблемы». Справа: «\(n) фото, \(k) с GPS».
- Статусы строки: «Проверка…», «GPS: 55.75580° N, 37.61730° E» (5 знаков, N/S, E/W), «GPS есть (в превью или XMP)», «GPS нет», «Формат не поддерживается», «Не фото», «Видео — пропущено», «Очищено → \(имя копии)», «Скопировано без изменений», «Не удалось: \(причина)».
- Кнопки строки: «На карте» (`maps://?ll=\(lat),\(lon)` через `NSWorkspace.shared.open`), «Показать в Finder» (`activateFileViewerSelecting`).
- Низ: «Выбрать…» (`NSOpenPanel`: файлы и папки, несколько, prompt «Проверить»), «Очистить список», справа `.borderedProminent` «Сохранить копии без GPS (\(savableCount))»; во время работы вместо неё прогресс «Проверено \(d) из \(t)» / «Сохранено \(d) из \(t)» и кнопка «Стоп».
- Итог (над нижней панелью): «Сохранено \(n) \(копия|копии|копий)» + « в «\(имя папки)»» при одной папке; «Остановлено: сохранено \(d) из \(t)»; «\(k) \(файл|файла|файлов) не попали в копию» со списком «имя — причина»; «Пропущено: \(v) видео, \(x) не-фото, \(u) не поддерживается» (нулевые части опускаются); кнопка «Показать в Finder».
- Подсветка при перетаскивании: `.dropDestination(for: URL.self)` на всю вкладку, рамка `Chamfer` цвета `Arcade.ice` при `isTargeted`.
- Оформление — как `JournalTab` (верхняя панель, `List(.inset)`, нижняя панель); иконки статусов и цвета из `Palette`.

- [ ] **Step 1: Реализовать `PhotoCleanModel` и `PhotosTab`, добавить вкладку в `SettingsView`.**

- [ ] **Step 2: Добавить снимки в `SnapshotRenderer`**: `PhotosTab` с `PhotoCleanModel(previewRows:summary:)` — по строке на каждый статус — в `settings-photos-light.png` и `settings-photos-dark.png` (600×560), пустое состояние в `settings-photos-empty-dark.png` (600×400).

- [ ] **Step 3: Собрать и отрендерить снимки**

Run: `swift build && .build/debug/Subzero --render-snapshots /tmp/subzero-snaps && ls /tmp/subzero-snaps | grep photos`
Expected: сборка без ошибок и предупреждений Swift 6 о конкурентности; три PNG. Открыть их и проверить вёрстку в 600 pt: длинные имена и пути обрезаются по середине, кнопки не наезжают.

- [ ] **Step 4: README** — раздел «Фото без GPS»: что делает, где копии, какие форматы, что не трогается (видео, названия мест, MakerNote — известный пробел), что оригиналы не меняются, что копии перепроверяются.

- [ ] **Step 5: Коммит**

```bash
git add Sources/Subzero README.md
git commit -m "Add Photos tab that saves GPS-free copies of photos and folders"
```

### Task 9: Проверка на реальных файлах

**Files:** без изменений кода, если проверка не нашла дефект. Дефект → тест, воспроизводящий его, в задаче-владельце, затем исправление.

- [ ] **Step 1: Полный прогон тестов**

Run: `swift test`
Expected: все тесты PASS (47 старых и новые).

- [ ] **Step 2: Собрать и запустить приложение**

Run: `Scripts/compile_and_run.sh`
Expected: Subzero запущен, в настройках шестая вкладка «Фото».

- [ ] **Step 3: Ручная проверка на образцах от пользователя.** Попросить пользователя дать (или разрешить скачать с raw.pixls.us) iPhone HEIC с HDR, iPhone Portrait HEIC, JPEG с iPhone, по одному RAW: CR3, NEF, ARW, DNG, RAF. Для каждого: строка показывает координаты; «Сохранить» создаёт копию; `mdls -name kMDItemLatitude <копия>` пусто; копия открывается в Просмотре; у HEIC в Просмотре → Инспектор видно, что HDR и глубина на месте. Проверить папку с подпапкой, видео и `.DS_Store`: зеркальная папка, итог перечисляет пропущенное.

- [ ] **Step 4: Отчёт** — какие форматы ушли в запасной путь и почему, что не прошло, что осталось пробелом.
