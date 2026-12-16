import Foundation
import NetworkExtension
import os
import SubzeroCore
import SystemExtensions

// Installing, configuring and removing the content-filter system extension. Every call into
// SystemExtensions, NetworkExtension and XPC sits behind `FilterSystemControl`, so the rest
// (the link's state machine, the configuration, the error mapping) is testable without them.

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
        guard let id = info[bundleIDKey] as? String, isBundleID(id),
              let service = info[machServiceKey] as? String, !service.isEmpty,
              let teamID, isTeamID(teamID)
        else { return nil }
        let embedded = bundleURL.appending(
            path: "Contents/Library/SystemExtensions/\(id).systemextension", directoryHint: .notDirectory)
        guard fileExists(embedded.path(percentEncoded: false)) else { return nil }
        return FilterConfiguration(filterBundleID: id, machService: service, teamID: teamID)
    }

    /// What the extension's signature must satisfy before the app trusts the connection:
    /// the extension itself, signed by our team.
    public var peerRequirement: String {
        "identifier \"\(filterBundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// Both identifiers go into a code requirement and a path: no quotes, slashes or spaces.
    private static func isBundleID(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") && !value.contains("..")
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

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

/// The saved content-filter configuration as the system has it.
public enum FilterStatus: Sendable {
    case missing
    case disabled
    case enabled
}

/// What comes over one XPC connection to the extension, delivered on the main actor in order.
public enum FilterConnectionEvent: Sendable {
    case flows([FilterFlowEvent])
    case hosts([FilterHostEvent])
    case probe(ProbeRequest)
    /// The extension went away; the connection still works and reaches its next instance.
    case interrupted
    /// The connection is dead.
    case invalidated
}

/// One XPC connection to the extension's Mach service.
@MainActor
public protocol FilterConnectionHandle: AnyObject {
    func send(snapshot: FilterSnapshot)
    func send(probeResult: ProbeResult)
    /// Sends `snapshot` and blocks until the extension has taken it (and so everything sent
    /// before it), at most `timeout` seconds. False on a timeout or a failed send.
    func flush(snapshot: FilterSnapshot, timeout: TimeInterval) -> Bool
    /// After everything already sent.
    func invalidate()
}

/// The system calls behind `FilterLink`.
@MainActor
public protocol FilterSystemControl: AnyObject {
    /// Submits an activation request for the embedded extension. `events` gets each step.
    func activate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void)
    func deactivate(extensionID: String, events: @escaping @MainActor (ExtensionRequestEvent) -> Void)
    /// Saves the content-filter configuration, enabled. May wait while the system asks the user.
    func enableFilter() async throws
    /// Turns the saved filter off; nothing when there is none.
    func disableFilter() async throws
    /// Removes the saved filter; nothing when there is none.
    func removeFilter() async throws
    /// Reloads the saved configuration.
    func filterStatus() async throws -> FilterStatus
    /// `handler` runs whenever the filter configuration changes, ours or not (System Settings).
    func observeFilterChanges(_ handler: @escaping @MainActor @Sendable () -> Void)
    func connect(
        _ configuration: FilterConfiguration, events: @escaping @MainActor @Sendable (FilterConnectionEvent) -> Void
    ) -> any FilterConnectionHandle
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

    /// Short Russian text for «ошибка: …» in the UI; the system's own text for codes not listed.
    static func message(for error: NSError) -> String {
        if error.domain == OSSystemExtensionError.errorDomain {
            switch OSSystemExtensionError.Code(rawValue: error.code) {
            case .missingEntitlement: return "у приложения нет права ставить системные расширения"
            case .unsupportedParentBundleLocation: return "Subzero не в папке «Программы»"
            case .extensionNotFound: return "расширение не найдено внутри приложения"
            case .extensionMissingIdentifier: return "у расширения нет идентификатора"
            case .duplicateExtensionIdentifer: return "два расширения с одним идентификатором"
            case .unknownExtensionCategory: return "неизвестный тип системного расширения"
            case .codeSignatureInvalid: return "подпись расширения недействительна"
            case .validationFailed: return "расширение не прошло проверку системы"
            case .forbiddenBySystemPolicy: return "расширение запрещено политикой системы"
            case .requestCanceled: return "запрос отменён"
            case .requestSuperseded: return "запрос заменён новым"
            case .authorizationRequired: return "нужно разрешение администратора"
            default: return error.localizedDescription
            }
        }
        if error.domain == NEFilterErrorDomain {
            switch NEFilterManagerError(rawValue: error.code) {
            case .configurationInvalid: return "настройки фильтра неверны"
            case .configurationDisabled: return "фильтр выключен"
            case .configurationStale: return "настройки фильтра устарели"
            case .configurationCannotBeRemoved: return "настройки фильтра нельзя удалить"
            case .configurationPermissionDenied: return "фильтрация контента не разрешена"
            case .configurationInternalError: return "внутренняя ошибка настроек фильтра"
            default: return error.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// Removes the filter configuration and (if `deactivate`) deactivates the extension. Both
    /// steps run even if the first fails; the first error is thrown. An extension that is not
    /// installed, or cannot be managed from this location, counts as removed.
    /// - Returns: true when the system finishes the removal only on the next restart.
    @MainActor
    @discardableResult
    public static func uninstall(extensionID: String, deactivate: Bool, system: any FilterSystemControl) async throws -> Bool {
        var first: NSError?
        var afterReboot = false
        do {
            try await system.removeFilter()
        } catch {
            filterLog.error("removing the filter configuration failed: \(error as NSError, privacy: .public)")
            first = error as NSError
        }
        if deactivate {
            switch await deactivation(extensionID: extensionID, system: system) {
            case .done: break
            case .afterReboot:
                filterLog.info("the extension is removed on the next restart")
                afterReboot = true
            case .failed(let failure):
                filterLog.error("deactivating the extension failed: \(failure, privacy: .public)")
                first = first ?? failure
            }
        }
        if let first { throw first }
        return afterReboot
    }

    private enum Deactivation: @unchecked Sendable {
        case done, afterReboot
        case failed(NSError)
    }

    @MainActor
    private static func deactivation(extensionID: String, system: any FilterSystemControl) async -> Deactivation {
        await withCheckedContinuation { continuation in
            var finished = false
            system.deactivate(extensionID: extensionID) { event in
                guard !finished else { return }
                switch event {
                case .needsApproval:
                    return
                case .completed:
                    finished = true
                    continuation.resume(returning: .done)
                case .completedAfterReboot:
                    finished = true
                    continuation.resume(returning: .afterReboot)
                case .failed(let error):
                    finished = true
                    let harmless = error.domain == OSSystemExtensionError.errorDomain
                        && [OSSystemExtensionError.Code.extensionNotFound.rawValue,
                            OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue].contains(error.code)
                    continuation.resume(returning: harmless ? .done : .failed(error))
                }
            }
        }
    }

    /// `operation`'s result, or nil if it takes longer than `limit` (it is left running).
    @MainActor
    static func withTimeout<T: Sendable>(_ limit: Duration, _ operation: @escaping @MainActor () async -> T) async -> T? {
        let once = Once<T>()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            once.timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                once.finish(nil)
            }
            Task { @MainActor in once.finish(await operation()) }
        }
    }

    /// `Subzero --deactivate-filter` (the cask's zap step): no UI, no engine. A build
    /// without the extension has nothing to remove and succeeds; outside /Applications only
    /// the configuration is removed (the system would refuse the deactivation request).
    @MainActor
    public static func deactivateForUninstall() async -> Bool {
        guard let configuration = FilterConfiguration.fromMainBundle() else {
            filterLog.info("--deactivate-filter: no filter extension in this build")
            return true
        }
        do {
            try await uninstall(
                extensionID: configuration.filterBundleID, deactivate: isInApplications(Bundle.main.bundleURL),
                system: SystemFilterControl())
            filterLog.info("--deactivate-filter: filter removed")
            return true
        } catch {
            filterLog.error("--deactivate-filter failed: \(error as NSError, privacy: .public)")
            return false
        }
    }
}

@MainActor
private final class Once<T: Sendable> {
    var continuation: CheckedContinuation<T?, Never>?
    var timer: Task<Void, Never>?

    func finish(_ value: T?) {
        timer?.cancel()
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// The real system: `OSSystemExtensionManager`, `NEFilterManager.shared()` and NSXPCConnection.
@MainActor
public final class SystemFilterControl: FilterSystemControl {
    /// Request delegates are weak in `OSSystemExtensionRequest`: kept here until the request ends.
    private var delegates: [ObjectIdentifier: ExtensionRequestDelegate] = [:]
    private var observers: [any NSObjectProtocol] = []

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

    public func filterStatus() async throws -> FilterStatus {
        let manager = NEFilterManager.shared()
        try await manager.loadFromPreferences()
        guard manager.providerConfiguration != nil else { return .missing }
        return manager.isEnabled ? .enabled : .disabled
    }

    public func observeFilterChanges(_ handler: @escaping @MainActor @Sendable () -> Void) {
        observers.append(NotificationCenter.default.addObserver(
            forName: .NEFilterConfigurationDidChange, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { handler() }
        })
    }

    public func connect(
        _ configuration: FilterConfiguration, events: @escaping @MainActor @Sendable (FilterConnectionEvent) -> Void
    ) -> any FilterConnectionHandle {
        XPCConnectionHandle(FilterConnection(configuration: configuration, events: events))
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

@MainActor
private final class XPCConnectionHandle: FilterConnectionHandle {
    private let connection: FilterConnection

    init(_ connection: FilterConnection) {
        self.connection = connection
    }

    func send(snapshot: FilterSnapshot) { connection.send(snapshot: snapshot) }
    func send(probeResult: ProbeResult) { connection.send(probeResult: probeResult) }
    func flush(snapshot: FilterSnapshot, timeout: TimeInterval) -> Bool {
        connection.flush(snapshot: snapshot, timeout: timeout)
    }
    func invalidate() { connection.invalidate() }
}

/// One XPC connection to the extension. Outgoing messages are encoded and sent in order on a
/// serial queue, off the main thread; incoming ones are decoded on the XPC queue and handed
/// over on the main queue, in order.
private final class FilterConnection: @unchecked Sendable {
    private let connection: NSXPCConnection
    private let proxy: (any SubzeroFilterXPC)?
    private let outbox = DispatchQueue(label: "subzero.filter.link", qos: .utility)

    init(
        configuration: FilterConfiguration, events: @escaping @MainActor @Sendable (FilterConnectionEvent) -> Void
    ) {
        let post: @Sendable (FilterConnectionEvent) -> Void = { event in
            DispatchQueue.main.async { MainActor.assumeIsolated { events(event) } }
        }
        let connection = NSXPCConnection(machServiceName: configuration.machService, options: [])
        // Only our own extension, signed by our team, may receive the snapshot or talk back.
        connection.setCodeSigningRequirement(configuration.peerRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: SubzeroFilterXPC.self)
        connection.exportedInterface = NSXPCInterface(with: SubzeroFilterClientXPC.self)
        connection.exportedObject = FilterClientInbox(post: post)
        connection.interruptionHandler = { post(.interrupted) }
        connection.invalidationHandler = { post(.invalidated) }
        self.connection = connection
        self.proxy = connection.remoteObjectProxyWithErrorHandler { error in
            filterLog.error("filter XPC send failed: \(error.localizedDescription, privacy: .public)")
        } as? any SubzeroFilterXPC
        if proxy == nil { filterLog.error("filter XPC proxy has the wrong type") }
        connection.resume()
    }

    func send(snapshot: FilterSnapshot) {
        outbox.async { [self] in
            guard let data = FilterLink.encode(snapshot) else {
                filterLog.error("snapshot \(snapshot.sequence) did not encode")
                return
            }
            proxy?.update(data)
        }
    }

    func send(probeResult: ProbeResult) {
        outbox.async { [self] in
            FilterWire.encode(probeResult).map { proxy?.probeResult($0) }
        }
    }

    /// Queued behind everything sent so far; the extension's reply ends the wait. A failed send
    /// ends it at once.
    func flush(snapshot: FilterSnapshot, timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let taken = OSAllocatedUnfairLock(initialState: false)
        outbox.async { [self] in
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                filterLog.error("filter XPC flush failed: \(error.localizedDescription, privacy: .public)")
                done.signal()
            } as? any SubzeroFilterXPC
            guard let proxy, let data = FilterLink.encode(snapshot) else {
                done.signal()
                return
            }
            proxy.update(data) {
                taken.withLock { $0 = true }
                done.signal()
            }
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return false }
        return taken.withLock { $0 }
    }

    func invalidate() {
        outbox.async { [self] in connection.invalidate() }
    }
}

/// What the extension calls. Runs on the XPC queue; a message that does not decode is dropped.
private final class FilterClientInbox: NSObject, SubzeroFilterClientXPC, @unchecked Sendable {
    private let post: @Sendable (FilterConnectionEvent) -> Void

    init(post: @escaping @Sendable (FilterConnectionEvent) -> Void) {
        self.post = post
    }

    func flowEvents(_ events: Data) {
        guard let decoded = FilterWire.decode([FilterFlowEvent].self, from: events) else {
            filterLog.error("flow events unreadable (\(events.count) bytes)")
            return
        }
        post(.flows(decoded))
    }

    func hostEvents(_ events: Data) {
        guard let decoded = FilterWire.decode([FilterHostEvent].self, from: events) else {
            filterLog.error("host events unreadable (\(events.count) bytes)")
            return
        }
        post(.hosts(decoded))
    }

    func probeRequest(_ request: Data) {
        guard let decoded = FilterWire.decode(ProbeRequest.self, from: request) else {
            filterLog.error("probe request unreadable (\(request.count) bytes)")
            return
        }
        post(.probe(decoded))
    }
}
