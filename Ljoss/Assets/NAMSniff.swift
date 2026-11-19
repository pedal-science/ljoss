import Foundation

/// What a `.nam` file says about itself, read without loading the model.
struct NAMInfo: Equatable, Sendable {
    var architecture: String?
    var sampleRate: Double?
    /// `metadata.name` — the name the person who made the capture gave it.
    var name: String?
    var make: String?
    var model: String?
    var gearType: String?
    var toneType: String?
}

/// What a `.wav` file's header says.
struct WAVInfo: Equatable, Sendable {
    var sampleRate: Double?
    var channels: Int?
    var frames: Int?
}

/// Reading a file's own description, boundedly.
///
/// This is a **sniff, not a parse**: for a `.nam`, the keys we want found in the front of
/// the file and, for the rate, in the tail; for a `.wav`, its chunk headers found in the
/// first few kilobytes. It started as the daemon's sniff (`namchain/src/assets/registry.cpp`)
/// and reads one more window than the daemon does: a container's own metadata, which is what
/// carries `gear_make` and `gear_model`, sits after its submodels near the end of the file. A model's weights are megabytes of JSON
/// numbers, so parsing every file whole would make a scan of a real library cost
/// seconds and hundreds of megabytes — and nothing functional depends on any of it,
/// because it is *loading* a model that decides whether it is usable.
///
/// A field outside the window comes back nil, which a row shows as a dash. That is the
/// honest failure, and it is the rule `docs/assets.md` keeps on the other side: nil for
/// "the file did not say", nil for "the file could not be read", never a number that
/// looks like an answer.
enum NAMSniff {

    /// The daemon's own window sizes. Matching them means the two libraries describe
    /// the same file the same way, including the fields each of them gives up on.
    static let prefixBytes = 16 * 1024
    static let tailBytes = 1024
    /// A `SlimmableContainer` puts its own `metadata` — the one with `gear_make` and
    /// `gear_model` — after its submodels, near the end of the file, while the first
    /// `metadata` in the file belongs to a submodel and has neither. The tail is read
    /// for it when the front did not answer; larger than `tailBytes` because that
    /// metadata can carry a capture's training settings.
    static let tailMetadataBytes = 64 * 1024
    static let wavHeaderBytes = 4 * 1024

    /// The architecture whose container is an impulse response rather than a model:
    /// the reference core's `Linear` model is a convolution, and namchain's registry
    /// accepts a `.nam` in an IR root for exactly that reason.
    static let irArchitecture = "Linear"

    /// Bumped when what this sniff reads changes, so a library scanned by an older build is read
    /// once more instead of keeping answers the new one would not give. 2: a container's own
    /// metadata, and `gear_type` and `tone_type`.
    static let version = 2

    // MARK: - .nam

    /// `architecture` and `sample_rate`, plus whatever `metadata` the window holds.
    ///
    /// The reference writer puts `metadata` and `architecture` near the front and
    /// `sample_rate` after the weights, which can be hundreds of kilobytes further on,
    /// so the tail is read only for what the front did not answer.
    static func nam(at url: URL) -> NAMInfo {
        var info = NAMInfo()

        if let front = text(prefix: url, limit: prefixBytes) {
            info.architecture = stringField("architecture", in: front)
            info.sampleRate = numberField("sample_rate", in: front)
            // A metadata object that has something to say, not simply the last one: a file can
            // hold a nested `metadata` (a capture's training run) after the one it declares its
            // gear in, and a container's own comes after its submodels'.
            if let metadata = metadataObject(in: front) {
                apply(metadata, to: &info)
            }
        }

        // In a container the front's metadata is a submodel's and has no gear fields; the
        // container's own is near the end of the file. Look there rather than leave the gear
        // unknown for every container in a library.
        if info.make == nil || info.model == nil,
           let tail = tailText(url: url, limit: tailMetadataBytes),
           let metadata = metadataObject(in: tail.text,
                                         startingAtOrAfter: tail.start >= UInt64(prefixBytes)
                                             ? 0 : UInt64(prefixBytes) - tail.start) {
            apply(metadata, to: &info)
        }

        if (info.sampleRate == nil || info.architecture == nil),
           let tail = text(tail: url, limit: tailBytes) {
            if info.sampleRate == nil { info.sampleRate = numberField("sample_rate", in: tail) }
            if info.architecture == nil { info.architecture = stringField("architecture", in: tail) }
        }

        if let rate = info.sampleRate, rate <= 0 { info.sampleRate = nil }
        if info.architecture?.isEmpty == true { info.architecture = nil }
        return info
    }

    /// Take from a metadata object the fields this build reads, keeping what is already known.
    private static func apply(_ metadata: [String: Any], to info: inout NAMInfo) {
        if info.name == nil { info.name = string(metadata["name"]) }
        if info.make == nil { info.make = string(metadata["gear_make"]) }
        if info.model == nil { info.model = string(metadata["gear_model"]) }
        if info.gearType == nil { info.gearType = string(metadata["gear_type"]) }
        if info.toneType == nil { info.toneType = string(metadata["tone_type"]) }
    }

    // MARK: - .wav

    /// A RIFF `fmt ` and `data` pair, read from the header.
    ///
    /// Reading stops at the first `data` chunk header, so a WAV whose header is buried
    /// behind megabytes of metadata reports no frame count rather than being read
    /// whole — the same clamp the daemon's probe makes.
    static func wav(at url: URL) -> WAVInfo? {
        guard let header = data(prefix: url, limit: wavHeaderBytes), header.count >= 12 else {
            return nil
        }
        let bytes = [UInt8](header)
        guard chunk(bytes, at: 0) == "RIFF", chunk(bytes, at: 8) == "WAVE" else { return nil }

        var sampleRate: Double?
        var channels: Int?
        var bits = 0
        var dataBytes: Int?
        var haveFormat = false

        var at = 12
        while at + 8 <= bytes.count {
            let size = Int(u32(bytes, at + 4))
            let payload = at + 8

            if chunk(bytes, at: at) == "fmt ", payload + 16 <= bytes.count {
                channels = Int(u16(bytes, payload + 2))
                sampleRate = Double(u32(bytes, payload + 4))
                bits = Int(u16(bytes, payload + 14))
                haveFormat = true
            } else if chunk(bytes, at: at) == "data" {
                dataBytes = size
            }

            if haveFormat, dataBytes != nil { break }
            // Chunks are word-aligned, so an odd size is followed by a pad byte.
            at = payload + size + (size % 2)
        }

        guard haveFormat else { return nil }
        var frames: Int?
        if let dataBytes {
            let frameBytes = (bits / 8) * max(channels ?? 1, 1)
            frames = frameBytes == 0 ? nil : dataBytes / frameBytes
        }
        if let rate = sampleRate, rate <= 0 { sampleRate = nil }
        return WAVInfo(sampleRate: sampleRate, channels: channels, frames: frames)
    }

    // MARK: - Windows

    private static func data(prefix url: URL, limit: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: limit)
    }

    private static func text(prefix url: URL, limit: Int) -> String? {
        data(prefix: url, limit: limit).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func text(tail url: URL, limit: Int) -> String? {
        tailText(url: url, limit: limit)?.text
    }

    /// The last `limit` bytes of the file, and where in the file they start.
    ///
    /// The start is what lets a caller tell a key that the front window already saw from
    /// one that is only here: a metadata object whose start was in the front is one the
    /// front could not finish, and reading it again from the tail would turn a truncated
    /// file's half object into a full one.
    private static func tailText(url: URL, limit: Int) -> (text: String, start: UInt64)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let want = min(UInt64(limit), size)
        let start = size - want
        guard (try? handle.seek(toOffset: start)) != nil,
              let body = try? handle.read(upToCount: Int(want)) else { return nil }
        return (String(decoding: body, as: UTF8.self), start)
    }

    // MARK: - The JSON out of the window

    /// The index of the first character of a key's value, whitespace and the `:` gone.
    private static func valueStart(after key: String, in text: String) -> String.Index? {
        guard let found = text.range(of: "\"\(key)\"") else { return nil }
        var at = found.upperBound
        func skipWhitespace() {
            while at < text.endIndex, text[at] == " " || text[at] == "\t"
                    || text[at] == "\n" || text[at] == "\r" {
                at = text.index(after: at)
            }
        }
        skipWhitespace()
        guard at < text.endIndex, text[at] == ":" else { return nil }
        at = text.index(after: at)
        skipWhitespace()
        return at < text.endIndex ? at : nil
    }

    private static func stringField(_ key: String, in text: String) -> String? {
        guard let start = valueStart(after: key, in: text), text[start] == "\"" else { return nil }
        var at = text.index(after: start)
        var out = ""
        while at < text.endIndex {
            let character = text[at]
            if character == "\\" {
                let escaped = text.index(after: at)
                guard escaped < text.endIndex else { return nil }
                out.append(text[escaped])
                at = text.index(after: escaped)
                continue
            }
            if character == "\"" {
                let value = out.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            out.append(character)
            at = text.index(after: at)
        }
        return nil
    }

    private static func numberField(_ key: String, in text: String) -> Double? {
        guard let start = valueStart(after: key, in: text) else { return nil }
        var at = start
        var digits = ""
        while at < text.endIndex, text[at].isNumber || text[at] == "." || text[at] == "-"
                || text[at] == "+" || text[at] == "e" || text[at] == "E" {
            digits.append(text[at])
            at = text.index(after: at)
        }
        return Double(digits)
    }

    /// A complete JSON object under `key`, or nil when the window cut it in half.
    ///
    /// Brace matching rather than a regex, and then `JSONSerialization` on the slice:
    /// the object is small even when the file is not, so this parses the metadata for
    /// real instead of pattern-matching fields out of the whole window, where a
    /// `"name"` inside the training settings would be indistinguishable from the
    /// capture's own name.
    private static func jsonObject(named key: String, in text: String) -> [String: Any]? {
        guard let start = valueStart(after: key, in: text), text[start] == "{" else { return nil }

        var depth = 0
        var inString = false
        var escaped = false
        var at = start
        while at < text.endIndex {
            let character = text[at]
            if inString {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    let end = text.index(after: at)
                    guard let body = String(text[start..<end]).data(using: .utf8),
                          let object = try? JSONSerialization.jsonObject(with: body) else { return nil }
                    return object as? [String: Any]
                }
            }
            at = text.index(after: at)
        }
        return nil
    }

    /// The metadata fields this build reads. A `metadata` object with none of them is somebody
    /// else's: a submodel's, or a training run's.
    private static let wantedMetadata = ["name", "gear_make", "gear_model", "gear_type", "tone_type"]

    /// The last complete `metadata` object in `text` that actually says something, or nil.
    ///
    /// Searched backwards, because the top-level `metadata` of a container comes after its
    /// submodels'. An object that parses but carries none of the fields above is passed over —
    /// the real file has a nested training `metadata` after the top-level one, and taking the
    /// last that parses would pick the training run and lose the gear. Then the same brace
    /// matcher the front uses, so a window that cut the object reports nothing rather than half.
    ///
    /// `startingAtOrAfter` is an offset in `text`, for a window that is not the start of the file:
    /// an occurrence before it was the front window's to read, and is skipped so a truncated
    /// object is not completed from the bytes after it.
    private static func metadataObject(in text: String, startingAtOrAfter: UInt64 = 0) -> [String: Any]? {
        var end = text.endIndex
        while let found = text.range(of: "\"metadata\"", options: .backwards,
                                     range: text.startIndex..<end) {
            let offset = UInt64(text[text.startIndex..<found.lowerBound].utf8.count)
            if offset >= startingAtOrAfter,
               let object = jsonObject(named: "metadata", in: String(text[found.lowerBound...])),
               wantedMetadata.contains(where: { object[$0] != nil }) {
                return object
            }
            end = found.lowerBound
        }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - RIFF

    private static func chunk(_ bytes: [UInt8], at offset: Int) -> String? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }
}
