import Foundation
import Testing
import SubzeroCore
import SubzeroSystem

struct BundleInstallerTests {
    private func version(of app: URL) throws -> String? {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return info?["CFBundleShortVersionString"] as? String
    }

    @Test func replaceSwapsBundle() throws {
        let fake = try FakeApps()
        let installed = try fake.app(in: fake.dir("Applications"), version: "0.5.0")
        let new = try fake.app(in: fake.dir("staging"), version: "0.6.0")
        try BundleInstaller().replace(installed: installed, with: new)
        #expect(try version(of: installed) == "0.6.0")
        #expect(!FileManager.default.fileExists(atPath: new.path))
    }

    @Test func replaceIntoReadOnlyFolderKeepsOldApp() throws {
        let fake = try FakeApps()
        let folder = try fake.dir("Applications")
        let installed = try fake.app(in: folder, version: "0.5.0")
        let new = try fake.app(in: fake.dir("staging"), version: "0.6.0")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        #expect(throws: (any Error).self) { try BundleInstaller().replace(installed: installed, with: new) }
        #expect(try version(of: installed) == "0.5.0")
        #expect(FileManager.default.fileExists(atPath: installed.appendingPathComponent("Contents/MacOS/Subzero").path))
    }

    @Test func relaunchWaitsForProcessExit() async throws {
        let fake = try FakeApps()
        let marker = fake.root.appendingPathComponent("launched")
        let script = fake.root.appendingPathComponent("app.sh")
        try "touch '\(marker.path)'\n".write(to: script, atomically: true, encoding: .utf8)

        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["1"]
        try old.run()

        try BundleInstaller(launcher: URL(fileURLWithPath: "/bin/sh")).relaunch(script, afterExitOf: old.processIdentifier)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try await Task.sleep(for: .milliseconds(2500))
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func locationReadsWritability() throws {
        let fake = try FakeApps()
        let app = try fake.app(in: fake.dir("Applications"))
        let conditions = InstallLocation.conditions(for: app, somethingFrozen: true)
        #expect(conditions.folderIsWritable)
        #expect(!conditions.volumeIsReadOnly)
        #expect(conditions.somethingFrozen)
        #expect(conditions.appPath == app.path)
        #expect(conditions.hasTeamID == (CodeIdentity.runningTeamID() != nil))
    }

    @Test func locationSeesReadOnlyFolder() throws {
        let fake = try FakeApps()
        let folder = try fake.dir("Applications")
        let app = try fake.app(in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        #expect(!InstallLocation.conditions(for: app, somethingFrozen: false).folderIsWritable)
    }
}
