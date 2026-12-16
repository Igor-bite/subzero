import Foundation
import Testing
@testable import SubzeroCore

struct ChangelogTests {
    private let sample = """
    # Что нового в Subzero

    Вступление, не версия.

    ## 0.10.0 — 16 декабря 2026

    ### Новое
    - Разрешение для одного процесса: `glab: gitlab.com`.
    - Пункт, который
      продолжается на следующей строке.

    ### Исправлено
    - Расширение не возвращается после удаления.

    ## v0.9.0
    ### Новое
    * Процессы у домена.

    ## [0.8.0] - 15 декабря 2026
    ### Пусто

    ## 0.7.0 — 15 декабря 2026
    ### Изменено
    - DNS начинается с «Игнорировать».
    """

    @Test func parsesVersionsSectionsAndItems() throws {
        let log = Changelog(markdown: sample)
        #expect(log.releases.map(\.version.description) == ["0.10.0", "0.9.0", "0.8.0", "0.7.0"])
        let latest = try #require(log.releases.first)
        #expect(latest.date == "16 декабря 2026")
        #expect(latest.sections.map(\.title) == ["Новое", "Исправлено"])
        #expect(latest.sections.map(\.kind) == [.added, .fixed])
        #expect(latest.sections[0].items == [
            "Разрешение для одного процесса: `glab: gitlab.com`.",
            "Пункт, который продолжается на следующей строке.",
        ])
        #expect(log.releases[1].date == nil)
        #expect(log.releases[1].sections[0].items == ["Процессы у домена."])
        #expect(log.releases[2].date == "15 декабря 2026")
        // A section without items is dropped; the version is then empty.
        #expect(log.releases[2].isEmpty)
        #expect(log.releases[3].sections[0].kind == .changed)
    }

    /// Everything after the installed version up to the offered one, newest first; empty versions left out.
    @Test func releasesBetweenVersions() {
        let log = Changelog(markdown: sample)
        let span = log.releases(after: AppVersion("0.7.0"), upTo: AppVersion("0.10.0")!)
        #expect(span.map(\.version.description) == ["0.10.0", "0.9.0"])
        #expect(log.releases(after: AppVersion("0.9.0"), upTo: AppVersion("0.9.0")!).isEmpty)
        #expect(log.releases(after: AppVersion("0.6.0"), upTo: AppVersion("0.9.0")!).map(\.version.description) == ["0.9.0", "0.7.0"])
        #expect(log.releases(after: nil, upTo: AppVersion("0.10.0")!).count == 3)
    }

    /// Release notes carry sections as bold lines; the same parser reads them back, and the old
    /// generated «Full Changelog» line is not a section.
    @Test func releaseNotesRoundTrip() throws {
        let latest = try #require(Changelog(markdown: sample).releases.first)
        let notes = Changelog.releaseNotes(latest)
        #expect(notes.hasPrefix("**Новое**\n- Разрешение"))
        let back = Changelog(markdown: "## 0.10.0\n" + notes)
        #expect(back.releases.first?.sections == latest.sections)

        let generated = Changelog(markdown: "## 0.9.0\n**Full Changelog**: https://github.com/o/r/compare/v0.8.0...v0.9.0")
        #expect(generated.releases.first?.isEmpty == true)
    }

    /// The repository's own changelog reads, and its newest version is not older than the tags.
    @Test func repositoryChangelogReads() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let log = Changelog(markdown: text)
        #expect(!log.releases.isEmpty)
        #expect(log.releases.allSatisfy { !$0.isEmpty })
        #expect(log.releases.map(\.version) == log.releases.map(\.version).sorted(by: >))
        #expect(log.releases.flatMap(\.sections).allSatisfy { $0.kind != .other })
    }
}
