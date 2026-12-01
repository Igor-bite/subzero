import Foundation
import Security

/// Code signature of the running process.
public enum CodeIdentity {
    /// Developer team of the running app; `nil` for ad-hoc and unsigned builds.
    public static func runningTeamID() -> String? {
        guard let staticCode = selfStaticCode() else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any]
        else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Designated requirement of the running app as text, e.g.
    /// `identifier "com.klyuzhevigor.subzero" and anchor apple generic and … leaf[subject.OU] = "4D7YJ8BY8H"`.
    public static func runningRequirement() -> String? {
        guard let code = selfStaticCode() else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        return text as String
    }

    private static func selfStaticCode() -> SecStaticCode? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess else { return nil }
        return staticCode
    }
}
