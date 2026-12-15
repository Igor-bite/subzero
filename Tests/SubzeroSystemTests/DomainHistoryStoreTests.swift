import Foundation
import Testing
import SubzeroCore
import SubzeroSystem

@Suite struct DomainHistoryStoreTests {
    private func tempStore() -> DomainHistoryStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-domains-\(UUID())", isDirectory: true)
        return DomainHistoryStore(url: dir.appendingPathComponent("domain-history.json"))
    }

    private func sample() -> DomainHistory {
        var history = DomainHistory()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        history.record(
            app: UUID(), name: "Cursor", entry: .init(name: "api2.cursor.sh", source: .sni, local: false),
            newConnection: true, wentAround: true, at: at
        )
        history.record(
            app: UUID(), name: "Chrome", entry: .init(name: "192.168.1.1", source: nil, local: true),
            newConnection: true, wentAround: false, at: at
        )
        return history
    }

    private func siblings(of store: DomainHistoryStore) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path).sorted()
    }

    private func write(_ data: Data, to store: DomainHistoryStore) throws {
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: store.url)
    }

    private func setPermissions(_ mode: Int, of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    @Test func historyRoundTrips() throws {
        let store = tempStore()
        let history = sample()
        try store.save(history)
        #expect(store.load() == DomainHistoryLoad(history: history, status: .loaded))

        var changed = history
        changed.clear(app: history.apps.keys.first)
        try store.save(changed)
        #expect(store.load().history == changed)
    }

    @Test func missingFileIsEmptyHistory() {
        #expect(tempStore().load() == DomainHistoryLoad(status: .missing))
    }

    /// Undecodable JSON of a supported version is moved aside, never overwritten by the next save.
    @Test func corruptFileIsMovedAside() throws {
        let store = tempStore()
        let garbage = Data("{\"version\": 1, \"apps\": [".utf8)
        try write(garbage, to: store)

        let now = Date(timeIntervalSince1970: 1_800_000_123)
        #expect(store.load(now: now) == DomainHistoryLoad(status: .movedAside("domain-history.corrupt-1800000123.json")))
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(try siblings(of: store) == ["domain-history.corrupt-1800000123.json"])
        let aside = store.url.deletingLastPathComponent().appendingPathComponent("domain-history.corrupt-1800000123.json")
        #expect(try Data(contentsOf: aside) == garbage)

        // A second bad file in the same second does not replace the first one.
        try garbage.write(to: store.url)
        #expect(store.load(now: now).status == .movedAside("domain-history.corrupt-1800000123-2.json"))
        #expect(try siblings(of: store).count == 2)

        let history = sample()
        try store.save(history)
        #expect(try Data(contentsOf: aside) == garbage)
        #expect(store.load().history == history)
    }

    /// A file from a newer Subzero is left exactly where and as it is.
    @Test func newerFileIsLeftAlone() throws {
        let store = tempStore()
        let newer = Data(#"{"version": 99, "apps": [{"something": "else"}]}"#.utf8)
        try write(newer, to: store)
        #expect(store.load() == DomainHistoryLoad(status: .newer))
        #expect(try siblings(of: store) == ["domain-history.json"])
        #expect(try Data(contentsOf: store.url) == newer)
    }

    /// A file that is there but cannot be read is not mistaken for a missing one.
    @Test func unreadableFileIsLeftAlone() throws {
        let store = tempStore()
        let history = sample()
        try store.save(history)
        try setPermissions(0o000, of: store.url)
        defer { try? setPermissions(0o644, of: store.url) }

        #expect(store.load() == DomainHistoryLoad(status: .unreadable))
        try setPermissions(0o644, of: store.url)
        #expect(store.load().history == history)
    }

    /// A broken file that cannot be moved aside stays where it is, and says so.
    @Test func corruptFileThatCannotMoveIsKept() throws {
        let store = tempStore()
        let garbage = Data("not json".utf8)
        try write(garbage, to: store)
        let dir = store.url.deletingLastPathComponent()
        try setPermissions(0o555, of: dir)
        defer { try? setPermissions(0o755, of: dir) }

        #expect(store.load() == DomainHistoryLoad(status: .corruptKept))
        #expect(try siblings(of: store) == ["domain-history.json"])
        #expect(try Data(contentsOf: store.url) == garbage)
    }

    @Test func defaultLocationIsApplicationSupport() {
        let url = DomainHistoryStore.defaultURL
        #expect(url.lastPathComponent == "domain-history.json")
        #expect(url.deletingLastPathComponent() == ConfigStore.defaultURL.deletingLastPathComponent())
    }
}
