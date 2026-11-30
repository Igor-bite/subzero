import AppKit
import SubzeroSystem
import SwiftUI

/// Photos and folders in, GPS-free copies out. Originals are never changed.
struct PhotosTab: View {
    @Bindable var model: PhotoCleanModel
    @State private var dropTargeted = false

    private var isBusy: Bool { model.activity != .idle }

    var body: some View {
        let shown = model.rows.filter { model.filter == .all || $0.status.filter == model.filter }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("Показывать", selection: $model.filter) {
                    ForEach(PhotoCleanModel.Filter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if let counter {
                    Text(counter)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 8)

            if model.rows.isEmpty {
                ContentUnavailableView {
                    Label("Перетащите сюда фото или папки", systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text("JPEG, HEIC, PNG, WebP, AVIF, JPEG XL, GIF, PSD, DNG и RAW. Оригиналы не меняются: рядом появятся копии без координат. Из «Фото» сначала экспортируйте снимки.")
                }
                .background {
                    Chamfer(cut: 10)
                        .strokeBorder(Arcade.steelLight.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .frame(maxHeight: .infinity)
            } else if shown.isEmpty {
                ContentUnavailableView {
                    Label("Ничего не найдено", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Попробуйте другой фильтр.")
                }
                .frame(maxHeight: .infinity)
            } else {
                List(shown) { PhotoRow(row: $0) }
                    .listStyle(.inset)
            }

            if let summary = model.summary {
                SummaryCard(summary: summary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }

            Divider()
            HStack(spacing: 10) {
                switch model.activity {
                case .idle:
                    Button { pick() } label: { Label("Выбрать…", systemImage: "plus") }
                    Button { model.clear() } label: { Label("Очистить список", systemImage: "xmark.circle") }
                        .disabled(model.rows.isEmpty)
                    Spacer()
                    Button { model.save() } label: {
                        Label("Сохранить копии без GPS (\(model.savableCount))", systemImage: "location.slash.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.savableCount == 0)
                case .checking(let done, let total):
                    progress(total == 0 ? "Проверка…" : "Проверено \(done) из \(total)", done: done, total: total,
                             stopHelp: "Остановить проверку: непроверенные файлы уйдут из списка")
                case .saving(let done, let total):
                    progress("Сохранено \(done) из \(total)", done: done, total: total,
                             stopHelp: "Остановить: уже сохранённые копии останутся")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .contentShape(Rectangle())
        .overlay {
            if dropTargeted && !isBusy {
                Chamfer(cut: 10)
                    .strokeBorder(Arcade.ice, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            // Web URLs (an image dragged from Safari) are refused: the tab never touches the network.
            let files = urls.filter(\.isFileURL)
            guard !isBusy, !files.isEmpty else { return false }
            model.add(files)
            return true
        } isTargeted: {
            dropTargeted = $0
        }
    }

    /// «48 фото, 12 с GPS · пропущено 3»
    private var counter: String? {
        let skipped = model.skippedVideos + model.skippedOther
        guard !model.rows.isEmpty || skipped > 0 else { return nil }
        let photos = model.rows.count(where: { $0.status != .video && $0.status != .notPhoto })
        let withGPS = model.rows.count(where: { $0.status.filter == .gps })
        return "\(photos) фото, \(withGPS) с GPS" + (skipped > 0 ? " · пропущено \(skipped)" : "")
    }

    /// Replaces the whole bottom bar while working: «Выбрать…» and «Очистить список» are unavailable then.
    @ViewBuilder private func progress(_ text: String, done: Int, total: Int, stopHelp: String) -> some View {
        if total == 0 {
            ProgressView().controlSize(.small)
        } else {
            ProgressView(value: Double(done), total: Double(total))
        }
        Text(text)
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
        if total == 0 { Spacer() }
        Button("Стоп") { model.stop() }
            .help(stopHelp)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Проверить"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        model.add(panel.urls)
    }
}

private struct PhotoRow: View {
    let row: PhotoCleanModel.Row

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.status.symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(row.status.tint)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    // Equal priority: a short place keeps its full width, two long texts share the line.
                    Text(row.item.source.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(place)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(row.status.text)
                    .font(.caption)
                    .foregroundStyle(row.status.tint)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(row.status.text)
            }
            Spacer(minLength: 8)
            action
        }
        .padding(.vertical, 2)
        .help(row.item.source.path)
    }

    /// Folder rows: "Отпуск/день 1"; loose files: the parent folder, "~/Desktop".
    private var place: String {
        let item = row.item
        guard let folder = item.folder else {
            return (item.source.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        }
        return item.relativeDirectory.isEmpty ? folder.lastPathComponent : "\(folder.lastPathComponent)/\(item.relativeDirectory)"
    }

    @ViewBuilder private var action: some View {
        switch row.status {
        case .gps(let coordinate?):
            Button("На карте") { openMap(coordinate) }
                .controlSize(.small)
                .help("Открыть место съёмки в Картах")
        case .saved(let copy), .copied(let copy):
            Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([copy]) }
                .controlSize(.small)
                .help(copy.path)
        default:
            EmptyView()
        }
    }

    private func openMap(_ c: PhotoCoordinate) {
        // Fixed-point: Double's description switches to exponent form near 0 (1e-05).
        let ll = String(format: "%.6f,%.6f", c.latitude, c.longitude)
        if let url = URL(string: "maps://?ll=\(ll)") { NSWorkspace.shared.open(url) }
    }
}

private struct SummaryCard: View {
    let summary: PhotoCleanModel.Summary
    private static let failuresShown = 3

    var body: some View {
        Card(tint: summary.stopped || !summary.failed.isEmpty ? Palette.warning : Palette.frozen) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline)
                        .font(.callout.weight(.semibold))
                    if !summary.failed.isEmpty {
                        let count = summary.failed.count
                        Text(verbatim: "\(count) \(plural(count, "файл не попал", "файла не попали", "файлов не попали")) в копию")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.danger)
                        ForEach(Array(summary.failed.prefix(Self.failuresShown).enumerated()), id: \.offset) { _, failure in
                            Text(verbatim: "\(failure.name) — \(failure.reason)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help("\(failure.name) — \(failure.reason)")
                        }
                        if count > Self.failuresShown {
                            Text(verbatim: "и ещё \(count - Self.failuresShown) — в фильтре «Проблемы»")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let skipped {
                        Text(skipped)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let url = summary.revealURL {
                    Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .help(url.path)
                }
            }
        }
        // The HUD plate is always dark, so its text must be too (matters outside the dark settings window).
        .environment(\.colorScheme, .dark)
    }

    private var headline: String {
        let written = summary.saved + summary.copied
        if summary.stopped { return "Остановлено: сохранено \(written) из \(summary.total)" }
        let place = summary.folderName.map { " в «\($0)»" } ?? ""
        return "Сохранено \(written) \(plural(written, "копия", "копии", "копий"))\(place)"
    }

    /// «Пропущено: 3 видео, 1 не-фото, 2 не поддерживается», zero parts left out.
    private var skipped: String? {
        let parts = [
            summary.videos > 0 ? "\(summary.videos) видео" : nil,
            summary.notPhotos > 0 ? "\(summary.notPhotos) не-фото" : nil,
            summary.unsupported > 0 ? "\(summary.unsupported) не поддерживается" : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? nil : "Пропущено: " + parts.joined(separator: ", ")
    }
}

// MARK: - Texts

extension PhotoCleanModel.Filter {
    var title: String {
        switch self {
        case .all: "Все"
        case .gps: "С GPS"
        case .noGPS: "Без GPS"
        case .problems: "Проблемы"
        }
    }
}

extension PhotoCleanModel.Status {
    /// The filter this status belongs to (`.all` for a file still being checked).
    var filter: PhotoCleanModel.Filter {
        switch self {
        case .checking: .all
        case .gps, .saved: .gps
        case .noGPS, .copied: .noGPS
        case .unsupported, .notPhoto, .video, .failed: .problems
        }
    }

    var text: String {
        switch self {
        case .checking: "Проверка…"
        case .gps(let c?):
            "GPS: " + String(format: "%.5f° %@, %.5f° %@",
                             abs(c.latitude), c.latitude >= 0 ? "N" : "S",
                             abs(c.longitude), c.longitude >= 0 ? "E" : "W")
        case .gps(nil): "GPS есть (в превью или XMP)"
        case .noGPS: "GPS нет"
        case .unsupported: "Формат не поддерживается"
        case .notPhoto: "Не фото"
        case .video: "Видео — пропущено"
        case .saved(let copy): "Очищено → \(copy.lastPathComponent)"
        case .copied: "Скопировано без изменений"
        case .failed(let reason): "Не удалось: \(reason)"
        }
    }

    var symbol: String {
        switch self {
        case .checking: "hourglass"
        case .gps: "location.fill"
        case .noGPS: "location.slash.fill"
        case .unsupported: "exclamationmark.triangle.fill"
        case .notPhoto: "doc.fill"
        case .video: "film.fill"
        case .saved: "checkmark.seal.fill"
        case .copied: "doc.on.doc.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .checking, .notPhoto, .video: .secondary
        case .gps, .unsupported: Palette.warning
        case .noGPS: Palette.running
        case .saved, .copied: Palette.frozen
        case .failed: Palette.danger
        }
    }
}

extension PhotoCleanError {
    var text: String {
        switch self {
        case .gpsRemains: "координаты остались после очистки"
        case .metadataLost(let tags): "пропали бы метаданные: \(tags.joined(separator: ", "))"
        case .imageChanged(let detail): "изменилось бы изображение: \(detail)"
        case .scrubFailed(let detail): "файл не разобран: \(detail)"
        case .unsupportedFormat: "формат не поддерживается"
        case .notAnImage: "не фото"
        case .refused(let refusal): "не удалось безопасно очистить этот формат: \(refusal.text)"
        }
    }
}

extension PhotoCleanError.Refusal {
    var text: String {
        switch self {
        case .nestedGPS: "GPS во вложенной структуре XMP"
        case .gpsBeyondFirstImage: "GPS не в первом кадре"
        case .noMetadata: "нет метаданных"
        }
    }
}

extension PhotoReadError {
    var text: String {
        switch self {
        case .tooLarge: "файл больше 1 ГБ"
        }
    }
}

/// Russian plural: 1 копия, 2 копии, 5 копий, 11 копий, 21 копия.
private func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let mod10 = n % 10, mod100 = n % 100
    if mod10 == 1 && mod100 != 11 { return one }
    if (2...4).contains(mod10) && !(12...14).contains(mod100) { return few }
    return many
}
