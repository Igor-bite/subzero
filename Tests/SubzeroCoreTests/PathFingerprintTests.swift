import Foundation
import Testing

@testable import SubzeroCore

@Suite struct PathFingerprintTests {
    private func ip(_ s: String) -> Hop { .address(IPAddress(s)!) }

    @Test func silenceIsAValue() {
        let gw = ip("192.168.88.1")
        let quiet = PathFingerprint(hops: [gw, .silent, .silent])
        let loud = PathFingerprint(hops: [gw, ip("10.222.11.254"), ip("10.11.12.163")])
        #expect(quiet != loud)
        #expect(quiet.isSilent == false)
        #expect(PathFingerprint(hops: [.silent, .silent]).isSilent)
        #expect(PathFingerprint(hops: []).isSilent == false)
    }

    @Test func stableWhenPassesAgree() {
        let a = [ip("192.168.88.1"), .silent, ip("10.11.12.163")]
        let b = [ip("192.168.88.1"), ip("10.0.0.1"), ip("10.11.12.163")]
        #expect(PathFingerprint.stabilized(a, a) == PathFingerprint(hops: a))
        #expect(PathFingerprint.stabilized(a, b) == nil)
    }

    @Test func stabilizedComparesNormalizedPasses() {
        let g = ip("192.168.88.1")
        #expect(PathFingerprint.stabilized([g, .destination, .silent], [g, .destination]) == PathFingerprint(hops: [g, .destination]))
    }

    @Test func majorityPerPosition() {
        let g = ip("192.168.88.1"), x = ip("10.0.0.1"), y = ip("10.0.0.2")
        #expect(PathFingerprint.majority([[g, x, y], [g, .silent, y], [g, x, y]]).hops == [g, x, y])
        let z = ip("10.0.0.3")
        #expect(PathFingerprint.majority([[g, x, y], [g, .silent, y], [g, z, y]]).hops == [g, .silent, y])
    }

    @Test func majorityOfUnevenPassesTreatsMissingAsSilent() {
        let g = ip("192.168.88.1"), x = ip("10.0.0.1")
        let result = PathFingerprint.majority([[g, x], [g], [g]])
        #expect(result.hops == [g, .silent])
    }

    @Test func destinationEndsPath() {
        let g = ip("192.168.88.1")
        let fp = PathFingerprint(hops: [g, .destination, ip("10.0.0.9"), .silent])
        #expect(fp.hops == [g, .destination])
        let decoded = try? JSONDecoder().decode(
            PathFingerprint.self, from: JSONEncoder().encode(PathFingerprint(hops: [g, .destination])))
        #expect(decoded?.hops == [g, .destination])
    }

    @Test func nearlyMatchesOnePosition() {
        let g = ip("192.168.88.1"), x = ip("10.0.0.1"), y = ip("10.0.0.2"), z = ip("10.0.0.3")
        let base = PathFingerprint(hops: [g, x, y])
        #expect(base.nearlyMatches(PathFingerprint(hops: [g, .silent, y])))
        #expect(!base.nearlyMatches(PathFingerprint(hops: [g, .silent, z])))
        #expect(!base.nearlyMatches(PathFingerprint(hops: [g, x])))
    }

    @Test func display() {
        let fp = PathFingerprint(hops: [ip("192.168.88.1"), .silent, ip("10.11.12.163")])
        #expect(fp.display == "192.168.88.1 → * → 10.11.12.163")
        #expect(PathFingerprint(hops: [.silent, .silent]).display == "тишина")
        #expect(PathFingerprint(hops: [ip("10.0.0.1"), .destination]).display == "10.0.0.1 → назначение")
    }
}
