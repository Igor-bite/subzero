import Testing
@testable import SubzeroCore

// Hand-assembled per RFC 1035 / RFC 3596.

private func u16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
private func u32(_ v: Int) -> [UInt8] { u16(v >> 16) + u16(v & 0xffff) }

private func labels(_ name: String) -> [UInt8] {
    var out: [UInt8] = []
    for l in name.split(separator: ".") { out.append(UInt8(l.utf8.count)); out += Array(l.utf8) }
    return out + [0]
}

private func header(id: Int = 0x1234, flags: Int, qd: Int, an: Int) -> [UInt8] {
    u16(id) + u16(flags) + u16(qd) + u16(an) + u16(0) + u16(0)
}

private let ptrToQuestion: [UInt8] = [0xC0, 0x0C]

private func question(_ name: String, type: Int) -> [UInt8] { labels(name) + u16(type) + u16(1) }

private func record(name: [UInt8], type: Int, ttl: Int, rdata: [UInt8]) -> [UInt8] {
    name + u16(type) + u16(1) + u32(ttl) + u16(rdata.count) + rdata
}

private func aResponse() -> [UInt8] {
    header(flags: 0x8180, qd: 1, an: 1)
        + question("example.com", type: 1)
        + record(name: ptrToQuestion, type: 1, ttl: 300, rdata: [192, 0, 2, 1])
}

@Test func dnsAAnswer() {
    let r = DNSMessage.answers(in: aResponse(), overTCP: false)
    #expect(r == [DNSAnswer(name: "example.com", address: IPAddress("192.0.2.1")!, ttl: 300)])
}

@Test func dnsAAAAAnswer() {
    let v6 = IPAddress("2001:db8::1")!.bytes
    let msg = header(flags: 0x8180, qd: 1, an: 1)
        + question("Example.com", type: 28)
        + record(name: ptrToQuestion, type: 28, ttl: 60, rdata: v6)
    let r = DNSMessage.answers(in: msg, overTCP: false)
    #expect(r == [DNSAnswer(name: "example.com", address: IPAddress("2001:db8::1")!, ttl: 60)])
}

@Test func dnsCNAMEChainUsesQuestionName() {
    // www.example.com CNAME edge.example.net ; edge.example.net A 192.0.2.7, 192.0.2.8
    let q = question("www.example.com", type: 1)
    let cnameTarget = labels("edge.example.net")
    let cnameOffset = 12 + q.count + 2 + 2 + 2 + 4 + 2   // start of the CNAME rdata
    let msg = header(flags: 0x8180, qd: 1, an: 3)
        + q
        + record(name: ptrToQuestion, type: 5, ttl: 100, rdata: cnameTarget)
        + record(name: [0xC0, UInt8(cnameOffset)], type: 1, ttl: 30, rdata: [192, 0, 2, 7])
        + record(name: [0xC0, UInt8(cnameOffset)], type: 1, ttl: 30, rdata: [192, 0, 2, 8])
    let r = DNSMessage.answers(in: msg, overTCP: false)
    #expect(r.map(\.name) == ["www.example.com", "www.example.com"])
    #expect(r.map(\.address.description) == ["192.0.2.7", "192.0.2.8"])
    #expect(r.allSatisfy { $0.ttl == 30 })
}

@Test func dnsOverTCPLengthPrefix() {
    let m = aResponse()
    let framed = u16(m.count) + m
    #expect(DNSMessage.answers(in: framed, overTCP: true).count == 1)
    #expect(DNSMessage.answers(in: m, overTCP: true).isEmpty)
    #expect(DNSMessage.answers(in: framed, overTCP: false).isEmpty)
}

@Test func dnsQueryIsIgnored() {
    var m = aResponse()
    m[2] = 0x01; m[3] = 0x00   // QR=0
    #expect(DNSMessage.answers(in: m, overTCP: false).isEmpty)
}

@Test func dnsErrorRcodeIsIgnored() {
    var m = aResponse()
    m[3] = 0x83   // NXDOMAIN
    #expect(DNSMessage.answers(in: m, overTCP: false).isEmpty)
}

@Test func dnsCompressionLoopIsRejected() {
    // Question name is a pointer to itself.
    let msg = header(flags: 0x8180, qd: 1, an: 1)
        + [0xC0, 0x0C] + u16(1) + u16(1)
        + record(name: ptrToQuestion, type: 1, ttl: 1, rdata: [192, 0, 2, 1])
    #expect(DNSMessage.answers(in: msg, overTCP: false).isEmpty)

    // Answer owner name loops through two pointers; CNAME-less, so it is simply skipped/ignored safely.
    let q = question("example.com", type: 1)
    let loopAt = 12 + q.count
    let msg2 = header(flags: 0x8180, qd: 1, an: 1) + q
        + [0xC0, UInt8(loopAt + 2), 0xC0, UInt8(loopAt)]
        + u16(5) + u16(1) + u32(1) + u16(2) + [0xC0, UInt8(loopAt)]
    #expect(DNSMessage.answers(in: msg2, overTCP: false).isEmpty)
}

@Test func dnsSurvivesTruncation() {
    let m = aResponse()
    for n in 0...m.count {
        let r = DNSMessage.answers(in: Array(m.prefix(n)), overTCP: false)
        #expect(r.count <= 1)
    }
    let framed = u16(m.count) + m
    for n in 0...framed.count { _ = DNSMessage.answers(in: Array(framed.prefix(n)), overTCP: true) }
    for i in 0..<m.count {
        var x = m; x[i] = 0xFF
        _ = DNSMessage.answers(in: x, overTCP: false)
    }
}

@Test func dnsForeignOwnerIsIgnored() {
    let msg = header(flags: 0x8180, qd: 1, an: 2)
        + question("www.example.com", type: 1)
        + record(name: ptrToQuestion, type: 1, ttl: 5, rdata: [192, 0, 2, 1])
        + record(name: labels("other.net"), type: 1, ttl: 5, rdata: [192, 0, 2, 9])
    let r = DNSMessage.answers(in: msg, overTCP: false)
    #expect(r.map(\.address.description) == ["192.0.2.1"])
}

@Test func dnsUnorderedCNAMEChain() {
    let q = question("www.example.com", type: 1)
    let msg = header(flags: 0x8180, qd: 1, an: 2) + q
        + record(name: labels("edge.example.net"), type: 1, ttl: 5, rdata: [192, 0, 2, 7])
        + record(name: ptrToQuestion, type: 5, ttl: 5, rdata: labels("edge.example.net"))
    #expect(DNSMessage.answers(in: msg, overTCP: false).map(\.address.description) == ["192.0.2.7"])
}

@Test func dnsNonASCIILabelIsRejected() {
    // KELVIN SIGN (E2 84 AA) in the question name.
    let kelvin: [UInt8] = [3, 0xE2, 0x84, 0xAA, 3] + Array("com".utf8) + [0]
    let msg = header(flags: 0x8180, qd: 1, an: 1) + kelvin + u16(1) + u16(1)
        + record(name: ptrToQuestion, type: 1, ttl: 5, rdata: [192, 0, 2, 1])
    #expect(DNSMessage.answers(in: msg, overTCP: false).isEmpty)

    // A '.' byte inside a label.
    let dotted: [UInt8] = [3, 0x61, 0x2E, 0x62, 3] + Array("com".utf8) + [0]
    let msg2 = header(flags: 0x8180, qd: 1, an: 1) + dotted + u16(1) + u16(1)
        + record(name: ptrToQuestion, type: 1, ttl: 5, rdata: [192, 0, 2, 1])
    #expect(DNSMessage.answers(in: msg2, overTCP: false).isEmpty)
}

@Test func dnsClassOpcodeQdcountAndTTL() {
    var m = aResponse()
    m[2] = 0x88   // OPCODE 1
    #expect(DNSMessage.answers(in: m, overTCP: false).isEmpty)

    var two = aResponse()
    two[5] = 2    // qdcount 2
    #expect(DNSMessage.answers(in: two, overTCP: false).isEmpty)

    let chaos = header(flags: 0x8180, qd: 1, an: 1) + question("example.com", type: 1)
        + ptrToQuestion + u16(1) + u16(3) + u32(5) + u16(4) + [192, 0, 2, 1]
    #expect(DNSMessage.answers(in: chaos, overTCP: false).isEmpty)

    let hi = header(flags: 0x8180, qd: 1, an: 1) + question("example.com", type: 1)
        + record(name: ptrToQuestion, type: 1, ttl: 0x8000_0001, rdata: [192, 0, 2, 1])
    #expect(DNSMessage.answers(in: hi, overTCP: false).first?.ttl == 0)
}
