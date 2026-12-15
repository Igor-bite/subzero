import SubzeroCore

/// Texts for the IP check: services that disagree, per-service results.
enum IPCheckTexts {
    /// "185.10.10.10 (NL), 185.20.20.20 (DE)"; an address without a known country has no parentheses.
    static func addresses(_ ips: [String], countries: [String?]) -> String {
        ips.enumerated().map { index, ip in
            let country = index < countries.count ? countries[index] : nil
            return country.map { "\(ip) (\($0))" } ?? ip
        }
        .joined(separator: ", ")
    }
}
