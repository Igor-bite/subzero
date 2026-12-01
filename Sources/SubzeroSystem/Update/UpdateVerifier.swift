import CryptoKit
import Foundation
import Security
import SubzeroCore

/// An unpacked update that passed every check, waiting to replace the installed app.
public struct VerifiedUpdate: Equatable, Sendable {
    /// The new `.app`, inside `stagingDirectory` on the installed app's volume.
    public let appURL: URL
    public let version: AppVersion
    public let stagingDirectory: URL

    public init(appURL: URL, version: AppVersion, stagingDirectory: URL) {
        self.appURL = appURL
        self.version = version
        self.stagingDirectory = stagingDirectory
    }
}

public protocol UpdateVerifying: Sendable {
    func verify(archive: URL, offer: UpdateOffer, installedApp: URL) throws -> VerifiedUpdate
    /// Checks a staged update again right before it replaces the app: it may have waited for hours
    /// in a folder other processes of the user can write to, or been partly cleaned up.
    func recheck(_ update: VerifiedUpdate) throws
}

public enum UpdateVerifyError: Error, Equatable, Sendable {
    case checksumMismatch
    case unpackFailed(String)
    /// No `<appName>.app` at the top of the archive.
    case appMissing
    /// The app plus something else at the top of the archive (sorted names).
    case unexpectedContents([String])
    case wrongBundleID(String?)
    case wrongVersion(String?)
    case signatureRejected(String)
}

/// Checks a downloaded archive before anything of it may replace the installed app:
/// checksum, layout, bundle identity and version, then the code signature against `requirement`.
public struct UpdateVerifier: UpdateVerifying {
    private let appName: String
    private let bundleIdentifier: String
    private let requirement: String
    /// Tests only: unpack under this folder instead of the system replacement directory.
    var stagingRoot: URL?

    /// - Parameter requirement: code requirement text the new app must satisfy, e.g. the running app's
    ///   designated requirement `and notarized`.
    public init(appName: String, bundleIdentifier: String, requirement: String) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.requirement = requirement
    }

    public func verify(archive: URL, offer: UpdateOffer, installedApp: URL) throws -> VerifiedUpdate {
        if let expected = offer.sha256, try Self.sha256(of: archive) != expected {
            throw UpdateVerifyError.checksumMismatch
        }
        // Same volume as the installed app, so the final swap is an atomic rename.
        let staging = try makeStaging(near: installedApp)
        do {
            let app = try unpack(archive, into: staging)
            try checkInfo(of: app, version: offer.version)
            try checkSignature(of: app)
            return VerifiedUpdate(appURL: app, version: offer.version, stagingDirectory: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func makeStaging(near installedApp: URL) throws -> URL {
        guard let stagingRoot else {
            return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: installedApp, create: true)
        }
        let dir = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func recheck(_ update: VerifiedUpdate) throws {
        try checkInfo(of: update.appURL, version: update.version)
        try checkSignature(of: update.appURL)
    }

    private func unpack(_ archive: URL, into staging: URL) throws -> URL {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, staging.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw UpdateVerifyError.unpackFailed(error.localizedDescription)
        }
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdateVerifyError.unpackFailed(text.isEmpty ? "ditto \(process.terminationStatus)" : text)
        }
        let items = try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted()
        let expected = "\(appName).app"
        guard items.contains(expected) else { throw UpdateVerifyError.appMissing }
        guard items == [expected] else { throw UpdateVerifyError.unexpectedContents(items) }
        return staging.appendingPathComponent(expected, isDirectory: true)
    }

    private func checkInfo(of app: URL, version: AppVersion) throws {
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        let info = (try? Data(contentsOf: plistURL))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let identifier = info?["CFBundleIdentifier"] as? String
        guard identifier == bundleIdentifier else { throw UpdateVerifyError.wrongBundleID(identifier) }
        let shortVersion = info?["CFBundleShortVersionString"] as? String
        guard shortVersion == version.description else { throw UpdateVerifyError.wrongVersion(shortVersion) }
    }

    private func checkSignature(of app: URL) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateVerifyError.signatureRejected("не удалось прочитать подпись")
        }
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled else {
            throw UpdateVerifyError.signatureRejected("неверное требование к подписи")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, compiled, &error)
        guard status == errSecSuccess else {
            let reason = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "OSStatus \(status)"
            throw UpdateVerifyError.signatureRejected(reason)
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
