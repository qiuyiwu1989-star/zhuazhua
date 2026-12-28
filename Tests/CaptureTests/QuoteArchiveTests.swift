import XCTest
@testable import Tendedero

final class QuoteArchiveTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let sentence = "每一个判断都可以点击，回到当时的那场对话。"
    private let question = "记忆要怎么样才能读得懂？"
    private let timestamp = "2026-12-26T16:42:09.071Z"
    private var folder: URL {
        home.appendingPathComponent(".chatmemo/sample/memory-hub/conversations/codex")
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: home.path) { try FileManager.default.removeItem(at: home) }
    }

    @discardableResult
    private func write(_ thread: String, _ rows: [(String, String)], channel: String = "codex") throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(thread + ".jsonl")
        var data = try JSONSerialization.data(withJSONObject: [
            "channelId": channel, "threadId": thread, "title": "个人记忆"
        ])
        for (index, pair) in rows.enumerated() {
            data.append(10)
            data.append(try JSONSerialization.data(withJSONObject: [
                "id": "m\(index)", "role": pair.0, "text": pair.1, "ts": timestamp
            ]))
        }
        try data.write(to: url)
        return url
    }

    func testLooksUpActualQuestionAndIgnoresMetadataAndTools() throws {
        let url = try write("archive", [
            ("user", "第一个问题"), ("user", question), ("user", "<external_browser_tabs>" + sentence),
            ("system", sentence), ("tool", sentence), ("user", "# AGENTS.md instructions for " + sentence),
            ("assistant", "让我看一下"), ("assistant", sentence)
        ])
        let original = try Data(contentsOf: url)
        let expected = QuoteContext(threadID: "archive", messageID: "m7", title: "个人记忆",
                                    role: "assistant", question: question, message: sentence, timestamp: timestamp)
        XCTAssertEqual(QuoteArchive.match(sentence, home: home), .found(expected))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try JSONDecoder().decode(QuoteContext.self, from: JSONEncoder().encode(expected)), expected)
    }

    func testUserVoiceAndIDEWrapper() throws {
        try write("thread", [("user", "上一个问题"), ("user", "# Context from my IDE setup:\n## My request for Codex:\n" + sentence)])
        guard case .found(let match) = QuoteArchive.match(sentence, home: home) else { return XCTFail() }
        XCTAssertNil(match.question)
        XCTAssertEqual(match.role, "user")
        XCTAssertEqual(match.message, sentence)
    }

    func testMarkdownAndLineWrapping() throws {
        try write("topic", [("assistant", "## 回看笔记\n- 每一个**判断**都可以点击，回到[当时的那场对话](https://example.org)。")])
        guard case .found(let match) = QuoteArchive.match("回看笔记\n\n" + sentence, home: home) else { return XCTFail() }
        XCTAssertTrue(match.message.contains(sentence))
        XCTAssertNil(match.question)
        XCTAssertEqual(QuoteArchive.match("每一个判断都可以点击，回到其他人的对话。", home: home), .missing)
    }

    func testThreadScopingAndAmbiguity() throws {
        try write("one", [("assistant", sentence), ("assistant", "可以做。")])
        try write("two", [("user", sentence)])
        XCTAssertEqual(QuoteArchive.match(sentence, home: home), .ambiguous)
        XCTAssertEqual(QuoteArchive.match("可以做。", home: home), .ambiguous)
        XCTAssertEqual(QuoteArchive.match(" \n", home: home), .missing)
        XCTAssertEqual(QuoteArchive.match(sentence, threadID: "other", home: home), .missing)
        XCTAssertEqual(QuoteArchive.match(sentence, threadID: "../one", home: home), .missing)
        guard case .found(let match) = QuoteArchive.match(sentence, threadID: "one", home: home) else { return XCTFail() }
        XCTAssertEqual(match.threadID, "one")
        try write("one", [("user", sentence), ("assistant", sentence)])
        XCTAssertEqual(QuoteArchive.match(sentence, threadID: "one", home: home), .ambiguous)
    }

    func testNoArchiveAndPartiallyWrittenArchive() throws {
        XCTAssertEqual(QuoteArchive.match(sentence, home: home), .unavailable)
        let url = try write("partial", [("assistant", sentence)])
        var data = try Data(contentsOf: url)
        data.append(Data("\n{\"role\":".utf8))
        try data.write(to: url)
        guard case .found = QuoteArchive.match(sentence, home: home) else { return XCTFail() }
        try Data("broken".utf8).write(to: url)
        XCTAssertEqual(QuoteArchive.match(sentence, home: home), .unavailable)
    }

    func testOtherChannelsAndSymbolicLinksAreExcluded() throws {
        let file = try write("moved", [("assistant", sentence)])
        let outside = home.appendingPathComponent("outside.jsonl")
        try FileManager.default.moveItem(at: file, to: outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        try write("wrong", [("assistant", sentence)], channel: "unrelated")
        try write("valid", [("user", question)])
        XCTAssertEqual(QuoteArchive.match(sentence, home: home), .missing)
    }

    func testBoundedContextAroundLateQuoteInVeryLargeThread() throws {
        let padding = String(repeating: "前", count: 10_000)
        try write("large", [
            ("user", String(repeating: "x", count: 4_300_000)),
            ("user", question + padding), ("assistant", padding + sentence + padding)
        ])
        guard case .found(let match) = QuoteArchive.match(sentence, home: home) else { return XCTFail() }
        XCTAssertEqual(match.question?.count, 600)
        XCTAssertTrue(match.message.contains(sentence))
        XCTAssertLessThan(match.message.count, 800)
    }
}
