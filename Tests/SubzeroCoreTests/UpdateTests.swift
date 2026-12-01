import Foundation
import Testing
import SubzeroCore

/// Trimmed real response of `GET /repos/Igor-bite/subzero/releases/latest` for v0.5.0.
let releaseFixture = """
{
  "url": "https://api.github.com/repos/Igor-bite/subzero/releases/1",
  "html_url": "https://github.com/Igor-bite/subzero/releases/tag/v0.5.0",
  "tag_name": "v0.5.0",
  "name": "Subzero 0.5.0",
  "draft": false,
  "prerelease": false,
  "published_at": "2026-12-01T07:17:13Z",
  "body": "**Full Changelog**: https://github.com/Igor-bite/subzero/compare/v0.4.2...v0.5.0",
  "assets": [
    {
      "name": "Subzero-0.5.0.zip",
      "size": 3071294,
      "content_type": "application/zip",
      "digest": "sha256:bc5d66965acdf1be47417b9a505b5c1d4d5a741cb7b285fc2b166e3ed55ecc66",
      "browser_download_url": "https://github.com/Igor-bite/subzero/releases/download/v0.5.0/Subzero-0.5.0.zip"
    }
  ]
}
"""

private func release(
    tag: String = "v0.5.0",
    draft: Bool = false,
    assets: [(name: String, size: Int, digest: String?)] = [("Subzero-0.5.0.zip", 3_071_294, "sha256:bc5d66965acdf1be47417b9a505b5c1d4d5a741cb7b285fc2b166e3ed55ecc66")]
) throws -> GitHubRelease {
    let assetsJSON = assets.map { asset in
        let digest = asset.digest.map { "\"\($0)\"" } ?? "null"
        return """
        {"name": "\(asset.name)", "size": \(asset.size), "digest": \(digest),
         "browser_download_url": "https://github.com/Igor-bite/subzero/releases/download/\(tag)/\(asset.name)"}
        """
    }.joined(separator: ",")
    let json = """
    {"html_url": "https://github.com/Igor-bite/subzero/releases/tag/\(tag)", "tag_name": "\(tag)",
     "name": null, "draft": \(draft), "prerelease": false, "body": null, "assets": [\(assetsJSON)]}
    """
    return try GitHubRelease.decode(Data(json.utf8))
}

struct UpdateTests {
    @Test func parsesVersions() throws {
        #expect(AppVersion("v0.5.0") == AppVersion("0.5.0"))
        let v0_10_0 = try #require(AppVersion("0.10.0")), v0_9_9 = try #require(AppVersion("0.9.9"))
        let v1_0_0 = try #require(AppVersion("1.0.0")), v0_99_99 = try #require(AppVersion("0.99.99"))
        #expect(v0_10_0 > v0_9_9)
        #expect(v1_0_0 > v0_99_99)
        #expect(AppVersion("0.5.0")?.description == "0.5.0")
    }

    @Test func malformedTagIsRejected() throws {
        for text in ["0.6", "nightly", "1.2.3.4", "1.-2.3", "", "v", "1.2.x", " 1.2.3"] {
            #expect(AppVersion(text) == nil, "\(text)")
        }
        let current = try #require(AppVersion("0.4.2"))
        #expect(throws: UpdateFeedError.malformedTag("nightly")) {
            try updateOffer(for: release(tag: "nightly"), appName: "Subzero", current: current)
        }
    }

    @Test func decodesRealRelease() throws {
        let release = try GitHubRelease.decode(Data(releaseFixture.utf8))
        #expect(release.tag == "v0.5.0")
        #expect(release.name == "Subzero 0.5.0")
        #expect(release.pageURL == URL(string: "https://github.com/Igor-bite/subzero/releases/tag/v0.5.0"))
        #expect(release.notes?.hasPrefix("**Full Changelog**") == true)
        #expect(!release.draft)
        #expect(!release.prerelease)
        #expect(release.assets.count == 1)
        #expect(release.assets[0].size == 3_071_294)
        #expect(release.assets[0].downloadURL.lastPathComponent == "Subzero-0.5.0.zip")
    }

    @Test func offersNewerRelease() throws {
        let release = try GitHubRelease.decode(Data(releaseFixture.utf8))
        let current = try #require(AppVersion("0.4.2"))
        let offer = try #require(try updateOffer(for: release, appName: "Subzero", current: current))
        #expect(offer.version == AppVersion("0.5.0"))
        #expect(offer.asset.name == "Subzero-0.5.0.zip")
        #expect(offer.sha256 == "bc5d66965acdf1be47417b9a505b5c1d4d5a741cb7b285fc2b166e3ed55ecc66")
        #expect(offer.release == release)
    }

    @Test func olderOrEqualReleaseIsNotOffered() throws {
        let release = try GitHubRelease.decode(Data(releaseFixture.utf8))
        let same = try #require(AppVersion("0.5.0")), newer = try #require(AppVersion("0.6.0"))
        #expect(try updateOffer(for: release, appName: "Subzero", current: same) == nil)
        #expect(try updateOffer(for: release, appName: "Subzero", current: newer) == nil)
    }

    @Test func missingOrForeignAssetIsRejected() throws {
        let current = try #require(AppVersion("0.4.2"))
        for name in ["Subzero-0.5.0.dmg", "Other-0.5.0.zip", "Subzero-0.4.9.zip", "subzero-0.5.0.zip"] {
            #expect(throws: UpdateFeedError.missingAsset("Subzero-0.5.0.zip")) {
                try updateOffer(for: release(assets: [(name, 100, nil)]), appName: "Subzero", current: current)
            }
        }
    }

    @Test func oversizedAssetIsRejected() throws {
        let current = try #require(AppVersion("0.4.2"))
        #expect(throws: UpdateFeedError.assetTooLarge(200_000_001)) {
            try updateOffer(for: release(assets: [("Subzero-0.5.0.zip", 200_000_001, nil)]), appName: "Subzero", current: current)
        }
    }

    @Test func draftIsRejected() throws {
        let current = try #require(AppVersion("0.4.2"))
        #expect(throws: UpdateFeedError.unpublished) {
            try updateOffer(for: release(draft: true), appName: "Subzero", current: current)
        }
    }

    @Test func digestWithoutPrefixIsIgnored() throws {
        let current = try #require(AppVersion("0.4.2"))
        let md5 = try updateOffer(for: release(assets: [("Subzero-0.5.0.zip", 100, "md5:abc")]), appName: "Subzero", current: current)
        #expect(md5?.sha256 == nil)
        let none = try updateOffer(for: release(assets: [("Subzero-0.5.0.zip", 100, nil)]), appName: "Subzero", current: current)
        #expect(none?.sha256 == nil)
        let upper = try updateOffer(for: release(assets: [("Subzero-0.5.0.zip", 100, "sha256:ABCDEF")]), appName: "Subzero", current: current)
        #expect(upper?.sha256 == "abcdef")
    }

    @Test func scheduleIsDue() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(UpdateSchedule.isDue(lastCheck: nil, now: now))
        #expect(!UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-86_399), now: now))
        #expect(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-86_400), now: now))
        #expect(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(60), now: now))
    }
}
