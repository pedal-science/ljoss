import Foundation

// Server-Sent Events, as pedald's `GET /events` sends them (pedal.project docs/pedal-service.md,
// "The pedal's identity and its event stream").
//
// The parser is fed bytes as they arrive and hands back whole events. It knows the format, not
// pedald: `id`, `event`, `data` (several `data` lines join with a newline), comments (a line starting
// with `:`, which is pedald's keep-alive) and either line ending. Foundation only, so it compiles
// into the test runner.

struct SSEEvent: Hashable, Sendable {
    /// The `id` field, or nil when the event had none. A client sends the last one it saw as
    /// `Last-Event-ID` when it reconnects.
    var id: String?
    /// The `event` field; `message` when the event did not name one, as the format says.
    var name: String
    var data: String
}

struct SSEParser: Sendable {
    private var buffer = Data()
    private var id: String?
    private var name: String?
    private var data: [String] = []
    private var sawField = false

    /// The id of the last whole event that carried one: what `Last-Event-ID` should say.
    private(set) var lastEventID: String?

    init() {}

    /// Everything the bytes complete. A partial line waits for the next call.
    mutating func feed(_ bytes: Data) -> [SSEEvent] {
        buffer.append(bytes)
        var events: [SSEEvent] = []
        while let line = nextLine() {
            if let event = take(line) { events.append(event) }
        }
        return events
    }

    /// One line, without its ending, or nil when the buffer holds no whole line yet. A lone `\r` at
    /// the very end may be the first half of `\r\n`, so it waits.
    private mutating func nextLine() -> String? {
        guard let end = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { return nil }
        var next = buffer.index(after: end)
        if buffer[end] == 0x0D {
            if next == buffer.endIndex { return nil }
            if buffer[next] == 0x0A { next = buffer.index(after: next) }
        }
        let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
        buffer.removeSubrange(buffer.startIndex..<next)
        return line
    }

    private mutating func take(_ line: String) -> SSEEvent? {
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "id":
            // The format ignores an id with a NUL in it.
            if !value.contains("\0") { id = String(value) }
        case "event": name = String(value)
        case "data": data.append(String(value))
        default: return nil
        }
        sawField = true
        return nil
    }

    private mutating func dispatch() -> SSEEvent? {
        defer { name = nil; data = []; sawField = false }
        guard sawField else { return nil }
        if let id { lastEventID = id }
        // An event with no data is not dispatched (the format's own rule); its id still counts.
        guard !data.isEmpty else { return nil }
        return SSEEvent(id: id, name: name ?? "message", data: data.joined(separator: "\n"))
    }
}
