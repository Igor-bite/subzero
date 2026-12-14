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

    /// A and AAAA answers of a successful response (QR=1, RCODE=0). Names are the lowercased QNAME
    /// of the first question, so CNAME chains collapse to the name that was asked for.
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
              flags & 0x8000 != 0,        // QR: response
              flags & 0x000F == 0,        // RCODE: no error
              qd >= 1, an >= 1
        else { return [] }

        var questionName: String?
        for i in 0..<Int(min(qd, 16)) {
            guard let name = readName(message, at: &r), r.skip(4) else { return [] }
            if i == 0 { questionName = name }
        }
        guard let asked = questionName, !asked.isEmpty else { return [] }

        var out: [DNSAnswer] = []
        for _ in 0..<Int(min(an, UInt16(maxRecords))) {
            guard readName(message, at: &r) != nil,
                  let type = r.u16(), r.skip(2),
                  let ttl = r.u32(),
                  let rdLen = r.u16(),
                  let rdata = r.take(Int(rdLen))
            else { break }
            guard type == 1 || type == 28 else { continue }
            guard rdata.count == (type == 1 ? 4 : 16), let ip = IPAddress(bytes: rdata) else { continue }
            out.append(DNSAnswer(name: asked, address: ip, ttl: ttl))
        }
        return out
    }

    /// Reads a possibly compressed name at the reader's position and advances it past the name's
    /// in-place encoding. Returns the lowercased dotted name, or nil if malformed or looping.
    private static func readName(_ msg: [UInt8], at r: inout Reader) -> String? {
        var labels: [String] = []
        var pos = r.offset
        var endOfInPlace: Int?
        var hops = 0
        var total = 0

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
                total += len + 1
                guard total <= 255 else { return nil }
                labels.append(String(decoding: msg[pos + 1..<pos + 1 + len], as: UTF8.self).lowercased())
                pos += 1 + len
            } else {
                return nil   // reserved label types
            }
        }
        let end = endOfInPlace ?? pos
        guard r.skip(end - r.offset) else { return nil }
        return labels.joined(separator: ".")
    }
}
