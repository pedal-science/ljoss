import Foundation

// What pedald says, over HTTP and on its event stream (pedal.project docs/pedal-service.md: "The
// pedal's identity and its event stream", "Keeping the rig", "Files", "The catalogue").
//
// As with the engine's protocol, every field is optional and only what ljoss reads is declared: a
// pedald one step older or newer than this build degrades rather than fails to decode. Foundation
// only, so it compiles into the test runner.

// MARK: - Identity

/// `GET /pedal`.
struct PedalInfo: Decodable, Sendable, Hashable {
    var id: String
    var name: String
    var api: Int?
    var service: String?
    var engine: Engine?
    var http: HTTP?

    struct Engine: Decodable, Sendable, Hashable {
        var port: Int?
        var `protocol`: Int?
    }

    struct HTTP: Decodable, Sendable, Hashable {
        var port: Int?
    }
}

/// The `pedal` part of `hello`, and the `pedal` event.
struct PedalIdentity: Decodable, Sendable, Hashable {
    var id: String
    var name: String
    var api: Int?
}

// MARK: - What is playing

/// The `running` event, and `hello.running`. `performance` is the keys that differ from the stored
/// rig (footswitch and MIDI changes), which are shown and never saved.
struct PedalRunning: Decodable, Sendable, Hashable {
    var rig: String?
    var bank: Int?
    var position: Int?
    var bankSize: Int?
    var next: String?
    var bypass: Bool?
    var outputBypass: PedalOutputBypass?
    var effectHold: PedalEffectHold?
    var modified: Bool?
    var performance: [JSONValue]?
    var recovery: String?
    var loadID: String?
    var selectionPending: Bool?

    enum CodingKeys: String, CodingKey {
        case rig, bank, position, next, bypass, modified, performance, recovery
        case bankSize = "bank_size"
        case loadID = "load_id"
        case outputBypass = "output_bypass"
        case effectHold = "effect_hold"
        case selectionPending = "selection_pending"
    }
}

struct PedalEffectHold: Decodable, Sendable, Hashable {
    var element: String
    var held: Bool
    var loadID: String

    enum CodingKeys: String, CodingKey {
        case element, held
        case loadID = "load_id"
    }
}

struct PedalSelectionOffer: Decodable, Sendable, Hashable {
    let permit: String
    let loadID: String
    let bankRevision: String
    let ttlMs: Int

    enum CodingKeys: String, CodingKey {
        case permit
        case loadID = "load_id"
        case bankRevision = "bank_revision"
        case ttlMs = "ttl_ms"
    }
}

struct PedalOutputBypass: Decodable, Sendable, Hashable {
    let requested: Bool?
    let active: Bool?
    let renderRoute: String
    let engineRunID: String?
    let revision: Int?
    let resolvedRevision: Int?
    let permit: String?
    let expired: Bool?
    var held: Bool? = nil
    var latched: Bool? = nil

    var pending: Bool { revision != resolvedRevision }
    var available: Bool { active != nil && renderRoute != "unknown" && !pending }

    enum CodingKeys: String, CodingKey {
        case requested, active, revision, permit, expired, held, latched
        case renderRoute = "render_route"
        case engineRunID = "engine_run_id"
        case resolvedRevision = "resolved_revision"
    }
}

/// `GET /running`.
struct PedalRunningReply: Decodable, Sendable, Hashable {
    var rig: String?
    var inLibrary: Bool?
    var modified: Bool?
    var seq: Int?
    var undo: Int?
    var redo: Int?
    var loadID: String?
    var historyHead: String?
    var historyPending: Bool?

    enum CodingKeys: String, CodingKey {
        case rig, modified, seq, undo, redo
        case inLibrary = "in_library"
        case loadID = "load_id"
        case historyHead = "history_head"
        case historyPending = "history_pending"
    }
}

/// The `engine` event, and `hello.engine`: what pedald sees of the engine.
struct PedalEngineState: Decodable, Sendable, Hashable {
    var reachable: Bool?
    var state: String?
    var health: String?
    var mute: Bool?
    var `protocol`: Int?
}

/// The `bank` event, `hello.bank` and `GET /bank`: the banks in footswitch order, and which one is
/// selected.
struct PedalBanks: Decodable, Sendable, Hashable {
    var banks: [[String]] = []
    var bank: Int?
    var revision: String?
}

struct PedalHello: Decodable, Sendable, Hashable {
    var pedal: PedalIdentity?
    var running: PedalRunning?
    var engine: PedalEngineState?
    var bank: PedalBanks?
}

// MARK: - What caused a change

struct PedalCause: Decodable, Sendable, Hashable {
    /// `footswitch`, `midi`, `panel`, `service`, `http`, `app` or `unknown`.
    var source: String?
    var kind: String?
    var a: Int?
    var b: Int?
    /// pedald's own words for the trigger: "footswitch 2", "CC 81".
    var label: String?
    /// The app that asked, when one did (its `Pedal-Client` header).
    var client: String?
}

struct PedalActionResult: Decodable, Sendable, Hashable {
    var ok: Bool?
    var rig: String?
    var how: String?
    var reason: String?
    var code: String?
    var message: String?
    /// A block toggle's element and where it ended up.
    var element: String?
    var bypass: Bool?
    var requested: Bool?
}

/// The `action` event: a trigger with something mapped to it did something, or could not.
struct PedalAction: Decodable, Sendable, Hashable {
    var cause: PedalCause?
    /// The mapping's answer, as written in the map: `{"action": "load", "rig": …}`, `bypass`, `block`.
    var action: JSONValue?
    var result: PedalActionResult?

    /// What the action did, in the words the play line uses — the same ones rigpa uses ("Footswitch 2 →
    /// Clean", "Rigpa → bypass on"). `title(of:)` names a block by its element. Nil for an action
    /// with nothing to say.
    func describe(title: (String) -> String? = { _ in nil }) -> String? {
        var who = cause?.label ?? ""
        if cause?.source == "app" {
            who = cause?.client.flatMap { $0.isEmpty ? nil : $0 } ?? "an app"
        }
        who = who.capitalisedFirst

        let what = action?["action"]?.string
        let did: String
        if result?.ok == false {
            did = "nothing (\(result?.reason ?? result?.message ?? "refused"))"
        } else if what == "load" {
            guard let rig = result?.rig ?? action?["rig"]?.string else { return nil }
            did = rig
        } else if what == "bypass" {
            guard let target = action?["on"]?.bool ?? result?.requested else { return nil }
            did = target ? "requested dry bypass" : "requested rig output"
        } else if what == "block" {
            let element = result?.element ?? action?["element"]?.string ?? ""
            let name = title(element) ?? element
            did = result?.bypass == true ? "\(name) off" : "\(name) on"
        } else {
            return nil
        }
        return who.isEmpty ? did : "\(who) → \(did)"
    }
}

// MARK: - The library

/// `GET /library/rigs`.
struct PedalRigListing: Decodable, Sendable, Hashable {
    var rigs: [Entry] = []
    /// The rig the engine runs, by its file; null when it runs something not in the library.
    var running: String?

    struct Entry: Decodable, Sendable, Hashable, Identifiable {
        var name: String
        var modified: Double?
        var size: Int?
        var revision: String?
        var id: String { name }
    }
}

/// The `library` event.
struct PedalLibraryChange: Decodable, Sendable, Hashable {
    /// `rigs`, `models` or `irs`.
    var library: String?
    /// `put`, `rename` or `delete`.
    var change: String?
    var name: String?
    var to: String?
}

/// `GET /library/models` and `/library/irs`: the engine's scan, with each file's hash.
struct PedalFileListing: Decodable, Sendable, Hashable {
    var kind: String?
    var files: [File] = []

    struct File: Decodable, Sendable, Hashable, Identifiable {
        /// What a document names: the path under the root, without its extension.
        var id: String
        var relative: String?
        var size: Int?
        var sha256: String?
    }
}

/// The `saved` event: the running rig was written to its library entry.
struct PedalSaved: Decodable, Sendable, Hashable {
    var rig: String?
    var seq: Int?
    var loadID: String?

    enum CodingKeys: String, CodingKey {
        case rig, seq
        case loadID = "load_id"
    }
}

/// The `history` event: how far undo and redo can go for the running rig.
struct PedalHistoryState: Decodable, Sendable, Hashable {
    var rig: String?
    var undo: Int?
    var redo: Int?
    var loadID: String?
    var head: String?
    var pending: Bool?

    enum CodingKeys: String, CodingKey {
        case rig, undo, redo
        case loadID = "load_id"
        case head = "history_head"
        case pending = "history_pending"
    }
}

/// `GET /catalogue`: the blocks this pedal offers, and the ones its engine can't play.
struct PedalCatalogue: Decodable, Sendable, Hashable {
    var format: Int?
    /// False until the engine has been asked whether it can play them.
    var checked: Bool?
    var templates: [BlockTemplate] = []
    var refused: [Refused] = []

    struct Refused: Decodable, Sendable, Hashable {
        var id: String
        var name: String?
        var reason: String?
    }
}

// MARK: - Events

enum PedalEvent: Sendable, Hashable {
    case hello(PedalHello)
    /// Drop what is held; a `hello` follows.
    case resync
    case action(PedalAction)
    case running(PedalRunning)
    case engine(PedalEngineState)
    case bank(PedalBanks)
    case library(PedalLibraryChange)
    case pedal(PedalIdentity)
    case saved(PedalSaved)
    case history(PedalHistoryState)
    case selection(PedalSelectionOffer)
    /// An event this build doesn't know, kept by name so it can be logged.
    case other(String)

    /// One event off the stream. Nil when its data is not what its name says it should be.
    static func decode(_ event: SSEEvent) -> PedalEvent? {
        let data = Data(event.data.utf8)
        func read<T: Decodable>(_ type: T.Type) -> T? { try? PedalCoding.decoder.decode(type, from: data) }
        switch event.name {
        case "hello": return read(PedalHello.self).map(PedalEvent.hello)
        case "resync": return .resync
        case "action": return read(PedalAction.self).map(PedalEvent.action)
        case "running": return read(PedalRunning.self).map(PedalEvent.running)
        case "engine": return read(PedalEngineState.self).map(PedalEvent.engine)
        case "bank": return read(PedalBanks.self).map(PedalEvent.bank)
        case "library": return read(PedalLibraryChange.self).map(PedalEvent.library)
        case "pedal": return read(PedalIdentity.self).map(PedalEvent.pedal)
        case "saved": return read(PedalSaved.self).map(PedalEvent.saved)
        case "history": return read(PedalHistoryState.self).map(PedalEvent.history)
        case "selection": return read(PedalSelectionOffer.self).map(PedalEvent.selection)
        default: return .other(event.name)
        }
    }
}

/// A plain decoder, deliberately: a snake-case key strategy converts **dictionary** keys too, and
/// pedald's dictionaries hold engine parameter names (`gain_db`) and option values, which must arrive
/// exactly as written. The few snake-case fields are spelled in their types' `CodingKeys`.
enum PedalCoding {
    static let decoder = JSONDecoder()
}

extension String {
    /// The first letter upper case and the rest as it was: "footswitch 2" → "Footswitch 2", and an
    /// app's name "ljoss" → "Ljoss", as rigpa writes them.
    var capitalisedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
