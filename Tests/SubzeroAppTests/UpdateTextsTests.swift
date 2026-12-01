import Foundation
import Testing
import SubzeroCore
import SubzeroSystem
@testable import Subzero

@MainActor
struct UpdateTextsTests {
    private var offer: UpdateOffer {
        let asset = GitHubRelease.Asset(name: "Subzero-0.6.0.zip", size: 1, digest: nil, downloadURL: URL(string: "https://example.com/a.zip")!)
        let release = GitHubRelease(tag: "v0.6.0", pageURL: URL(string: "https://example.com")!, assets: [asset])
        return UpdateOffer(release: release, version: AppVersion("0.6.0")!, asset: asset, sha256: nil)
    }

    @Test func blockTexts() {
        #expect(UpdateBlock.notDeveloperID.text == "Это сборка для разработки — обновляется только подписанная версия.")
        #expect(UpdateBlock.notInstalled.text == "Subzero запущен не из папки «Программы» (из загрузок или с образа диска). Перенесите его в «Программы» и запустите снова.")
        #expect(UpdateBlock.notWritable(folder: "/Applications").text == "Нет прав на запись в папку «/Applications». Скачайте обновление со страницы релиза.")
        #expect(UpdateBlock.frozen.text == "Нельзя обновиться, пока программы заморожены: перезапуск разморозит их.")
    }

    @Test func pauseNotices() throws {
        #expect(pauseNotice(until: .distantFuture) == "Пауза сохранится и после обновления — без срока.")
        let date = try #require(Calendar.current.date(bySettingHour: 14, minute: 5, second: 0, of: Date()))
        #expect(pauseNotice(until: date) == "Пауза сохранится и после обновления — до 14:05.")
    }

    @Test func statusTexts() {
        let verified = VerifiedUpdate(appURL: URL(fileURLWithPath: "/tmp/Subzero.app"), version: AppVersion("0.6.0")!, stagingDirectory: URL(fileURLWithPath: "/tmp"))
        #expect(UpdateModel.State.available(offer).statusText == "Доступна версия 0.6.0")
        #expect(UpdateModel.State.downloading(offer, progress: 0.426).statusText == "Скачиваю… 42%")
        #expect(UpdateModel.State.verifying(offer).statusText == "Проверяю…")
        #expect(UpdateModel.State.ready(offer, verified).statusText == "Скачано и проверено — поставлю по кнопке, когда можно")
        #expect(UpdateModel.State.installing(offer).statusText == "Перезапускаю…")
        #expect(UpdateModel.State.upToDate.statusText == "Установлена последняя версия")
        #expect(UpdateModel.State.checking.statusText == "Проверяю обновления…")
        #expect(UpdateModel.State.failed("нет связи с GitHub", offer: nil).statusText == "Не удалось: нет связи с GitHub")
    }

    @Test func errorTexts() {
        #expect(updateErrorText(UpdateVerifyError.checksumMismatch) == "архив повреждён")
        #expect(updateErrorText(UpdateDownloadError.sizeMismatch(expected: 2, received: 1)) == "архив повреждён")
        #expect(updateErrorText(UpdateVerifyError.signatureRejected("x")) == "подпись не совпадает с установленной версией")
        #expect(updateErrorText(UpdateVerifyError.wrongVersion("0.5.9")) == "в архиве не та версия Subzero")
        #expect(updateErrorText(UpdateVerifyError.wrongBundleID(nil)) == "в архиве не та версия Subzero")
        #expect(updateErrorText(ReleaseFeedError.rateLimited) == "GitHub временно ограничил запросы, попробуйте позже")
        #expect(updateErrorText(ReleaseFeedError.http(502)) == "нет связи с GitHub")
        #expect(updateErrorText(URLError(.notConnectedToInternet)) == "нет связи с GitHub")
    }

    @Test func updatesPageIsInSidebar() {
        #expect(SettingsPage.allCases.last == .updates)
        #expect(SettingsPage.updates.title == "Обновления")
    }
}
