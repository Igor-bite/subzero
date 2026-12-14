// Checks a signed bundle against its embedded provisioning profile, the way the system will
// at launch: a mismatch here means the app or the extension would be killed on start.
//
// Usage: swift Scripts/check_provisioning.swift <bundle> <team-id>
//
// - the profile's App ID (`com.apple.application-identifier`) is `<team-id>.<CFBundleIdentifier>`,
//   the profile belongs to the team and has not expired;
// - the bundle's signing certificate is one the profile lists;
// - every signed entitlement is granted by the profile (a profile entry ending in `*` is a
//   prefix). Plain `com.apple.security.*` entitlements (sandbox, hardened runtime exceptions)
//   need no profile and are skipped, except app groups, which do.
// Exits 1 with every problem listed.
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("ERROR: \(message)\n".utf8))
    exit(1)
}

/// The tool's output, or why it failed.
func attempt(_ tool: String, _ arguments: [String]) -> Result<Data, ToolError> {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return .failure(ToolError(message: "cannot run \(tool): \(error)")) }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        return .failure(ToolError(
            message: "\(tool) \(arguments.joined(separator: " ")) exited with \(process.terminationStatus)"))
    }
    return .success(data)
}

struct ToolError: Error {
    let message: String
}

func run(_ tool: String, _ arguments: [String]) -> Data {
    switch attempt(tool, arguments) {
    case .success(let data): return data
    case .failure(let error): fail(error.message)
    }
}

func plist(_ data: Data, _ what: String) -> [String: Any] {
    guard let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        fail("\(what) is not a property list")
    }
    return value
}

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count == 2, let bundlePath = arguments.first, let teamID = arguments.last else {
    fail("usage: check_provisioning.swift <bundle> <team-id>")
}
let bundle = URL(fileURLWithPath: bundlePath)
let name = bundle.lastPathComponent

guard let info = NSDictionary(contentsOf: bundle.appending(path: "Contents/Info.plist")) as? [String: Any],
      let bundleID = info["CFBundleIdentifier"] as? String
else { fail("\(name): no CFBundleIdentifier") }

let profileURL = bundle.appending(path: "Contents/embedded.provisionprofile")
guard FileManager.default.fileExists(atPath: profileURL.path) else { fail("\(name): no embedded.provisionprofile") }
let profile = plist(run("/usr/bin/security", ["cms", "-D", "-i", profileURL.path]), "\(name) profile")
let granted = profile["Entitlements"] as? [String: Any] ?? [:]
let signed = plist(
    run("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", bundle.path]), "\(name) entitlements")

var problems: [String] = []

// App ID, team, expiry.
let expectedAppID = "\(teamID).\(bundleID)"
let profileAppID = (granted["com.apple.application-identifier"] ?? granted["application-identifier"]) as? String
if profileAppID != expectedAppID {
    problems.append("profile App ID is \(profileAppID ?? "missing"), expected \(expectedAppID)")
}
if !((profile["TeamIdentifier"] as? [String]) ?? []).contains(teamID) {
    problems.append("profile is not for team \(teamID)")
}
if let expires = profile["ExpirationDate"] as? Date, expires < Date() {
    problems.append("profile expired on \(expires)")
}

// The signing certificate must be one of the profile's. The temporary folder is gone before
// anything can exit (`fail` calls exit, which skips `defer`).
func signingCertificate() -> Data? {
    let folder = FileManager.default.temporaryDirectory.appending(path: "check-provisioning-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let extracted = attempt("/usr/bin/codesign", ["-d", "--extract-certificates=\(folder.path)/cert", bundle.path])
    let leaf = try? Data(contentsOf: folder.appending(path: "cert0"))
    try? FileManager.default.removeItem(at: folder)
    if case .failure(let error) = extracted { fail(error.message) }
    return leaf
}
let leaf = signingCertificate()
let listed = profile["DeveloperCertificates"] as? [Data] ?? []
if leaf == nil || !listed.contains(leaf!) {
    problems.append("the signing certificate is not in the profile")
}

// Entitlements: a subset of the profile's.
func matches(_ value: Any, _ pattern: Any) -> Bool {
    if let value = value as? String, let pattern = pattern as? String {
        return pattern.hasSuffix("*") ? value.hasPrefix(pattern.dropLast()) : value == pattern
    }
    return (value as AnyObject).isEqual(pattern)
}

func allowed(_ value: Any, by grant: Any) -> Bool {
    let values = value as? [Any] ?? [value]
    let grants = grant as? [Any] ?? [grant]
    return values.allSatisfy { v in grants.contains { matches(v, $0) } }
}

let needsNoProfile: (String) -> Bool = {
    $0.hasPrefix("com.apple.security.") && $0 != "com.apple.security.application-groups"
}
for key in signed.keys.sorted() {
    guard let value = signed[key] else { continue }
    if let grant = granted[key] {
        if !allowed(value, by: grant) { problems.append("entitlement \(key) = \(value) is not granted by the profile") }
    } else if !needsNoProfile(key) {
        problems.append("entitlement \(key) is not in the profile")
    }
}

guard problems.isEmpty else {
    fail("\(name):\n  - " + problems.joined(separator: "\n  - "))
}
print("OK \(name): profile App ID \(expectedAppID), signing certificate in profile, \(signed.count) entitlements within profile")
