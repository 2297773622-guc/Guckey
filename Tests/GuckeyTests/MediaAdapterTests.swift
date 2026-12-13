import XCTest
@testable import Guckey

// MARK: - adapter 输出解析

/// 解析一律走纯函数，不 spawn perl、不联网 —— 测试要保持零外部依赖。
final class MediaRemoteAdapterParsingTests: XCTestCase {

    func testStreamLineFullPayload() {
        let line = """
        {"type":"data","diff":false,"payload":{"title":"晴天","artist":"周杰伦","album":"叶惠美","playing":true,"bundleIdentifier":"com.tencent.QQMusicMac"}}
        """
        guard case .track(let track) = MediaRemoteAdapterClient.decode(streamLine: line) else {
            return XCTFail("应当解析出曲目")
        }
        XCTAssertEqual(track.title, "晴天")
        XCTAssertEqual(track.artist, "周杰伦")
        XCTAssertEqual(track.album, "叶惠美")
        XCTAssertTrue(track.isPlaying)
        XCTAssertEqual(track.bundleID, "com.tencent.QQMusicMac")
    }

    func testStreamLineDiffPayloadStillParsed() {
        // 默认 diff 模式下也可能只带变化字段；解析不该因为缺 album / playing 就丢弃。
        let line = #"{"type":"data","diff":true,"payload":{"title":"无人知晓的我"}}"#
        guard case .track(let track) = MediaRemoteAdapterClient.decode(streamLine: line) else {
            return XCTFail("diff 载荷也应当解析")
        }
        XCTAssertEqual(track.title, "无人知晓的我")
        XCTAssertTrue(track.artist.isEmpty)
        XCTAssertTrue(track.album.isEmpty)
        XCTAssertTrue(track.isPlaying, "缺 playing 时按在播处理")
        XCTAssertNil(track.bundleID)
    }

    func testPlayingFalseIsHonored() {
        let line = #"{"type":"data","diff":false,"payload":{"title":"A","artist":"B","playing":false}}"#
        guard case .track(let track) = MediaRemoteAdapterClient.decode(streamLine: line) else {
            return XCTFail("应当解析出曲目")
        }
        XCTAssertFalse(track.isPlaying)
    }

    func testEmptyPayloadMeansNoTrack() {
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: #"{"type":"data","diff":false,"payload":{}}"#), .empty)
        // 只有空白歌名也算「无曲目」
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: #"{"type":"data","payload":{"title":"   ","artist":""}}"#), .empty)
    }

    func testJunkLinesAreIgnored() {
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: "Failed to load framework"), .ignore)
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: ""), .ignore)
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: "[1,2,3]"), .ignore)
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: #"{"type":"log","payload":{"title":"X"}}"#), .ignore)
        XCTAssertEqual(MediaRemoteAdapterClient.decode(streamLine: "{\"broken\":"), .ignore)
    }

    func testArtistOnlyPayloadKeepsTrack() {
        // 少数本地音乐库只有歌手没有歌名，仍然算「有曲目」，由上层 hasUsableMetadata 再判。
        guard case .track(let track) = MediaRemoteAdapterClient.decode(streamLine: #"{"type":"data","payload":{"artist":"某歌手"}}"#) else {
            return XCTFail("应当解析出曲目")
        }
        XCTAssertEqual(track.artist, "某歌手")
    }

    func testGetOutputSkipsNoiseLines() {
        let output = """
        objc[1234]: warning something
        {"title":"晴天","artist":"周杰伦","playing":true,"bundleIdentifier":"com.apple.Music"}
        """
        let track = MediaRemoteAdapterClient.decode(getOutput: output)
        XCTAssertEqual(track?.title, "晴天")
        XCTAssertEqual(track?.bundleID, "com.apple.Music")
    }

    func testGetOutputEmptyDictionaryIsNil() {
        XCTAssertNil(MediaRemoteAdapterClient.decode(getOutput: "{}"))
        XCTAssertNil(MediaRemoteAdapterClient.decode(getOutput: ""))
    }
}

// MARK: - MediaRemote 可用性判定

final class MediaRemoteAvailabilityTests: XCTestCase {

    func testBecomesUnavailableOnlyAfterRepeatedEmptyResults() {
        var tracker = MediaRemoteAvailabilityTracker(emptyThreshold: 3)
        XCTAssertFalse(tracker.looksUnavailable, "一次都还没读，默认可用")

        tracker.record(hasData: false)
        tracker.record(hasData: false)
        XCTAssertFalse(tracker.looksUnavailable, "两次空还不够 —— 可能只是切歌瞬间")

        tracker.record(hasData: false)
        XCTAssertTrue(tracker.looksUnavailable, "连续三次空判定不可用")
    }

    func testDataResetsStreak() {
        var tracker = MediaRemoteAvailabilityTracker(emptyThreshold: 2)
        tracker.record(hasData: false)
        tracker.record(hasData: true)
        XCTAssertFalse(tracker.looksUnavailable)
        XCTAssertEqual(tracker.consecutiveEmpty, 0)
    }

    func testStreakIsCapped() {
        var tracker = MediaRemoteAvailabilityTracker(emptyThreshold: 2)
        for _ in 0..<10 { tracker.record(hasData: false) }
        XCTAssertEqual(tracker.consecutiveEmpty, 2, "计数封顶在阈值，避免无意义增长")
    }
}

// MARK: - adapter 资源定位

final class MediaRemoteAdapterLocatorTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("guckey-adapter-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeFramework(in dir: URL) throws {
        let framework = dir.appendingPathComponent("MediaRemoteAdapter.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: framework.appendingPathComponent("MediaRemoteAdapter").path,
                                       contents: Data("x".utf8))
    }

    private func makeScript(in dir: URL) throws {
        try Data("#!/usr/bin/perl\n".utf8).write(to: dir.appendingPathComponent("mediaremote-adapter.pl"))
    }

    func testLocatesFrameworkAndScriptInSameDirectory() throws {
        try makeFramework(in: root)
        try makeScript(in: root)
        let found = MediaRemoteAdapterResources.locate(in: [root])
        XCTAssertNotNil(found)
        XCTAssertEqual(found?.framework.lastPathComponent, "MediaRemoteAdapter.framework")
        XCTAssertNil(found?.testClient, "没有 test client 也应定位成功，只是跳过自检")
    }

    func testLocatesFrameworkFromFrameworksAndScriptFromResources() throws {
        // 打包后的真实布局：framework 在 Contents/Frameworks，脚本在 Contents/Resources
        let frameworks = root.appendingPathComponent("Frameworks", isDirectory: true)
        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try makeFramework(in: frameworks)
        try makeScript(in: resources)

        let found = MediaRemoteAdapterResources.locate(in: [frameworks, resources])
        XCTAssertEqual(found?.framework.deletingLastPathComponent().lastPathComponent, "Frameworks")
        XCTAssertEqual(found?.script.deletingLastPathComponent().lastPathComponent, "Resources")
    }

    func testSkipsRootWithoutFramework() throws {
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try makeScript(in: empty)
        XCTAssertNil(MediaRemoteAdapterResources.locate(in: [empty]))
    }

    func testSkipsFrameworkWithoutScript() throws {
        try makeFramework(in: root)
        XCTAssertNil(MediaRemoteAdapterResources.locate(in: [root]), "缺脚本不能算可用，否则运行期才炸")
    }

    func testClientWithoutLayoutIsNotUsable() {
        let client = MediaRemoteAdapterClient(layout: nil)
        XCTAssertFalse(client.isUsable)
        XCTAssertFalse(client.isStreaming)
        XCTAssertEqual(client.status, .idle)
    }
}
