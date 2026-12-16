import SubzeroCore
import SwiftUI

/// «Что нового»: the versions an update brings, each split into what was added, fixed and changed.
struct ChangesView: View {
    let changes: [Changelog.Release]
    let current: AppVersion?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let span = ChangesTexts.span(changes, current: current) {
                Text(span).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(changes, id: \.version) { release in
                VStack(alignment: .leading, spacing: 8) {
                    Text(ChangesTexts.versionTitle(release)).font(.headline)
                    ForEach(Array(release.sections.enumerated()), id: \.offset) { _, section in
                        SectionBlock(section: section)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SectionBlock: View {
    let section: Changelog.Section

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(ChangesTexts.sectionTitle(section)).font(.subheadline.weight(.semibold))
            } icon: {
                Image(systemName: style.symbol).foregroundStyle(style.color)
            }
            ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "•").foregroundStyle(.secondary)
                    Text(inlineMarkdown(item))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 4)
            }
        }
    }

    private var style: (symbol: String, color: Color) {
        switch section.kind {
        case .added: ("plus.circle.fill", Palette.running)
        case .fixed: ("wrench.and.screwdriver.fill", .orange)
        case .changed: ("arrow.triangle.2.circlepath", .blue)
        case .removed: ("minus.circle.fill", Palette.danger)
        case .other: ("circle.fill", .secondary)
        }
    }
}

/// `code`, **bold** and links inside one item.
func inlineMarkdown(_ text: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
}
