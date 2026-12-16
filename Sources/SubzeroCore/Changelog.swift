import Foundation

/// The user-facing changelog (`CHANGELOG.md`): what each version added, fixed and changed.
///
/// ```
/// ## 0.10.0 — 16 декабря 2026
/// ### Новое
/// - пункт, который может
///   продолжаться на следующей строке
/// ```
/// A section header may also be a line of bold text (`**Новое**`): that is how release notes on
/// GitHub carry it, so the same parser reads them. Anything before the first version is ignored.
public struct Changelog: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case added, fixed, changed, removed, other
        }

        public let title: String
        public var items: [String]

        public init(title: String, items: [String]) {
            self.title = title
            self.items = items
        }

        public var kind: Kind {
            switch title.lowercased() {
            case "новое", "добавлено": .added
            case "исправлено": .fixed
            case "изменено": .changed
            case "удалено", "убрано": .removed
            default: .other
            }
        }
    }

    public struct Release: Equatable, Sendable {
        public let version: AppVersion
        /// What follows the version on its line (`16 декабря 2026`), if anything.
        public let date: String?
        public var sections: [Section]

        public init(version: AppVersion, date: String?, sections: [Section]) {
            self.version = version
            self.date = date
            self.sections = sections
        }

        public var isEmpty: Bool { sections.allSatisfy(\.items.isEmpty) }
    }

    /// Newest first, as written.
    public let releases: [Release]

    public init(releases: [Release]) {
        self.releases = releases
    }

    public init(markdown: String) {
        var releases: [Release] = []
        var lastWasItem = false
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let (version, date) = Self.versionHeader(line) {
                releases.append(Release(version: version, date: date, sections: []))
                lastWasItem = false
                continue
            }
            guard !releases.isEmpty else { continue }
            if line.hasPrefix("#") {
                // A deeper heading is a section; any other heading ends the version's content.
                if line.hasPrefix("### ") {
                    releases[releases.count - 1].sections.append(Section(title: Self.text(line.dropFirst(4)), items: []))
                }
                lastWasItem = false
            } else if let title = Self.boldTitle(line) {
                releases[releases.count - 1].sections.append(Section(title: title, items: []))
                lastWasItem = false
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                let item = Self.text(line.dropFirst(2))
                if releases[releases.count - 1].sections.isEmpty {
                    releases[releases.count - 1].sections.append(Section(title: "", items: []))
                }
                let last = releases[releases.count - 1].sections.count - 1
                releases[releases.count - 1].sections[last].items.append(item)
                lastWasItem = true
            } else if line.isEmpty {
                lastWasItem = false
            } else if lastWasItem, raw.first == " " || raw.first == "\t" {
                // An indented continuation of the item above.
                let s = releases[releases.count - 1].sections.count - 1
                let i = releases[releases.count - 1].sections[s].items.count - 1
                releases[releases.count - 1].sections[s].items[i] += " " + line
            } else {
                lastWasItem = false
            }
        }
        for index in releases.indices {
            releases[index].sections.removeAll { $0.items.isEmpty }
        }
        self.releases = releases
    }

    /// The versions newer than `current` up to and including `target`, newest first. Versions
    /// without any item are left out.
    public func releases(after current: AppVersion?, upTo target: AppVersion) -> [Release] {
        releases
            .filter { release in
                release.version <= target && !release.isEmpty && current.map { release.version > $0 } ?? true
            }
            .sorted { $0.version > $1.version }
    }

    /// `## 0.10.0 — 16 декабря 2026`, `## v0.10.0`, `## [0.10.0] - …`.
    private static func versionHeader(_ line: String) -> (AppVersion, String?)? {
        guard line.hasPrefix("## ") else { return nil }
        let rest = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        let token = rest.prefix { !$0.isWhitespace }
        let bare = token.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard let version = AppVersion(bare) else { return nil }
        let date = rest.dropFirst(token.count)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "—–-·:")))
        return (version, date.isEmpty ? nil : date)
    }

    /// A whole line of bold text, `**Новое**`.
    private static func boldTitle(_ line: String) -> String? {
        guard line.count > 4, line.hasPrefix("**"), line.hasSuffix("**") else { return nil }
        let inner = line.dropFirst(2).dropLast(2)
        guard !inner.contains("*") else { return nil }
        let title = text(inner)
        return title.isEmpty ? nil : title
    }

    private static func text(_ s: Substring) -> String {
        s.trimmingCharacters(in: .whitespaces)
    }
}

extension Changelog {
    /// One version's notes for its GitHub release: sections as bold lines, readable both on GitHub
    /// and by older Subzero versions, which render release notes as inline Markdown only.
    public static func releaseNotes(_ release: Release) -> String {
        release.sections
            .map { section in
                let items = section.items.map { "- " + $0 }.joined(separator: "\n")
                return section.title.isEmpty ? items : "**\(section.title)**\n" + items
            }
            .joined(separator: "\n\n")
    }
}
