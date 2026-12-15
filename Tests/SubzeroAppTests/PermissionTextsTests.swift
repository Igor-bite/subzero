import Foundation
import SubzeroCore
import Testing
import UserNotifications
@testable import Subzero

struct PermissionTextsTests {
    @Test func installationNeedsApplicationsFolder() {
        #expect(PermissionTexts.installation(bundlePath: "/Applications/Subzero.app").status == .ok)
        #expect(PermissionTexts.installation(bundlePath: "/Users/me/Downloads/Subzero.app").status == .warning)
        #expect(PermissionTexts.installation(bundlePath: "/Users/me/Applications/Subzero.app").status == .warning)
    }

    @Test func routeMonitorRow() {
        #expect(PermissionTexts.routeMonitor(enabled: true).status == .ok)
        #expect(PermissionTexts.routeMonitor(enabled: false).status == .warning)
    }

    @Test func filterRowFollowsLinkState() {
        #expect(PermissionTexts.filter(.running).status == .ok)
        #expect(PermissionTexts.filter(.needsApproval).status == .warning)
        #expect(PermissionTexts.filter(.disabledInSettings).status == .warning)
        #expect(PermissionTexts.filter(.failed("нет")).text == "нет")
        #expect(PermissionTexts.filter(.starting).status == .unknown)
        #expect(PermissionTexts.filter(.unavailable).status == .unknown)
    }

    /// The installation row already warns: the extension row points to it instead of a second warning.
    @Test func filterRowDoesNotRepeatTheInstallationWarning() {
        let row = PermissionTexts.filter(.notInApplications)
        #expect(row.status == .unknown)
        #expect(row.text == "сначала перенесите Subzero в «Программы» — строка выше")
        let installation = PermissionTexts.installation(bundlePath: "/Users/me/Downloads/Subzero.app")
        #expect(PermissionTexts.summary([installation, row]) == "Требуют внимания: 1")
    }

    @Test func notificationAccessMapping() {
        #expect(NotificationAccess(.authorized) == .authorized)
        #expect(NotificationAccess(.provisional) == .authorized)
        #expect(NotificationAccess(.denied) == .denied)
        #expect(NotificationAccess(.notDetermined) == .notDetermined)
        #expect(NotificationAccess(nil) == .unknown)
    }

    @Test func notificationRows() {
        #expect(PermissionTexts.notifications(.authorized).status == .ok)
        #expect(PermissionTexts.notifications(.denied).status == .warning)
        #expect(PermissionTexts.notifications(.notDetermined).status == .warning)
        let unknown = PermissionTexts.notifications(.unknown)
        #expect(unknown.status == .unknown)
        #expect(unknown.text == "неизвестно (запуск не из .app)")
    }

    @Test func notificationsAskedOnlyInsideAppBundle() {
        let app = URL(fileURLWithPath: "/Applications/Subzero.app")
        let bare = URL(fileURLWithPath: "/tmp/.build/debug")
        #expect(PermissionTexts.canAskNotifications(bundleIdentifier: "com.example.subzero", bundleURL: app))
        #expect(!PermissionTexts.canAskNotifications(bundleIdentifier: nil, bundleURL: app))
        #expect(!PermissionTexts.canAskNotifications(bundleIdentifier: "com.example.subzero", bundleURL: bare))
    }

    @Test func safariRow() {
        #expect(PermissionTexts.safari(identifier: nil, isEnabled: nil, problem: "только в .app").status == .unknown)
        #expect(PermissionTexts.safari(identifier: "id", isEnabled: false, problem: "выключено").status == .warning)
        #expect(PermissionTexts.safari(identifier: "id", isEnabled: nil, problem: nil).status == .unknown)
        let ok = PermissionTexts.safari(identifier: "id", isEnabled: true, problem: nil)
        #expect(ok.status == .ok)
        #expect(ok.text == "включено, вкладки защищаемых сайтов подчиняются Subzero")
        // Reported before and stopped: not a green check, not a fault either.
        let lost = PermissionTexts.safari(identifier: "id", isEnabled: true, problem: nil, linkLost: true)
        #expect(lost.status == .unknown)
        #expect(lost.text == "связь с расширением потеряна — откройте Safari")
        #expect(PermissionTexts.safari(identifier: "id", isEnabled: false, problem: "выключено", linkLost: true).status == .warning)
    }

    @Test func summaryCountsWarnings() {
        let ok = PermissionState(status: .ok, text: "")
        let warn = PermissionState(status: .warning, text: "")
        let unknown = PermissionState(status: .unknown, text: "")
        #expect(PermissionTexts.summary([ok, ok]) == "Всё в порядке")
        #expect(PermissionTexts.summary([ok, warn, warn]) == "Требуют внимания: 2")
        #expect(PermissionTexts.summary([ok, unknown]) == "Всё выдано, кроме того, что проверить нельзя")
    }
}
