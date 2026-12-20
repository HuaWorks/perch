import Foundation

/// Read from the latest turn boundary on attachment, then only consume appended lines.
struct CodexTurnCursor {
    let launch: Date
    private(set) var offset: UInt64
    private var partial = Data()
    private var skippingLine = false
    private var executing = false
    // Synchronous calls finish on tool output. Async calls stay open until the desktop delivers the answers.
    private var synchronous = Set<String>()
    private var asynchronous: [String: Set<Int>] = [:]

    var activity: ToolActivity {
        guard executing else { return .running }
        return synchronous.isEmpty && asynchronous.isEmpty ? .processing : .waiting
    }

    private static let block = 65536
    private static let events = ["task_started", "task_complete", "turn_aborted", "shutdown_complete"]
    private static let markers = events.map { Data("\"type\":\"event_msg\",\"payload\":{\"type\":\"\($0)\"".utf8) }

    init(file: FileHandle, end: UInt64, launch: Date) throws {
        self.launch = launch
        offset = 0
        var position = end
        var overlap = Data()
        while position > 0 {
            let length = Int(min(position, UInt64(Self.block)))
            position -= UInt64(length)
            try file.seek(toOffset: position)
            let bytes = try file.read(upToCount: length) ?? Data()
            let block = bytes + overlap
            // Use a complete record (including its framing) to reject mentions in payloads.
            var latest: Int?
            for marker in Self.markers {
                guard let match = block.range(of: marker, options: .backwards) else { continue }
                let prior = block[..<match.lowerBound].lastIndex(of: 10)
                guard prior != nil || position == 0 else { continue }
                let start = prior.map { $0 + 1 } ?? 0
                guard block[start...].starts(with: Data("{\"timestamp\":".utf8)),
                      match.lowerBound - start < 256 else { continue }
                latest = max(latest ?? 0, start)
            }
            if let latest { offset = position + UInt64(latest); break }
            overlap = Data(bytes.prefix(512))
        }
    }

    mutating func update(file: FileHandle, end: UInt64) throws {
        try file.seek(toOffset: offset)
        while offset < end {
            let length = Int(min(UInt64(Self.block), end - offset))
            guard let bytes = try file.read(upToCount: length), !bytes.isEmpty else { break }
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let newline = bytes[start...].firstIndex(of: 10)
                let stop = newline ?? bytes.endIndex
                if !skippingLine {
                    if partial.count + stop - start <= 1024 * 1024 {
                        partial.append(contentsOf: bytes[start..<stop])
                    } else {
                        partial.removeAll()
                        skippingLine = true
                    }
                }
                guard let newline else { break }
                if !skippingLine { consume(partial) }
                partial.removeAll(keepingCapacity: true)
                skippingLine = false
                start = newline + 1
            }
            offset += UInt64(bytes.count)
        }
    }

    private mutating func consume(_ data: Data) {
        let header = String(decoding: data.prefix(512), as: UTF8.self)
        guard Self.events.contains(where: { header.contains("\"type\":\"\($0)\"") })
                || (executing && (header.contains("request_user_input") || header.contains("function_call_output")
                                 || header.contains("\"role\":\"user\""))) else { return }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? Object,
              let payload = obj["payload"] as? Object, let type = payload["type"] as? String else { return }

        if obj["type"] as? String == "event_msg" {
            if Self.events.contains(type) {
                synchronous.removeAll()
                asynchronous.removeAll()
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let stamp = obj["timestamp"] as? String ?? ""
                let date = iso.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
                executing = type == "task_started" && (date ?? .distantPast) >= launch
            }
            return
        }

        guard executing, obj["type"] as? String == "response_item" else { return }
        if type == "message", payload["role"] as? String == "user" {
            for item in payload["content"] as? [Object] ?? [] {
                if let text = item["text"] as? String { applyDesktopReply(text) }
            }
            return
        }
        guard let id = payload["call_id"] as? String else { return }
        if type == "function_call" {
            let name = (payload["name"] as? String)?.split(separator: ".").last
            if name == "request_user_input" { synchronous.insert(id) }
            if name == "request_user_input_async", let args = payload["arguments"] as? String,
               let fields = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? Object,
               let questions = fields["questions"] as? [Object], !questions.isEmpty {
                asynchronous[id] = Set(questions.indices)
            }
        } else if type == "function_call_output" {
            synchronous.remove(id)
            if asynchronous[id] != nil, let raw = payload["output"] as? String {
                let result = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? Object
                if result?["accepted"] as? Bool != true { asynchronous.removeValue(forKey: id) }
            }
        }
    }

    private mutating func applyDesktopReply(_ text: String) {
        let start = "<send_user_message_question_reply>", end = "</send_user_message_question_reply>"
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(start), text.hasSuffix(end),
              let replies = (try? JSONSerialization.jsonObject(with: Data(text.dropFirst(start.count).dropLast(end.count).utf8))) as? [Object] else { return }
        for reply in replies {
            guard let raw = reply["questionItemId"] as? String,
                  let parts = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [Any],
                  parts.count == 3, parts[0] as? String == "request_user_input_async",
                  let id = parts[1] as? String, let index = parts[2] as? Int else { continue }
            asynchronous[id]?.remove(index)
            if asynchronous[id]?.isEmpty == true { asynchronous.removeValue(forKey: id) }
        }
    }
}
