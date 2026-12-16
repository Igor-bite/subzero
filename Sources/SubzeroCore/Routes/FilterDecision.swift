import Foundation

public enum FilterDecisionResult: Equatable, Sendable {
    /// Let the flow through; the status is nil when the flow is not checked at all.
    case allow(RouteStatus?)
    case drop(RouteStatus)
    /// Pause the flow until the app answers this probe request (or the wait times out).
    case hold(ProbeRequest)
}

/// What the content filter does with a new flow. `rule` is the protected program the flow
/// belongs to (nil for anything else); `process` the shown name of the process that opened it,
/// for the user's process rules; `appAlive` is false once the app's heartbeat is lost.
public func filterDecision(
    flow: Flow, rule: UUID?, interface: NetInterface?, routeMatchesFlow: Bool, snapshot: FilterSnapshot?,
    appAlive: Bool, process: String? = nil
) -> FilterDecisionResult {
    // Started without the app, protection off, or not a protected program: nothing to check.
    guard let rule, let snapshot, snapshot.enabled,
        let appRule = snapshot.rules.first(where: { $0.id == rule }), appRule.enabled
    else { return .allow(nil) }

    let fingerprint = interface.flatMap {
        snapshot.fingerprints[FingerprintKey(interface: $0.key, address: flow.remote)]
    } ?? .unknown
    let effect = ProcessRuleEffect(
        rules: snapshot.processRules, process: process, flow: flow, appAllowed: appRule.routeAllowed, action: snapshot.action)
    let action = effect.action
    let status = routeStatus(
        flow: flow, interface: interface, routeMatchesFlow: routeMatchesFlow, fingerprint: fingerprint,
        appAllowed: effect.allowed, context: snapshot.context)

    // The app crashed mid-run: nobody answers probes or reacts, so under a stopping action
    // only what is known to be fine goes through, by the last rules in memory.
    guard appAlive else {
        guard action.stopsTraffic else { return .allow(status) }
        switch status {
        case .asReference, .labeledVPN, .allowed, .local, .proxyClient: return .allow(status)
        case .leak, .otherPath, .checking, .undetermined, .referenceBlocked: return .drop(status)
        }
    }

    switch status {
    case .checking:
        // Without a reference a fingerprint cannot change `checking`: holding would only delay
        // every new connection by the timeout while the reference is rebuilt.
        if snapshot.hold, action.stopsTraffic, !snapshot.context.references.isEmpty, let interface {
            return .hold(ProbeRequest(interface: interface.key, address: flow.remote))
        }
        return .allow(status)
    case .leak:
        switch routeReaction(status, action: action, canDrop: true) {
        case .drop, .freeze, .kill: return .drop(status)
        case .notify, .none: return .allow(status)
        }
    case .local, .allowed, .proxyClient, .referenceBlocked, .undetermined, .asReference, .labeledVPN, .otherPath:
        return .allow(status)
    }
}
