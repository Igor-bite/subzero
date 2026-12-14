import Foundation
import Network   // its own IPAddress shadows SubzeroCore.IPAddress in this file
import SubzeroCore

/// An address and port read from a flow's endpoint (`remoteFlowEndpoint` / `localFlowEndpoint`,
/// which the Swift overlay hands over as `NWEndpoint` rather than `nw_endpoint_t`).
struct Endpoint {
    let address: SubzeroCore.IPAddress
    let port: UInt16

    init(address: SubzeroCore.IPAddress, port: UInt16) {
        self.address = address
        self.port = port
    }

    /// Address endpoints only (a name endpoint carries no IP). The unspecified address
    /// (`0.0.0.0`, `::`) gives nil: the socket is not bound yet.
    init?(_ endpoint: NWEndpoint?) {
        guard case .hostPort(let host, let port)? = endpoint else { return nil }
        let bytes: Data
        switch host {
        case .ipv4(let address): bytes = address.rawValue
        case .ipv6(let address): bytes = address.rawValue
        default: return nil
        }
        // A dual-stack socket talking IPv4 reports `::ffff:a.b.c.d`: the rest of Subzero (routes,
        // fingerprints, libproc flows) knows it as `a.b.c.d`. Unmapped first, so `::ffff:0.0.0.0`
        // counts as unspecified too.
        guard let address = SubzeroCore.IPAddress(bytes: [UInt8](bytes))?.unmapped,
              address.bytes.contains(where: { $0 != 0 })
        else { return nil }
        self.address = address
        self.port = port.rawValue
    }
}

/// Address → name pairs from DNS answers seen by the filter. In memory only; each entry
/// lives for its record's TTL, at most an hour, and the cache holds at most 4096 entries.
/// Not thread-safe: used on the provider's serial queue. Times are a clock that keeps
/// running during sleep, so TTLs expire across it.
struct DNSCache {
    static let maxTTL: TimeInterval = 3600
    static let maxEntries = 4096

    private var entries: [SubzeroCore.IPAddress: (name: String, expires: TimeInterval)] = [:]

    var count: Int { entries.count }

    mutating func insert(_ answers: [DNSAnswer], now: TimeInterval) {
        for answer in answers where answer.ttl > 0 {
            if entries[answer.address] == nil, entries.count >= Self.maxEntries { makeRoom(now: now) }
            let ttl = min(TimeInterval(answer.ttl), Self.maxTTL)
            entries[answer.address] = (answer.name, now + ttl)
        }
    }

    func name(for address: SubzeroCore.IPAddress, now: TimeInterval) -> String? {
        guard let entry = entries[address], entry.expires > now else { return nil }
        return entry.name
    }

    /// Drops expired entries; if that frees nothing, the eighth that expires soonest.
    private mutating func makeRoom(now: TimeInterval) {
        entries = entries.filter { $0.value.expires > now }
        guard entries.count >= Self.maxEntries else { return }
        let soonest = entries.sorted { $0.value.expires < $1.value.expires }.prefix(Self.maxEntries / 8)
        for (address, _) in soonest { entries[address] = nil }
    }
}

enum HostNames {
    /// The flow's domain: the name the program connected by (`remoteHostname`), else the last
    /// DNS answer for the address. An IP literal is not a name.
    static func host(
        remoteHostname: String?, remote: SubzeroCore.IPAddress, cache: DNSCache, now: TimeInterval
    ) -> (host: String, source: HostSource)? {
        if let name = remoteHostname?.trimmingCharacters(in: .whitespaces), !name.isEmpty, SubzeroCore.IPAddress(name) == nil {
            return (name.lowercased(), .system)
        }
        if let name = cache.name(for: remote, now: now) { return (name, .dns) }
        return nil
    }
}
