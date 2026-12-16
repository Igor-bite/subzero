import AppKit
import SubzeroCore
import SwiftUI

/// Menu panel card while a newer version is offered (until dismissed for that version).
struct UpdateCard: View {
    let updates: UpdateModel

    var body: some View {
        if updates.showsMenuCard, let offer = updates.offer {
            Card(tint: Palette.running) {
                HStack(alignment: .top, spacing: 8) {
                    Label {
                        Text(updates.state.statusText)
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(Palette.running)
                    }
                    Spacer(minLength: 4)
                    IconButton(symbol: "xmark", color: .gray, help: "Скрыть до следующей версии") { updates.dismiss() }
                }
                if case .downloading(_, let progress) = updates.state {
                    ProgressView(value: progress).tint(Palette.running)
                }
                if let summary = ChangesTexts.summary(updates.changes) {
                    Button { WindowOpener.shared.openSettings(page: .updates) } label: {
                        HStack(spacing: 4) {
                            Text(summary)
                            Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Что нового — подробно в «Обновлениях»")
                }
                UpdateNotices(updates: updates)
                UpdateButton(updates: updates, offer: offer, title: "Обновить", fullWidth: true)
            }
        }
    }
}

/// Why the update waits, and the pause that will survive the restart.
struct UpdateNotices: View {
    let updates: UpdateModel

    var body: some View {
        let block = updates.block
        if let block {
            Label(block.text, systemImage: block.isPassing ? "snowflake" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(block.isPassing ? Palette.frozen : Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let until = updates.pauseToKeep {
            Label(pauseNotice(until: until), systemImage: "pause.circle.fill")
                .font(.caption)
                .foregroundStyle(Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// «Обновить», or the release page when this copy of the app cannot replace itself.
struct UpdateButton: View {
    let updates: UpdateModel
    let offer: UpdateOffer
    let title: String
    /// Stretch across the container (the menu card) instead of hugging the label.
    var fullWidth = false

    var body: some View {
        if let block = updates.block, !block.isPassing {
            Button { NSWorkspace.shared.open(offer.release.pageURL) } label: { label("Открыть страницу релиза") }
                .buttonStyle(PillButtonStyle(color: .blue, filled: false))
                .fixedSize(horizontal: !fullWidth, vertical: true)
        } else {
            Button { Task { await updates.update() } } label: { label(isReady ? "Обновить и перезапустить" : title) }
                .buttonStyle(PillButtonStyle(color: Palette.running))
                .fixedSize(horizontal: !fullWidth, vertical: true)
                .disabled(updates.block != nil || updates.isBusy)
                .opacity(updates.block != nil || updates.isBusy ? 0.5 : 1)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .lineLimit(1)
            .frame(maxWidth: fullWidth ? .infinity : nil)
    }

    private var isReady: Bool {
        if case .ready = updates.state { return true }
        return false
    }
}
