import Foundation
import Testing
@testable import Subzero

@MainActor
struct SettingsPageTests {
    @Test func settingsPageFallsBackToApps() {
        let defaults = UserDefaults(suiteName: "subzero-tests-\(UUID().uuidString)")!
        #expect(SettingsNavigation(defaults: defaults).page == .apps)
        defaults.set("bogus", forKey: "settingsPage")
        #expect(SettingsNavigation(defaults: defaults).page == .apps)
        defaults.set("journal", forKey: "settingsPage")
        #expect(SettingsNavigation(defaults: defaults).page == .journal)
    }

    @Test func selectedPageIsRemembered() {
        let defaults = UserDefaults(suiteName: "subzero-tests-\(UUID().uuidString)")!
        SettingsNavigation(defaults: defaults).page = .photos
        #expect(defaults.string(forKey: "settingsPage") == "photos")
        #expect(SettingsNavigation(defaults: defaults).page == .photos)
    }

    @Test func routesPageInSidebar() {
        #expect(SettingsPage.allCases == [.apps, .allow, .ipCheck, .behavior, .routes, .journal, .stats, .photos, .updates])
        #expect(SettingsPage.routes.title == "Мониторинг трафика")
        #expect(SettingsPage.routes.symbol == "point.3.connected.trianglepath.dotted")
        let defaults = UserDefaults(suiteName: "subzero-tests-\(UUID().uuidString)")!
        defaults.set("routes", forKey: "settingsPage")
        #expect(SettingsNavigation(defaults: defaults).page == .routes)
    }

    @Test func ipCheckPageBetweenAllowAndBehavior() {
        #expect(SettingsPage.ipCheck.title == "Проверка IP")
        #expect(SettingsPage.ipCheck.symbol == "checklist")
        let defaults = UserDefaults(suiteName: "subzero-tests-\(UUID().uuidString)")!
        defaults.set("ipCheck", forKey: "settingsPage")
        #expect(SettingsNavigation(defaults: defaults).page == .ipCheck)
    }
}
