import Foundation

/// The text Claude writes between tool calls, tailed from each session's transcript. The VM bridge's
/// transcript.py is the same reader; bridge-golden/conversation pins both through the same turns.
///
/// A main-thread assistant text block is in-between once a tool_use follows it in the same turn. A user
/// entry other than a tool result starts a turn, so the text before it was a final answer, which the Stop
/// hook posts. A tail starts at the end of the file the first time it is seen, and again after the file is
/// replaced or shrinks, so no block is read twice and no history is posted. A file that did not exist yet
/// is new from its first byte. Text is never logged.
struct TranscriptTails {
    private struct Tail {
        let path: String
        var ident: FileIdent?
        var offset: UInt64
        var pending: [String] = []
    }

    private struct FileIdent: Equatable {
        let device: Int
        let inode: Int
    }

    private var tails: [SessionKey: Tail] = [:]

    /// The confirmed blocks per session since the last read. A session new to the list, or whose path
    /// changed, starts at its file's end and confirms nothing yet; a session missing from `paths` is dropped.
    mutating func read(_ paths: [SessionKey: String]) -> [(SessionKey, [String])] {
        for key in tails.keys where paths[key] == nil { tails[key] = nil }
        var seen: [(SessionKey, [String])] = []
        for key in paths.keys.sorted(by: { ($0.host, $0.sessionId) < ($1.host, $1.sessionId) }) {
            guard let path = paths[key] else { continue }
            guard var tail = tails[key], tail.path == path else {
                tails[key] = Self.start(path)
                continue
            }
            let texts = Self.advance(&tail)
            tails[key] = tail
            if !texts.isEmpty { seen.append((key, texts)) }
        }
        return seen
    }

    /// (confirmed in-between texts, texts still waiting for a tool call) after the complete lines.
    static func scan(_ lines: [Data], pending: [String]) -> (confirmed: [String], pending: [String]) {
        var confirmed: [String] = []
        var pending = pending
        for line in lines {
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  entry["isSidechain"] as? Bool != true else { continue }
            let content = (entry["message"] as? [String: Any])?["content"]
            switch entry["type"] as? String {
            case "user":
                let blocks = content as? [Any] ?? []
                if !blocks.contains(where: { ($0 as? [String: Any])?["type"] as? String == "tool_result" }) {
                    pending = []
                }
            case "assistant":
                guard entry["isApiErrorMessage"] as? Bool != true, let blocks = content as? [Any] else { continue }
                for case let block as [String: Any] in blocks {
                    switch block["type"] as? String {
                    case "text":
                        if let text = block["text"] as? String,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            pending.append(text)
                        }
                    case "tool_use":
                        confirmed += pending
                        pending = []
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
        return (confirmed, pending)
    }

    private static func start(_ path: String) -> Tail {
        guard let (ident, size) = stat(path) else { return Tail(path: path, ident: nil, offset: 0) }
        return Tail(path: path, ident: ident, offset: size)
    }

    private static func stat(_ path: String) -> (FileIdent, UInt64)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.intValue,
              let device = (attributes[.systemNumber] as? NSNumber)?.intValue,
              let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
        return (FileIdent(device: device, inode: inode), size)
    }

    private static func advance(_ tail: inout Tail) -> [String] {
        guard let (ident, size) = stat(tail.path) else { return [] }
        if tail.ident == nil {
            tail.ident = ident
        } else if ident != tail.ident || size < tail.offset {
            tail.ident = ident
            tail.offset = size
            tail.pending = []
            return []
        }
        guard size > tail.offset, let handle = FileHandle(forReadingAtPath: tail.path) else { return [] }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: tail.offset)) != nil,
              let data = try? handle.read(upToCount: Int(size - tail.offset)),
              let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let complete = data[data.startIndex..<end]
        tail.offset += UInt64(end - data.startIndex + 1)
        let lines = complete.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true).map { Data($0) }
        let result = scan(lines, pending: tail.pending)
        tail.pending = result.pending
        return result.confirmed
    }
}
