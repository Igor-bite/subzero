import CryptoKit
import Foundation
import Testing
import SubzeroCore
@testable import SubzeroSystem

/// Builds small ad-hoc signed app bundles and their ditto archives.
struct FakeApps {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-upd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// `<dir>/<name>.app` with an Info.plist and a copy of /usr/bin/true, ad-hoc signed.
    @discardableResult
    func app(named name: String = "Subzero", in dir: URL, bundleID: String = "com.klyuzhevigor.subzero", version: String = "0.6.0") throws -> URL {
        let app = dir.appendingPathComponent("\(name).app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "1",
            "CFBundleExecutable": name,
            "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent(name).path)
        try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    /// Zips everything inside `dir` the way release.sh does (`ditto -c -k`).
    func archive(_ dir: URL) throws -> URL {
        let zip = root.appendingPathComponent("\(UUID().uuidString).zip")
        let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        if items.count == 1 {
            try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", dir.appendingPathComponent(items[0]).path, zip.path])
        } else {
            try run("/usr/bin/ditto", ["-c", "-k", dir.path, zip.path])
        }
        return zip
    }

    func dir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Stand-in for the running app: the verifier unpacks next to it.
    func installedApp() throws -> URL {
        try app(in: dir("Installed-\(UUID().uuidString)"), version: "0.5.0")
    }

    func run(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }
}

func sha256Hex(_ file: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
}

func offer(version: String = "0.6.0", sha256: String?) -> UpdateOffer {
    let name = "Subzero-\(version).zip"
    let asset = GitHubRelease.Asset(name: name, size: 1, digest: nil, downloadURL: URL(string: "https://example.com/\(name)")!)
    let release = GitHubRelease(tag: "v\(version)", pageURL: URL(string: "https://example.com")!, assets: [asset])
    return UpdateOffer(release: release, version: AppVersion(version)!, asset: asset, sha256: sha256)
}

struct UpdateVerifierTests {
    private let ownID = "identifier \"com.klyuzhevigor.subzero\""
    private func verifier(_ requirement: String) -> UpdateVerifier {
        UpdateVerifier(appName: "Subzero", bundleIdentifier: "com.klyuzhevigor.subzero", requirement: requirement)
    }

    @Test func acceptsMatchingArchive() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        let installed = try fake.installedApp()
        let result = try verifier(ownID).verify(archive: zip, offer: offer(sha256: sha256Hex(zip)), installedApp: installed)
        #expect(result.version == AppVersion("0.6.0"))
        #expect(result.appURL.lastPathComponent == "Subzero.app")
        #expect(FileManager.default.fileExists(atPath: result.appURL.appendingPathComponent("Contents/Info.plist").path))
    }

    @Test func rejectsAdHocAgainstDeveloperID() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        let developerID = "anchor apple generic and certificate leaf[subject.OU] = \"4D7YJ8BY8H\""
        #expect {
            try verifier(developerID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        } throws: { error in
            if case UpdateVerifyError.signatureRejected = error { true } else { false }
        }
    }

    @Test func rejectsChecksumMismatch() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        #expect(throws: UpdateVerifyError.checksumMismatch) {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: String(repeating: "0", count: 64)), installedApp: fake.installedApp())
        }
    }

    @Test func rejectsForeignBundleID() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source, bundleID: "com.example.other")
        let zip = try fake.archive(source)
        #expect(throws: UpdateVerifyError.wrongBundleID("com.example.other")) {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        }
    }

    @Test func rejectsVersionMismatch() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source, version: "0.5.9")
        let zip = try fake.archive(source)
        #expect(throws: UpdateVerifyError.wrongVersion("0.5.9")) {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        }
    }

    @Test func rejectsArchiveWithTwoApps() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        try fake.app(named: "Extra", in: source)
        let zip = try fake.archive(source)
        #expect {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        } throws: { error in
            if case UpdateVerifyError.unexpectedContents = error { true } else { false }
        }
    }

    @Test func rejectsWrongAppName() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(named: "Other", in: source)
        let zip = try fake.archive(source)
        #expect(throws: UpdateVerifyError.appMissing) {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        }
    }

    @Test func rejectsTamperedBundle() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        let app = try fake.app(in: source)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        var data = try Data(contentsOf: plist)
        data.append(contentsOf: Array("\n".utf8))
        try data.write(to: plist)
        let zip = try fake.archive(source)
        #expect {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        } throws: { error in
            if case UpdateVerifyError.signatureRejected = error { true } else { false }
        }
    }

    @Test func rejectsGarbageArchive() throws {
        let fake = try FakeApps()
        let zip = fake.root.appendingPathComponent("broken.zip")
        try Data("not a zip".utf8).write(to: zip)
        #expect {
            try verifier(ownID).verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        } throws: { error in
            if case UpdateVerifyError.unpackFailed = error { true } else { false }
        }
    }

    @Test func cleansStagingOnFailure() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source, bundleID: "com.example.other")
        let zip = try fake.archive(source)
        let root = try fake.dir("staging")
        var verifier = verifier(ownID)
        verifier.stagingRoot = root
        _ = try? verifier.verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func keepsStagingOnSuccess() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        let root = try fake.dir("staging")
        var verifier = verifier(ownID)
        verifier.stagingRoot = root
        let result = try verifier.verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        #expect(result.stagingDirectory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: result.appURL.path))
    }

    @Test func recheckPassesUntouchedUpdate() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        var verifier = verifier(ownID)
        verifier.stagingRoot = try fake.dir("staging")
        let verified = try verifier.verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        try verifier.recheck(verified)
    }

    @Test func recheckCatchesTamperingAfterVerify() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        var verifier = verifier(ownID)
        verifier.stagingRoot = try fake.dir("staging")
        let verified = try verifier.verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        let plist = verified.appURL.appendingPathComponent("Contents/Info.plist")
        var data = try Data(contentsOf: plist)
        data.append(contentsOf: Array("\n".utf8))
        try data.write(to: plist)
        #expect {
            try verifier.recheck(verified)
        } throws: { error in
            if case UpdateVerifyError.signatureRejected = error { true } else { false }
        }
    }

    @Test func recheckCatchesRemovedBundle() throws {
        let fake = try FakeApps()
        let source = try fake.dir("src")
        try fake.app(in: source)
        let zip = try fake.archive(source)
        var verifier = verifier(ownID)
        verifier.stagingRoot = try fake.dir("staging")
        let verified = try verifier.verify(archive: zip, offer: offer(sha256: nil), installedApp: fake.installedApp())
        try FileManager.default.removeItem(at: verified.appURL.appendingPathComponent("Contents/MacOS"))
        #expect(throws: UpdateVerifyError.self) { try verifier.recheck(verified) }
    }

    @Test func runningTestBinaryHasRequirement() {
        // The test runner is signed (ad-hoc at least), so a designated requirement exists.
        #expect(CodeIdentity.runningRequirement() != nil)
    }
}
