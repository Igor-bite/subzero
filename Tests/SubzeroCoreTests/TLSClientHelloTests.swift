import Testing
@testable import SubzeroCore

// Hand-assembled per RFC 8446 section 4.1.2 / RFC 6066 section 3.

private func u16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
private func u24(_ v: Int) -> [UInt8] { [UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }

private func clientHello(host: String?, extraExtensionFirst: Bool = false) -> [UInt8] {
    var ext: [UInt8] = []
    if extraExtensionFirst {
        // supported_groups (10): x25519
        ext += u16(10) + u16(4) + u16(2) + u16(0x001d)
    }
    if let host {
        let name = Array(host.utf8)
        let entry: [UInt8] = [0] + u16(name.count) + name
        let list = u16(entry.count) + entry
        ext += u16(0) + u16(list.count) + list
    }
    // supported_versions (43): TLS 1.3
    ext += u16(43) + u16(3) + [2, 0x03, 0x04]

    var body: [UInt8] = [0x03, 0x03]
    body += [UInt8](repeating: 0xAB, count: 32)   // random
    body += [0]                                   // session id
    body += u16(2) + [0x13, 0x01]                 // cipher suites
    body += [1, 0]                                // compression
    body += u16(ext.count) + ext
    let handshake: [UInt8] = [0x01] + u24(body.count) + body
    return [0x16, 0x03, 0x01] + u16(handshake.count) + handshake
}

@Test func sniFromClientHello() {
    let bytes = clientHello(host: "example.com")
    #expect(TLSClientHello.serverName(in: bytes) == "example.com")
    #expect(TLSClientHello.serverName(in: clientHello(host: "example.com", extraExtensionFirst: true)) == "example.com")
}

@Test func sniLowercased() {
    #expect(TLSClientHello.serverName(in: clientHello(host: "Example.COM")) == "example.com")
}

@Test func sniAbsentGivesNil() {
    #expect(TLSClientHello.serverName(in: clientHello(host: nil)) == nil)
}

@Test func notHandshakeGivesNil() {
    var bytes = clientHello(host: "example.com")
    bytes[0] = 0x17   // application data
    #expect(TLSClientHello.serverName(in: bytes) == nil)
    #expect(TLSClientHello.serverName(in: []) == nil)
    #expect(TLSClientHello.serverName(in: Array("GET / HTTP/1.1\r\n".utf8)) == nil)
}

@Test func sniSurvivesTruncation() {
    let bytes = clientHello(host: "example.com")
    for n in 0...bytes.count {
        let r = TLSClientHello.serverName(in: Array(bytes.prefix(n)))
        #expect(r == nil || r == "example.com")
    }
    // Garbage bytes after a valid header must not trap either.
    for i in 0..<bytes.count {
        var mutated = bytes
        mutated[i] = 0xFF
        _ = TLSClientHello.serverName(in: mutated)
    }
}

@Test func sniAcrossSplitRecords() {
    let whole = clientHello(host: "example.com")
    let handshake = Array(whole.dropFirst(5))
    let cut = 20
    let a = handshake.prefix(cut), b = handshake.dropFirst(cut)
    let split = [0x16, 0x03, 0x01] + u16(a.count) + a + [0x16, 0x03, 0x01] + u16(b.count) + b
    #expect(TLSClientHello.serverName(in: split.map { $0 }) == "example.com")
}

@Test func sniFoundInTruncatedClientHello() {
    // SNI first, then a large extension that is cut off by the peek window.
    var ext: [UInt8] = []
    let name = Array("example.com".utf8)
    let entry: [UInt8] = [0] + u16(name.count) + name
    let list = u16(entry.count) + entry
    ext += u16(0) + u16(list.count) + list
    ext += u16(51) + u16(1500) + [UInt8](repeating: 0x11, count: 1500)   // big key_share

    var body: [UInt8] = [0x03, 0x03] + [UInt8](repeating: 0xAB, count: 32) + [0]
    body += u16(2) + [0x13, 0x01] + [1, 0] + u16(ext.count) + ext
    let handshake: [UInt8] = [0x01] + u24(body.count) + body
    let full = [0x16, 0x03, 0x01] + u16(handshake.count) + handshake
    let cut = Array(full.prefix(300))
    #expect(cut.count < full.count)
    #expect(TLSClientHello.serverName(in: cut) == "example.com")

    // Cut inside the SNI extension -> nil.
    let sniStart = 5 + 4 + 2 + 32 + 1 + 4 + 2 + 2
    for n in 0..<(sniStart + 4 + list.count) {
        #expect(TLSClientHello.serverName(in: Array(full.prefix(n))) == nil)
    }
}
