import Darwin
import Foundation
import NetworkExtension
import os
import SubzeroCore
import SubzeroSystem

let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SubzeroFilter", category: "filter")

enum Clock {
    /// Seconds of awake time: stops while the Mac sleeps.
    static func awake() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    /// Seconds including sleep.
    static func continuous() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

/// Carries a value the compiler cannot prove Sendable across a queue hop.
struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// The app is alive while its last message is younger than 15 s of awake time. Waking from
/// sleep gives it another 15 s to reconnect.
struct Heartbeat {
    static let timeout: TimeInterval = 15
    /// Sleep shorter than this is clock noise, not a wake.
    private static let sleepThreshold: TimeInterval = 1

    private var last: TimeInterval?
    private var observed: (awake: TimeInterval, continuous: TimeInterval)?

    mutating func beat() {
        last = Clock.awake()
    }

    mutating func alive() -> Bool {
        let awake = Clock.awake()
        let continuous = Clock.continuous()
        if let observed, last != nil,
           (continuous - observed.continuous) - (awake - observed.awake) > Self.sleepThreshold {
            last = awake
            log.info("woke from sleep: the app gets \(Int(Self.timeout)) s to reconnect")
        }
        observed = (awake, continuous)
        guard let last else { return false }
        return awake - last < Self.timeout
    }
}

/// The content filter. Every flow of a protected program is decided by `filterDecision`
/// from the app's last snapshot; anything else is let through at once. All mutable state
/// lives on `queue`; NE callbacks that must return a verdict wait for it briefly, the rest
/// hop onto it asynchronously.
final class FilterProvider: NEFilterDataProvider, FilterServiceHandler, @unchecked Sendable {
    private static let resolverPath = "/usr/sbin/mDNSResponder"
    private static let sniPeekBytes = 2048
    private static let dnsPeekBytes = 4096
    private static let holdTimeout: TimeInterval = 5
    private static let maxHeld = 256
    private static let maxPendingEvents = 1000
    /// Beyond this many flows awaiting their peek, new flows are not peeked.
    private static let maxPeeks = 4096
    /// A peeked flow whose data never came is forgotten after this long.
    private static let peekLifetime: TimeInterval = 60

    private enum Peek {
        case sni(pid: Int32, remote: Endpoint, at: TimeInterval)
        case dns(overTCP: Bool, at: TimeInterval)

        var at: TimeInterval {
            switch self {
            case .sni(_, _, let at), .dns(_, let at): return at
            }
        }
    }

    private struct HeldFlow {
        let flow: NEFilterFlow
        let info: Flow
        let rule: UUID
        let interface: NetInterface?
        let interfaceName: String?
        let routeMatches: Bool
        let request: ProbeRequest
        let at: TimeInterval
        let process: String?
    }

    private let queue = DispatchQueue(label: "subzero.filter")
    private var service: FilterService?
    private var timer: DispatchSourceTimer?
    private var ticks = 0

    private var snapshot: FilterSnapshot?
    private var heartbeat = Heartbeat()
    private var wasAlive = false
    private var ignoredVersion: Int?
    private let attribution = ProcessAttribution()
    private var dns = DNSCache()
    private let held = HeldFlows<UUID>()
    private var heldFlows: [UUID: HeldFlow] = [:]
    /// Flows waiting for their peeked bytes, by `NEFilterFlow.identifier`.
    private var peeks: [UUID: Peek] = [:]
    private var flowEvents: [FilterFlowEvent] = []
    private var hostEvents: [FilterHostEvent] = []

    // MARK: Lifecycle

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        log.info("filter starting")
        let settings = NEFilterSettings(rules: [], defaultAction: .filterData)
        // NE calls the handler once, from its own queue; the box only carries it across.
        let completion = UncheckedBox(completionHandler)
        apply(settings) { error in
            if let error {
                log.error("filter settings not applied: \(error.localizedDescription, privacy: .public)")
            } else {
                log.info("filter settings applied: no rules, every socket flow goes to the provider")
            }
            completion.value(error)
        }
        queue.sync {
            let service = FilterService(queue: queue, handler: self)
            self.service = service
            service.start()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        log.info("filter stopping, reason \(reason.rawValue)")
        queue.sync {
            releaseAllHeld()
            timer?.cancel()
            timer = nil
            service?.stop()
            service = nil
        }
        completionHandler()
    }

    // MARK: Flows

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard let socket = flow as? NEFilterSocketFlow else { return .allow() }
        return queue.sync { decide(socket) }
    }

    override func handleOutboundData(
        from flow: NEFilterFlow, readBytesStartOffset offset: Int, readBytes: Data
    ) -> NEFilterDataVerdict {
        let id = flow.identifier
        queue.async { [self] in
            guard case .sni(let pid, let remote, _) = peeks.removeValue(forKey: id), offset == 0,
                  let name = TLSClientHello.serverName(in: [UInt8](readBytes))
            else { return }
            guard service?.hasClient == true else { return }
            appendBounded(&hostEvents, FilterHostEvent(
                pid: pid, remote: remote.address, remotePort: remote.port, host: name, source: .sni))
        }
        return .allow()
    }

    override func handleInboundData(
        from flow: NEFilterFlow, readBytesStartOffset offset: Int, readBytes: Data
    ) -> NEFilterDataVerdict {
        let id = flow.identifier
        queue.async { [self] in
            guard case .dns(let overTCP, _) = peeks.removeValue(forKey: id), offset == 0 else { return }
            dns.insert(DNSMessage.answers(in: [UInt8](readBytes), overTCP: overTCP), now: Clock.continuous())
        }
        return .allow()
    }

    override func handleInboundDataComplete(for flow: NEFilterFlow) -> NEFilterDataVerdict {
        forgetPeek(flow.identifier)
        return .allow()
    }

    override func handleOutboundDataComplete(for flow: NEFilterFlow) -> NEFilterDataVerdict {
        forgetPeek(flow.identifier)
        return .allow()
    }

    private func forgetPeek(_ id: UUID) {
        queue.async { [self] in peeks[id] = nil }
    }

    /// Queue only. Anything unexpected lets the flow through.
    private func decide(_ socket: NEFilterSocketFlow) -> NEFilterNewFlowVerdict {
        guard socket.direction != .inbound,
              let process = ProcessIdentity(auditToken: socket.sourceProcessAuditToken ?? socket.sourceAppAuditToken),
              let remote = Endpoint(socket.remoteFlowEndpoint)
        else { return .allow() }
        let proto: FlowProtocol
        switch socket.socketProtocol {
        case IPPROTO_TCP: proto = .tcp
        case IPPROTO_UDP: proto = .udp
        default: return .allow()
        }
        let now = Clock.awake()

        // The system resolver: read its answers for the DNS cache, never stop it. Only while
        // protection is on: nobody asks for domains otherwise.
        if remote.port == 53, snapshot?.enabled == true,
           attribution.path(of: process, now: now) == Self.resolverPath {
            return dnsPeek(socket.identifier, overTCP: proto == .tcp, now: now)
        }

        guard let snapshot, snapshot.enabled,
              let rule = attribution.rule(of: process, snapshot: snapshot, now: now)
        else { return .allow() }

        let local = Endpoint(socket.localFlowEndpoint)
        let host = HostNames.host(
            remoteHostname: socket.remoteHostname, remote: remote.address, cache: dns, now: Clock.continuous())
        let interfaceName = RouteLookup.interfaceName(for: remote.address, in: snapshot.interfaces)
        let interface = interfaceName.flatMap { name in snapshot.interfaces.first { $0.name == name } }
        // The route for the address must be the interface the flow's own address is on.
        let routeMatches = local.map { local in
            interfaceName != nil
                && InterfaceTable.interface(owning: local.address, in: snapshot.interfaces)?.name == interfaceName
        } ?? true
        // Read here: a short-lived process may be gone before the app's next scan.
        let processName = attribution.displayName(of: process, now: now)
        let flow = Flow(
            pid: process.pid, proto: proto, local: local?.address, localPort: local?.port ?? 0,
            remote: remote.address, remotePort: remote.port, host: host?.host, hostSource: host?.source)

        let decision = filterDecision(
            flow: flow, rule: rule, interface: interface, routeMatchesFlow: routeMatches, snapshot: snapshot,
            appAlive: isAppAlive(), process: processName)
        switch decision {
        case .allow(nil):
            return .allow()
        case .allow(let status?):
            record(flow, rule: rule, interface: interfaceName, status: status, verdict: .allow, held: false, process: processName)
            log.debug("allow \(flow.remote.description, privacy: .public):\(flow.remotePort) pid \(flow.pid) \(String(describing: status), privacy: .public)")
            return allowVerdict(socket.identifier, flow: flow, now: now)
        case .drop(let status):
            record(flow, rule: rule, interface: interfaceName, status: status, verdict: .drop, held: false, process: processName)
            log.info("drop \(flow.remote.description, privacy: .public):\(flow.remotePort) pid \(flow.pid) via \(interfaceName ?? "?", privacy: .public): \(String(describing: status), privacy: .public)")
            return .drop()
        case .hold(let request):
            guard let service, service.hasClient, heldFlows.count < Self.maxHeld else {
                record(
                    flow, rule: rule, interface: interfaceName, status: .checking, verdict: .allow, held: false,
                    process: processName)
                return allowVerdict(socket.identifier, flow: flow, now: now)
            }
            let asked = heldFlows.values.contains { $0.request == request }
            let token = UUID()
            held.add(token, request: request, at: now)
            heldFlows[token] = HeldFlow(
                flow: socket, info: flow, rule: rule, interface: interface, interfaceName: interfaceName,
                routeMatches: routeMatches, request: request, at: now, process: processName)
            if !asked { service.send(probe: request) }
            log.info("hold \(flow.remote.description, privacy: .public):\(flow.remotePort) pid \(flow.pid) until \(request.interface, privacy: .public) is probed")
            return .pause()
        }
    }

    /// Let a protected flow through, peeking at what tells its domain: the TLS ClientHello
    /// of HTTPS, the answers of its own DNS queries.
    private func allowVerdict(_ id: UUID, flow: Flow, now: TimeInterval) -> NEFilterNewFlowVerdict {
        guard peeks.count < Self.maxPeeks else { return .allow() }
        if flow.proto == .tcp, flow.remotePort == 443 {
            peeks[id] = .sni(
                pid: flow.pid, remote: Endpoint(address: flow.remote, port: flow.remotePort), at: now)
            return .filterDataVerdict(
                withFilterInbound: false, peekInboundBytes: 0, filterOutbound: true,
                peekOutboundBytes: Self.sniPeekBytes)
        }
        if flow.remotePort == 53 {
            return dnsPeek(id, overTCP: flow.proto == .tcp, now: now)
        }
        return .allow()
    }

    private func dnsPeek(_ id: UUID, overTCP: Bool, now: TimeInterval) -> NEFilterNewFlowVerdict {
        guard peeks.count < Self.maxPeeks else { return .allow() }
        peeks[id] = .dns(overTCP: overTCP, at: now)
        return .filterDataVerdict(
            withFilterInbound: true, peekInboundBytes: Self.dnsPeekBytes, filterOutbound: false,
            peekOutboundBytes: 0)
    }

    // MARK: Held flows

    /// Re-decides the flows held for `request`. A flow that still needs the probe stays held,
    /// unless `final`: then its path is undetermined and it goes through.
    private func recheck(_ request: ProbeRequest, final: Bool) {
        let alive = isAppAlive()
        for token in held.resolve(request) {
            guard let entry = heldFlows[token] else { continue }
            let decision = filterDecision(
                flow: entry.info, rule: entry.rule, interface: entry.interface,
                routeMatchesFlow: entry.routeMatches, snapshot: snapshot, appAlive: alive, process: entry.process)
            switch decision {
            case .hold where !final:
                held.add(token, request: request, at: entry.at)
            case .hold:
                finish(token, status: .undetermined, verdict: .allow)
            case .allow(let status):
                finish(token, status: status, verdict: .allow)
            case .drop(let status):
                finish(token, status: status, verdict: .drop)
            }
        }
    }

    private func finish(_ token: UUID, status: RouteStatus?, verdict: FilterVerdict) {
        guard let entry = heldFlows.removeValue(forKey: token) else { return }
        // Let through as a flow allowed at once would be, peeks included (SNI of HTTPS).
        let resumed = verdict == .drop
            ? NEFilterNewFlowVerdict.drop() : allowVerdict(entry.flow.identifier, flow: entry.info, now: Clock.awake())
        resumeFlow(entry.flow, with: resumed)
        if let status {
            record(
                entry.info, rule: entry.rule, interface: entry.interfaceName, status: status, verdict: verdict, held: true,
                process: entry.process)
        }
        log.info("resume \(entry.info.remote.description, privacy: .public):\(entry.info.remotePort) pid \(entry.info.pid): \(verdict.rawValue, privacy: .public), \(status.map { String(describing: $0) } ?? "unchecked", privacy: .public)")
    }

    private func releaseAllHeld() {
        for token in held.expired(now: .greatestFiniteMagnitude, timeout: 0) {
            finish(token, status: .undetermined, verdict: .allow)
        }
    }

    // MARK: From the app (queue)

    func received(snapshot next: FilterSnapshot?, size: Int) {
        heartbeat.beat()
        // A snapshot this extension cannot read says the old one no longer holds: nothing is
        // judged until a readable one comes (the app is alive, so everything goes through).
        guard let next else {
            log.error("snapshot unreadable (\(size) bytes): letting everything through")
            forgetSnapshot()
            return
        }
        guard next.version <= FilterSnapshot.currentVersion else {
            if ignoredVersion != next.version {
                ignoredVersion = next.version
                log.error("snapshot version \(next.version) is newer than \(FilterSnapshot.currentVersion): letting everything through, the extension needs an update")
            }
            forgetSnapshot()
            return
        }
        let previous = snapshot
        snapshot = next
        if previous?.rules != next.rules {
            attribution.reset()
        } else if previous?.targets != next.targets {
            // A new target pid may now be an ancestor; positive answers still hold.
            attribution.forgetUnmatched()
        }
        if previous?.enabled != next.enabled || previous?.action != next.action || previous?.hold != next.hold
            || previous?.rules != next.rules || previous?.networkID != next.networkID {
            log.info("snapshot \(next.sequence): enabled \(next.enabled), action \(next.action.rawValue, privacy: .public), hold \(next.hold), rules \(next.rules.count), targets \(next.targets.count), references \(next.context.references.count), fingerprints \(next.fingerprints.count)")
        }
        // A fingerprint may have come with the snapshot, or protection may be off now.
        for request in Set(heldFlows.values.map(\.request)) { recheck(request, final: false) }
    }

    /// No snapshot: every flow is let through, held ones too.
    private func forgetSnapshot() {
        guard snapshot != nil else { return }
        snapshot = nil
        for request in Set(heldFlows.values.map(\.request)) { recheck(request, final: false) }
    }

    func received(probeResult result: ProbeResult?, size: Int) {
        heartbeat.beat()
        guard let result else {
            log.error("probe result unreadable (\(size) bytes)")
            return
        }
        let key = FingerprintKey(interface: result.request.interface, address: result.request.address)
        snapshot?.fingerprints[key] = result.state
        recheck(result.request, final: true)
    }

    func clientChanged(connected: Bool) {
        if connected {
            // A new app instance has not seen the requests the flows are waiting for.
            for request in Set(heldFlows.values.map(\.request)) { service?.send(probe: request) }
        } else {
            // Nobody answers probes any more: a held flow would only wait out its timeout.
            releaseAllHeld()
        }
    }

    // MARK: Timer (queue)

    private func tick() {
        ticks &+= 1
        if let service, service.hasClient {
            service.send(flowEvents: flowEvents)
            service.send(hostEvents: hostEvents)
        }
        flowEvents.removeAll(keepingCapacity: true)
        hostEvents.removeAll(keepingCapacity: true)

        _ = isAppAlive()
        guard ticks % 2 == 0 else { return }
        for token in held.expired(now: Clock.awake(), timeout: Self.holdTimeout) {
            finish(token, status: .undetermined, verdict: .allow)
        }
        let now = Clock.awake()
        if !peeks.isEmpty { peeks = peeks.filter { now - $0.value.at < Self.peekLifetime } }
    }

    /// Also notices waking from sleep and logs when the heartbeat is lost or back.
    private func isAppAlive() -> Bool {
        let alive = heartbeat.alive()
        if alive != wasAlive, snapshot != nil {
            if alive { log.info("app heartbeat present") } else { log.error("app heartbeat lost for \(Int(Heartbeat.timeout)) s") }
        }
        wasAlive = alive
        return alive
    }

    // MARK: Events

    private func record(
        _ flow: Flow, rule: UUID, interface: String?, status: RouteStatus, verdict: FilterVerdict, held: Bool,
        process: String?
    ) {
        guard service?.hasClient == true else { return }
        appendBounded(&flowEvents, FilterFlowEvent(
            id: UUID(), at: Date(), pid: flow.pid, rule: rule, flow: flow, interface: interface, status: status,
            verdict: verdict, held: held, process: process))
    }

    private func appendBounded<Event>(_ events: inout [Event], _ event: Event) {
        if events.count >= Self.maxPendingEvents { events.removeFirst(events.count - Self.maxPendingEvents + 1) }
        events.append(event)
    }
}
