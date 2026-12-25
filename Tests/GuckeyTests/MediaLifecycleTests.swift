import XCTest
@testable import Guckey

final class MediaLifecycleTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("guckey-media-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLayout(scriptBody: String) throws -> MediaRemoteAdapterResources {
        let framework = root.appendingPathComponent("MediaRemoteAdapter.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: framework.appendingPathComponent("MediaRemoteAdapter").path,
                                       contents: Data("x".utf8))

        let script = root.appendingPathComponent("mediaremote-adapter.pl")
        try Data(scriptBody.utf8).write(to: script)

        let testClient = root.appendingPathComponent("MediaRemoteAdapterTestClient")
        try Data("#!/usr/bin/perl\nexit 0;\n".utf8).write(to: testClient)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: testClient.path)
        return MediaRemoteAdapterResources(framework: framework, script: script, testClient: testClient)
    }

    private func waitUntil(timeout: TimeInterval = 4,
                           _ predicate: @escaping () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            usleep(20_000)
        }
        guard predicate() else {
            throw NSError(domain: "MediaLifecycleTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "condition not met before timeout"])
        }
    }

    private var streamScript: String {
        """
        use strict; use warnings; $| = 1;
        if (($ARGV[2] // '') eq 'test') { exit 0; }
        if (($ARGV[1] // '') eq 'stream') {
            while (1) {
                print qq({"type":"data","payload":{"title":"Song","artist":"Artist","playing":true}}\\n);
                sleep 1;
            }
        }
        if (($ARGV[1] // '') eq 'get') {
            select undef, undef, undef, 0.25;
            print qq({"title":"Song","artist":"Artist","playing":true}\\n);
            exit 0;
        }
        exit 2;
        """
    }

    func testStartStopStartUsesFreshGenerationAndCleansChildren() throws {
        let client = MediaRemoteAdapterClient(layout: try makeLayout(scriptBody: streamScript))
        defer { client.stop() }

        client.start()
        try waitUntil { client.isStreaming }
        let firstGeneration = client.currentGeneration

        client.stop()
        try waitUntil { client.status == .idle }
        XCTAssertFalse(client.hasActiveChildren)

        client.start()
        try waitUntil { client.isStreaming }
        XCTAssertGreaterThan(client.currentGeneration, firstGeneration)
        XCTAssertTrue(client.hasActiveChildren)
    }

    func testConcurrentStartDoesNotCreateDuplicateStream() throws {
        let client = MediaRemoteAdapterClient(layout: try makeLayout(scriptBody: streamScript))
        defer { client.stop() }

        client.start()
        client.start()
        try waitUntil { client.isStreaming }
        XCTAssertEqual(client.currentGeneration, 1, "第二次并发 start 应被 checking/streaming 状态忽略")
    }

    func testStopDuringSelfTestKillsTrackedChild() throws {
        let slowTest = """
        use strict; use warnings;
        if (($ARGV[2] // '') eq 'test') { sleep 10; exit 0; }
        exit 2;
        """
        let client = MediaRemoteAdapterClient(layout: try makeLayout(scriptBody: slowTest))
        defer { client.stop() }

        client.start()
        try waitUntil { client.status == .checking }
        client.stop()
        try waitUntil { client.status == .idle }
        XCTAssertFalse(client.hasActiveChildren)
    }

    func testProbeIsSingleFlightAndBusyIsExplicit() throws {
        let client = MediaRemoteAdapterClient(layout: try makeLayout(scriptBody: streamScript))
        defer { client.stop() }
        client.start()
        try waitUntil { client.isStreaming }

        let first = expectation(description: "first probe")
        let second = expectation(description: "second probe")
        var firstResult: Result<MediaRemoteAdapterClient.Track?, Error>?
        var secondResult: Result<MediaRemoteAdapterClient.Track?, Error>?

        client.probeOnce { firstResult = $0; first.fulfill() }
        client.probeOnce { secondResult = $0; second.fulfill() }
        wait(for: [first, second], timeout: 5)

        guard let firstResult, case .success(let track) = firstResult else { return XCTFail("first probe should succeed") }
        XCTAssertEqual(track?.title, "Song")
        guard let secondResult, case .failure(let error) = secondResult,
              let probeError = error as? MediaRemoteAdapterClient.ProbeError,
              case .busy = probeError else {
            return XCTFail("second probe should report busy, got \(String(describing: secondResult))")
        }
    }

    func testProbeFailureIsNotReportedAsNoTrack() throws {
        let badProbe = """
        use strict; use warnings; $| = 1;
        if (($ARGV[2] // '') eq 'test') { exit 0; }
        if (($ARGV[1] // '') eq 'stream') { while (1) { sleep 1; } }
        if (($ARGV[1] // '') eq 'get') { print "not-json\\n"; exit 0; }
        exit 2;
        """
        let client = MediaRemoteAdapterClient(layout: try makeLayout(scriptBody: badProbe))
        defer { client.stop() }
        client.start()
        try waitUntil { client.isStreaming }

        let done = expectation(description: "probe failure")
        var result: Result<MediaRemoteAdapterClient.Track?, Error>?
        client.probeOnce { result = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        guard let result, case .failure(let error) = result,
              let probeError = error as? MediaRemoteAdapterClient.ProbeError,
              case .invalidOutput = probeError else {
            return XCTFail("invalid probe output must be an error, got \(String(describing: result))")
        }
    }

    func testProbeDecoderDistinguishesEmptyFromInvalid() throws {
        let empty = try MediaRemoteAdapterClient.decodeProbeOutput("{}").get()
        XCTAssertNil(empty)
        XCTAssertThrowsError(try MediaRemoteAdapterClient.decodeProbeOutput("junk").get())
    }
}
