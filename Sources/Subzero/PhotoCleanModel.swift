import Foundation
import Observation
import SubzeroSystem

/// State of the «Фото» tab: added files, their GPS check and the saving of GPS-free copies.
/// File work runs off the main actor, up to `parallelism` files at a time.
@MainActor @Observable final class PhotoCleanModel {
    enum Status: Equatable, Sendable {
        case checking
        case gps(PhotoCoordinate?)
        case noGPS
        case unsupported
        case notPhoto
        case video
        case saved(URL)
        case copied(URL)
        case failed(String)
    }

    struct Row: Identifiable, Equatable {
        let item: PhotoItem
        var status: Status
        var id: URL { item.source }

        /// GPS to remove, or a folder photo without GPS that goes into the mirror folder unchanged.
        var isSavable: Bool {
            switch status {
            case .gps: true
            case .noGPS: item.folder != nil
            default: false
            }
        }
    }

    enum Filter: CaseIterable, Identifiable {
        case all, gps, noGPS, problems
        var id: Self { self }
    }

    enum Activity: Equatable {
        case idle
        case checking(done: Int, total: Int)
        case saving(done: Int, total: Int)
    }

    struct Failure: Equatable {
        let name: String
        let reason: String
    }

    /// Result of the last save.
    struct Summary: Equatable {
        var saved = 0, copied = 0, videos = 0, notPhotos = 0, unsupported = 0
        /// Files the save set out to write.
        var total = 0
        var stopped = false
        var failed: [Failure] = []
        /// The mirror folder when every copy went into one, otherwise the first copy.
        var revealURL: URL?
        /// Set when every copy went into one mirror folder.
        var folderName: String?
    }

    private static let parallelism = 4

    private(set) var rows: [Row] = []
    private(set) var activity: Activity = .idle
    private(set) var summary: Summary?
    /// Videos and non-photos found in folders: not listed, only counted.
    private(set) var skippedVideos = 0
    private(set) var skippedOther = 0
    var filter: Filter = .all

    @ObservationIgnored private var task: Task<Void, Never>?
    /// Paths ever added (including skipped folder files), so adding a folder again only adds new files.
    @ObservationIgnored private var seen: Set<String> = []
    /// Folder path → its mirror folder, kept so a later save (after «Стоп» or new files) fills the same mirror.
    @ObservationIgnored private var mirrors: [String: URL] = [:]

    init() {}

    #if DEBUG
    init(previewRows: [Row], summary: Summary?, activity: Activity = .idle) {
        rows = previewRows
        self.summary = summary
        self.activity = activity
    }
    #endif

    var savableCount: Int { rows.count(where: \.isSavable) }

    /// Only local files: a web URL (an image dragged from Safari) would otherwise be downloaded.
    func add(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard activity == .idle, !files.isEmpty else { return }
        summary = nil
        activity = .checking(done: 0, total: 0)
        task = Task { await runCheck(files) }
    }

    func save() {
        guard activity == .idle else { return }
        let jobs = rows.filter(\.isSavable).map(\.item)
        guard !jobs.isEmpty else { return }
        summary = nil
        activity = .saving(done: 0, total: jobs.count)
        task = Task { await runSave(jobs) }
    }

    /// Files already in progress finish (each write is atomic); no new ones start.
    func stop() {
        task?.cancel()
    }

    func clear() {
        guard activity == .idle else { return }
        rows = []
        summary = nil
        skippedVideos = 0
        skippedOther = 0
        seen = []
        mirrors = [:]
    }

    // MARK: - Checking

    private func runCheck(_ urls: [URL]) async {
        defer { finish() }
        let items = await PhotoWorker.items(from: urls)
        guard !Task.isCancelled else { return }

        var updated = rows
        let index = Dictionary(rows.enumerated().map { ($1.item.source.path, $0) }) { first, _ in first }
        var newRows: [Row] = []
        for item in items {
            if seen.insert(item.source.path).inserted {
                if PhotoBatch.isVideo(item.source) {
                    if item.folder == nil { newRows.append(Row(item: item, status: .video)) } else { skippedVideos += 1 }
                } else {
                    newRows.append(Row(item: item, status: .checking))
                }
            } else if let i = index[item.source.path] {
                updated[i] = Self.adopt(updated[i], into: item)
            }
        }
        rows = updated + newRows
        let jobs = rows.filter { $0.status == .checking }.map(\.item)

        await run(jobs, report: { .checking(done: $0, total: $1) }) { item in
            await PhotoWorker.check(item)
        } onBatch: { results in
            setStatuses(results)
        }

        // «Стоп» during the check: files not checked yet leave the list and can be added again.
        let unchecked = rows.filter { $0.status == .checking }
        if !unchecked.isEmpty {
            rows.removeAll { $0.status == .checking }
            for row in unchecked { seen.remove(row.item.source.path) }
        }
    }

    /// A file listed earlier (loose, or from an inner folder) arrives again from an outer folder: the row moves
    /// to that folder, like `PhotoBatch` does within one selection, so the folder's mirror gets the file too.
    /// Rows whose meaning changes with the move are checked again: a loose `.noGPS` may be a format the mirror
    /// must not take, and `.saved`/`.copied` went beside the original or into the inner mirror.
    private static func adopt(_ row: Row, into item: PhotoItem) -> Row {
        guard let folder = item.folder else { return row }
        if let current = row.item.folder, current.path.count <= folder.path.count { return row }
        switch row.status {
        case .saved, .copied:
            return Row(item: item, status: .checking)
        case .noGPS where row.item.folder == nil:
            return Row(item: item, status: .checking)
        default:
            return Row(item: item, status: row.status)
        }
    }

    // MARK: - Saving

    private func runSave(_ jobs: [PhotoItem]) async {
        defer { finish() }
        var newFolders: [String: URL] = [:]
        for case let folder? in jobs.map(\.folder) where mirrors[folder.path] == nil { newFolders[folder.path] = folder }
        if !newFolders.isEmpty {
            let found = await PhotoWorker.mirrorRoots(for: Array(newFolders.values))
            mirrors.merge(found) { old, _ in old }
        }
        let mirrors = self.mirrors

        var results: [URL: Status] = [:]
        await run(jobs, report: { .saving(done: $0, total: $1) }) { item in
            await PhotoWorker.save(item, mirrorRoot: item.folder.flatMap { mirrors[$0.path] })
        } onBatch: { batch in
            results.merge(batch) { _, new in new }
            setStatuses(batch)
        }
        summary = makeSummary(jobs: jobs, results: results)
    }

    private func makeSummary(jobs: [PhotoItem], results: [URL: Status]) -> Summary {
        var summary = Summary(total: jobs.count, stopped: results.count < jobs.count)
        var written: [(item: PhotoItem, copy: URL)] = []
        for item in jobs {
            switch results[item.source] {
            case .saved(let copy):
                summary.saved += 1
                written.append((item, copy))
            case .copied(let copy):
                summary.copied += 1
                written.append((item, copy))
            case .failed(let reason):
                summary.failed.append(Failure(name: item.source.lastPathComponent, reason: reason))
            default:
                break
            }
        }
        // Folder files that failed earlier (unreadable at check time, or in a previous save) are missing
        // from the mirror too, so the summary names them as well.
        let jobIDs = Set(jobs.map(\.source))
        for row in rows where row.item.folder != nil && !jobIDs.contains(row.id) {
            if case .failed(let reason) = row.status {
                summary.failed.append(Failure(name: row.item.source.lastPathComponent, reason: reason))
            }
        }
        summary.videos = skippedVideos + rows.count(where: { $0.status == .video })
        summary.notPhotos = skippedOther + rows.count(where: { $0.status == .notPhoto })
        summary.unsupported = rows.count(where: { $0.status == .unsupported })

        let usedMirrors = Set(written.compactMap { $0.item.folder.flatMap { mirrors[$0.path] } })
        if usedMirrors.count == 1, let mirror = usedMirrors.first, written.allSatisfy({ $0.item.folder != nil }) {
            summary.revealURL = mirror
            summary.folderName = mirror.lastPathComponent
        } else {
            summary.revealURL = written.first?.copy
        }
        return summary
    }

    // MARK: - Plumbing

    /// Runs `work` for each item, at most `parallelism` at a time, and hands results to `onBatch` in batches
    /// so a big folder does not redraw the list once per file. Stops starting new items when cancelled.
    private func run(
        _ items: [PhotoItem],
        report: (Int, Int) -> Activity,
        work: @escaping @Sendable (PhotoItem) async -> Status,
        onBatch: ([URL: Status]) -> Void
    ) async {
        activity = report(0, items.count)
        var done = 0
        var batch: [URL: Status] = [:]
        var flushed = ContinuousClock.now
        await withTaskGroup(of: (URL, Status).self) { group in
            var queue = items.makeIterator()
            for _ in 0..<Self.parallelism {
                guard let item = queue.next() else { break }
                group.addTask { (item.source, await work(item)) }
            }
            for await (id, status) in group {
                batch[id] = status
                done += 1
                if batch.count >= 64 || flushed.duration(to: .now) > .milliseconds(100) {
                    onBatch(batch)
                    batch = [:]
                    flushed = .now
                    activity = report(done, items.count)
                }
                if !Task.isCancelled, let item = queue.next() {
                    group.addTask { (item.source, await work(item)) }
                }
            }
        }
        onBatch(batch)
    }

    /// Writes statuses into rows. Non-photos found in folders leave the list and are only counted.
    private func setStatuses(_ results: [URL: Status]) {
        guard !results.isEmpty else { return }
        rows = rows.compactMap { row in
            guard let status = results[row.id] else { return row }
            if status == .notPhoto, row.item.folder != nil {
                skippedOther += 1
                return nil
            }
            return Row(item: row.item, status: status)
        }
    }

    private func finish() {
        activity = .idle
        task = nil
    }
}

/// File work for `PhotoCleanModel`. Never runs on the main actor.
private enum PhotoWorker {
    @concurrent static func items(from urls: [URL]) async -> [PhotoItem] {
        PhotoBatch.items(from: urls)
    }

    @concurrent static func mirrorRoots(for folders: [URL]) async -> [String: URL] {
        var roots: [String: URL] = [:]
        for folder in folders { roots[folder.path] = PhotoFiles.mirrorURL(forFolder: folder) }
        return roots
    }

    @concurrent static func check(_ item: PhotoItem) async -> PhotoCleanModel.Status {
        let data: Data
        do {
            data = try PhotoFiles.read(item.source)
        } catch let error as PhotoReadError {
            return .failed(error.text)
        } catch {
            return .failed(error.localizedDescription)
        }
        let result = PhotoCleaner.check(data, fileExtension: fileExtension(item))
        switch result.kind {
        case .gps(let coordinate):
            return result.supported ? .gps(coordinate) : .unsupported
        case .noGPS:
            // A folder copy must be guaranteed clean, so a format without a cleaner stays out of the mirror.
            return item.folder != nil && !result.supported ? .unsupported : .noGPS
        case .notImage:
            return .notPhoto
        }
    }

    /// Every byte written goes through `PhotoCleaner.clean`, which also verifies photos without GPS.
    @concurrent static func save(_ item: PhotoItem, mirrorRoot: URL?) async -> PhotoCleanModel.Status {
        do {
            let data = try PhotoFiles.read(item.source)
            let clean = try PhotoCleaner.clean(data, fileExtension: fileExtension(item))
            let destination = PhotoBatch.destination(for: item, mirrorRoot: mirrorRoot)
            try PhotoFiles.write(clean, to: destination, datesFrom: item.source)
            return clean == data ? .copied(destination) : .saved(destination)
        } catch let error as PhotoCleanError {
            return .failed(error.text)
        } catch let error as PhotoReadError {
            return .failed(error.text)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func fileExtension(_ item: PhotoItem) -> String? {
        let ext = item.source.pathExtension
        return ext.isEmpty ? nil : ext
    }
}
