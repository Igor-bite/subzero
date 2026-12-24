import Darwin
import Foundation
import Synchronization
import Testing
import SubzeroCore
@testable import SubzeroEngine
import SubzeroSystem

// The engine runs against fakes: no network, no real signals.

private struct FakeProbe: NetworkProbing {
    let result: NetworkSnapshot

    func snapshot(includeIPv6: Bool, includeDNS: Bool) async -> NetworkSnapshot { result }
}

private final class FakeProcesses: ProcessControlling {
    private let state: Mutex<(records: [ProcessRecord], signals: [(Int32, Set<Int32>)])>

    init(_ records: [ProcessRecord]) {
        state = Mutex((records, []))
    }

    func snapshot(includeInterpreterArguments: Bool) -> [ProcessRecord] {
        state.withLock { $0.records }
    }

    @discardableResult
    func send(_ signal: Int32, to pids: Set<Int32>) -> Int {
        state.withLock { $0.signals.append((signal, pids)) }
        return pids.count
    }

    func setRecords(_ records: [ProcessRecord]) {
        state.withLock { $0.records = records }
    }

    func pids(sent signal: Int32) -> Set<Int32> {
        state.withLock { $0.signals.filter { $0.0 == signal }.reduce(into: Set()) { $0.formUnion($1.1) } }
    }
}

private let cursorPath = "/Applications/Cursor.app"
private let cursorProcesses = [
    ProcessRecord(pid: 9001, ppid: 1, name: "Cursor", path: "\(cursorPath)/Contents/MacOS/Cursor"),
    ProcessRecord(pid: 9002, ppid: 9001, name: "zsh", path: "/bin/zsh"),
    ProcessRecord(pid: 9100, ppid: 1, name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari"),
]

private func snapshot(_ ip: String, country: String) -> NetworkSnapshot {
    let address = IPAddress(ip)!
    return NetworkSnapshot(ipv4: .agreed(address, votes: 3), ipv6: .none, countries: [address: country])
}

@MainActor
private func makeEngine(_ snap: NetworkSnapshot, processes: FakeProcesses, journal: JournalStore? = nil) -> GuardEngine {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-test-\(UUID()).json")
    let engine = GuardEngine(
        store: ConfigStore(url: url), defaults: nil,
        probe: FakeProbe(result: snap), processes: processes, safari: nil, journal: journal, observesSystem: false
    )
    var config = GuardConfig()
    config.allowedCountries = ["NL"]
    config.apps = [AppRule(name: "Cursor", kind: .bundle(path: cursorPath))]
    config.checkIPv6 = false
    config.dnsCheck = .off
    engine.config = config
    return engine
}

@MainActor
@Test func blockedIPFreezesAppAndItsChildren() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()

    #expect(engine.phase == .blocked(.notAllowed(IPAddress("95.165.10.20")!, country: "RU")))
    #expect(processes.pids(sent: SIGSTOP) == [9001, 9002])
    #expect(engine.frozenAppNames == ["Cursor"])
    #expect(engine.frozenAppCount == 1)
    #expect(events.contains { if case .blocked(_, ["Cursor"]) = $0 { true } else { false } })

    engine.shutdown()
    #expect(processes.pids(sent: SIGCONT).isSuperset(of: [9001, 9002]))
    #expect(!processes.pids(sent: SIGSTOP).contains(9100))
}

@MainActor
@Test func pauseSetBeforeStartKeepsAppsRunningOnForeignIP() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    engine.pause(until: .distantFuture)
    engine.start()
    await engine.checkNow()
    #expect(engine.phase == .paused(until: .distantFuture))
    #expect(processes.pids(sent: SIGSTOP).isEmpty)   // even the fail-closed start freeze is skipped
    engine.shutdown()
}

@MainActor
@Test func timedPauseBeforeStartEndsAndFreezes() async throws {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    engine.pause(until: Date().addingTimeInterval(0.2))
    engine.start()
    #expect(processes.pids(sent: SIGSTOP).isEmpty)
    try await Task.sleep(for: .milliseconds(1400))
    await engine.checkNow()
    #expect(engine.phase == .blocked(.notAllowed(IPAddress("95.165.10.20")!, country: "RU")))
    #expect(processes.pids(sent: SIGSTOP) == [9001, 9002])
    engine.shutdown()
}

@MainActor
@Test func quitReleasesProtectionUntilAllowedVerdict() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("185.10.10.10", country: "NL"), processes: processes)
    engine.start()
    #expect(engine.quitReleasesProtection)   // fail-closed start: the running app is held
    await engine.checkNow()
    #expect(engine.phase == .protected)
    #expect(!engine.quitReleasesProtection)
    engine.shutdown()
}

@MainActor
@Test func quitReleasesProtectionWhileBlockedButNotWhilePaused() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    engine.start()
    await engine.checkNow()
    #expect(engine.quitReleasesProtection)
    engine.pause(for: nil)
    #expect(!engine.quitReleasesProtection)
    engine.shutdown()
}

/// A blocked IP alone holds nothing: with no protected app running, a restart releases nothing.
@MainActor
@Test func quitReleasesNothingWhileProtectedAppsAreNotRunning() async {
    let processes = FakeProcesses(cursorProcesses.filter { $0.name == "Safari" })
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    engine.start()
    #expect(engine.phase == .checking)
    #expect(!engine.quitReleasesProtection)
    await engine.checkNow()
    #expect(engine.phase == .blocked(.notAllowed(IPAddress("95.165.10.20")!, country: "RU")))
    #expect(!engine.quitReleasesProtection)

    processes.setRecords(cursorProcesses)
    await engine.checkNow()
    #expect(engine.quitReleasesProtection)   // launched during the block: frozen

    processes.setRecords([])
    await engine.checkNow()
    #expect(!engine.quitReleasesProtection)
    engine.shutdown()
}

@MainActor
@Test func allowedIPLeavesAppsRunning() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("185.10.10.10", country: "NL"), processes: processes)

    engine.start()
    await engine.checkNow()

    #expect(engine.phase == .protected)
    // Fail-closed: frozen on start until the first verdict, then released.
    #expect(processes.pids(sent: SIGCONT).isSuperset(of: [9001, 9002]))
    #expect(engine.controlledApps.first?.state == .running)
    #expect(engine.frozenAppCount == 0)
    engine.shutdown()
}

@MainActor
@Test func manualFreezeHoldsEvenOnAllowedIP() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("185.10.10.10", country: "NL"), processes: processes)

    engine.start()
    await engine.checkNow()
    engine.freezeManually(kind: .bundle(path: "/Applications/Safari.app"), name: "Safari")

    #expect(processes.pids(sent: SIGSTOP).contains(9100))
    #expect(engine.controlledApps.first { $0.name == "Safari" }?.state == .frozen)
    #expect(engine.controlledApps.first { $0.name == "Cursor" }?.state == .running)
    #expect(engine.lastHit?.kind == .freeze)
    engine.shutdown()
}

@MainActor
@Test func freezeAllFreezesEveryRunningAppAtOnce() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("185.10.10.10", country: "NL"), processes: processes)

    engine.start()
    await engine.checkNow()
    engine.freezeAllManually()

    #expect(processes.pids(sent: SIGSTOP).isSuperset(of: [9001, 9002]))
    let cursor = engine.controlledApps.first { $0.name == "Cursor" }
    #expect(cursor?.state == .frozen)
    #expect(cursor?.isManuallyFrozen == true)
    #expect(engine.lastHit?.kind == .freeze)
    #expect(engine.lastHit?.names == ["Cursor"])
    engine.shutdown()
    #expect(events(engine).contains(.frozen(targets: ["Cursor"], manual: true)))
}

@MainActor
@Test func unfreezeAllReleasesManualAndBlockFreezes() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)

    engine.start()
    await engine.checkNow()
    engine.freezeManually(kind: .bundle(path: "/Applications/Safari.app"), name: "Safari")
    #expect(engine.controlledApps.allSatisfy { $0.state == .frozen })

    engine.unfreezeAll()

    #expect(processes.pids(sent: SIGCONT).isSuperset(of: [9001, 9002, 9100]))
    #expect(engine.controlledApps.allSatisfy { $0.state == .running })
    // Cursor runs past the IP block until it ends; Safari is no longer frozen by hand.
    #expect(engine.controlledApps.first { $0.name == "Cursor" }?.isOverridden == true)
    #expect(engine.manualFreezes.isEmpty)
    #expect(engine.lastHit?.kind == .thaw)
    #expect(Set(engine.lastHit?.names ?? []) == ["Cursor", "Safari"])
    engine.shutdown()
}

@MainActor
@Test func allowingTheCountryResumesRightAway() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()
    engine.allowCountry("ru")

    #expect(engine.phase == .protected)
    #expect(processes.pids(sent: SIGCONT).isSuperset(of: [9001, 9002]))
    #expect(events.last == .resumed(ip: IPAddress("95.165.10.20"), country: "RU"))
    engine.shutdown()
}

// MARK: - Journal

@MainActor
private func events(_ engine: GuardEngine) -> [JournalEvent] {
    engine.journal.entries.map(\.event)
}

@MainActor
@Test func journalRecordsBlockFreezeAndRelease() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("95.165.10.20", country: "RU"), processes: processes)

    engine.start()
    await engine.checkNow()
    engine.allowCountry("RU")
    engine.shutdown()

    let block = JournalBlock(kind: .notAllowed, ip: "95.165.10.20", country: "RU")
    #expect(events(engine) == [
        .started,
        // The fail-closed freeze while checking is not logged.
        .status(.checking),
        .ipChanged(ip: "95.165.10.20", country: "RU"),
        .status(.blocked, block: block),
        .frozen(targets: ["Cursor"], manual: false),
        .status(.protected),
        .thawed(targets: ["Cursor"], manual: false),
        .stopped(clean: true),
    ])
}

@MainActor
@Test func journalRecordsManualFreezeAndKill() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeEngine(snapshot("185.10.10.10", country: "NL"), processes: processes)

    engine.start()
    await engine.checkNow()
    engine.freezeManually(kind: .bundle(path: "/Applications/Safari.app"), name: "Safari")
    let safari = engine.controlledApps.first { $0.name == "Safari" }!
    engine.forceKill(safari)
    engine.shutdown()

    let tail = Array(events(engine).suffix(3))
    #expect(tail == [
        .frozen(targets: ["Safari"], manual: true),
        .killed(targets: ["Safari"], cause: .manual),
        .stopped(clean: true),
    ])
}

@MainActor
@Test func journalClosesACrashedRunAtLastAlive() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-journal-\(UUID())", isDirectory: true)
    let store = JournalStore(url: dir.appendingPathComponent("journal.jsonl"))
    let crashedAt = Date().addingTimeInterval(-600)
    try store.append([
        JournalEntry(at: crashedAt.addingTimeInterval(-300), event: .started),
        JournalEntry(at: crashedAt.addingTimeInterval(-300), event: .status(.protected)),
    ])
    store.markAlive(at: crashedAt)

    let engine = makeEngine(snapshot("185.10.10.10", country: "NL"), processes: FakeProcesses([]), journal: store)
    engine.start()
    engine.shutdown()

    let saved = store.load()
    #expect(saved[2].event == .stopped(clean: false))
    // Seconds since 1970 on disk: allow rounding.
    #expect(abs(saved[2].at.timeIntervalSince(crashedAt)) < 0.001)
    #expect(saved[3].event == .started)
    #expect(saved.last?.event == .stopped(clean: true))
    let spans = JournalTimeline.statusSpans(saved, now: Date())
    #expect(abs(spans[0].duration - 300) < 0.01)
}

// MARK: - Services disagree

/// A probe whose answer the test changes between checks.
private final class SwitchableProbe: NetworkProbing {
    private let current: Mutex<NetworkSnapshot>

    init(_ snap: NetworkSnapshot) { current = Mutex(snap) }

    func set(_ snap: NetworkSnapshot) { current.withLock { $0 = snap } }

    func snapshot(includeIPv6: Bool, includeDNS: Bool) async -> NetworkSnapshot { current.withLock { $0 } }
}

private let nlIP = IPAddress("185.10.10.10")!
private let deIP = IPAddress("185.20.20.20")!
private let ruIP = IPAddress("95.165.10.20")!
private let splitCountries = [nlIP: "NL", deIP: "DE", ruIP: "RU"]

private func split(_ votes: [IPAddress: Int]) -> NetworkSnapshot {
    NetworkSnapshot(ipv4: .disagreement(votes), ipv6: .none, countries: splitCountries)
}

@MainActor
private func makeSplitEngine(_ probe: SwitchableProbe, processes: FakeProcesses) -> GuardEngine {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-test-\(UUID()).json")
    let engine = GuardEngine(
        store: ConfigStore(url: url), defaults: nil,
        probe: probe, processes: processes, safari: nil, journal: nil, observesSystem: false
    )
    var config = GuardConfig()
    config.allowedCountries = ["NL", "DE"]
    config.apps = [AppRule(name: "Cursor", kind: .bundle(path: cursorPath))]
    config.checkIPv6 = false
    config.dnsCheck = .off
    config.minAgree = 2
    engine.config = config
    return engine
}

@MainActor
private func warnings(_ events: [GuardEvent]) -> [IPDisagreement] {
    events.compactMap { if case .servicesDisagreeAllowed(let found) = $0 { found } else { nil } }
}

@MainActor
private func journalWarnings(_ engine: GuardEngine) -> [JournalEvent] {
    engine.journal.entries.map(\.event).filter { if case .servicesDisagreed = $0 { true } else { false } }
}

@MainActor
@Test func allowedDisagreementKeepsAppsRunningAndWarnsOnce() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeSplitEngine(SwitchableProbe(split([nlIP: 1, deIP: 2])), processes: processes)
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()
    await engine.checkNow()

    #expect(engine.phase == .protected)
    #expect(engine.verdict == .allowed(deIP))
    #expect(engine.frozenAppNames.isEmpty)
    #expect(engine.controlledApps.first?.state == .running)
    #expect(!events.contains { if case .blocked = $0 { true } else { false } })
    let expected = IPDisagreement(addresses: [nlIP, deIP], countries: [nlIP: "NL", deIP: "DE"])
    #expect(engine.ipWarning == expected)
    #expect(warnings(events) == [expected])
    #expect(journalWarnings(engine) == [.servicesDisagreed(ips: ["185.10.10.10", "185.20.20.20"], countries: ["NL", "DE"])])
    // The majority address is the current one.
    #expect(engine.currentCountry == "DE")
    engine.shutdown()
}

private let thirdIP = IPAddress("185.20.20.21")!
private let agreedNL = NetworkSnapshot(ipv4: .agreed(nlIP, votes: 3), ipv6: .none, countries: [nlIP: "NL"])

private func split3(_ votes: [IPAddress: Int]) -> NetworkSnapshot {
    NetworkSnapshot(ipv4: .disagreement(votes), ipv6: .none, countries: [nlIP: "NL", deIP: "DE", thirdIP: "DE"])
}

@MainActor
@Test func sameSetAfterAgreementDoesNotWarnAgain() async {
    let probe = SwitchableProbe(split([nlIP: 1, deIP: 2]))
    let engine = makeSplitEngine(probe, processes: FakeProcesses(cursorProcesses))
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()
    probe.set(split([nlIP: 2, deIP: 1]))   // same addresses, other votes
    await engine.checkNow()
    probe.set(agreedNL)
    await engine.checkNow()
    #expect(engine.ipWarning == nil)
    probe.set(split([nlIP: 1, deIP: 2]))
    await engine.checkNow()
    probe.set(agreedNL)
    await engine.checkNow()

    #expect(warnings(events).count == 1)
    #expect(journalWarnings(engine).count == 1)
    engine.shutdown()
}

@MainActor
@Test func onlyAnUncoveredSetWarnsAgain() async {
    let probe = SwitchableProbe(split3([nlIP: 1, deIP: 2]))
    let engine = makeSplitEngine(probe, processes: FakeProcesses(cursorProcesses))
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()
    probe.set(split3([nlIP: 1, deIP: 1, thirdIP: 1]))
    await engine.checkNow()
    #expect(warnings(events).map(\.addresses) == [[nlIP, deIP], [nlIP, deIP, thirdIP]])

    // Part of a set already shown: covered.
    probe.set(split3([nlIP: 2, thirdIP: 1]))
    await engine.checkNow()
    #expect(warnings(events).count == 2)
    #expect(journalWarnings(engine).count == 2)
    engine.shutdown()
}

@MainActor
@Test func networkChangeAndWakeWarnAgain() async {
    let probe = SwitchableProbe(split([nlIP: 1, deIP: 2]))
    let engine = makeSplitEngine(probe, processes: FakeProcesses(cursorProcesses))
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()
    await engine.checkNow()
    #expect(warnings(events).count == 1)

    engine.simulateNetworkChange()
    await engine.checkNow()
    #expect(warnings(events).count == 2)

    engine.simulateWake()
    await engine.checkNow()
    #expect(warnings(events).count == 3)
    #expect(journalWarnings(engine).count == 3)
    engine.shutdown()
}

@MainActor
@Test func swappedVotesKeepTheCurrentAddress() async {
    let probe = SwitchableProbe(split([nlIP: 1, deIP: 2]))
    let engine = makeSplitEngine(probe, processes: FakeProcesses(cursorProcesses))

    engine.start()
    await engine.checkNow()
    #expect(engine.currentIP == deIP)
    probe.set(split([nlIP: 2, deIP: 1]))   // the majority moves to NL: the current address stays
    await engine.checkNow()
    await engine.checkNow()
    #expect(engine.currentIP == deIP)
    #expect(engine.currentCountry == "DE")

    // Services agree on another address: that one is current now.
    probe.set(agreedNL)
    await engine.checkNow()
    #expect(engine.currentIP == nlIP)

    let changes = engine.journal.entries.map(\.event).filter { if case .ipChanged = $0 { true } else { false } }
    #expect(changes == [.ipChanged(ip: "185.20.20.20", country: "DE"), .ipChanged(ip: "185.10.10.10", country: "NL")])
    engine.shutdown()
}

@MainActor
@Test func disagreementWithForeignIPFreezesAsBefore() async {
    let processes = FakeProcesses(cursorProcesses)
    let engine = makeSplitEngine(SwitchableProbe(split([nlIP: 2, ruIP: 1])), processes: processes)
    var events: [GuardEvent] = []
    engine.onEvent = { events.append($0) }

    engine.start()
    await engine.checkNow()

    #expect(engine.phase == .blocked(.servicesDisagree([ruIP, nlIP])))
    #expect(processes.pids(sent: SIGSTOP) == [9001, 9002])
    #expect(engine.frozenAppNames == ["Cursor"])
    #expect(engine.ipWarning == nil)
    #expect(warnings(events).isEmpty)
    #expect(journalWarnings(engine).isEmpty)
    engine.shutdown()
}
