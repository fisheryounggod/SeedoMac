import XCTest
@testable import SeedoMac

final class RegressionTests: XCTestCase {
    func testSessionBufferExtendsPreviousEventOnContinuousSwitch() {
        var flushed: [Event] = []
        let buf = SessionBuffer { events in flushed.append(contentsOf: events) }

        buf.process(app: "Xcode", title: "A", url: "", bundleId: "com.apple.dt.Xcode", nowMs: 1_000)
        buf.process(app: "Safari", title: "B", url: "", bundleId: "com.apple.Safari", nowMs: 2_000)
        buf.flushAll()

        XCTAssertEqual(flushed.count, 2)
        XCTAssertEqual(flushed[0].startTs, 1_000)
        XCTAssertEqual(flushed[0].endTs, 2_000)
    }

    func testSessionBufferDoesNotBridgeLargeGapOnSwitch() {
        var flushed: [Event] = []
        let buf = SessionBuffer { events in flushed.append(contentsOf: events) }

        buf.process(app: "Xcode", title: "A", url: "", bundleId: "com.apple.dt.Xcode", nowMs: 1_000)
        buf.process(app: "Safari", title: "B", url: "", bundleId: "com.apple.Safari", nowMs: 60_000)
        buf.flushAll()

        XCTAssertEqual(flushed.count, 2)
        XCTAssertEqual(flushed[0].endTs, 1_000)
    }

    func testSessionCategoryDecodesLegacyJsonWithoutIsFocus() throws {
        let json = ##"[{"id":"focus","name":"专注工作","color":"#4A90D9","display_order":0},{"id":"daily","name":"日常事务","color":"#52C41A","display_order":1}]"##
        let decoded = try JSONDecoder().decode([SessionCategory].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertTrue(decoded[0].isFocus)
        XCTAssertFalse(decoded[1].isFocus)
    }

    func testObsidianDefaultPatternParsesFiveCaptureGroups() {
        let note = """
        - 09:30 #log/专注工作 写论文引言 花了 45 分钟
        - 10:20 #log/日常事务 回复邮件 花了 15 分钟
        """
        let entries = ObsidianImporter.shared.parseEntries(note, day: Date())
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].title, "写论文引言")
        XCTAssertEqual(entries[0].durationSecs, 45 * 60)
        XCTAssertEqual(entries[1].title, "回复邮件")
        XCTAssertEqual(entries[1].durationSecs, 15 * 60)
    }
}
