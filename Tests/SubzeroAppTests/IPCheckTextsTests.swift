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
}
