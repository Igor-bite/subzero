import Foundation

/// What is allowed: countries (ISO 3166-1 alpha-2) and explicit addresses/subnets.
public struct AllowRules: Sendable, Equatable {
    public var countries: Set<String>
    public var networks: [IPNetwork]

    public init(countries: [String], networks: [String]) {
        self.countries = Set(countries.map { $0.trimmingCharacters(in: .whitespaces).uppercased() }.filter { $0.count == 2 })
        self.networks = networks.compactMap(IPNetwork.init)
    }

    public func allows(_ ip: IPAddress, country: String?) -> Bool {
        if networks.contains(where: { $0.contains(ip) }) { return true }
        if let country, countries.contains(country.uppercased()) { return true }
        return false
    }
}

/// How independent "what is my IP" services answered.
public enum Consensus: Equatable, Sendable {
    /// Nobody answered.
    case none
    /// Everyone who answered named the same address.
    case agreed(IPAddress, votes: Int)
    /// Services named different addresses (votes per address): a leak or split routing,
    /// unless every one of them is allowed.
    case disagreement([IPAddress: Int])

    public init(answers: [IPAddress]) {
        guard !answers.isEmpty else { self = .none; return }
        let votes = answers.reduce(into: [IPAddress: Int]()) { $0[$1, default: 0] += 1 }
        if votes.count > 1 {
            self = .disagreement(votes)
        } else {
            self = .agreed(answers[0], votes: answers.count)
        }
    }

    public var agreedIP: IPAddress? {
        if case .agreed(let ip, _) = self { return ip }
        return nil
    }

    /// Every address named, sorted.
    public var addresses: [IPAddress] {
        switch self {
        case .none: []
        case .agreed(let ip, _): [ip]
        case .disagreement(let votes): votes.keys.sorted()
        }
    }

    /// How many services answered with an address.
    public var answerCount: Int {
        switch self {
        case .none: 0
        case .agreed(_, let votes): votes
        case .disagreement(let votes): votes.values.reduce(0, +)
        }
    }

    /// Services disagree and no single address has the most votes.
    public var isTie: Bool {
        guard case .disagreement(let votes) = self, let most = votes.values.max() else { return false }
        return votes.values.filter { $0 == most }.count > 1
    }

    /// The agreed address, or the one most services named (a tie goes to the first in sorted order).
    public var primaryIP: IPAddress? {
        switch self {
        case .none: return nil
        case .agreed(let ip, _): return ip
        case .disagreement(let votes):
            let most = votes.values.max() ?? 0
            return votes.keys.sorted().first { votes[$0] == most }
        }
    }
}

/// Address family of an IP check service.
public enum IPFamily: String, Sendable, CaseIterable {
    case v4, v6
}

/// What one "what is my IP" service answered in one check.
public struct ServiceAnswer: Equatable, Sendable {
    /// Why a service gave no usable address. The texts live in the app.
    public enum Failure: Equatable, Sendable {
        /// No answer in time.
        case timeout
        /// Answered with an HTTP status other than 200.
        case http(Int)
        /// The body is not an IP address.
        case notAnIP
        /// An address of the other family (IPv6 from an IPv4 service, or the reverse): not counted.
        case wrongFamily(IPAddress)
        /// The request failed (`URLError` code: no host, no connection, TLS…).
        case network(code: Int)
    }

    /// Service host, e.g. "api.ipify.org".
    public var service: String
    public var family: IPFamily
    /// The address it named; nil on failure.
    public var ip: IPAddress?
    public var failure: Failure?
    /// How long the request took, seconds.
    public var duration: TimeInterval

    public init(service: String, family: IPFamily, ip: IPAddress?, failure: Failure? = nil, duration: TimeInterval) {
        self.service = service
        self.family = family
        self.ip = ip
        self.failure = failure
        self.duration = duration
    }
}

public struct NetworkSnapshot: Equatable, Sendable {
    public var ipv4: Consensus
    public var ipv6: Consensus
    /// Country codes resolved for every answered address and the DNS resolver.
    public var countries: [IPAddress: String]
    /// Address the DNS resolver uses to reach the internet (as seen by
    /// `whoami.akamai.net`), or nil if not checked / not determined.
    public var dnsResolver: IPAddress?
    /// What each service answered, IPv4 services first; empty when not recorded.
    public var services: [ServiceAnswer]

    public init(
        ipv4: Consensus, ipv6: Consensus, countries: [IPAddress: String], dnsResolver: IPAddress? = nil,
        services: [ServiceAnswer] = []
    ) {
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.countries = countries
        self.dnsResolver = dnsResolver
        self.services = services
    }

    /// Main external address: IPv4, else IPv6; when services disagree, the address most of them named.
    public var primaryIP: IPAddress? { ipv4.primaryIP ?? ipv6.primaryIP }

    /// Countries the services see as the exit: of every address named in the main family (IPv4, else IPv6).
    /// One country when services agree; when they disagree, each address's.
    public var exitCountries: Set<String> {
        let family = ipv4 != .none ? ipv4 : ipv6
        return Set(family.addresses.compactMap { countries[$0]?.uppercased() })
    }
}

/// Services named different addresses, and every one of them is allowed: a warning, not a block.
public struct IPDisagreement: Equatable, Sendable {
    /// The addresses named: IPv4 first, then IPv6, each sorted.
    public var addresses: [IPAddress]
    /// Their countries, where known.
    public var countries: [IPAddress: String]

    public init(addresses: [IPAddress], countries: [IPAddress: String]) {
        self.addresses = addresses
        self.countries = countries
    }
}

/// The disagreement to warn about: services named different addresses, yet the verdict is "allowed"
/// (every address is allowed and nothing else blocks). Nil when services agree or apps are blocked.
public func allowedDisagreement(in snapshot: NetworkSnapshot, rules: AllowRules, settings: PolicySettings) -> IPDisagreement? {
    var addresses: [IPAddress] = []
    if case .disagreement = snapshot.ipv4 { addresses += snapshot.ipv4.addresses }
    if settings.checkIPv6, case .disagreement = snapshot.ipv6 { addresses += snapshot.ipv6.addresses }
    guard !addresses.isEmpty, evaluate(snapshot, rules: rules, settings: settings).isAllowed else { return nil }
    return IPDisagreement(addresses: addresses, countries: snapshot.countries.filter { addresses.contains($0.key) })
}

/// What to do about a DNS leak.
public enum DNSCheckMode: String, Codable, Sendable, CaseIterable {
    case off
    /// Show and notify, keep apps running.
    case warn
    /// Treat as a block: freeze apps (killed after the usual grace, if enabled).
    case block
    /// Freeze and kill protected apps right away, ignoring the grace period.
    case kill

    /// Stops protected apps.
    public var stops: Bool { self == .block || self == .kill }
}

/// Explicit DNS behavior for a resolver located in one country.
public struct DNSCountryRule: Codable, Hashable, Sendable {
    public var country: String
    public var action: DNSCheckMode

    public init(country: String, action: DNSCheckMode) {
        self.country = country.uppercased()
        self.action = action
    }
}

public struct DNSLeak: Equatable, Sendable {
    public var resolver: IPAddress
    public var country: String

    public init(resolver: IPAddress, country: String) {
        self.resolver = resolver
        self.country = country
    }
}

public struct PolicySettings: Sendable, Equatable {
    public var minAgree: Int
    public var checkIPv6: Bool
    public var blockWhenOffline: Bool
    /// DNS behavior for countries without an explicit rule.
    public var dnsCheck: DNSCheckMode
    /// Explicit DNS behavior by resolver country (uppercase ISO code).
    public var dnsCountries: [String: DNSCheckMode]

    public init(
        minAgree: Int, checkIPv6: Bool, blockWhenOffline: Bool,
        dnsCheck: DNSCheckMode = .off, dnsCountries: [String: DNSCheckMode] = [:]
    ) {
        self.minAgree = minAgree
        self.checkIPv6 = checkIPv6
        self.blockWhenOffline = blockWhenOffline
        self.dnsCheck = dnsCheck
        self.dnsCountries = dnsCountries
    }

    /// Whether the DNS resolver needs to be looked up at all.
    public var needsDNS: Bool {
        dnsCheck != .off || dnsCountries.values.contains { $0 != .off }
    }
}

/// A DNS leak together with what to do about it.
public struct DNSFinding: Equatable, Sendable {
    public var leak: DNSLeak
    public var action: DNSCheckMode

    public init(leak: DNSLeak, action: DNSCheckMode) {
        self.leak = leak
        self.action = action
    }
}

/// Applies the DNS settings to the observed resolver.
///
/// - A resolver in the exit IP's country is never a leak (when services disagree, the country of any address named).
/// - A country with an explicit rule uses that rule, even if the country is allowed.
/// - Otherwise a resolver outside the allowed countries/networks gets the default action.
public func dnsFinding(in snapshot: NetworkSnapshot, rules: AllowRules, settings: PolicySettings) -> DNSFinding? {
    guard let resolver = snapshot.dnsResolver, let country = snapshot.countries[resolver]?.uppercased() else { return nil }
    if snapshot.exitCountries.contains(country) { return nil }
    let leak = DNSLeak(resolver: resolver, country: country)
    if let explicit = settings.dnsCountries[country] {
        return explicit == .off ? nil : DNSFinding(leak: leak, action: explicit)
    }
    guard settings.dnsCheck != .off, dnsLeak(in: snapshot, rules: rules) != nil else { return nil }
    return DNSFinding(leak: leak, action: settings.dnsCheck)
}

/// DNS goes through a resolver in a country that is neither allowed nor the
/// country of the current exit IP: typically the ISP's DNS while traffic uses a VPN.
/// Unknown resolver or unknown country is not reported (cannot tell).
public func dnsLeak(in snapshot: NetworkSnapshot, rules: AllowRules) -> DNSLeak? {
    guard let resolver = snapshot.dnsResolver, let country = snapshot.countries[resolver] else { return nil }
    if rules.allows(resolver, country: country) { return nil }
    if snapshot.exitCountries.contains(country.uppercased()) { return nil }
    return DNSLeak(resolver: resolver, country: country)
}

public enum BlockReason: Equatable, Sendable {
    case offline
    case servicesDisagree([IPAddress])
    case notEnoughAnswers(got: Int, need: Int)
    case countryUnknown(IPAddress)
    case notAllowed(IPAddress, country: String?)
    case ipv6Leak(IPAddress, country: String?)
    case ipv6Disagree([IPAddress])
    case dnsLeak(IPAddress, country: String)

    /// Address and country the user could allow to resolve this block.
    public var allowable: (ip: IPAddress, country: String?)? {
        switch self {
        case .notAllowed(let ip, let country), .ipv6Leak(let ip, let country):
            return (ip, country)
        case .countryUnknown(let ip):
            return (ip, nil)
        case .dnsLeak(let ip, let country):
            return (ip, country)
        default:
            return nil
        }
    }
}

public enum Verdict: Equatable, Sendable {
    case allowed(IPAddress?)
    case blocked(BlockReason)

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }
}

/// Pure decision: may protected apps run with this network state?
/// Fails closed: anything uncertain is a block.
public func evaluate(_ snapshot: NetworkSnapshot, rules: AllowRules, settings: PolicySettings) -> Verdict {
    func problem(with ip: IPAddress) -> BlockReason? {
        let country = snapshot.countries[ip]
        if rules.allows(ip, country: country) { return nil }
        guard let country else { return .countryUnknown(ip) }
        return .notAllowed(ip, country: country)
    }

    /// Different addresses are fine only when every one of them is allowed.
    func allAllowed(_ consensus: Consensus) -> Bool {
        consensus.addresses.allSatisfy { problem(with: $0) == nil }
    }

    var primary: IPAddress?

    switch snapshot.ipv4 {
    case .disagreement:
        guard allAllowed(snapshot.ipv4) else { return .blocked(.servicesDisagree(snapshot.ipv4.addresses)) }
        let answers = snapshot.ipv4.answerCount
        guard answers >= max(1, settings.minAgree) else {
            return .blocked(.notEnoughAnswers(got: answers, need: settings.minAgree))
        }
        primary = snapshot.ipv4.primaryIP
    case .agreed(let ip, let votes):
        guard votes >= max(1, settings.minAgree) else {
            return .blocked(.notEnoughAnswers(got: votes, need: settings.minAgree))
        }
        if let reason = problem(with: ip) { return .blocked(reason) }
        primary = ip
    case .none:
        break
    }

    if settings.checkIPv6 {
        switch snapshot.ipv6 {
        case .none:
            break
        case .disagreement:
            guard allAllowed(snapshot.ipv6) else { return .blocked(.ipv6Disagree(snapshot.ipv6.addresses)) }
            if primary == nil { primary = snapshot.ipv6.primaryIP }
        case .agreed(let ip, _):
            if problem(with: ip) != nil {
                if primary == nil {
                    // IPv6-only network: this is the main address, not a leak.
                    return .blocked(problem(with: ip)!)
                }
                return .blocked(.ipv6Leak(ip, country: snapshot.countries[ip]))
            }
            if primary == nil { primary = ip }
        }
    }

    if primary == nil {
        return settings.blockWhenOffline ? .blocked(.offline) : .allowed(nil)
    }
    if let finding = dnsFinding(in: snapshot, rules: rules, settings: settings), finding.action.stops {
        return .blocked(.dnsLeak(finding.leak.resolver, country: finding.leak.country))
    }
    return .allowed(primary)
}

public enum EnforcementAction: Equatable, Sendable {
    case none
    case freeze
    case resume
    case kill
}

/// Tracks how long protected apps have been blocked and when to escalate to a kill.
public struct Enforcer: Sendable {
    public private(set) var blockedSince: Date?
    private var killClock: Date?

    public init() {}

    public var isBlocking: Bool { blockedSince != nil }

    public func deadline(grace: TimeInterval?) -> Date? {
        guard let grace, let killClock else { return nil }
        return killClock.addingTimeInterval(grace)
    }

    /// - Parameter grace: seconds to wait before killing, or `nil` to never kill.
    public mutating func step(blocked: Bool, now: Date, grace: TimeInterval?) -> EnforcementAction {
        guard blocked else {
            guard blockedSince != nil else { return .none }
            blockedSince = nil
            killClock = nil
            return .resume
        }
        if blockedSince == nil {
            blockedSince = now
            killClock = now
            return .freeze
        }
        if let deadline = deadline(grace: grace), now >= deadline {
            killClock = now
            return .kill
        }
        return .freeze
    }
}
