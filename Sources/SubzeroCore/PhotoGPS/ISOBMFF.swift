import Foundation

/// Боксы ISOBMFF: GPS в Exif-элементах HEIF/AVIF (в `meta` верхнего уровня и во вложенных в `moov`),
/// координаты QuickTime (`keys`/`ilst`, `©xyz`) и `CMT4` у Canon CR3. Длина файла не меняется.
///
/// Обход нерекурсивный и фиксированной глубины (самый глубокий путь —
/// `moov` → `trak` → `udta` → `meta` → `ilst` → элемент → `data`), число боксов и элементов ограничено бюджетом.
enum ISOBMFF {
    struct Box: Equatable {
        let type: String
        /// Начало заголовка.
        let start: Int
        /// Начало полезной нагрузки (после size/type и, если есть, largesize).
        let payload: Int
        /// Конец бокса (не включительно).
        let end: Int
    }

    /// Бюджет боксов на один вызов `boxes` и на весь обход файла.
    static let maxBoxes = 4096
    /// Предел числа элементов в `iinf` и `iloc`.
    static let maxItems = 4096
    /// Предел Exif-элементов на файл: элементы могут ссылаться на один и тот же экстент,
    /// и каждый стоит полного обхода TIFF.
    static let maxExifItems = 64

    private static let canonUUID: [UInt8] = [0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0,
                                             0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]

    /// Боксы одного уровня внутри `range`. Размер 1 — 64-битный largesize после типа, 0 — до конца `range`.
    /// Бокс меньше своего заголовка или выходящий за `range` → `.malformed`. `terminator`: меньше 8 нулевых байт
    /// в конце — не обрезанный бокс, а завершающий 32-битный ноль списка `udta` в QuickTime.
    /// Тип читается побайтно как Latin-1: `©xyz` — это `A9 78 79 7A`.
    static func boxes(_ b: [UInt8], in range: Range<Int>, terminator: Bool = false) throws -> [Box] {
        guard range.lowerBound >= 0, range.upperBound <= b.count else {
            throw GPSScrubError.malformed("ISOBMFF: диапазон вне данных")
        }
        var result: [Box] = []
        var pos = range.lowerBound
        while pos < range.upperBound {
            let left = range.upperBound - pos
            if terminator, left < 8, b[pos..<range.upperBound].allSatisfy({ $0 == 0 }) { break }
            guard left >= 8 else { throw GPSScrubError.malformed("ISOBMFF: обрезанный заголовок бокса") }
            let type = String(String.UnicodeScalarView(b[(pos + 4)..<(pos + 8)].map { Unicode.Scalar($0) }))
            let size: Int, header: Int
            switch try b.u32BE(at: pos) {
            case 0:
                (size, header) = (left, 8)
            case 1:
                guard left >= 16 else { throw GPSScrubError.malformed("ISOBMFF: обрезанный largesize") }
                let large = try b.u64BE(at: pos + 8)
                guard large <= UInt64(left) else { throw GPSScrubError.malformed("ISOBMFF: бокс \(type) длиннее родителя") }
                (size, header) = (Int(large), 16)
            case let small:
                (size, header) = (Int(small), 8)
            }
            guard size >= header else { throw GPSScrubError.malformed("ISOBMFF: бокс \(type) короче заголовка") }
            guard size <= left else { throw GPSScrubError.malformed("ISOBMFF: бокс \(type) длиннее родителя") }
            result.append(Box(type: type, start: pos, payload: pos + header, end: pos + size))
            guard result.count <= maxBoxes else { throw GPSScrubError.malformed("ISOBMFF: слишком много боксов") }
            pos += size
        }
        return result
    }

    /// Major brand в `ftyp` равен `crx ` (Canon CR3).
    static func isCR3(_ b: [UInt8]) -> Bool {
        b.count >= 12 && b[4..<8].elementsEqual("ftyp".utf8) && b[8..<12].elementsEqual("crx ".utf8)
    }

    // MARK: meta: HEIF / AVIF, последовательности, QuickTime

    /// Все `meta` файла: верхнего уровня (строго: ошибка разбора бросается, как раньше) и вложенные в `moov` по путям
    /// `moov/meta`, `moov/udta/meta`, `moov/trak/meta`, `moov/trak/udta/meta`, а также `©xyz` в `moov/udta` и
    /// `moov/trak/udta`. В каждом `meta` — Exif-элементы по `iinf`/`iloc`/`idat` и координаты QuickTime в `ilst`.
    ///
    /// Вложенная структура, которая не разбирается, не бросает, а становится находкой `.unparsed` на своём начале,
    /// если в её байтах есть признак GPS (`Exif`, `location.ISO6709`, `©xyz`); без признака она пропускается.
    /// Бюджеты на файл (боксы, Exif-элементы) бросают всегда.
    static func scrubMetas(_ b: inout [UInt8]) throws -> [GPSFinding] {
        var scan = Scan()
        for box in try scan.walk.children(b, in: 0..<b.count) {
            switch box.type {
            case "meta": try scrubMeta(&b, box, &scan)
            case "moov": try lenient(&b, box, &scan) { b, scan in try scrubMoov(&b, box, &scan) }
            default: break
            }
        }
        return scan.findings
    }

    /// Состояние обхода: бюджеты на файл и находки.
    private struct Scan {
        var walk = Walk()
        var exifItems = 0
        var findings: [GPSFinding] = []

        /// Исчерпан бюджет на файл: такая ошибка не становится `.unparsed`.
        var overBudget: Bool { walk.visited > ISOBMFF.maxBoxes || exifItems > ISOBMFF.maxExifItems }
    }

    private static let xyzName: [UInt8] = [0xA9, 0x78, 0x79, 0x7A]   // ©xyz

    /// Признаки GPS для вложенной структуры, которая не разобралась: тип Exif-элемента, ключ ISO 6709, `©xyz`.
    private static let markers: [[UInt8]] = [Array("Exif".utf8), Array("location.ISO6709".utf8), xyzName]

    /// Разбирает вложенную структуру `box`; ошибка разбора — `.unparsed` на `box.start`, если в `box` есть признак GPS.
    private static func lenient(_ b: inout [UInt8], _ box: Box, _ scan: inout Scan,
                                _ body: (inout [UInt8], inout Scan) throws -> Void) throws {
        do {
            try body(&b, &scan)
        } catch {
            guard !scan.overBudget else { throw error }
            if markers.contains(where: { contains(b, $0, in: box.start..<box.end) }) {
                scan.findings.append(GPSFinding(kind: .unparsed, offset: box.start))
            }
        }
    }

    private static func scrubMoov(_ b: inout [UInt8], _ moov: Box, _ scan: inout Scan) throws {
        for box in try scan.walk.children(b, in: moov.payload..<moov.end) {
            if box.type == "trak" {
                try lenient(&b, box, &scan) { b, scan in
                    for inner in try scan.walk.children(b, in: box.payload..<box.end) {
                        try scrubNested(&b, inner, &scan)
                    }
                }
            } else {
                try scrubNested(&b, box, &scan)
            }
        }
    }

    /// `meta` или `udta` внутри `moov` или `trak`; в `udta` — `meta` и `©xyz`.
    private static func scrubNested(_ b: inout [UInt8], _ box: Box, _ scan: inout Scan) throws {
        switch box.type {
        case "meta":
            try lenient(&b, box, &scan) { b, scan in try scrubMeta(&b, box, &scan) }
        case "udta":
            try lenient(&b, box, &scan) { b, scan in
                for inner in try scan.walk.children(b, in: box.payload..<box.end, terminator: true) {
                    switch inner.type {
                    case "meta": try lenient(&b, inner, &scan) { b, scan in try scrubMeta(&b, inner, &scan) }
                    case "©xyz": try lenient(&b, inner, &scan) { b, scan in try scrubXYZ(&b, inner, &scan) }
                    default: break
                    }
                }
            }
        default:
            break
        }
    }

    /// Один `meta`: Exif-элементы (`iinf` → `iloc` → смещение в файле или в `idat`) и координаты QuickTime в `ilst`.
    private static func scrubMeta(_ b: inout [UInt8], _ meta: Box, _ scan: inout Scan) throws {
        let children = try scan.walk.children(b, in: try metaBody(b, meta))
        if let iinf = try single("iinf", children) {
            let ids = try exifItemIDs(b, iinf: iinf, walk: &scan.walk)
            if !ids.isEmpty {
                scan.exifItems += ids.count
                guard scan.exifItems <= maxExifItems else { throw GPSScrubError.malformed("HEIF: слишком много Exif-элементов") }
                guard let iloc = try single("iloc", children) else {
                    throw GPSScrubError.malformed("HEIF: нет iloc для Exif")
                }
                let idat = try single("idat", children)
                for item in try exifLocations(b, iloc: iloc, ids: ids, idat: idat) {
                    scan.findings += try wipeExifPayload(&b, item)
                }
            }
        }
        if let ilst = try single("ilst", children) {
            let keys = try single("keys", children).map { try locationKeys(b, keys: $0) } ?? []
            try scrubIlst(&b, ilst, locationKeys: keys, &scan)
        }
    }

    /// Тело `meta`: в ISOBMFF это FullBox (4 байта version/flags), а QuickTime пишет `meta` без них —
    /// тогда сразу за заголовком идёт `hdlr`.
    private static func metaBody(_ b: [UInt8], _ meta: Box) throws -> Range<Int> {
        if meta.end - meta.payload >= 8, b[(meta.payload + 4)..<(meta.payload + 8)].elementsEqual("hdlr".utf8) {
            return meta.payload..<meta.end
        }
        return try fullBoxBody(meta)
    }

    /// Индексы (с 1) записей `keys`, в имени которых есть `location.ISO6709`, и записей `udta/©xyz` (идентификатор
    /// AVFoundation: пространство имён `udta`, имя `©xyz` = A9 78 79 7A).
    private static func locationKeys(_ b: [UInt8], keys: Box) throws -> Set<Int> {
        var c = Cursor(pos: keys.payload, end: keys.end)
        try c.skip(4)   // version/flags
        let count = try c.u32(b)
        guard count <= maxItems else { throw GPSScrubError.malformed("QuickTime: слишком много ключей") }
        var result = Set<Int>()
        for index in 0..<count {
            let size = try c.u32(b)
            guard size >= 8 else { throw GPSScrubError.malformed("QuickTime: ключ короче заголовка") }
            let namespace = try c.take(4)
            let name = try c.take(size - 8)
            let nameRange = name..<(name + size - 8)
            if contains(b, Array("location.ISO6709".utf8), in: nameRange)
                || (b[namespace..<(namespace + 4)].elementsEqual("udta".utf8) && b[nameRange].elementsEqual(xyzName)) {
                result.insert(index + 1)
            }
        }
        return result
    }

    /// Значения `data` в элементах `ilst` с ключом из `locationKeys` (тип элемента — индекс ключа) или типа `©xyz`.
    /// Двухфазно: сначала разбираются все такие элементы, затем значения затираются.
    private static func scrubIlst(_ b: inout [UInt8], _ ilst: Box, locationKeys: Set<Int>, _ scan: inout Scan) throws {
        var values: [Range<Int>] = []
        for item in try scan.walk.children(b, in: ilst.payload..<ilst.end) {
            let index = Int(try b.u32BE(at: item.start + 4))
            guard locationKeys.contains(index) || item.type == "©xyz" else { continue }
            for data in try scan.walk.children(b, in: item.payload..<item.end) where data.type == "data" {
                // type indicator (4) и locale (4), затем значение.
                guard data.end - data.payload >= 8 else { throw GPSScrubError.malformed("QuickTime: data без заголовка") }
                values.append((data.payload + 8)..<data.end)
            }
        }
        for value in values { blank(&b, value, &scan) }
    }

    /// Классический `©xyz`: строки (u16 длина, u16 язык, байты) до конца бокса. Двухфазно, как `scrubIlst`.
    private static func scrubXYZ(_ b: inout [UInt8], _ box: Box, _ scan: inout Scan) throws {
        var c = Cursor(pos: box.payload, end: box.end)
        var strings: [Range<Int>] = []
        while c.pos < c.end {
            let length = try c.u16(b)
            try c.skip(2)   // язык
            let at = try c.take(length)
            strings.append(at..<(at + length))
        }
        for string in strings { blank(&b, string, &scan) }
    }

    /// Затирает текст координат пробелами (длина та же) и записывает находку `.location`. Значение только из
    /// пробелов и нулей уже пусто: ни находки, ни записи.
    private static func blank(_ b: inout [UInt8], _ value: Range<Int>, _ scan: inout Scan) {
        guard b[value].contains(where: { $0 != 0x20 && $0 != 0 }) else { return }
        for i in value { b[i] = 0x20 }
        scan.findings.append(GPSFinding(kind: .location, offset: value.lowerBound))
    }

    /// `needle` встречается в `b[range]`.
    private static func contains(_ b: [UInt8], _ needle: [UInt8], in range: Range<Int>) -> Bool {
        guard let first = needle.first, range.count >= needle.count else { return false }
        var i = range.lowerBound
        while i <= range.upperBound - needle.count {
            if b[i] == first, b[(i + 1)..<(i + needle.count)].elementsEqual(needle.dropFirst()) { return true }
            i += 1
        }
        return false
    }

    /// Exif-полезная нагрузка HEIF и JPEG XL: `u32BE` смещение TIFF-заголовка от конца этого поля,
    /// затем TIFF. Смещение за пределами `payload` → `.malformed`.
    static func wipeExifPayload(_ b: inout [UInt8], _ payload: Range<Int>) throws -> [GPSFinding] {
        guard payload.count >= 4 else { throw GPSScrubError.malformed("Exif короче смещения TIFF") }
        let offset = Int(try b.u32BE(at: payload.lowerBound))
        guard offset <= payload.count - 4 else { throw GPSScrubError.malformed("смещение TIFF вне Exif") }
        return try TIFFGPS.wipe(&b, tiff: payload.lowerBound + 4 + offset, end: payload.upperBound)
            .map { GPSFinding(kind: .exif, offset: $0) }
    }

    /// ID элементов `Exif` из `iinf` (учитываются `infe` версий 2 и 3).
    private static func exifItemIDs(_ b: [UInt8], iinf: Box, walk: inout Walk) throws -> Set<Int> {
        var c = Cursor(pos: iinf.payload, end: iinf.end)
        let version = try c.u8(b)
        try c.skip(3)
        let count = try version == 0 ? c.u16(b) : c.u32(b)
        guard count <= maxItems else { throw GPSScrubError.malformed("HEIF: слишком много элементов в iinf") }
        var ids = Set<Int>()
        for infe in try walk.children(b, in: c.pos..<iinf.end) where infe.type == "infe" {
            var e = Cursor(pos: infe.payload, end: infe.end)
            let v = try e.u8(b)
            try e.skip(3)
            guard v == 2 || v == 3 else { continue }
            let id = try v == 2 ? e.u16(b) : e.u32(b)
            try e.skip(2)   // item_protection_index
            let typeAt = try e.take(4)
            if b[typeAt..<(typeAt + 4)].elementsEqual("Exif".utf8) { ids.insert(id) }
        }
        return ids
    }

    /// Абсолютные диапазоны Exif-элементов по `iloc`. Записи прочих элементов пропускаются целиком.
    private static func exifLocations(_ b: [UInt8], iloc: Box, ids: Set<Int>, idat: Box?) throws -> [Range<Int>] {
        var c = Cursor(pos: iloc.payload, end: iloc.end)
        let version = try c.u8(b)
        try c.skip(3)
        guard version <= 2 else { throw GPSScrubError.unsupported }
        let sizes1 = try c.u8(b), sizes2 = try c.u8(b)
        let offsetSize = sizes1 >> 4, lengthSize = sizes1 & 0xF
        let baseSize = sizes2 >> 4, indexSize = version > 0 ? sizes2 & 0xF : 0
        for s in [offsetSize, lengthSize, baseSize, indexSize] where ![0, 4, 8].contains(s) {
            throw GPSScrubError.malformed("HEIF: размер поля iloc \(s)")
        }
        let count = try version < 2 ? c.u16(b) : c.u32(b)
        guard count <= maxItems else { throw GPSScrubError.malformed("HEIF: слишком много элементов в iloc") }

        var result: [Range<Int>] = []
        var located = Set<Int>()
        for _ in 0..<count {
            let id = try version < 2 ? c.u16(b) : c.u32(b)
            let method = try version > 0 ? c.u16(b) & 0xF : 0
            let reference = try c.u16(b)
            let base = try c.uint(b, size: baseSize)
            let extents = try c.u16(b)
            guard ids.contains(id) else {
                try c.skip(extents * (indexSize + offsetSize + lengthSize))
                continue
            }
            guard located.insert(id).inserted else { throw GPSScrubError.malformed("HEIF: Exif-элемент в iloc дважды") }
            guard extents > 0 else { throw GPSScrubError.malformed("HEIF: у Exif нет экстентов") }
            guard extents == 1 else { throw GPSScrubError.unsupported }
            try c.skip(indexSize)
            let offset = try c.uint(b, size: offsetSize)
            let length = try c.uint(b, size: lengthSize)
            // Данные во внешнем файле или собираются из других элементов — не поддерживается.
            guard reference == 0, method == 0 || method == 1 else { throw GPSScrubError.unsupported }

            let source: Range<Int>
            if method == 0 {
                source = 0..<b.count
            } else {
                guard let idat else { throw GPSScrubError.malformed("HEIF: Exif в idat, но idat нет") }
                source = idat.payload..<idat.end
            }
            let (relative, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, relative <= UInt64(source.count) else {
                throw GPSScrubError.malformed("HEIF: Exif вне данных")
            }
            let start = source.lowerBound + Int(relative)
            // Длина 0 — до конца источника (ISO/IEC 14496-12, 8.11.3).
            let available = source.upperBound - start
            guard length <= UInt64(available) else { throw GPSScrubError.malformed("HEIF: Exif вне данных") }
            result.append(start..<(start + (length == 0 ? available : Int(length))))
        }
        guard located == ids else { throw GPSScrubError.malformed("HEIF: Exif-элемент без iloc") }
        return result
    }

    // MARK: CR3

    /// `moov` → `uuid` Canon → `CMT4` (IFD0 — сам GPS IFD).
    static func scrubCR3(_ b: inout [UInt8]) throws -> [GPSFinding] {
        var walk = Walk()
        var findings: [GPSFinding] = []
        for moov in try walk.children(b, in: 0..<b.count) where moov.type == "moov" {
            for uuid in try walk.children(b, in: moov.payload..<moov.end) where uuid.type == "uuid" {
                guard uuid.end - uuid.payload >= 16 else { throw GPSScrubError.malformed("CR3: uuid без usertype") }
                guard b[uuid.payload..<(uuid.payload + 16)].elementsEqual(canonUUID) else { continue }
                for cmt in try walk.children(b, in: (uuid.payload + 16)..<uuid.end) where cmt.type == "CMT4" {
                    let wiped = try TIFFGPS.wipe(&b, tiff: cmt.payload, end: cmt.end, ifd0IsGPS: true)
                    findings += wiped.map { GPSFinding(kind: .exif, offset: $0) }
                }
            }
        }
        return findings
    }

    // MARK: Помощники

    /// Тело FullBox (после 4 байт version/flags).
    private static func fullBoxBody(_ box: Box) throws -> Range<Int> {
        guard box.end - box.payload >= 4 else { throw GPSScrubError.malformed("ISOBMFF: \(box.type) без version/flags") }
        return (box.payload + 4)..<box.end
    }

    /// Единственный бокс типа `type`; дубликат → `.malformed`.
    private static func single(_ type: String, _ boxes: [Box]) throws -> Box? {
        let found = boxes.filter { $0.type == type }
        guard found.count <= 1 else { throw GPSScrubError.malformed("ISOBMFF: несколько \(type)") }
        return found.first
    }

    /// Общий бюджет боксов на обход файла.
    private struct Walk {
        var visited = 0

        mutating func children(_ b: [UInt8], in range: Range<Int>, terminator: Bool = false) throws -> [Box] {
            let found = try ISOBMFF.boxes(b, in: range, terminator: terminator)
            visited += found.count
            guard visited <= ISOBMFF.maxBoxes else { throw GPSScrubError.malformed("ISOBMFF: слишком много боксов") }
            return found
        }
    }

    /// Последовательное чтение big-endian полей, не выходящее за конец бокса.
    private struct Cursor {
        var pos: Int
        let end: Int

        /// Сдвигается на `n` байт и возвращает начало пропущенного.
        mutating func take(_ n: Int) throws -> Int {
            guard n >= 0, n <= end - pos else { throw GPSScrubError.malformed("ISOBMFF: поле за концом бокса") }
            defer { pos += n }
            return pos
        }

        mutating func skip(_ n: Int) throws { _ = try take(n) }
        mutating func u8(_ b: [UInt8]) throws -> Int { Int(b[try take(1)]) }
        mutating func u16(_ b: [UInt8]) throws -> Int { Int(try b.u16(at: try take(2), .big)) }
        mutating func u32(_ b: [UInt8]) throws -> Int { Int(try b.u32BE(at: try take(4))) }

        /// Беззнаковое поле размером 0, 4 или 8 байт.
        mutating func uint(_ b: [UInt8], size: Int) throws -> UInt64 {
            switch size {
            case 0: return 0
            case 4: return UInt64(try u32(b))
            default: return try b.u64BE(at: try take(8))
            }
        }
    }
}
