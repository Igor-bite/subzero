import SubzeroSystem
import Testing
@testable import Subzero

/// A refusal reads as one sentence after the row's «Не удалось:», without repeating it.
@MainActor @Test func refusalRowText() {
    let status = PhotoCleanModel.Status.failed(PhotoCleanError.refused(.nestedGPS).text)
    #expect(status.text == "Не удалось: этот формат нельзя безопасно очистить: GPS во вложенной структуре XMP")
}
