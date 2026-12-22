#if DEBUG
import Darwin
import Foundation
import SubzeroCore
@testable import SubzeroEngine
import SubzeroSystem
import Testing
@testable import Subzero

/// The demo's engine without its windows: every scenario happens, and only in the made-up world.
@MainActor
struct DemoTests {
    @MainActor
    private final class Run {
        let stage: DemoStage
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-demo-\(UUID())/config.json")
        var events: [GuardEvent] = []

        init(_ change: (inout GuardConfig) -> Void = { _ in }) {
            stage = DemoStage(configURL: configURL, latency: .zero)
            change(&stage.engine.config)
            stage.engine.onEvent = { [unowned self] in events.append($0) }
        }

        var engine: GuardEngine { stage.engine }
        var world: DemoWorld { stage.world }

        func start() async {
            engine.start()
            await engine.checkNow()
            await scan()
        }

        func scan() async {
            await engine.scanRoutesNow()
            await engine.settleRoutes()
        }

        func setInternet(_ internet: DemoWorld.Internet) async {
            stage.setInternet(internet)
            await engine.checkNow()
        }

        /// Scans until `condition` holds; the engine's own timer ticks meanwhile.
        func wait(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<120 {
                if condition() { return true }
                await scan()
                try? await Task.sleep(for: .milliseconds(50))
            }
            return condition()
        }

        var processes: [ProcessRecord] { world.snapshot(includeInterpreterArguments: false) }
        var frozen: Int { processes.count { $0.isStopped } }

        var leaks: [LeakedConnection] {
            events.compactMap { if case .routeLeak(_, _, _, _, let connection) = $0 { connection } else { nil } }
        }

        func openFlows(to address: String) async -> Int {
            await world.flows(for: Set(processes.map(\.pid))).filter { $0.remote.description == address }.count
        }

        func finish() {
            engine.shutdown()
            try? FileManager.default.removeItem(at: configURL.deletingLastPathComponent())
        }
    }

    @Test func noRealProcessCanHaveADemoPid() async {
        let run = Run()
        defer { run.finish() }
        for _ in 0..<50 { run.stage.relaunchApps() }
        run.stage.setProxyClient(running: true)
        let pids = run.world.snapshot(includeInterpreterArguments: true).map(\.pid)
        #expect(pids.count == DemoWorld.apps.flatMap(\.executables).count + 1)
        #expect(pids.allSatisfy { $0 >= DemoWorld.firstPID })
        // Signal 0 only asks whether the process exists.
        #expect(pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH })
    }

    @Test func signalsReachOnlyTheDemoPrograms() {
        let world = DemoWorld(latency: .zero)
        let before = world.snapshot(includeInterpreterArguments: false)
        #expect(world.send(SIGKILL, to: [getpid(), 1]) == 0)
        #expect(world.send(SIGSTOP, to: [getppid()]) == 0)
        #expect(world.snapshot(includeInterpreterArguments: false) == before)

        #expect(world.send(SIGSTOP, to: [before[0].pid]) == 1)
        #expect(world.snapshot(includeInterpreterArguments: false).filter(\.isStopped).map(\.pid) == [before[0].pid])
        #expect(world.send(SIGCONT, to: [before[0].pid]) == 1)
        #expect(world.snapshot(includeInterpreterArguments: false) == before)
    }

    @Test func startsCalm() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        #expect(run.engine.phase == .protected)
        #expect(run.engine.currentCountry == "NL")
        #expect(run.engine.filterState == .running)
        #expect(run.engine.controlledApps.count == DemoWorld.apps.count)
        #expect(run.stage.canConnect)
        #expect(run.events.isEmpty)
        #expect(run.engine.lastError == nil)
        #expect(FileManager.default.fileExists(atPath: run.configURL.path))
    }

    @Test func foreignIPFreezesAndTheVPNBringsBack() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        await run.setInternet(.foreign)
        #expect(run.events.contains { if case .blocked = $0 { true } else { false } })
        #expect(run.frozen == run.processes.count)
        #expect(!run.stage.canConnect)
        #expect(await run.wait { run.stage.signals.contains { $0.signal == SIGSTOP && $0.apps.count == DemoWorld.apps.count } })

        await run.setInternet(.vpn)
        #expect(run.events.contains { if case .resumed = $0 { true } else { false } })
        #expect(run.frozen == 0)
    }

    @Test func killsAfterTheGraceAndTheProgramsStartAgain() async {
        let run = Run { $0.grace = 0.1 }
        defer { run.finish() }
        await run.start()
        await run.setInternet(.foreign)
        #expect(await run.wait { run.events.contains { if case .killed = $0 { true } else { false } } })
        #expect(run.processes.isEmpty)
        await run.setInternet(.vpn)
        run.stage.relaunchApps()
        #expect(await run.wait { run.stage.canConnect })
    }

    @Test func internetTroublesWarn() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        for _ in 0..<2 {
            await run.setInternet(.split)
            await run.setInternet(.vpn)
        }
        #expect(run.events.filter { if case .servicesDisagreeAllowed = $0 { true } else { false } }.count == 2)
        await run.setInternet(.dnsLeak)
        #expect(run.events.contains { if case .dnsWarning(let leak) = $0 { leak.country == "RU" } else { false } })
        #expect(run.stage.canConnect)
        await run.setInternet(.offline)
        #expect(run.events.contains { if case .blocked(.offline, _) = $0 { true } else { false } })
    }

    /// Each press of the button is one more notification, and each leads to a row that is there.
    @Test func everyLeakIsReported() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        for count in 1...7 {
            run.stage.leak(named: true)
            #expect(await run.wait { run.leaks.count == count })
        }
        for leak in run.leaks {
            #expect(leak.name.contains("example."))
            #expect(await run.wait { run.engine.historyDomain(of: leak) != nil })
        }
    }

    @Test func aLeakByAddressGetsItsNameLater() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        run.stage.leak(named: false)
        #expect(await run.wait { run.leaks.count == 1 })
        let leak = run.leaks[0]
        #expect(leak.name == leak.address)
        #expect(await run.wait { run.engine.historyDomain(of: leak)?.contains("example.") == true })
    }

    @Test func dropNeverOpensTheConnection() async {
        let run = Run { $0.routeLeakAction = .drop }
        defer { run.finish() }
        await run.start()
        run.stage.leak(named: true)
        #expect(await run.wait { run.leaks.count == 1 })
        #expect(run.events.contains { if case .routeLeak(_, _, _, .drop, _) = $0 { true } else { false } })
        #expect(await run.openFlows(to: run.leaks[0].address) == 0)
    }

    @Test func freezeOnALeakFreezesOneProgram() async {
        let run = Run { $0.routeLeakAction = .block }
        defer { run.finish() }
        await run.start()
        run.stage.leak(named: true)
        #expect(await run.wait { run.frozen > 0 })
        #expect(run.engine.routeFrozenRuleIDs.count == 1)
    }

    @Test func everyNewPathIsReported() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        for count in 1...4 {
            run.stage.newPath()
            #expect(await run.wait {
                run.events.filter { if case .routeUnknownPath = $0 { true } else { false } }.count == count
            })
        }
        for case .routeUnknownPath(_, _, let key) in run.events {
            #expect(run.engine.knownPaths.contains { $0.id == key })
        }
        #expect(run.leaks.isEmpty)
    }

    @Test func anotherNetworkReportsAgain() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        let key = run.engine.networkKey
        run.stage.leak(named: true)
        #expect(await run.wait { run.leaks.count == 1 })
        run.stage.changeNetwork()
        await run.engine.checkNow()
        #expect(await run.wait { run.engine.networkKey != nil && run.engine.networkKey != key && run.stage.canConnect })
        run.stage.leak(named: true)
        #expect(await run.wait { run.leaks.count == 2 })
    }

    @Test func proxyClientIsNoticed() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        run.stage.setProxyClient(running: true)
        #expect(await run.wait { run.events.contains(.proxyClient(name: "sing-box")) })
        run.stage.setProxyClient(running: false)
        #expect(await run.wait { run.engine.proxyClient == nil })
    }

    @Test func theExtensionIsOnlyPlayed() async {
        let run = Run()
        defer { run.finish() }
        await run.start()
        run.engine.disableFilter()
        #expect(run.engine.filterState == .off)
        run.engine.enableFilter()
        #expect(run.engine.filterState == .running)
        await run.engine.uninstallFilter()
        #expect(run.engine.filterState == .off)
        // No filter: the scan finds the leak itself.
        run.stage.leak(named: false)
        #expect(await run.wait { run.leaks.count == 1 })
    }

    @Test func updatesFindNothingAndInstallNothing() async throws {
        let updates = DemoUpdates(version: "0.12.0")
        let tag = try await updates.latestRelease().tag
        #expect(tag == "v0.12.0")
        #expect(throws: DemoUpdates.Unavailable.self) { try updates.replace(installed: URL(filePath: "/a"), with: URL(filePath: "/b")) }
        #expect(throws: DemoUpdates.Unavailable.self) { try updates.relaunch(URL(filePath: "/a"), afterExitOf: 1) }
    }

    /// Tests run outside the demo's bundle: nothing here may behave as the demo.
    @Test func onlyTheDemoBundleIsTheDemo() {
        #expect(!DemoMode.isOn)
        #expect(DemoMode.shownConfigURL == ConfigStore.defaultURL)
        #expect(DemoMode.configURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }
}
#endif
