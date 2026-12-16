import SubzeroCore
import SwiftUI

/// «Обновления» page of the settings window.
struct UpdatesPage: View {
    @Bindable var updates: UpdateModel

    private var versionLine: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "Subzero \(version) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    if updates.state == .checking {
                        ProgressView().controlSize(.small)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(versionLine)
                        Text(updates.state.statusText)
                            .font(.caption)
                            .foregroundStyle(statusColor)
                        if let lastCheck = updates.lastCheck {
                            Text("Последняя проверка: \(lastCheck.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let error = updates.lastCheckError, !isFailed {
                            Text("Не удалось: \(error)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if case .downloading(_, let progress) = updates.state {
                    ProgressView(value: progress).tint(Palette.running)
                }
                if updates.offer != nil {
                    UpdateNotices(updates: updates)
                }
                HStack {
                    Button("Проверить сейчас") { Task { await updates.check(userInitiated: true) } }
                        .disabled(updates.isBusy)
                    Spacer()
                    if let offer = updates.offer {
                        UpdateButton(updates: updates, offer: offer, title: "Обновить и перезапустить")
                    }
                }
            } header: {
                Label { Text("Версия") } icon: { IconTile(symbol: "arrow.down.circle.fill", color: .green) }
            }

            if updates.offer != nil, !updates.changes.isEmpty {
                Section {
                    ChangesView(changes: updates.changes, current: updates.currentVersion)
                } header: {
                    Label { Text("Что нового") } icon: { IconTile(symbol: "sparkles", color: .orange) }
                }
            } else if let notes = updates.offer?.release.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                Section {
                    Text(inlineMarkdown(notes))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Label { Text("Что нового") } icon: { IconTile(symbol: "sparkles", color: .orange) }
                }
            }

            Section {
                Toggle(isOn: $updates.autoCheck) {
                    Label { Text("Проверять обновления автоматически") } icon: { IconTile(symbol: "clock.arrow.circlepath", color: .blue) }
                }
            } footer: {
                Text("Раз в час и при открытии этой страницы Subzero спрашивает у api.github.com, вышла ли новая версия, и берёт список изменений с raw.githubusercontent.com. Кроме номера версии, ничего не передаётся. Обновление ставится только по кнопке и только если подписано тем же разработчиком.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await updates.checkOnOpen() }
    }

    private var isFailed: Bool {
        if case .failed = updates.state { return true }
        return false
    }

    private var statusColor: Color {
        switch updates.state {
        case .failed: Palette.danger
        case .available, .ready: Palette.running
        default: .secondary
        }
    }
}
