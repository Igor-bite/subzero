import Foundation

/// Why an update cannot be installed in place right now.
public enum UpdateBlock: Equatable, Sendable {
    /// The running build has no Developer ID (ad-hoc or `swift run`): no signature to match a download against.
    case notDeveloperID
    /// Running from App Translocation (straight from Downloads) or a read-only volume (a mounted disk image).
    case notInstalled
    /// The folder holding the app cannot be written to.
    case notWritable(folder: String)
    /// Something stands frozen or the IP is blocked: quitting to restart would release it.
    case frozen
}

/// What decides whether the app may replace itself, gathered by the host.
public struct InstallConditions: Equatable, Sendable {
    public var hasTeamID: Bool
    /// Path of the running `.app`.
    public var appPath: String
    public var volumeIsReadOnly: Bool
    /// Whether the folder containing the `.app` is writable.
    public var folderIsWritable: Bool
    public var somethingFrozen: Bool

    public init(hasTeamID: Bool, appPath: String, volumeIsReadOnly: Bool, folderIsWritable: Bool, somethingFrozen: Bool) {
        self.hasTeamID = hasTeamID
        self.appPath = appPath
        self.volumeIsReadOnly = volumeIsReadOnly
        self.folderIsWritable = folderIsWritable
        self.somethingFrozen = somethingFrozen
    }
}

/// The reason not to install now, or `nil`. Lasting reasons come before the passing one (`frozen`),
/// so the user is told what will not go away on its own.
public func updateBlock(_ c: InstallConditions) -> UpdateBlock? {
    if !c.hasTeamID { return .notDeveloperID }
    if c.appPath.contains("/AppTranslocation/") || c.volumeIsReadOnly { return .notInstalled }
    if !c.folderIsWritable {
        return .notWritable(folder: (c.appPath as NSString).deletingLastPathComponent)
    }
    if c.somethingFrozen { return .frozen }
    return nil
}
