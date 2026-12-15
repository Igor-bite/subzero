import Foundation
import SubzeroCore
import SubzeroEngine
import Testing
@testable import Subzero

@MainActor
struct IPCheckTextsTests {
    @Test func journalEntryForAllowedDisagreement() {
        let event = JournalEvent.servicesDisagreed(ips: ["185.10.10.10", "185.20.20.20"], countries: ["NL", nil])
        #expect(event.title == "Сервисы видят разные IP")
        #expect(event.detail == "185.10.10.10 (NL), 185.20.20.20. Все они разрешены, программы не замораживались.")
        #expect(event.symbol == "exclamationmark.triangle.fill")
        #expect(!event.isAboutTargets)
    }

    @Test func blockTextsSayAnAddressIsNotAllowed() {
        let ips = [IPAddress("95.10.10.10")!, IPAddress("185.10.10.10")!]
        #expect(BlockReason.servicesDisagree(ips).text
            == "Сервисы видят разные IP (95.10.10.10, 185.10.10.10), и не все они разрешены — похоже на утечку.")
        #expect(JournalBlock(.servicesDisagree(ips)).text
            == "Сервисы видят разные IP (95.10.10.10, 185.10.10.10), и не все они разрешены — похоже на утечку.")
        #expect(BlockReason.ipv6Disagree(ips).text == "Сервисы IPv6 видят разные адреса, и не все они разрешены — похоже на утечку.")
    }

    private let nl = IPAddress("185.10.10.10")!
    private let de = IPAddress("185.20.20.20")!
    private let odd = IPAddress("203.0.113.9")!

    @Test func allowedDisagreementWarningAndNotification() {
        let warning = IPDisagreement(addresses: [nl, de], countries: [nl: "NL", de: "DE"])
        #expect(IPCheckTexts.allowedDisagreement(warning)
            == "Сервисы видят разные IP: 185.10.10.10 (NL), 185.20.20.20 (DE). Все они разрешены, поэтому программы не замораживаются.")
        let note = GuardEvent.servicesDisagreeAllowed(warning).notification
        #expect(note.title == "Сервисы видят разные IP")
        #expect(note.body == "185.10.10.10 (NL), 185.20.20.20 (DE). Все они разрешены, поэтому программы не замораживаются.")
        // An address allowed by its network may have no known country.
        let unknown = IPDisagreement(addresses: [nl, odd], countries: [nl: "NL"])
        #expect(IPCheckTexts.addresses(unknown) == "185.10.10.10 (NL), 203.0.113.9")
    }
}
