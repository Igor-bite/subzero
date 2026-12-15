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

    static func addresses(_ warning: IPDisagreement) -> String {
        addresses(warning.addresses.map(\.description), countries: warning.addresses.map { warning.countries[$0] })
    }

    /// «Сервисы видят разные IP: A (NL), B (DE). Все они разрешены, поэтому программы не замораживаются.»
    /// Without the lead the text starts at the addresses (the title already says it).
    static func allowedDisagreement(_ warning: IPDisagreement, lead: Bool = true) -> String {
        (lead ? "Сервисы видят разные IP: " : "") + addresses(warning) + ". Все они разрешены, поэтому программы не замораживаются."
    }
}
