import Foundation

/// Signs of a proxy client with its own TUN (sing-box, Clash/mihomo, Hiddify…).
/// Such a client decides inside itself what goes direct, so its traffic's path
/// cannot be checked from outside.
public enum ProxyClients {
    /// The fake-IP range these clients hand out for DNS answers.
    public static let fakeIP = IPNetwork("198.18.0.0/15")!

    /// Name for a client recognised by its signs only (fake IPs, a userspace stack), not by its process.
    public static let unnamed = "VPN-клиент"

    public static let knownNames: [String] = [
        "sing-box", "mihomo", "clash", "clash-meta", "verge-mihomo", "ClashX", "Clash Verge", "Hiddify",
        "HiddifyCli", "V2Box", "V2rayU", "FoXray", "Stash", "Surge", "Shadowrocket", "Karing", "Streisand",
    ]

    /// The first known (then user-added) client name that a running process
    /// matches by executable name or `.app` bundle name, case-insensitively.
    public static func runningClient(in processes: [ProcessRecord], extra: [String]) -> String? {
        let present = Set(processes.flatMap(identities))
        return (knownNames + extra).first { present.contains($0.lowercased()) }
    }

    /// A userspace network stack answers for the destination at the very first hop.
    public static func looksLikeUserspaceStack(_ fingerprint: PathFingerprint) -> Bool {
        fingerprint.hops.first == .destination
    }

    /// Lowercased executable name and the names of enclosing `.app` bundles.
    private static func identities(_ process: ProcessRecord) -> [String] {
        guard let path = process.path else { return [process.name.lowercased()] }
        let components = path.split(separator: "/").map { $0.lowercased() }
        var names = components.last.map { [$0] } ?? []
        for component in components where component.hasSuffix(".app") {
            names.append(String(component.dropLast(4)))
        }
        return names
    }
}
