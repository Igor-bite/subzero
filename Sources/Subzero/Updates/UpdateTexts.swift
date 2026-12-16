import Foundation
import SubzeroCore
import SubzeroSystem

/// Short reason for a failed check or update, shown after «Не удалось: ».
func updateErrorText(_ error: Error) -> String {
    switch error {
    case UpdateVerifyError.checksumMismatch, UpdateDownloadError.sizeMismatch, UpdateVerifyError.unpackFailed:
        return "архив повреждён"
    case UpdateVerifyError.signatureRejected:
        return "подпись не совпадает с установленной версией"
    case UpdateVerifyError.appMissing, UpdateVerifyError.unexpectedContents, UpdateVerifyError.wrongBundleID,
         UpdateVerifyError.wrongVersion, UpdateFeedError.missingAsset, UpdateFeedError.malformedTag,
         UpdateFeedError.unpublished, UpdateFeedError.assetTooLarge:
        return "в архиве не та версия Subzero"
    case ReleaseFeedError.rateLimited:
        return "GitHub временно ограничил запросы, попробуйте позже"
    case is ReleaseFeedError, is UpdateDownloadError, is URLError:
        return "нет связи с GitHub"
    default:
        return error.localizedDescription
    }
}

extension UpdateBlock {
    var text: String {
        switch self {
        case .notDeveloperID:
            "Это сборка для разработки — обновляется только подписанная версия."
        case .notInstalled:
            "Subzero запущен не из папки «Программы» (из загрузок или с образа диска). Перенесите его в «Программы» и запустите снова."
        case .notWritable(let folder):
            "Нет прав на запись в папку «\(folder)». Скачайте обновление со страницы релиза."
        case .frozen:
            "Нельзя обновиться, пока программы заморожены: перезапуск разморозит их."
        }
    }

    /// Goes away by itself (unlike the place the app lives in).
    var isPassing: Bool { self == .frozen }
}

/// Warning that the current pause carries over the update restart.
func pauseNotice(until: Date) -> String {
    guard until != .distantFuture else { return "Пауза сохранится и после обновления — без срока." }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "ru_RU")
    formatter.dateFormat = "HH:mm"
    return "Пауза сохранится и после обновления — до \(formatter.string(from: until))."
}

extension UpdateModel.State {
    var statusText: String {
        switch self {
        case .idle: "Обновления ещё не проверялись"
        case .checking: "Проверяю обновления…"
        case .upToDate: "Установлена последняя версия"
        case .available(let offer): "Доступна версия \(offer.version)"
        case .downloading(_, let progress): "Скачиваю… \(Int(progress * 100))%"
        case .verifying: "Проверяю…"
        case .ready: "Скачано и проверено — поставлю по кнопке, когда можно"
        case .installing: "Перезапускаю…"
        case .failed(let message, _): "Не удалось: \(message)"
        }
    }
}

enum ChangesTexts {
    /// «Версия 0.10.0 · 16 декабря 2026»
    static func versionTitle(_ release: Changelog.Release) -> String {
        "Версия \(release.version)" + (release.date.map { " · \($0)" } ?? "")
    }

    /// Above the list when the update skips versions: «С вашей 0.6.0 вышло 4 версии».
    static func span(_ changes: [Changelog.Release], current: AppVersion?) -> String? {
        guard changes.count > 1 else { return nil }
        let n = changes.count
        let since = current.map { "С вашей \($0) " } ?? ""
        let verb = n % 10 == 1 && n % 100 != 11 ? "вышла" : "вышло"
        return (since.isEmpty ? "Вышло " : since + verb + " ") + "\(n) \(plural(n, "версия", "версии", "версий"))"
    }

    /// The menu card's line: «3 новых возможности, 2 исправления».
    static func summary(_ changes: [Changelog.Release]) -> String? {
        let sections = changes.flatMap(\.sections)
        let added = sections.filter { $0.kind == .added }.reduce(0) { $0 + $1.items.count }
        let fixed = sections.filter { $0.kind == .fixed }.reduce(0) { $0 + $1.items.count }
        let changed = sections.filter { $0.kind == .changed }.reduce(0) { $0 + $1.items.count }
        let parts = [
            added > 0 ? "\(added) \(plural(added, "новая возможность", "новых возможности", "новых возможностей"))" : nil,
            fixed > 0 ? "\(fixed) \(plural(fixed, "исправление", "исправления", "исправлений"))" : nil,
            changed > 0 ? "\(changed) \(plural(changed, "изменение", "изменения", "изменений"))" : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    static func sectionTitle(_ section: Changelog.Section) -> String {
        if !section.title.isEmpty { return section.title }
        return "Изменения"
    }
}
