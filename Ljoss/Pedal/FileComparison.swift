import Foundation

// What ljoss's library and a pedal's have that the other hasn't (D17, O8).
//
// Content decides, not names: a file whose SHA-256 the other side has anywhere, under any name, is
// present there. A file the other side lacks is offered for copying, to the same path, unless that
// path (or its id: the path without its extension, which is what a rig names) is taken on that side
// by something else. Then both are kept, and the incoming one is named after where it came from:
// `Twin (vip).nam` into ljoss, `Twin (Rik's Mac).nam` onto a pedal, then `(vip 2)`. Nothing is ever
// deleted or overwritten, and no deletion is offered.
//
// Pure, so it compiles into the test runner. A file not hashed yet (the pedal hashes in the
// background) can't be compared, and is counted rather than guessed at.

struct ComparedFile: Hashable, Sendable, Identifiable {
    var kind: AssetKind
    /// The path under its library's root, extension included.
    var relative: String
    var sha256: String?
    var size: Int?
    var id: String { "\(kind.rawValue)/\(relative)" }
}

struct FileTransfer: Hashable, Sendable, Identifiable {
    var file: ComparedFile
    /// Where it goes on the other side: the same path, or that path renamed after its source.
    var destination: String
    var id: String { file.id }
    var isRenamed: Bool { destination != file.relative }
}

struct FileComparison: Hashable, Sendable {
    /// ljoss's files the pedal hasn't got.
    var toPedal: [FileTransfer] = []
    /// The pedal's files ljoss hasn't got.
    var toLjoss: [FileTransfer] = []
    /// Files on either side with no hash yet, which can't be compared.
    var unhashed = 0

    var isEmpty: Bool { toPedal.isEmpty && toLjoss.isEmpty }

    static func compare(local: [ComparedFile], pedal: [ComparedFile], pedalName: String, computerName: String) -> FileComparison {
        var result = FileComparison()
        result.unhashed = local.filter { $0.sha256 == nil }.count + pedal.filter { $0.sha256 == nil }.count
        result.toPedal = transfers(from: local, to: pedal, source: computerName)
        result.toLjoss = transfers(from: pedal, to: local, source: pedalName)
        return result
    }

    /// Everything in `from` whose content isn't anywhere in `to`, each with somewhere to go there.
    private static func transfers(from: [ComparedFile], to: [ComparedFile], source: String) -> [FileTransfer] {
        let present = Set(to.compactMap { $0.sha256 })
        var taken: [AssetKind: Set<String>] = [:]
        for file in to { taken[file.kind, default: []].formUnion(names(of: file.relative)) }

        var out: [FileTransfer] = []
        for file in from.sorted(by: { $0.relative < $1.relative }) {
            guard let hash = file.sha256, !present.contains(hash) else { continue }
            let destination = free(file.relative, after: source, taken: taken[file.kind] ?? [])
            taken[file.kind, default: []].formUnion(names(of: destination))
            out.append(FileTransfer(file: file, destination: destination))
        }
        return out
    }

    /// What a path takes up: itself, and its id (the path without its extension), since two files
    /// whose ids clash can't both be named by a rig.
    static func names(of relative: String) -> Set<String> {
        ["path:" + relative.lowercased(), "id:" + stem(relative).lowercased()]
    }

    /// `relative` if nothing takes it, else `stem (source).ext`, then `stem (source 2).ext`…
    static func free(_ relative: String, after source: String, taken: Set<String>) -> String {
        func isFree(_ path: String) -> Bool { names(of: path).isDisjoint(with: taken) }
        if isFree(relative) { return relative }
        let ext = fileExtension(relative)
        let base = stem(relative)
        var n = 1
        while true {
            let label = n == 1 ? source : "\(source) \(n)"
            let candidate = "\(base) (\(label))" + (ext.isEmpty ? "" : ".\(ext)")
            if isFree(candidate) { return candidate }
            n += 1
        }
    }

    static func stem(_ relative: String) -> String {
        let name = relative.split(separator: "/").last.map(String.init) ?? relative
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return relative }
        return String(relative.dropLast(name.distance(from: dot, to: name.endIndex)))
    }

    static func fileExtension(_ relative: String) -> String {
        let name = relative.split(separator: "/").last.map(String.init) ?? relative
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...])
    }
}
