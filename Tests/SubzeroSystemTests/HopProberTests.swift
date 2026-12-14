import Foundation
import Testing
import SubzeroCore
@testable import SubzeroSystem

@Suite struct HopProberTests {
    private func ip(_ s: String) -> IPAddress { IPAddress(s)! }

    private func fixture(_ name: String) throws -> [UInt8] {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "bin", subdirectory: "Fixtures"))
        return [UInt8](try Data(contentsOf: url))
    }

    // Fixtures: echo id 0x1234; sequence 4 (v4 time exceeded), 1 (v4 echo reply),
    // 7 (v6 time exceeded), 5 (v6 echo reply). The probes went to 203.0.113.99 (v4)
    // and 2001:db8::99 (v6); the v6 echo reply carries no header, its sender comes from recvfrom.
    private var target4: IPAddress { ip("203.0.113.99") }
    private var target6: IPAddress { ip("2001:db8::99") }

    @Test func parsesTimeExceededWithIPHeader() throws {
        let bytes = try fixture("icmp-v4-time-exceeded")
        #expect(ICMPPacket.parseReply(bytes, v6: false, id: 0x1234, sequence: 4, target: target4) == .address(ip("203.0.113.7")))
    }

    @Test func parsesTimeExceededWithoutIPHeader() throws {
        let bytes = try fixture("icmp-v4-time-exceeded-noip")
        let hop = ICMPPacket.parseReply(bytes, v6: false, id: 0x1234, sequence: 4, target: target4, from: ip("203.0.113.7"))
        #expect(hop == .address(ip("203.0.113.7")))
        // Without a header the sender is known only from recvfrom.
        #expect(ICMPPacket.parseReply(bytes, v6: false, id: 0x1234, sequence: 4, target: target4) == nil)
    }

    @Test func parsesEchoReply() throws {
        #expect(ICMPPacket.parseReply(try fixture("icmp-v4-echo-reply"), v6: false, id: 0x1234, sequence: 1, target: target4) == .destination)
        #expect(ICMPPacket.parseReply(
            try fixture("icmp-v6-echo-reply"), v6: true, id: 0x1234, sequence: 5, target: target6, from: target6) == .destination)
    }

    @Test func ignoresForeignID() throws {
        let exceeded = try fixture("icmp-v4-time-exceeded")
        #expect(ICMPPacket.parseReply(exceeded, v6: false, id: 0x4321, sequence: 4, target: target4) == nil)
        #expect(ICMPPacket.parseReply(exceeded, v6: false, id: 0x1234, sequence: 5, target: target4) == nil)
        let reply = try fixture("icmp-v4-echo-reply")
        #expect(ICMPPacket.parseReply(reply, v6: false, id: 0x4321, sequence: 1, target: target4) == nil)
        #expect(ICMPPacket.parseReply(reply, v6: false, id: 0x1234, sequence: 2, target: target4) == nil)
        let reply6 = try fixture("icmp-v6-echo-reply")
        #expect(ICMPPacket.parseReply(reply6, v6: true, id: 0x4321, sequence: 5, target: target6, from: target6) == nil)
    }

    /// Another probe with the same id and sequence (another prober, a reused id) went elsewhere: not ours.
    @Test func ignoresReplyAboutAnotherTarget() throws {
        let other4 = ip("198.51.100.1"), other6 = ip("2001:db8::77")
        #expect(ICMPPacket.parseReply(try fixture("icmp-v4-echo-reply"), v6: false, id: 0x1234, sequence: 1, target: other4) == nil)
        #expect(ICMPPacket.parseReply(try fixture("icmp-v4-time-exceeded"), v6: false, id: 0x1234, sequence: 4, target: other4) == nil)
        #expect(ICMPPacket.parseReply(
            try fixture("icmp-v4-time-exceeded-noip"), v6: false, id: 0x1234, sequence: 4, target: other4, from: ip("203.0.113.7")) == nil)
        #expect(ICMPPacket.parseReply(
            try fixture("icmp-v6-echo-reply"), v6: true, id: 0x1234, sequence: 5, target: target6, from: other6) == nil)
        #expect(ICMPPacket.parseReply(
            try fixture("icmp-v6-time-exceeded"), v6: true, id: 0x1234, sequence: 7, target: other6, from: ip("2001:db8::1")) == nil)
    }

    @Test func ignoresOwnEchoRequest() {
        // On loopback an ICMPv6 socket also receives the request it sent.
        let request = ICMPPacket.echoRequest(id: 0x1234, sequence: 5, v6: true)
        #expect(ICMPPacket.parseReply(request, v6: true, id: 0x1234, sequence: 5, target: ip("::1"), from: ip("::1")) == nil)
        let request4 = ICMPPacket.echoRequest(id: 0x1234, sequence: 5, v6: false)
        #expect(ICMPPacket.parseReply(request4, v6: false, id: 0x1234, sequence: 5, target: ip("127.0.0.1"), from: ip("127.0.0.1")) == nil)
    }

    @Test func parsesICMPv6TimeExceeded() throws {
        let bytes = try fixture("icmp-v6-time-exceeded")
        let router = ip("2001:db8::1")
        #expect(ICMPPacket.parseReply(bytes, v6: true, id: 0x1234, sequence: 7, target: target6, from: router) == .address(router))
        #expect(ICMPPacket.parseReply(bytes, v6: true, id: 0x1234, sequence: 8, target: target6, from: router) == nil)
        // An ICMPv4 reading of the same bytes is not a match.
        #expect(ICMPPacket.parseReply(bytes, v6: false, id: 0x1234, sequence: 7, target: target6, from: router) == nil)
    }

    @Test func parsingSurvivesTruncation() throws {
        let cases: [(String, Bool, UInt16, IPAddress, IPAddress, Hop)] = [
            ("icmp-v4-time-exceeded", false, 4, target4, ip("203.0.113.7"), .address(ip("203.0.113.7"))),
            ("icmp-v4-time-exceeded-noip", false, 4, target4, ip("203.0.113.7"), .address(ip("203.0.113.7"))),
            ("icmp-v4-echo-reply", false, 1, target4, ip("203.0.113.7"), .destination),
            ("icmp-v6-time-exceeded", true, 7, target6, ip("2001:db8::1"), .address(ip("2001:db8::1"))),
            ("icmp-v6-echo-reply", true, 5, target6, target6, .destination),
        ]
        for (name, v6, sequence, target, sender, full) in cases {
            let bytes = try fixture(name)
            #expect(ICMPPacket.parseReply(bytes, v6: v6, id: 0x1234, sequence: sequence, target: target, from: sender) == full, "\(name)")
            for length in 0..<bytes.count {
                let hop = ICMPPacket.parseReply(
                    Array(bytes.prefix(length)), v6: v6, id: 0x1234, sequence: sequence, target: target, from: sender)
                #expect(hop == nil || hop == full, "\(name) cut at \(length)")
            }
        }
    }

    /// Two probes running at once never share an echo id.
    @Test func echoIdentifiersDiffer() {
        let ids = (0..<1000).map { _ in HopProber.nextIdentifier() }
        #expect(Set(ids).count == ids.count)
        #expect(!ids.contains(0))
    }

    @Test func echoRequestChecksum() {
        let packet = ICMPPacket.echoRequest(id: 0xBEEF, sequence: 0x0102, v6: false)
        #expect(packet[0] == 8 && packet[1] == 0)
        #expect(Array(packet[4..<8]) == [0xBE, 0xEF, 0x01, 0x02])
        #expect(ICMPPacket.checksum(packet) == 0)
        #expect(ICMPPacket.echoRequest(id: 1, sequence: 1, v6: true)[0] == 128)
    }

    @Test(.timeLimit(.minutes(1)))
    func probingLoopbackReachesDestination() async {
        let state = await HopProber().fingerprint(to: ip("127.0.0.1"), depth: 3)
        #expect(state == .known(PathFingerprint(hops: [.destination])))
    }
}
