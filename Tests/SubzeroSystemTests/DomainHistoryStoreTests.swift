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

    @Test func historyRoundTrips() throws {
        let store = tempStore()
        let history = sample()
        try store.save(history)
        #expect(store.load() == history)

        var changed = history
        changed.clear(app: history.apps.keys.first)
        try store.save(changed)
        #expect(store.load() == changed)
    }

    @Test func missingFileIsEmptyHistory() {
        #expect(tempStore().load().isEmpty)
    }

    /// An unreadable file is moved aside, never overwritten by the next save.
    @Test func corruptFileIsEmptyAndKeptAside() throws {
        let store = tempStore()
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("{\"version\": 1, \"apps\": [".utf8)
        try garbage.write(to: store.url)

        let now = Date(timeIntervalSince1970: 1_800_000_123)
        #expect(store.load(now: now).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(try siblings(of: store) == ["domain-history.corrupt-1800000123.json"])
        let aside = store.url.deletingLastPathComponent().appendingPathComponent("domain-history.corrupt-1800000123.json")
        #expect(try Data(contentsOf: aside) == garbage)

        // A second bad file in the same second does not replace the first one.
        try garbage.write(to: store.url)
        #expect(store.load(now: now).isEmpty)
        #expect(try siblings(of: store).count == 2)

        let history = sample()
        try store.save(history)
        #expect(try Data(contentsOf: aside) == garbage)
        #expect(store.load() == history)
    }

    /// A file from a newer Subzero is kept aside too, not lost to the next save.
    @Test func newerFileIsKeptAside() throws {
        let store = tempStore()
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version": 99, "apps": []}"#.utf8).write(to: store.url)
        #expect(store.load(now: Date(timeIntervalSince1970: 1_800_000_000)).isEmpty)
        #expect(try siblings(of: store) == ["domain-history.corrupt-1800000000.json"])
    }

    @Test func defaultLocationIsApplicationSupport() {
        let url = DomainHistoryStore.defaultURL
        #expect(url.lastPathComponent == "domain-history.json")
        #expect(url.deletingLastPathComponent() == ConfigStore.defaultURL.deletingLastPathComponent())
    }
}
