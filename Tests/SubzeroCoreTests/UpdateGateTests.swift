import Foundation
import Testing
import SubzeroCore

struct UpdateGateTests {
    private func conditions(
        hasTeamID: Bool = true,
        appPath: String = "/Applications/Subzero.app",
        volumeIsReadOnly: Bool = false,
        folderIsWritable: Bool = true,
        somethingFrozen: Bool = false
    ) -> InstallConditions {
        InstallConditions(
            hasTeamID: hasTeamID, appPath: appPath, volumeIsReadOnly: volumeIsReadOnly,
            folderIsWritable: folderIsWritable, somethingFrozen: somethingFrozen
        )
    }

    @Test func allClearAllowsInstall() {
        #expect(updateBlock(conditions()) == nil)
    }

    @Test func blocksInPriorityOrder() {
        #expect(updateBlock(conditions(hasTeamID: false, somethingFrozen: true)) == .notDeveloperID)
        #expect(updateBlock(conditions(appPath: "/private/var/folders/x/AppTranslocation/ABC/d/Subzero.app", somethingFrozen: true)) == .notInstalled)
        #expect(updateBlock(conditions(volumeIsReadOnly: true, folderIsWritable: false)) == .notInstalled)
        #expect(updateBlock(conditions(folderIsWritable: false, somethingFrozen: true)) == .notWritable(folder: "/Applications"))
        #expect(updateBlock(conditions(somethingFrozen: true)) == .frozen)
    }

    @Test func handoffRestoresFreshPause() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let handoff = PauseHandoff(until: now.addingTimeInterval(600), writtenAt: now.addingTimeInterval(-30))
        #expect(handoff.restorableUntil(now: now) == now.addingTimeInterval(600))
    }

    @Test func handoffRestoresEndlessPause() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let data = try JSONEncoder().encode(PauseHandoff(until: .distantFuture, writtenAt: now))
        let decoded = try JSONDecoder().decode(PauseHandoff.self, from: data)
        #expect(decoded.restorableUntil(now: now.addingTimeInterval(5)) == .distantFuture)
    }

    @Test func handoffExpires() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let later = now.addingTimeInterval(600)
        #expect(PauseHandoff(until: later, writtenAt: now.addingTimeInterval(-121)).restorableUntil(now: now) == nil)
        #expect(PauseHandoff(until: now.addingTimeInterval(-1), writtenAt: now).restorableUntil(now: now) == nil)
        #expect(PauseHandoff(until: later, writtenAt: now.addingTimeInterval(5)).restorableUntil(now: now) == nil)
    }
}
