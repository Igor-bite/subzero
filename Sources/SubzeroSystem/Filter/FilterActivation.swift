import Foundation
import NetworkExtension
import os
import SubzeroCore
import SystemExtensions

// Installing, configuring and removing the content-filter system extension. Every call into
// SystemExtensions and NetworkExtension sits behind `FilterSystemControl`, so the rest (the
// link's state machine, the configuration, the error mapping) is testable without them.

let filterLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Subzero", category: "filter")

/// Where the app finds its filter extension. Read from the app's own Info.plist (written by
/// the packaging script) so the app and the build never disagree about the identifiers.
public struct FilterConfiguration: Equatable, Sendable {
    public static let bundleIDKey = "SubzeroFilterBundleID"
    public static let machServiceKey = "SubzeroFilterMachService"

    public let filterBundleID: String
    public let machService: String
    /// Team of the app's own signature: the extension must be signed by the same team.
    public let teamID: String

    public init(filterBundleID: String, machService: String, teamID: String) {
        self.filterBundleID = filterBundleID
        self.machService = machService
        self.teamID = teamID
    }

    /// nil when this build has no extension: no keys in Info.plist, no
    /// `Contents/Library/SystemExtensions/<id>.systemextension`, or no team signature
    /// (an ad-hoc build could not check whom it talks to).
    public static func fromMainBundle() -> FilterConfiguration? {
        let bundle = Bundle.main
        return resolve(
            info: bundle.infoDictionary ?? [:], bundleURL: bundle.bundleURL, teamID: CodeIdentity.runningTeamID(),
            fileExists: { FileManager.default.fileExists(atPath: $0) })
    }

    static func resolve(
        info: [String: Any], bundleURL: URL, teamID: String?, fileExists: (String) -> Bool
    ) -> FilterConfiguration? {
        guard let id = info[bundleIDKey] as? String, !id.isEmpty, !id.contains("/"),
              let service = info[machServiceKey] as? String, !service.isEmpty,
              let teamID, isTeamID(teamID)
        else { return nil }
        let embedded = bundleURL.appending(
            path: "Contents/Library/SystemExtensions/\(id).systemextension", directoryHint: .notDirectory)
        guard fileExists(embedded.path(percentEncoded: false)) else { return nil }
        return FilterConfiguration(filterBundleID: id, machService: service, teamID: teamID)
    }

    /// What the extension's signature must satisfy before the app trusts the connection.
    public var peerRequirement: String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// A team identifier goes into a code requirement: letters and digits only.
    private static func isTeamID(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}

/// One step of an `OSSystemExtensionRequest`, delivered on the main actor. Unchecked only
/// because of `NSError`, which is immutable.
public enum ExtensionRequestEvent: @unchecked Sendable {
    /// Waiting for the user in System Settings; the request stays pending.
    case needsApproval
    case completed
    /// Done, but the change takes effect after a restart.
    case completedAfterReboot
    case failed(NSError)
}

/// The system calls behind `FilterLink`.
@MainActor
public protocol FilterSystemControl: AnyObject {
    /// Submits an activation request for the embedded extension. `events` gets each step.
    func activate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void)
    func deactivate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void)
    /// Saves the content-filter configuration, enabled.
    func enableFilter() async throws
    /// Turns the saved filter off; nothing when there is none.
    func disableFilter() async throws
    /// Removes the saved filter; nothing when there is none.
    func removeFilter() async throws
}

public enum FilterActivation {
    /// System extensions activate only from an app in /Applications (any depth below it).
    public static func isInApplications(_ bundleURL: URL) -> Bool {
        let path = bundleURL.standardizedFileURL.path(percentEncoded: false)
        let prefix = "/Applications/"
        return path.hasPrefix(prefix) && path.count > prefix.count
    }

    /// The link state an error from SystemExtensions or NetworkExtension leaves behind.
    public static func state(for error: any Error) -> FilterLinkState {
        let error = error as NSError
        if error.domain == OSSystemExtensionError.errorDomain,
           error.code == OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue {
            return .notInApplications
        }
        if error.domain == NEFilterErrorDomain,
           error.code == NEFilterManagerError.configurationPermissionDenied.rawValue {
            return .needsFilterPermission
        }
        return .failed(message(for: error))
    }

    /// Short English text for the UI (localized there later) and the log.
    static func message(for error: NSError) -> String {
        if error.domain == OSSystemExtensionError.errorDomain {
            switch OSSystemExtensionError.Code(rawValue: error.code) {
            case .missingEntitlement: return "The app lacks the system extension entitlement"
            case .unsupportedParentBundleLocation: return "The app is not in /Applications"
            case .extensionNotFound: return "The filter extension is missing from the app"
            case .extensionMissingIdentifier: return "The filter extension has no identifier"
            case .duplicateExtensionIdentifer: return "Two extensions share the filter's identifier"
            case .unknownExtensionCategory: return "Unknown system extension category"
            case .codeSignatureInvalid: return "The filter extension's signature is invalid"
            case .validationFailed: return "The filter extension failed validation"
            case .forbiddenBySystemPolicy: return "System policy forbids the filter extension"
            case .requestCanceled: return "The request was canceled"
            case .requestSuperseded: return "The request was superseded"
            case .authorizationRequired: return "Authorization is required"
            default: return "System extension error \(error.code)"
            }
        }
        if error.domain == NEFilterErrorDomain {
            switch NEFilterManagerError(rawValue: error.code) {
            case .configurationInvalid: return "The filter configuration is invalid"
            case .configurationDisabled: return "The filter configuration is disabled"
            case .configurationStale: return "The filter configuration is out of date"
            case .configurationCannotBeRemoved: return "The filter configuration cannot be removed"
            case .configurationPermissionDenied: return "Content filtering was not allowed"
            case .configurationInternalError: return "Internal filter configuration error"
            default: return "Filter configuration error \(error.code)"
            }
        }
        return "\(error.domain) error \(error.code)"
    }

    /// Removes the filter configuration, then deactivates the extension. An extension that is
    /// not installed counts as removed. Throws the first error.
    @MainActor
    public static func uninstall(extensionID: String, system: any FilterSystemControl) async throws {
        try await system.removeFilter()
        let failure: NSError? = await withCheckedContinuation { continuation in
            var finished = false
            system.deactivate(extensionID: extensionID) { event in
                guard !finished else { return }
                switch event {
                case .needsApproval:
                    return
                case .completed, .completedAfterReboot:
                    finished = true
                    continuation.resume(returning: nil)
                case .failed(let error):
                    finished = true
                    let absent = error.domain == OSSystemExtensionError.errorDomain
                        && error.code == OSSystemExtensionError.Code.extensionNotFound.rawValue
                    continuation.resume(returning: absent ? nil : error)
                }
            }
        }
        if let failure { throw failure }
    }

    /// `Subzero --deactivate-filter` (the cask's uninstall step): no UI, no engine. A build
    /// without the extension has nothing to remove and succeeds.
    @MainActor
    public static func deactivateForUninstall() async -> Bool {
        guard let configuration = FilterConfiguration.fromMainBundle() else {
            filterLog.info("--deactivate-filter: no filter extension in this build")
            return true
        }
        do {
            try await uninstall(extensionID: configuration.filterBundleID, system: SystemFilterControl())
            filterLog.info("--deactivate-filter: filter removed")
            return true
        } catch {
            filterLog.error("--deactivate-filter failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

/// The real system: `OSSystemExtensionManager` and `NEFilterManager.shared()`.
@MainActor
public final class SystemFilterControl: FilterSystemControl {
    /// Request delegates are weak in `OSSystemExtensionRequest`: kept here until the request ends.
    private var delegates: [ObjectIdentifier: ExtensionRequestDelegate] = [:]

    public init() {}

    public func activate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        submit(.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main), events)
    }

    public func deactivate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        submit(.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main), events)
    }

    private func submit(_ request: OSSystemExtensionRequest, _ events: @escaping @MainActor (ExtensionRequestEvent) -> Void) {
        let delegate = ExtensionRequestDelegate()
        let key = ObjectIdentifier(delegate)
        delegate.handler = { [weak self] event in
            switch event {
            case .needsApproval: break
            case .completed, .completedAfterReboot, .failed: self?.delegates[key] = nil
            }
            events(event)
        }
        delegates[key] = delegate
        request.delegate = delegate
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    public func enableFilter() async throws {
        let manager = NEFilterManager.shared()
        try await manager.loadFromPreferences()
        let provider = NEFilterProviderConfiguration()
        provider.filterSockets = true
        provider.filterPackets = false
        manager.providerConfiguration = provider
        manager.localizedDescription = "Subzero"
        manager.isEnabled = true
        try await manager.saveToPreferences()
    }

    public func disableFilter() async throws {
        let manager = NEFilterManager.shared()
        try await manager.loadFromPreferences()
        guard manager.providerConfiguration != nil, manager.isEnabled else { return }
        manager.isEnabled = false
        try await manager.saveToPreferences()
    }

    public func removeFilter() async throws {
        let manager = NEFilterManager.shared()
        try await manager.loadFromPreferences()
        guard manager.providerConfiguration != nil else { return }
        try await manager.removeFromPreferences()
    }
}

/// Called on the main queue (the queue the requests were created with); `handler` is set
/// before the request is submitted and only read there.
private final class ExtensionRequestDelegate: NSObject, OSSystemExtensionRequestDelegate, @unchecked Sendable {
    var handler: (@MainActor (ExtensionRequestEvent) -> Void)?

    /// A new build of the app brings a new build of the extension: it replaces the running one.
    func request(
        _ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        filterLog.info("replacing filter extension \(existing.bundleShortVersion, privacy: .public) with \(ext.bundleShortVersion, privacy: .public)")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        deliver(.needsApproval)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        deliver(result == .willCompleteAfterReboot ? .completedAfterReboot : .completed)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        deliver(.failed(error as NSError))
    }

    private func deliver(_ event: ExtensionRequestEvent) {
        MainActor.assumeIsolated { handler?(event) }
    }
}
