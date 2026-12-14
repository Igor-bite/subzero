import Darwin
import SubzeroCore

/// Builds ICMP echo requests and reads the replies a `SOCK_DGRAM` ICMP socket returns.
///
/// Darwin hands ICMPv4 replies over with the IPv4 header in front (its total length
/// field already rewritten to host order, so it is not used here) and ICMPv6 replies
/// without one. The echo identifier is passed through unchanged. Checksums of replies
/// are not checked: the kernel has verified them, and matching is by identifier, sequence and target.
public enum ICMPPacket {
    static let payload: [UInt8] = Array("SZPROBE!".utf8)

    private enum Kind {
        static let echoReply4: UInt8 = 0, echoRequest4: UInt8 = 8, timeExceeded4: UInt8 = 11
        static let echoReply6: UInt8 = 129, echoRequest6: UInt8 = 128, timeExceeded6: UInt8 = 3
    }

    /// An echo request. The ICMPv4 checksum is filled in; the ICMPv6 one is left zero
    /// for the kernel, which computes it over the pseudo-header.
    public static func echoRequest(id: UInt16, sequence: UInt16, v6: Bool) -> [UInt8] {
        var packet: [UInt8] = [
            v6 ? Kind.echoRequest6 : Kind.echoRequest4, 0, 0, 0,
            UInt8(id >> 8), UInt8(id & 0xFF), UInt8(sequence >> 8), UInt8(sequence & 0xFF),
        ] + payload
        if !v6 {
            let sum = checksum(packet)
            packet[2] = UInt8(sum >> 8)
            packet[3] = UInt8(sum & 0xFF)
        }
        return packet
    }

    /// The hop a reply to our echo `id`/`sequence` towards `target` reveals: `.address` of the
    /// router for Time Exceeded, `.destination` for Echo Reply, `nil` for anything else.
    /// An Echo Reply counts only when it comes from `target`, a Time Exceeded only when the
    /// datagram it quotes went to `target`: another probe that happens to share the identifier
    /// (another prober on the Mac, a reused id) never lands in this fingerprint.
    /// `sender` is the address `recvfrom` reported; an IPv4 header, when present, wins over it.
    public static func parseReply(
        _ bytes: [UInt8], v6: Bool, id: UInt16, sequence: UInt16, target: IPAddress, from sender: IPAddress? = nil
    ) -> Hop? {
        var icmp = bytes[...]
        var source = sender
        if !v6, let first = bytes.first, first >> 4 == 4 {
            let headerLength = Int(first & 0x0F) * 4
            guard headerLength >= 20, bytes.count >= headerLength else { return nil }
            source = IPAddress(bytes: Array(bytes[12..<16]))
            icmp = bytes[headerLength...]
        }
        guard icmp.count >= 8 else { return nil }
        let type = icmp[icmp.startIndex], code = icmp[icmp.startIndex + 1]
        let body = icmp.dropFirst(8)

        switch (v6, type, code) {
        case (false, Kind.echoReply4, 0), (true, Kind.echoReply6, 0):
            return matches(icmp, id: id, sequence: sequence) && source == target ? .destination : nil
        case (false, Kind.timeExceeded4, 0):
            guard let original = embeddedICMPv4(body), original.destination == target,
                  original.icmp.first == Kind.echoRequest4, matches(original.icmp, id: id, sequence: sequence), let source
            else { return nil }
            return .address(source)
        case (true, Kind.timeExceeded6, 0):
            guard let original = embeddedICMPv6(body), original.destination == target,
                  original.icmp.first == Kind.echoRequest6, matches(original.icmp, id: id, sequence: sequence), let source
            else { return nil }
            return .address(source)
        default:
            return nil
        }
    }

    /// RFC 1071 one's-complement sum; over a packet with a valid checksum it is 0.
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count { sum += UInt32(bytes[index]) << 8 }
        while sum > 0xFFFF { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum)
    }

    /// The datagram an ICMPv4 error quotes: the destination in its IPv4 header and its ICMP header (8+ bytes).
    private static func embeddedICMPv4(_ quoted: ArraySlice<UInt8>) -> (destination: IPAddress?, icmp: ArraySlice<UInt8>)? {
        guard let first = quoted.first, first >> 4 == 4 else { return nil }
        let headerLength = Int(first & 0x0F) * 4
        let s = quoted.startIndex
        guard headerLength >= 20, quoted.count >= headerLength + 8,
              quoted[s + 9] == UInt8(IPPROTO_ICMP)
        else { return nil }
        return (IPAddress(bytes: Array(quoted[s + 16..<s + 20])), quoted.dropFirst(headerLength))
    }

    /// The same for ICMPv6: a fixed 40-byte header whose next header is ICMPv6.
    /// Extension headers are not walked; echo requests are sent without them.
    private static func embeddedICMPv6(_ quoted: ArraySlice<UInt8>) -> (destination: IPAddress?, icmp: ArraySlice<UInt8>)? {
        let s = quoted.startIndex
        guard let first = quoted.first, first >> 4 == 6, quoted.count >= 40 + 8,
              quoted[s + 6] == UInt8(IPPROTO_ICMPV6)
        else { return nil }
        return (IPAddress(bytes: Array(quoted[s + 24..<s + 40])), quoted.dropFirst(40))
    }

    /// Identifier and sequence of an ICMP echo header (at least 8 bytes).
    private static func matches(_ header: ArraySlice<UInt8>, id: UInt16, sequence: UInt16) -> Bool {
        let s = header.startIndex
        return UInt16(header[s + 4]) << 8 | UInt16(header[s + 5]) == id
            && UInt16(header[s + 6]) << 8 | UInt16(header[s + 7]) == sequence
    }
}
