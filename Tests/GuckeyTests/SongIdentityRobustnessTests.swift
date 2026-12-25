import XCTest
@testable import Guckey

final class SongIdentityRobustnessTests: XCTestCase {

    /// 沿用旧版语义：Live / Remix / Cover 等版本后缀归并到原版键。
    func testLiveVersionMergesIntoOriginalKey() {
        let studio = SongIdentityNormalizer.key(title: "晴天", artist: "周杰伦")
        let live = SongIdentityNormalizer.key(title: "晴天 (Live)", artist: "周杰伦")
        XCTAssertEqual(studio, live)
        XCTAssertFalse(live.contains("live"))
    }

    func testRemixAndCoverMergeIntoOriginalKey() {
        let original = SongIdentityNormalizer.key(title: "晴天", artist: "周杰伦")
        let remix = SongIdentityNormalizer.key(title: "晴天 - Remix", artist: "周杰伦")
        let cover = SongIdentityNormalizer.key(title: "晴天 (Cover)", artist: "周杰伦")
        XCTAssertEqual(original, remix)
        XCTAssertEqual(original, cover)
        XCTAssertFalse(remix.contains("remix"))
        XCTAssertFalse(cover.contains("cover"))
    }

    func testQualityNoiseStillStripped() {
        let base = SongIdentityNormalizer.key(title: "晴天", artist: "周杰伦")
        let noisy = SongIdentityNormalizer.key(title: "晴天 (HQ) (FLAC)", artist: "周杰伦")
        XCTAssertEqual(base, noisy)
    }

    func testParseRawTitlePreservesHyphenatedNames() {
        let a = SongIdentityNormalizer.parseRawTitle("A-Lin - 给我一个理由忘记")
        XCTAssertEqual(a.title, "A-Lin")
        XCTAssertEqual(a.artist, "给我一个理由忘记")

        let b = SongIdentityNormalizer.parseRawTitle("Jay-Z - Song")
        XCTAssertEqual(b.title, "Jay-Z")
        XCTAssertEqual(b.artist, "Song")
    }

    func testParseRawTitleHandlesSwappedOrderWithoutBreakingHyphens() {
        let parsed = SongIdentityNormalizer.parseRawTitle("给我一个理由忘记 - A-Lin")
        XCTAssertEqual(parsed.title, "给我一个理由忘记")
        XCTAssertEqual(parsed.artist, "A-Lin")
    }

    func testMultipleArtistSeparatorsUseEarliest() {
        XCTAssertEqual(SongIdentityNormalizer.cleanArtist("A & B/C"), "a")
        XCTAssertEqual(SongIdentityNormalizer.cleanArtist("周杰伦/费玉清 & 蔡依林"), "周杰伦")
    }

    func testLevenshteinRemainsSymmetric() {
        XCTAssertEqual(SongIdentityNormalizer.levenshtein("a", "long string"),
                       SongIdentityNormalizer.levenshtein("long string", "a"))
        XCTAssertEqual(SongIdentityNormalizer.levenshtein("晴天", "星晴"), 2)
    }
}
