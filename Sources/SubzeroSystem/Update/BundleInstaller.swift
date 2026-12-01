import Foundation
import SubzeroCore

/// Puts a verified update in place of the installed app and starts it once the old one has quit.
public protocol BundleInstalling: Sendable {
    /// Atomically swaps `installed` for `new` (same volume). On failure the installed app is untouched.
    func replace(installed: URL, with new: URL) throws
    /// Starts `app` after process `pid` exits, from a detached helper that outlives this process.
    func relaunch(_ app: URL, afterExitOf pid: Int32) throws
}

public struct BundleInstaller: BundleInstalling {
    private let launcher: URL

    /// - Parameter launcher: what opens the app once the old process is gone (`open`; tests use `sh`).
    public init(launcher: URL = URL(fileURLWithPath: "/usr/bin/open")) {
        self.launcher = launcher
    }

    public func replace(installed: URL, with new: URL) throws {
        _ = try FileManager.default.replaceItemAt(installed, withItemAt: new, backupItemName: nil, options: [])
    }

    public func relaunch(_ app: URL, afterExitOf pid: Int32) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Paths go in as positional arguments, never spliced into the script.
        process.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec "$2" "$3""#,
            "sh", String(pid), launcher.path, app.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

/// Facts about where the running app lives, for `updateBlock(_:)`.
public enum InstallLocation {
    public static func conditions(for app: URL, somethingFrozen: Bool) -> InstallConditions {
        let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        let folder = app.deletingLastPathComponent().path
        return InstallConditions(
            hasTeamID: CodeIdentity.runningTeamID() != nil,
            appPath: app.path,
            volumeIsReadOnly: readOnly,
            folderIsWritable: FileManager.default.isWritableFile(atPath: folder),
            somethingFrozen: somethingFrozen
        )
    }
}
