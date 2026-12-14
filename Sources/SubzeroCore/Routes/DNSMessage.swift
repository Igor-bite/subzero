/// One address record from a DNS response, named after the question that was asked.
public struct DNSAnswer: Equatable, Sendable {
    public let name: String
    public let address: IPAddress
    public let ttl: UInt32

    public init(name: String, address: IPAddress, ttl: UInt32) {
        self.name = name
        self.address = address
        self.ttl = ttl
    }
}

/// Minimal DNS response parser (RFC 1035 / 3596) for untrusted bytes: bounds-checked, no traps,
/// compression pointers are followed at most `maxPointerHops` times per name.
public enum DNSMessage {
    static let maxPointerHops = 16
    static let maxRecords = 256

    static let maxCNAMEChain = 8

    /// A and AAAA answers of a successful response (QR=1, OPCODE=0, RCODE=0, one question, class IN).
    /// Names are the lowercased QNAME, so CNAME chains collapse to the name that was asked for;
    /// only records owned by the QNAME or a CNAME target reachable from it are accepted.
    /// With `overTCP`, the first two bytes are the message length.
    public static func answers(in bytes: [UInt8], overTCP: Bool) -> [DNSAnswer] {
        var message = bytes
        if overTCP {
            guard bytes.count >= 2 else { return [] }
            let len = Int(bytes[0]) << 8 | Int(bytes[1])
            guard bytes.count - 2 >= len else { return [] }
            message = Array(bytes[2..<2 + len])
        }

        var r = Reader(message)
        guard r.skip(2),
              let flags = r.u16(),
              let qd = r.u16(), let an = r.u16(),
              r.skip(4),
              flags & 0x8000 != 0,              // QR: response
              (flags >> 11) & 0xF == 0,         // OPCODE: query
              flags & 0x000F == 0,              // RCODE: no error
              qd == 1, an >= 1
        else { return [] }

        guard let asked = readName(message, at: &r), !asked.isEmpty, r.skip(4) else { return [] }

        struct Record {
            let owner: String
            let type: UInt16
            let ttl: UInt32
            let rdata: [UInt8]
            let rdataOffset: Int
        }
        var records: [Record] = []
        for _ in 0..<Int(min(an, UInt16(maxRecords))) {
            guard let owner = readName(message, at: &r),
                  let type = r.u16(), let cls = r.u16(),
                  let ttl = r.u32(),
                  let rdLen = r.u16()
            else { break }
            let rdataOffset = r.offset
            guard let rdata = r.take(Int(rdLen)) else { break }
            guard cls == 1 else { continue }
            records.append(Record(owner: owner, type: type, ttl: ttl, rdata: rdata, rdataOffset: rdataOffset))
        }

        // Pass 1: names reachable from the question through CNAMEs (records may be unordered).
        var chain: Set<String> = [asked]
        for _ in 0..<maxCNAMEChain {
            var grew = false
            for rec in records where rec.type == 5 && chain.contains(rec.owner) {
                var rr = Reader(message)
                guard rr.skip(rec.rdataOffset), let target = readName(message, at: &rr) else { continue }
                if chain.insert(target).inserted { grew = true }
            }
            if !grew { break }
        }

        // Pass 2: addresses owned by a name in the chain.
        var out: [DNSAnswer] = []
        for rec in records where rec.type == 1 || rec.type == 28 {
            guard chain.contains(rec.owner),
                  rec.rdata.count == (rec.type == 1 ? 4 : 16),
                  let ip = IPAddress(bytes: rec.rdata)
            else { continue }
            // RFC 2181 section 8: a TTL with the high bit set is treated as zero.
            out.append(DNSAnswer(name: asked, address: ip, ttl: rec.ttl & 0x8000_0000 != 0 ? 0 : rec.ttl))
        }
        return out
    }

    /// Reads a possibly compressed name at the reader's position and advances it past the name's
    /// in-place encoding. Returns the lowercased dotted name, or nil if malformed or looping.
    /// Label bytes must be printable ASCII (0x21...0x7E) and not '.'; only A-Z is lowercased.
    private static func readName(_ msg: [UInt8], at r: inout Reader) -> String? {
        var name: [UInt8] = []
        var pos = r.offset
        var endOfInPlace: Int?
        var hops = 0
        var wireLength = 1   // terminating zero

        while true {
            guard pos < msg.count else { return nil }
            let len = Int(msg[pos])
            if len == 0 {
                pos += 1
                break
            } else if len & 0xC0 == 0xC0 {
                guard pos + 1 < msg.count else { return nil }
                hops += 1
                guard hops <= maxPointerHops else { return nil }
                if endOfInPlace == nil { endOfInPlace = pos + 2 }
                pos = (len & 0x3F) << 8 | Int(msg[pos + 1])
            } else if len & 0xC0 == 0 {
                guard pos + 1 + len <= msg.count else { return nil }
                wireLength += len + 1
                guard wireLength <= 255 else { return nil }
                if !name.isEmpty { name.append(0x2E) }
                for byte in msg[pos + 1..<pos + 1 + len] {
                    guard byte >= 0x21, byte <= 0x7E, byte != 0x2E else { return nil }
                    name.append(byte >= 0x41 && byte <= 0x5A ? byte + 32 : byte)
                }
                pos += 1 + len
            } else {
                return nil   // reserved label types
            }
        }
        let end = endOfInPlace ?? pos
        guard r.skip(end - r.offset) else { return nil }
        return String(decoding: name, as: UTF8.self)
    }
}
