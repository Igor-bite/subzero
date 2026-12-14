import Foundation

/// One traceroute position: a router that answered, silence, or the destination.
public enum Hop: Hashable, Codable, Sendable {
    case silent
    case address(IPAddress)
    case destination
}

extension IPAddress: Codable {
    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let ip = IPAddress(text) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid IP address: \(text)"))
        }
        self = ip
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// The sequence of hops a path takes. Silence is a value, not a gap: a hop that
/// does not answer is part of the path's identity.
public struct PathFingerprint: Hashable, Codable, Sendable {
    public let hops: [Hop]

    /// Nothing follows `.destination`, so the hops are cut after the first one.
    public init(hops: [Hop]) {
        if let end = hops.firstIndex(of: .destination) {
            self.hops = Array(hops[...end])
        } else {
            self.hops = hops
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(hops: try container.decode([Hop].self, forKey: .hops))
    }

    private enum CodingKeys: String, CodingKey { case hops }

    /// True when there are hops and none of them answered.
    public var isSilent: Bool {
        !hops.isEmpty && hops.allSatisfy { $0 == .silent }
    }

    /// Two consecutive passes that agree make a stable fingerprint; otherwise nil.
    public static func stabilized(_ a: [Hop], _ b: [Hop]) -> PathFingerprint? {
        a == b ? PathFingerprint(hops: a) : nil
    }

    /// Per position, the value held by a strict majority of passes, else silence.
    /// Shorter passes count as silent beyond their end.
    public static func majority(_ passes: [[Hop]]) -> PathFingerprint {
        let length = passes.map(\.count).max() ?? 0
        var result: [Hop] = []
        for position in 0..<length {
            var counts: [Hop: Int] = [:]
            for pass in passes {
                counts[position < pass.count ? pass[position] : .silent, default: 0] += 1
            }
            if let (hop, count) = counts.max(by: { $0.value < $1.value }), count * 2 > passes.count {
                result.append(hop)
            } else {
                result.append(.silent)
            }
        }
        return PathFingerprint(hops: result)
    }

    /// Same length and at most one differing position.
    public func nearlyMatches(_ other: PathFingerprint) -> Bool {
        guard hops.count == other.hops.count else { return false }
        return zip(hops, other.hops).filter { $0 != $1 }.count <= 1
    }

    public var display: String {
        if isSilent { return "тишина" }
        return hops.map { hop in
            switch hop {
            case .silent: "*"
            case .address(let ip): ip.description
            case .destination: "назначение"
            }
        }.joined(separator: " → ")
    }
}

/// A path as seen from one interface.
public struct PathKey: Hashable, Codable, Sendable {
    public let interface: String
    public let fingerprint: PathFingerprint

    public init(interface: String, fingerprint: PathFingerprint) {
        self.interface = interface
        self.fingerprint = fingerprint
    }
}

public enum PathLabel: String, Codable, Sendable {
    case vpn
    case direct
}

public enum FingerprintState: Equatable, Sendable {
    case unknown
    case failed
    case known(PathFingerprint)
}
