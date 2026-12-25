import AppKit
import XCTest
@testable import Guckey

@MainActor
final class UIStateTests: XCTestCase {

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("guckey-ui-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    func testMainWindowMinimumSizeMatchesSwiftUIContent() {
        XCTAssertEqual(WindowCoordinator.WindowMetrics.mainMinimumSize,
                       NSSize(width: 880, height: 600))
    }

    func testClampedFrameMovesOffscreenPanelFullyVisible() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: 1400, y: 860, width: 328, height: 150)
        let clamped = FloatingPanelController.clampedFrame(frame, visibleFrames: [visible])

        XCTAssertGreaterThanOrEqual(clamped.minX, visible.minX)
        XCTAssertGreaterThanOrEqual(clamped.minY, visible.minY)
        XCTAssertLessThanOrEqual(clamped.maxX, visible.maxX)
        XCTAssertLessThanOrEqual(clamped.maxY, visible.maxY)
    }

    func testClampedFrameUsesBestIntersectingScreen() {
        let left = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let right = NSRect(x: 1000, y: 0, width: 1000, height: 800)
        let frame = NSRect(x: 1750, y: 700, width: 328, height: 150)
        let clamped = FloatingPanelController.clampedFrame(frame, visibleFrames: [left, right])

        XCTAssertGreaterThanOrEqual(clamped.minX, right.minX)
        XCTAssertLessThanOrEqual(clamped.maxX, right.maxX)
        XCTAssertLessThanOrEqual(clamped.maxY, right.maxY)
    }

    func testClampedFrameShrinksOversizedPanel() {
        let visible = NSRect(x: 0, y: 0, width: 500, height: 300)
        let frame = NSRect(x: -100, y: -100, width: 800, height: 600)
        let clamped = FloatingPanelController.clampedFrame(frame, visibleFrames: [visible])

        XCTAssertEqual(clamped.width, visible.width)
        XCTAssertEqual(clamped.height, visible.height)
        XCTAssertEqual(clamped.origin, visible.origin)
    }

    func testFloatingPanelEscHideNotifiesStateCallback() {
        _ = NSApplication.shared
        let panel = FloatingPanel(width: 328, height: 150)
        var didNotify = false
        panel.onHide = { didNotify = true }

        panel.cancelOperation(nil)

        XCTAssertTrue(didNotify)
        XCTAssertFalse(panel.isVisible)
    }

    func testAtomicBundleReplaceInstallsNewCopy() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source.vst3")
        let target = root.appendingPathComponent("Installed.vst3")
        try write("new", to: source.appendingPathComponent("payload"))
        try write("old", to: target.appendingPathComponent("payload"))

        try BundleInstaller.atomicallyReplace(source: source, target: target)

        XCTAssertEqual(try read(target.appendingPathComponent("payload")), "new")
    }

    func testAtomicBundleValidationFailureKeepsOldCopy() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source.vst3")
        let target = root.appendingPathComponent("Installed.vst3")
        try write("new", to: source.appendingPathComponent("payload"))
        try write("old", to: target.appendingPathComponent("payload"))

        XCTAssertThrowsError(try BundleInstaller.atomicallyReplace(
            source: source,
            target: target,
            validateCopy: { _ in throw NSError(domain: "Test", code: 1) }
        ))

        XCTAssertEqual(try read(target.appendingPathComponent("payload")), "old")
    }

    func testAtomicBundleSwapFailureRollsBackOldCopy() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source.vst3")
        let target = root.appendingPathComponent("Installed.vst3")
        try write("new", to: source.appendingPathComponent("payload"))
        try write("old", to: target.appendingPathComponent("payload"))
        var moveCount = 0

        XCTAssertThrowsError(try BundleInstaller.atomicallyReplace(
            source: source,
            target: target,
            moveItem: { from, to in
                moveCount += 1
                if moveCount == 2 { throw NSError(domain: "Test", code: 2) }
                try FileManager.default.moveItem(at: from, to: to)
            }
        ))

        XCTAssertEqual(try read(target.appendingPathComponent("payload")), "old")
    }
}
