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
