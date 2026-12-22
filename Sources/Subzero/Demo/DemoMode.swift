import Foundation
import SubzeroSystem

/// The demo: Subzero's own engine and windows over a made-up Mac (`DemoWorld`), for trying features out.
/// It freezes nothing, asks no IP service, sends no probes and has no network or Safari extension.
///
/// It is a bundle of its own (`Scripts/run_demo.sh`), told apart by a key in its Info.plist and not by a
/// launch argument: opened in any way, from the Finder or by a notification, it can only be the demo.
enum DemoMode {
    static let infoKey = "SubzeroDemo"

    static let isOn = Bundle.main.object(forInfoDictionaryKey: infoKey) as? Bool == true

    /// The demo's settings, made anew on every launch.
    static let configURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("SubzeroDemo", isDirectory: true)
        .appendingPathComponent("config.json")

    static let panelID = "demo-panel"

    /// Opens (or brings forward) the demo's control panel.
    @MainActor
    static func showPanel() {
        #if DEBUG
        DemoPanel.shared.show()
        #endif
    }

    /// The settings file of this run.
    static var shownConfigURL: URL { isOn ? configURL : ConfigStore.defaultURL }
}
