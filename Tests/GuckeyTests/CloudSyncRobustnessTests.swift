import XCTest
import SQLite3
@testable import Guckey

private final class MockCloudURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw NSError(domain: "MockCloud", code: 1) }
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class CloudSyncRobustnessTests: XCTestCase {

    private var directory: URL!
    private var db: KeyDatabase!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("guckey-cloud-robust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        db = KeyDatabase(directory: directory)
        MockCloudURLProtocol.handler = nil
    }

    override func tearDownWithError() throws {
        MockCloudURLProtocol.handler = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeConfig() -> CloudConfig {
        CloudConfig(appID: "cli_test", appSecret: "secret",
                    link: "https://example.com/base/app", tableID: "tbl", autoSyncOnLaunch: true)
    }

    private func song(id: String, name: String, key: KeySignature = .init(root: .C, mode: .major),
                      updatedAt: String = "1700000000000") -> CloudSong {
        CloudSong(id: id, songName: name, artist: "Artist", key: key,
                  updatedAt: updatedAt, songKey: SongIdentityNormalizer.key(title: name, artist: "Artist"))
    }

    private func tokenResponse() -> Data {
        Data(#"{"code":0,"tenant_access_token":"token","expire":7200}"#.utf8)
    }

    private func searchResponse(items: [[String: Any]], hasMore: Bool = false,
                                pageToken: String? = nil, total: Int? = nil) -> Data {
        var payload: [String: Any] = ["items": items, "has_more": hasMore]
        if let pageToken { payload["page_token"] = pageToken }
        if let total { payload["total"] = total }
        let obj: [String: Any] = ["code": 0, "data": payload]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func validRecord(id: String = "new", title: String = "New") -> [String: Any] {
        ["record_id": id,
         "fields": [
            "歌名": [["text": title]],
            "歌手": [["text": "Artist"]],
            "调": "C",
            "调式": "Major",
            "更新时间": 1_700_000_000_000
         ]]
    }

    func testEmptyCloudResultKeepsExistingCache() async throws {
        XCTAssertNotNil(db.replaceCloud([song(id: "old", name: "Old")]))
        MockCloudURLProtocol.handler = { request in
            if request.url!.path.contains("tenant_access_token") { return (200, self.tokenResponse()) }
            return (200, self.searchResponse(items: [], total: 0))
        }
        let manager = CloudSyncManager(db: db, session: makeSession(), config: makeConfig())
        var relevel = false
        manager.onNeedRelevel = { relevel = true }

        await manager.sync()

        XCTAssertEqual(db.cloudCount(), 1)
        XCTAssertEqual(db.cloud(songKey: SongIdentityNormalizer.key(title: "Old", artist: "Artist"))?.id, "old")
        XCTAssertFalse(relevel)
    }

    func testDirtyCloudResultDoesNotReplaceCache() async throws {
        XCTAssertNotNil(db.replaceCloud([song(id: "old", name: "Old")]))
        MockCloudURLProtocol.handler = { request in
            if request.url!.path.contains("tenant_access_token") { return (200, self.tokenResponse()) }
            let dirty: [String: Any] = ["record_id": "bad", "fields": ["歌名": [["text": "Bad"]], "歌手": [["text": "Artist"]]]]
            return (200, self.searchResponse(items: [dirty], total: 1))
        }
        let manager = CloudSyncManager(db: db, session: makeSession(), config: makeConfig())
        var errorText = ""
        manager.onError = { errorText = $0 }

        await manager.sync()

        XCTAssertEqual(db.cloudCount(), 1)
        XCTAssertTrue(errorText.contains("不完整"))
    }

    func testSuccessfulSyncAtomicallyReplacesAndRequestsRelevel() async throws {
        XCTAssertNotNil(db.replaceCloud([song(id: "old", name: "Old")]))
        MockCloudURLProtocol.handler = { request in
            if request.url!.path.contains("tenant_access_token") { return (200, self.tokenResponse()) }
            return (200, self.searchResponse(items: [self.validRecord()], total: 1))
        }
        let manager = CloudSyncManager(db: db, session: makeSession(), config: makeConfig())
        let relevel = expectation(description: "relevel")
        manager.onNeedRelevel = { relevel.fulfill() }

        await manager.sync()
        await fulfillment(of: [relevel], timeout: 2)

        XCTAssertEqual(db.cloudCount(), 1)
        XCTAssertNil(db.cloud(songKey: SongIdentityNormalizer.key(title: "Old", artist: "Artist")))
        XCTAssertNotNil(db.cloud(songKey: SongIdentityNormalizer.key(title: "New", artist: "Artist")))
        XCTAssertNil(db.syncState().lastError)
    }

    func testMissingPageTokenFailsWithoutPruning() async throws {
        XCTAssertNotNil(db.replaceCloud([song(id: "old", name: "Old")]))
        MockCloudURLProtocol.handler = { request in
            if request.url!.path.contains("tenant_access_token") { return (200, self.tokenResponse()) }
            return (200, self.searchResponse(items: [self.validRecord()], hasMore: true, pageToken: nil, total: 2))
        }
        let manager = CloudSyncManager(db: db, session: makeSession(), config: makeConfig())

        await manager.sync()

        XCTAssertEqual(db.cloudCount(), 1)
        XCTAssertEqual(db.cloud(songKey: SongIdentityNormalizer.key(title: "Old", artist: "Artist"))?.id, "old")
    }

    func testReplaceCloudRollsBackOnFailure() throws {
        XCTAssertNotNil(db.replaceCloud([song(id: "old", name: "Old")]))
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(db.fileURL!.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = "CREATE TRIGGER fail_cloud_insert BEFORE INSERT ON cloud_keys BEGIN SELECT RAISE(ABORT, 'fail'); END;"
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)

        let result = db.replaceCloud([song(id: "new", name: "New")])
        XCTAssertNil(result)
        XCTAssertEqual(db.cloudCount(), 1)
        XCTAssertEqual(db.cloud(songKey: SongIdentityNormalizer.key(title: "Old", artist: "Artist"))?.id, "old")
    }

    func testExactMatchUsesNewestThenIDForDuplicateSongKeys() throws {
        let older = song(id: "a", name: "Same", updatedAt: "1700000000000")
        let newer = song(id: "b", name: "Same", updatedAt: "1700000001000")
        XCTAssertNotNil(db.replaceCloud([older, newer]))
        XCTAssertEqual(db.cloud(songKey: newer.songKey)?.id, "b")
    }

    func testInvalidDatabaseRowIsSkipped() throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(db.fileURL!.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = "INSERT INTO cloud_keys (id, song_key, song_name, artist, key_root, scale, updated_at) VALUES ('bad','bad_key','Bad','Artist',NULL,NULL,'0');"
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)

        XCTAssertNil(db.cloud(songKey: "bad_key"))
        XCTAssertTrue(db.allCloud().isEmpty)
    }

    func testSearchEscapesLikeWildcards() throws {
        XCTAssertNotNil(db.replaceCloud([song(id: "p", name: "100% Live"), song(id: "o", name: "Other")]))
        let rows = db.searchCloud("%")
        XCTAssertNil(db.lastError)
        XCTAssertEqual(rows.map(\.id), ["p"])
    }
}
