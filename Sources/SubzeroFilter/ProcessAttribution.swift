import Darwin
import Foundation
import SubzeroCore
import SubzeroSystem

/// A process as identified by its audit token: the pid plus the pid version, so a reused pid
/// never inherits a cached answer.
struct ProcessIdentity: Hashable {
    let pid: Int32
    let version: Int32

    /// Reads `NEFilterFlow.sourceProcessAuditToken` / `sourceAppAuditToken`.
    init?(auditToken data: Data?) {
        guard let data, data.count == MemoryLayout<audit_token_t>.size else { return nil }
        let token = data.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
        let pid = audit_token_to_pid(token)
        guard pid > 0 else { return nil }
        self.pid = pid
        self.version = audit_token_to_pidversion(token)
    }
}

/// Which protected program (rule) a process belongs to. Not thread-safe: used on the
/// provider's serial queue. Answers are cached per process for 30 s; a change of rules
/// forgets them all, a change of the app's pid list only the negative ones.
final class ProcessAttribution {
    private static let cacheLifetime: TimeInterval = 30
    private static let maxParentSteps = 64
    private static let maxEntries = 4096

    private var cache: [ProcessIdentity: (rule: UUID?, at: TimeInterval)] = [:]
    private var paths: [ProcessIdentity: (path: String?, at: TimeInterval)] = [:]
    private var names: [ProcessIdentity: (name: String?, at: TimeInterval)] = [:]

    /// The rules changed: every answer may be wrong now.
    func reset() {
        cache.removeAll(keepingCapacity: true)
    }

    /// Only the app's pid list changed: a process found unprotected may now descend from a
    /// listed pid, while a found rule stays right.
    func forgetUnmatched() {
        cache = cache.filter { $0.value.rule != nil }
    }

    /// The executable path, cached like rules (it never changes for a pid version).
    func path(of process: ProcessIdentity, now: TimeInterval) -> String? {
        if let hit = paths[process], now - hit.at < Self.cacheLifetime { return hit.path }
        let path = ProcessScanner.executablePath(process.pid)
        if paths.count >= Self.maxEntries { paths.removeAll(keepingCapacity: true) }
        paths[process] = (path, now)
        return path
    }

    /// The name the app shows for the process (`ProcessRecord.displayName`), cached like paths.
    func displayName(of process: ProcessIdentity, now: TimeInterval) -> String? {
        if let hit = names[process], now - hit.at < Self.cacheLifetime { return hit.name }
        let path = path(of: process, now: now)
        let exeName = path.map { ($0 as NSString).lastPathComponent }
        var name: String?
        if let command = Self.command(of: process.pid) ?? exeName {
            let arguments = ProcessMatcher.isInterpreter(exeName ?? command) || ProcessMatcher.isInterpreter(command)
                ? ProcessScanner.arguments(process.pid) ?? [] : []
            name = ProcessRecord(pid: process.pid, ppid: 0, name: command, path: path, arguments: arguments).displayName
        }
        if names.count >= Self.maxEntries { names.removeAll(keepingCapacity: true) }
        names[process] = (name, now)
        return name
    }

    /// The rule of `process`: the app's pid list first, then the nearest listed ancestor,
    /// then the matcher on the process itself (path, and arguments for interpreters).
    func rule(of process: ProcessIdentity, snapshot: FilterSnapshot, now: TimeInterval) -> UUID? {
        if let rule = snapshot.targets[process.pid] { return rule }
        if let hit = cache[process], now - hit.at < Self.cacheLifetime { return hit.rule }

        let rule = ancestorRule(of: process.pid, targets: snapshot.targets)
            ?? matchedRule(of: process, rules: snapshot.rules, now: now)
        if cache.count >= Self.maxEntries { cache.removeAll(keepingCapacity: true) }
        cache[process] = (rule, now)
        return rule
    }

    private func ancestorRule(of pid: Int32, targets: [Int32: UUID]) -> UUID? {
        guard !targets.isEmpty else { return nil }
        var current = pid
        for _ in 0..<Self.maxParentSteps {
            guard let parent = Self.parent(of: current), parent > 1, parent != current else { return nil }
            if let rule = targets[parent] { return rule }
            current = parent
        }
        return nil
    }

    private func matchedRule(of process: ProcessIdentity, rules: [AppRule], now: TimeInterval) -> UUID? {
        let enabled = rules.filter(\.enabled)
        guard !enabled.isEmpty, process.pid > 1 else { return nil }
        // Named as `ProcessScanner.snapshot` names them, so the app and the filter agree.
        let path = path(of: process, now: now)
        let exeName = path.map { ($0 as NSString).lastPathComponent }
        let name = Self.command(of: process.pid) ?? exeName ?? ""
        var arguments: [String] = []
        if ProcessMatcher.isInterpreter(exeName ?? name) || ProcessMatcher.isInterpreter(name),
           enabled.contains(where: { $0.kind.needsArguments }) {
            arguments = ProcessScanner.arguments(process.pid) ?? []
        }
        let record = ProcessRecord(
            pid: process.pid, ppid: Self.parent(of: process.pid) ?? 0, name: name, path: path, arguments: arguments)
        return enabled.first { ProcessMatcher.matches($0.kind, record) }?.id
    }

    private static func kinfo(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    static func parent(of pid: Int32) -> Int32? {
        kinfo(pid)?.kp_eproc.e_ppid
    }

    private static func command(of pid: Int32) -> String? {
        guard var info = kinfo(pid) else { return nil }
        return withUnsafeBytes(of: &info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
