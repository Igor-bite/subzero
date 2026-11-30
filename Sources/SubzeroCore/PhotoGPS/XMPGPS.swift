import Foundation

/// Единственное место правила «что считать GPS-свойством».
public enum GPSTagName {
    /// Локальное имя (без префикса) начинается с `gps` либо равно `latitude`/`longitude`, без учёта регистра.
    public static func matches(_ localName: some StringProtocol) -> Bool {
        let n = localName.lowercased()
        return n.hasPrefix("gps") || n == "latitude" || n == "longitude"
    }
}

/// Затирает пробелами GPS-свойства в несжатых XMP-пакетах. Длина буфера не меняется.
///
/// Пакет — от `<x:xmpmeta` (или `<x:xapmeta`) до первого закрывающего тега того же вида; весь разбор
/// внутри пакета ограничен этим тегом, а после сломанного пакета поиск продолжается за ним. Так проход
/// линеен по размеру буфера, сколько бы незакрытых элементов и пакетов в нём ни было.
///
/// Сломанный или незакрытый пакет не трогается. Если в его байтах есть GPS-подобное имя (`:gps`, `latitude`,
/// `longitude` без учёта регистра), он становится находкой `.unparsed`: ImageIO может прочитать то,
/// что не разобрал этот сканер.
enum XMPGPS {
    private static let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">"), slash = UInt8(ascii: "/")
    private static let colon = UInt8(ascii: ":"), eq = UInt8(ascii: "=")
    private static let dq = UInt8(ascii: "\""), sq = UInt8(ascii: "'")

    /// Возвращает находки: `.xmp` — начало каждого затёртого свойства, `.unparsed` — начало сломанного пакета
    /// с GPS-подобным именем. Смещения абсолютные. Не бросает.
    static func wipe(_ bytes: inout [UInt8], in range: Range<Int>) -> [GPSFinding] {
        let lo = max(0, range.lowerBound), hi = min(bytes.count, range.upperBound)
        guard lo < hi else { return [] }
        var spans: [Range<Int>] = []
        var unparsed: [Int] = []
        var closes = Closes()
        /// Первый незакрытый пакет каждого вида; его хвост проверяется после затирания: в нём могут лежать
        /// полные пакеты другого вида, чьи GPS-свойства затираются.
        var unterminated: [[UInt8]: Int] = [:]
        var i = lo
        while i + 10 <= hi {
            guard bytes[i] == lt, bytes[i + 1] == UInt8(ascii: "x"), bytes[i + 2] == colon,
                  let kind = packetKind(bytes, at: i + 3, hi) else { i += 1; continue }
            // Без закрывающего тега этот пакет не полон, как и любой следующий того же вида: они лежат
            // внутри уже проверенного хвоста.
            guard let close = closes.first(kind, in: bytes, from: i, hi) else {
                if unterminated[kind] == nil { unterminated[kind] = i }
                i += 1
                continue
            }
            var found: [Range<Int>] = []
            if let end = scanPacket(bytes, from: i, closeAt: close.lowerBound, closeEnd: close.upperBound, hi, &found) {
                spans += found
                i = end
            } else {
                if hasGPSLikeName(bytes, i..<close.upperBound) { unparsed.append(i) }
                i = close.upperBound
            }
        }
        for s in spans { for k in s { bytes[k] = 0x20 } }
        unparsed += unterminated.values.sorted().filter { hasGPSLikeName(bytes, $0..<hi) }
        return spans.map { GPSFinding(kind: .xmp, offset: $0.lowerBound) }
            + unparsed.map { GPSFinding(kind: .unparsed, offset: $0) }
    }

    private static let gpsLikeNames = [":gps", "latitude", "longitude"].map { Array($0.utf8) }

    /// Есть ли в `range` `:gps`, `latitude` или `longitude` без учёта регистра (ASCII).
    private static func hasGPSLikeName(_ b: [UInt8], _ range: Range<Int>) -> Bool {
        func lower(_ c: UInt8) -> UInt8 { c >= 0x41 && c <= 0x5A ? c | 0x20 : c }
        for k in range {
            for name in gpsLikeNames where k + name.count <= range.upperBound && lower(b[k]) == name[0] {
                if (1..<name.count).allSatisfy({ lower(b[k + $0]) == name[$0] }) { return true }
            }
        }
        return false
    }

    /// "xmpmeta" или "xapmeta" в позиции `at`.
    private static func packetKind(_ b: [UInt8], at: Int, _ hi: Int) -> [UInt8]? {
        for kind in [Array("xmpmeta".utf8), Array("xapmeta".utf8)] where at + kind.count <= hi {
            if (0..<kind.count).allSatisfy({ b[at + $0] == kind[$0] }) { return kind }
        }
        return nil
    }

    /// Первые закрывающие `</x:xmpmeta`/`</x:xapmeta` после места поиска, с запоминанием: поиск идёт только
    /// вперёд, так что за весь проход каждый вид просматривается один раз.
    private struct Closes {
        /// Вид → (откуда искали, найденный диапазон тега или nil, если до конца буфера его нет).
        private var cache: [[UInt8]: (from: Int, found: Range<Int>?)] = [:]

        mutating func first(_ kind: [UInt8], in b: [UInt8], from: Int, _ hi: Int) -> Range<Int>? {
            if let hit = cache[kind], hit.from <= from {
                guard let found = hit.found else { return nil }
                if found.lowerBound >= from { return found }
            }
            let tag = Array("</x:".utf8) + kind
            var k = from
            var found: Range<Int>?
            while k + tag.count <= hi {
                if b[k] == tag[0], (1..<tag.count).allSatisfy({ b[k + $0] == tag[$0] }) {
                    found = k..<(k + tag.count)
                    break
                }
                k += 1
            }
            cache[kind] = (from, found)
            return found
        }
    }

    private struct Tag {
        var nameRange: Range<Int>
        var end: Int            // индекс после '>'
        var selfClosing: Bool
        var attrs: [(name: Range<Int>, whole: Range<Int>)]
    }

    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }

    private static func localName(_ b: [UInt8], _ r: Range<Int>) -> (prefix: ArraySlice<UInt8>, local: String) {
        let s = b[r]
        if let c = s.lastIndex(of: colon) {
            return (s[s.startIndex..<c], String(decoding: s[(c + 1)...], as: UTF8.self))
        }
        return ([], String(decoding: s, as: UTF8.self))
    }

    private static func isGPSName(_ b: [UInt8], _ r: Range<Int>) -> Bool {
        let (prefix, local) = localName(b, r)
        if prefix.elementsEqual(Array("xmlns".utf8)) || r.count == 5 && b[r].elementsEqual(Array("xmlns".utf8)) { return false }
        return GPSTagName.matches(local)
    }

    /// Разбирает открывающий тег, начиная с '<' в `start`.
    private static func parseTag(_ b: [UInt8], at start: Int, _ hi: Int) -> Tag? {
        var i = start + 1
        let nameStart = i
        while i < hi, !isSpace(b[i]), b[i] != slash, b[i] != gt { i += 1 }
        guard i < hi, i > nameStart else { return nil }
        var tag = Tag(nameRange: nameStart..<i, end: 0, selfClosing: false, attrs: [])
        while i < hi {
            while i < hi, isSpace(b[i]) { i += 1 }
            guard i < hi else { return nil }
            if b[i] == gt { tag.end = i + 1; return tag }
            if b[i] == slash {
                guard i + 1 < hi, b[i + 1] == gt else { return nil }
                tag.selfClosing = true; tag.end = i + 2; return tag
            }
            let aStart = i
            while i < hi, !isSpace(b[i]), b[i] != eq, b[i] != gt, b[i] != slash { i += 1 }
            let aName = aStart..<i
            while i < hi, isSpace(b[i]) { i += 1 }
            guard i < hi, b[i] == eq else { return nil }
            i += 1
            while i < hi, isSpace(b[i]) { i += 1 }
            guard i < hi, b[i] == dq || b[i] == sq else { return nil }
            let q = b[i]
            i += 1
            while i < hi, b[i] != q { i += 1 }
            guard i < hi else { return nil }
            i += 1
            tag.attrs.append((aName, aStart..<i))
        }
        return nil
    }

    /// Индекс после конца служебной конструкции (`<!--`, `<![CDATA[`, `<?`, `<!`), начиная с '<'.
    private static func skipSpecial(_ b: [UInt8], at i: Int, _ hi: Int) -> Int? {
        func find(_ pat: String, from: Int) -> Int? {
            let p = Array(pat.utf8)
            var k = from
            while k + p.count <= hi {
                if b[k] == p[0], (1..<p.count).allSatisfy({ b[k + $0] == p[$0] }) { return k + p.count }
                k += 1
            }
            return nil
        }
        let rest = b[i..<min(hi, i + 9)]
        if rest.starts(with: Array("<!--".utf8)) { return find("-->", from: i + 4) }
        if rest.starts(with: Array("<![CDATA[".utf8)) { return find("]]>", from: i + 9) }
        return find(">", from: i + 1)
    }

    /// Проходит пакет от `start` до его закрывающего тега `[closeAt, closeEnd)`, собирая диапазоны GPS-свойств.
    /// Ничто внутри не читается дальше `closeAt`: элемент или конструкция, не закрытые до него, — сломанный пакет.
    /// Возвращает индекс после `>` закрывающего тега либо nil.
    private static func scanPacket(_ b: [UInt8], from start: Int, closeAt: Int, closeEnd: Int, _ hi: Int,
                                   _ out: inout [Range<Int>]) -> Int? {
        var i = start
        while i < closeAt {
            guard b[i] == lt else { i += 1; continue }
            let c = b[i + 1]   // i + 1 <= closeAt < hi
            if c == slash || c == UInt8(ascii: "!") || c == UInt8(ascii: "?") {
                guard let e = skipSpecial(b, at: i, closeAt) else { return nil }
                i = e
            } else {
                guard let tag = parseTag(b, at: i, closeAt) else { return nil }
                if isGPSName(b, tag.nameRange) {
                    if tag.selfClosing {
                        out.append(i..<tag.end); i = tag.end
                    } else if let e = elementEnd(b, tag, closeAt) {
                        out.append(i..<e); i = e
                    } else {
                        return nil
                    }
                } else {
                    for a in tag.attrs where isGPSName(b, a.name) { out.append(a.whole) }
                    i = tag.end
                }
            }
        }
        var j = closeEnd
        while j < hi, isSpace(b[j]) { j += 1 }
        guard j < hi, b[j] == gt else { return nil }
        return j + 1
    }

    /// Индекс после `>` закрывающего тега, парного `open` (с учётом вложенных одноимённых), не дальше `hi`.
    private static func elementEnd(_ b: [UInt8], _ open: Tag, _ hi: Int) -> Int? {
        let name = Array(b[open.nameRange])
        var depth = 1
        var i = open.end
        while i < hi {
            guard b[i] == lt else { i += 1; continue }
            guard i + 1 < hi else { return nil }
            let c = b[i + 1]
            if c == slash {
                var j = i + 2
                let ns = j
                while j < hi, !isSpace(b[j]), b[j] != gt { j += 1 }
                guard j < hi else { return nil }
                let same = b[ns..<j].elementsEqual(name)
                while j < hi, b[j] != gt { j += 1 }
                guard j < hi else { return nil }
                i = j + 1
                if same { depth -= 1; if depth == 0 { return i } }
            } else if c == UInt8(ascii: "!") || c == UInt8(ascii: "?") {
                guard let e = skipSpecial(b, at: i, hi) else { return nil }
                i = e
            } else {
                guard let t = parseTag(b, at: i, hi) else { return nil }
                if !t.selfClosing, b[t.nameRange].elementsEqual(name) { depth += 1 }
                i = t.end
            }
        }
        return nil
    }
}
