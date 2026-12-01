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
}
