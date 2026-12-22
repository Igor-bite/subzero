#if DEBUG
import Foundation
import SubzeroCore
import SubzeroEngine

/// Plays the network extension: decides the demo's connections with the extension's own rules
/// (`filterDecision`) and reports them the same way. No system extension, no filter in System Settings, no XPC.
@MainActor
final class DemoFilter: FilterControlling {
    private(set) var state = FilterLinkState.off {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: (@MainActor (FilterLinkState) -> Void)?
    var onFlowEvents: (@MainActor ([FilterFlowEvent]) -> Void)?
    var onHostEvents: (@MainActor ([FilterHostEvent]) -> Void)?
    var onProbeRequest: (@MainActor (ProbeRequest) -> Void)?

    /// A connection a program is about to open.
    struct Attempt {
        let flow: Flow
        let interface: NetInterface
        let process: String
        /// Lets it through.
        let open: @MainActor () -> Void
    }

    private var snapshot: FilterSnapshot?
    private var held: [ProbeRequest: [Attempt]] = [:]

    func enable(explicit: Bool) { state = .running }
    func disable() { stop() }
    func uninstall() async { stop() }
    func send(_ snapshot: FilterSnapshot) { self.snapshot = snapshot }
    func flush(timeout: TimeInterval) {}

    private func stop() {
        state = .off
        let waiting = held.values.joined()
        held = [:]
        for attempt in waiting { attempt.open() }
    }

    func sendProbeResult(_ request: ProbeRequest, _ state: FingerprintState) {
        guard let waiting = held.removeValue(forKey: request) else { return }
        snapshot?.fingerprints[FingerprintKey(interface: request.interface, address: request.address)] = state == .unknown ? .failed : state
        for attempt in waiting { decide(attempt, held: true) }
    }

    func decide(_ attempt: Attempt, held wasHeld: Bool = false) {
        guard state == .running, let rule = snapshot?.targets[attempt.flow.pid] else { return attempt.open() }
        let decision = filterDecision(
            flow: attempt.flow, rule: rule, interface: attempt.interface, routeMatchesFlow: true, snapshot: snapshot,
            appAlive: true, process: attempt.process
        )
        func report(_ status: RouteStatus, _ verdict: FilterVerdict) {
            onFlowEvents?([FilterFlowEvent(
                id: UUID(), at: Date(), pid: attempt.flow.pid, rule: rule, flow: attempt.flow, interface: attempt.interface.name,
                status: status, verdict: verdict, held: wasHeld, process: attempt.process
            )])
        }
        switch decision {
        case .allow(let status):
            attempt.open()
            if let status { report(status, .allow) }
        case .drop(let status):
            report(status, .drop)
        case .hold(let request):
            held[request, default: []].append(attempt)
            onProbeRequest?(request)
        }
    }
}
#endif
