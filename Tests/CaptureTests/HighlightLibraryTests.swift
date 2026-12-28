import XCTest
@testable import Tendedero

@MainActor
final class HighlightLibraryTests: XCTestCase {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testPrivateRoundTripDuplicateAndNote() throws {
        let root = try scratch()
        let store = HighlightLibrary(folder: root, home: root)
        let input = " **保留原话** 与换行\n第二行 "
        let (row, created) = try store.add(input, source: "Codex", resolve: false)
        XCTAssertTrue(created)
        XCTAssertFalse(try store.add(input, source: "Codex", resolve: false).1)
        XCTAssertThrowsError(try store.add("\n  ", source: "Codex"))
        XCTAssertThrowsError(try store.add(String(repeating: "X", count: 524_289), source: "Codex"))
        XCTAssertTrue(store.annotate(row.id, note: "素材甲"))
        let second = HighlightLibrary(folder: root, home: root)
        second.reload(resolve: false)
        XCTAssertEqual(second.items.count, 1)
        XCTAssertEqual(second.record(row.id)?.text, input)
        XCTAssertTrue(second.items[0].matches("原话 素材甲"))
        XCTAssertTrue(second.items[0].matches(""))
        XCTAssertFalse(second.items[0].matches("不存在的词"))
        let path = try HighlightDisk(folder: root).url(row.id)
        for (url, mode) in [(path,0o600),(root,0o700)] {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attrs[.posixPermissions] as? Int,mode)
        }
        XCTAssertThrowsError(try HighlightDisk(folder: root).url("../not-a-record"))
        try FileManager.default.removeItem(at: path)
        XCTAssertFalse(store.annotate(row.id, note: "不应恢复已删除内容"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testMCPFixtureAndCorruptFilePreserved() throws {
        let root = try scratch()
        let id = UUID().uuidString.lowercased()
        let json: [String: Any] = ["id": id, "createdAt": Date().timeIntervalSince1970, "kind": "discussion", "text": "整理后的想法", "note": "", "title": "测试研讨", "source": "Codex", "fromMCP": true]
        try JSONSerialization.data(withJSONObject: json).write(to: root.appendingPathComponent(id + ".json"))
        let damaged = root.appendingPathComponent("damaged.json")
        try Data("bad".utf8).write(to: damaged)
        let lib = HighlightLibrary(folder: root, home: root)
        lib.reload()
        let row = try XCTUnwrap(lib.record(id))
        XCTAssertTrue(row.matches("测试研讨"))
        XCTAssertEqual(row.byline, "AI 提炼")
        XCTAssertFalse(row.canMatch)
        XCTAssertFalse(lib.error.isEmpty)
        XCTAssertEqual(try String(contentsOf: damaged, encoding: .utf8), "bad")
    }

    func testArchiveDoesNotLoseRapidAnnotation() async throws {
        let home = try scratch()
        let archive = home.appendingPathComponent(".chatmemo/test/memory-hub/conversations/codex")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let transcript = """
        {"threadId":"t","title":"测试会话","channelId":"codex"}
        {"id":"a","role":"user","text":"如何确定上下文？"}
        {"id":"b","role":"assistant","text":"答案是**保留选中内容**，并尝试定位。"}
        """
        try transcript.write(to: archive.appendingPathComponent("t.jsonl"), atomically: true, encoding: .utf8)
        let store = HighlightLibrary(folder: home.appendingPathComponent("Highlights"), home: home)
        let value = try store.add("答案是保留选中内容", source: "Codex").0
        XCTAssertTrue(store.annotate(value.id, note: "新批注"))
        for _ in 0..<80 {
            if store.matching.isEmpty { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let row = try XCTUnwrap(store.record(value.id))
        XCTAssertEqual(row.byline, "AI 原话")
        XCTAssertEqual(row.context?.question, "如何确定上下文？")
        XCTAssertTrue(row.matches("上下文 新批注"))
        XCTAssertEqual(row.note, "新批注")
        XCTAssertEqual(row.threadID, "t")
    }

    func testExtractKeepsOriginalAndUsesOnlyVerbatimSentences() throws {
        let root = try scratch()
        let store = HighlightLibrary(folder: root, home: root)
        let original = "一共讨论了两件事情。\n建议先做第一件事。\n建议先做第一件事。\n核心问题是使用时机。\n下一步需要保留原始证据。"
        let result = try store.add(original, source: "测试", extract: true).0
        let phrases = try XCTUnwrap(result.digest).components(separatedBy: "\n\n")
        XCTAssertEqual(result.text, original)
        XCTAssertLessThanOrEqual(phrases.count, 3)
        XCTAssertTrue(phrases.allSatisfy { original.contains($0) })
        XCTAssertEqual(Set(phrases).count, phrases.count)
    }
}
