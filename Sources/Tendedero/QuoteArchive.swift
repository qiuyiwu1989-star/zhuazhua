import Foundation

struct QuoteContext: Codable, Equatable, Sendable {
    let threadID: String
    let messageID: String
    let title: String
    let role: String
    let question: String?
    let message: String
    let timestamp: String?
}

enum QuoteMatch: Equatable, Sendable {
    case found(QuoteContext)
    case ambiguous
    case missing
    case unavailable
}

/// Read only. Call off the main thread. No Chat Memo database, process or network is needed.
enum QuoteArchive {
    private struct Header: Decodable {
        let channelId: String
        let threadId: String
        let title: String?
    }

    private struct Message: Decodable {
        let id: String
        let role: String
        let text: String
        let ts: String?
    }

    // A bounded window of recent conversations, never a background crawl of the full archive.
    private static let fileLimit = 96
    private static let byteLimit = 16 * 1024 * 1024
    private static let threadLimit = 4 * 1024 * 1024

    static func match(_ quote: String, threadID: String? = nil,
                      home: URL = FileManager.default.homeDirectoryForCurrentUser) -> QuoteMatch {
        guard !quote.isEmpty, quote.utf8.count <= 64 * 1024 else { return .missing }
        let literal = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        let rendered = plain(literal)
        guard !rendered.isEmpty else { return .missing }
        let letters = rendered.unicodeScalars.filter(CharacterSet.alphanumerics.contains)
        guard letters.count >= 6 else { return .ambiguous }
        // Cheap prefilter before Markdown normalization, safe across emphasis and line breaks.
        let anchor = String(letters.first(where: { !$0.isASCII }) ?? letters.first!)
        guard let files = candidates(home: home, threadID: threadID) else { return .unavailable }
        let decoder = JSONDecoder()
        var remaining = byteLimit
        var found: QuoteContext?
        var hasHeader = false
        for url in files.prefix(fileLimit) {
            guard remaining > 0, !Task.isCancelled else { break }
            guard let (header, data) = try? read(url, decoder: decoder, budget: &remaining),
                  header.channelId == "codex", !header.threadId.isEmpty,
                  threadID == nil || header.threadId == threadID else { continue }
            hasHeader = true
            var question: String?
            for line in data.split(separator: 10) {
                if Task.isCancelled { return .missing }
                guard let row = try? decoder.decode(Message.self, from: line) else {
                    // A truncated or corrupted record must not imply a stale question.
                    question = nil
                    continue
                }
                guard row.role == "user" || row.role == "assistant", !row.id.isEmpty,
                      let body = visibleText(row.text) else { continue }
                let isUser = row.role == "user"
                if isUser { question = String(body.prefix(600)) }
                guard body.contains(anchor) else { continue }
                let source: String
                let hit: Range<String.Index>
                if let exact = body.range(of: literal, options: .literal) {
                    source = body
                    hit = exact
                } else {
                    source = plain(body)
                    guard let range = source.range(of: rendered, options: .literal) else { continue }
                    hit = range
                }
                let context = QuoteContext(threadID: header.threadId, messageID: row.id,
                                           title: String((header.title ?? "").prefix(120)), role: row.role,
                                           question: isUser ? nil : question,
                                           message: excerpt(source, hit: hit), timestamp: row.ts)
                if let found, found != context { return .ambiguous }
                found = context
            }
        }
        if Task.isCancelled { return .missing }
        if let found { return .found(found) }
        return hasHeader || files.isEmpty ? .missing : .unavailable
    }

    private static func candidates(home: URL, threadID: String?) -> [URL]? {
        let base = home.resolvingSymlinksInPath().appendingPathComponent(".chatmemo")
        let fm = FileManager.default
        guard base.resolvingSymlinksInPath().path == base.path,
              let accounts = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil,
                                                        options: .skipsHiddenFiles) else { return nil }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        var results: [(url: URL, modified: Date)] = []
        var readable = false
        for account in accounts {
            // FileManager can canonicalize /var into /private/var when listing an otherwise safe folder.
            let folder = base.appendingPathComponent(account.lastPathComponent)
                .appendingPathComponent("memory-hub/conversations/codex")
            guard folder.resolvingSymlinksInPath().path == folder.path,
                  let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                         options: .skipsHiddenFiles) else { continue }
            readable = true
            for item in items where item.pathExtension == "jsonl" {
                if let threadID, item.deletingPathExtension().lastPathComponent != threadID { continue }
                guard let values = try? item.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                results.append((item, values.contentModificationDate ?? .distantPast))
            }
        }
        guard readable else { return nil }
        return results.sorted { $0.modified > $1.modified }.map(\.url)
    }

    /// Retain the header and the most recent complete rows of oversized files.
    private static func read(_ url: URL, decoder: JSONDecoder, budget: inout Int) throws -> (Header, Data)? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        let limit = min(threadLimit, budget)
        let large = size > UInt64(limit)
        try file.seek(toOffset: 0)
        let first = try file.read(upToCount: large ? min(16_384, limit) : limit) ?? Data()
        budget -= first.count
        guard let end = first.firstIndex(of: 10) else { return nil }
        let header = try decoder.decode(Header.self, from: first[..<end])
        if !large { return (header, first[(end + 1)...]) }
        let capacity = limit - first.count
        guard capacity > 0 else { return (header, Data()) }
        try file.seek(toOffset: size - UInt64(capacity))
        let tail = try file.read(upToCount: capacity) ?? Data()
        budget -= tail.count
        guard let newline = tail.firstIndex(of: 10) else { return (header, Data()) }
        return (header, tail[(newline + 1)...])
    }

    private static func visibleText(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("# Context from my IDE setup:"),
           let boundary = text.range(of: "## My request for Codex:") {
            text = text[boundary.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty,
              !["# AGENTS.md instructions", "<INSTRUCTIONS>", "<environment_context>", "<app-context>",
                "<external_browser_tabs>", "<system>", "<developer>", "<tool_result>", "<turn_aborted>"]
                .contains(where: text.hasPrefix) else { return nil }
        return text
    }

    // Compare only literal text or its basic rendered Markdown. Keep case, numbers and punctuation.
    private static let rules: [(NSRegularExpression, String)] = [
        (#"(?m)^[ \t]*(?:#{1,6}|>|[-+*•]|\d+\.)[ \t]+"#, ""),
        (#"!?\[([^\]\n]+)\]\([^\)\n]+\)"#, "$1"),
        (#"\*\*|__|~~|\x60"#, ""),
        (#"\s+"#, " ")
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static func plain(_ text: String) -> String {
        rules.reduce(text) { result, rule in
            rule.0.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                            withTemplate: rule.1)
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func excerpt(_ text: String, hit: Range<String.Index>) -> String {
        let left = text[..<hit.lowerBound]
        let right = text[hit.upperBound...]
        let start = left.suffix(360)
        let end = right.prefix(360)
        let quote = text[hit]
        var snippet = start.startIndex == left.startIndex ? "" : "…"
        snippet += start + quote.prefix(2400)
        if quote.count > 2400 { snippet += "…" }
        snippet += end
        if end.endIndex != right.endIndex { snippet += "…" }
        return snippet
    }
}
