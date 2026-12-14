import Foundation
import Testing
import SubzeroCore
import SubzeroSystem

@Suite struct PathLabelStoreTests {
    private func tempStore() -> PathLabelStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-labels-\(UUID())", isDirectory: true)
        return PathLabelStore(url: dir.appendingPathComponent("path-labels.json"))
    }

    private func key(_ interface: String, _ hops: [Hop]) -> PathKey {
        PathKey(interface: interface, fingerprint: PathFingerprint(hops: hops))
    }

    @Test func labelBookRoundTrips() throws {
        let store = tempStore()
        let vpn = key("tunnel:10.8.0.2", [.address(IPAddress("10.8.0.1")!), .silent, .destination])
        let direct = key("if:en0", [.address(IPAddress("192.168.1.1")!), .destination])
        let book = PathLabelBook(networks: [
            "gw:192.168.1.1@aa:bb:cc:dd:ee:ff": [vpn: .vpn, direct: .direct],
            "none": [:],
        ])
        try store.save(book)
        #expect(store.load() == book)

        var changed = book
        changed.networks["gw:192.168.1.1@aa:bb:cc:dd:ee:ff"]?[direct] = nil
        try store.save(changed)
        #expect(store.load() == changed)
    }

    @Test func missingLabelFileIsEmptyBook() {
        let store = tempStore()
        #expect(store.load() == PathLabelBook())
        #expect(store.load().networks.isEmpty)
    }

    @Test func corruptLabelFileIsEmptyBook() throws {
        let store = tempStore()
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"networks\": [".utf8).write(to: store.url)
        #expect(store.load() == PathLabelBook())
    }

    @Test func defaultLocationIsApplicationSupport() {
        let url = PathLabelStore.defaultURL
        #expect(url.lastPathComponent == "path-labels.json")
        #expect(url.deletingLastPathComponent().lastPathComponent == "Subzero")
        #expect(url.deletingLastPathComponent() == ConfigStore.defaultURL.deletingLastPathComponent())
    }
}
