/// Extracts the SNI host name from the first bytes of a TCP stream carrying a TLS ClientHello.
///
/// Runs on untrusted bytes inside a system extension: every read is bounds-checked, there are no
/// traps and loops are bounded by the input size (at most `maxBytes`).
public enum TLSClientHello {
    /// Only this many leading bytes of the stream are ever looked at.
    static let maxBytes = 2048

    /// The lowercased `host_name` of the first ClientHello, or nil if the bytes are not a complete
    /// ClientHello carrying one. The handshake may be split over several consecutive TLS records.
    public static func serverName(in bytes: [UInt8]) -> String? {
        let data = bytes.count > maxBytes ? Array(bytes.prefix(maxBytes)) : bytes
        guard let hello = firstHandshakeMessage(in: data), hello.first == 0x01 else { return nil }

        // Handshake header: type(1) length(3). Body follows.
        var r = Reader(hello)
        guard r.skip(4),
              r.skip(2),             // legacy_version
              r.skip(32),            // random
              let sidLen = r.u8(), r.skip(Int(sidLen)),
              let csLen = r.u16(), r.skip(Int(csLen)),
              let cmLen = r.u8(), r.skip(Int(cmLen)),
              let extLen = r.u16(),
              var exts = r.sub(Int(extLen))
        else { return nil }

        while let type = exts.u16(), let len = exts.u16() {
            guard var body = exts.sub(Int(len)) else { return nil }
            guard type == 0 else { continue }
            guard let listLen = body.u16(), var list = body.sub(Int(listLen)) else { return nil }
            while let nameType = list.u8(), let nameLen = list.u16() {
                guard let raw = list.take(Int(nameLen)) else { return nil }
                if nameType == 0 { return normalized(raw) }
            }
            return nil
        }
        return nil
    }

    /// Concatenates handshake-record payloads until one complete handshake message is available.
    private static func firstHandshakeMessage(in data: [UInt8]) -> [UInt8]? {
        var r = Reader(data)
        var message: [UInt8] = []
        while let contentType = r.u8() {
            guard contentType == 0x16,                    // handshake
                  r.skip(2),                              // record version
                  let len = r.u16(),
                  let payload = r.take(Int(len))
            else { return nil }
            message += payload
            if message.count >= 4 {
                let total = 4 + (Int(message[1]) << 16 | Int(message[2]) << 8 | Int(message[3]))
                if message.count >= total { return Array(message.prefix(total)) }
            }
        }
        return nil
    }

    private static func normalized(_ raw: [UInt8]) -> String? {
        guard !raw.isEmpty, raw.count <= 253 else { return nil }
        // Host names are ASCII; anything else is not a usable SNI.
        guard raw.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else { return nil }
        return String(decoding: raw, as: UTF8.self).lowercased()
    }
}

/// Bounds-checked forward-only byte reader. Never traps.
struct Reader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - offset }

    mutating func u8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    mutating func u32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        defer { offset += 4 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, remaining >= n else { return false }
        offset += n
        return true
    }

    mutating func take(_ n: Int) -> [UInt8]? {
        guard n >= 0, remaining >= n else { return nil }
        defer { offset += n }
        return Array(bytes[offset..<offset + n])
    }

    mutating func sub(_ n: Int) -> Reader? {
        take(n).map { Reader($0) }
    }
}
