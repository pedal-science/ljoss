import Foundation

// The engine's event frames (namchain docs/daemon.md, "Events: what changed, and who changed it").
//
// A connection that has sent `engine.subscribe` is also sent frames it did not ask for: they have
// `event` and no `id`. ljoss subscribes so it shows what the pedal is playing as it changes,
// whoever changed it, rather than owning a document and sending it (D17).
//
// Frames are read with **no** key strategy (`JSONValue.parse`): a document's keys are engine
// parameter names, and the snake-case conversion `EngineCoding` uses for replies would rename them.
// Foundation only, so it compiles into the test runner.

/// Who caused a change: the connection, the client name it gave in `engine.hello`, and the request's
/// tag. `{connection: 0, client: "namchaind"}` is a change nobody asked for.
struct EngineOrigin: Hashable, Sendable {
    var connection: Int?
    var client: String?
    var tag: String?

    init(connection: Int? = nil, client: String? = nil, tag: String? = nil) {
        self.connection = connection
        self.client = client
        self.tag = tag
    }

    init(_ json: JSONValue?) {
        self.init(connection: json?["connection"]?.int, client: json?["client"]?.string,
                  tag: json?["tag"]?.string)
    }
}

/// One value a `rig.params` frame says moved.
struct EngineParamValue: Hashable, Sendable {
    var chain: String
    /// The document node it landed on; nil for runtime state that is not in the document.
    var node: String?
    var param: String
    var value: JSONValue
    var origin: EngineOrigin
    var seq: Int?
}

enum EngineEvent: Hashable, Sendable {
    /// The running document was replaced: `why` is `load`, `apply`, `switch`, `reload` or `startup`.
    case replaced(seq: Int?, why: String?, name: String?, document: JSONValue?, origin: EngineOrigin)
    /// A structural or bypass patch landed, and this is the document after it.
    case patched(seq: Int?, chain: String?, ops: [JSONValue], document: JSONValue?, origin: EngineOrigin)
    /// Ramped values moved, coalesced.
    case params([EngineParamValue])
    /// Something a status light binds to changed. Carries the frame, for the fields this build reads.
    case state(JSONValue)
    case mute(JSONValue)
    case assets
    /// This connection missed events: read `rig.get` and `engine.status` again.
    case resync
    case other(String)

    /// An event frame, or nil when the frame is a reply (it has an `id`) or isn't an event at all.
    static func parse(_ data: Data) -> EngineEvent? {
        guard let frame = JSONValue.parse(data), frame["id"]?.string == nil,
              let kind = frame["event"]?.string else { return nil }
        return parse(frame, kind: kind)
    }

    static func parse(_ frame: JSONValue, kind: String) -> EngineEvent {
        let seq = frame["seq"]?.int
        let origin = EngineOrigin(frame["origin"])
        switch kind {
        case "rig.replaced":
            return .replaced(seq: seq, why: frame["why"]?.string, name: frame["name"]?.string,
                             document: frame["document"], origin: origin)
        case "rig.patched":
            return .patched(seq: seq, chain: frame["chain"]?.string, ops: frame["ops"]?.array ?? [],
                            document: frame["document"], origin: origin)
        case "rig.params":
            let values = (frame["values"]?.array ?? []).compactMap { entry -> EngineParamValue? in
                guard let chain = entry["chain"]?.string, let param = entry["param"]?.string,
                      let value = entry["value"] else { return nil }
                return EngineParamValue(chain: chain, node: entry["node"]?.string, param: param,
                                        value: value, origin: EngineOrigin(entry["origin"]),
                                        seq: entry["seq"]?.int)
            }
            return .params(values)
        case "engine.state": return .state(frame)
        case "engine.mute": return .mute(frame)
        case "engine.assets": return .assets
        case "resync": return .resync
        default: return .other(kind)
        }
    }
}

// MARK: - Keeping a document current

extension JSONValue {
    /// The document with `values` written into the nodes they landed on. A value whose node isn't in
    /// the document (runtime state, or a node this copy doesn't have) changes nothing.
    func applying(_ values: [EngineParamValue]) -> JSONValue {
        guard case .object(var document) = self, var chains = document["chains"]?.array else { return self }
        for value in values {
            guard let node = value.node,
                  let c = chains.firstIndex(where: { $0["id"]?.string == value.chain }),
                  case .object(var chain) = chains[c], var nodes = chain["nodes"]?.array,
                  let n = nodes.firstIndex(where: { $0["id"]?.string == node }),
                  case .object(var fields) = nodes[n] else { continue }
            fields[value.param] = value.value
            nodes[n] = .object(fields)
            chain["nodes"] = .array(nodes)
            chains[c] = .object(chain)
        }
        document["chains"] = .array(chains)
        return .object(document)
    }
}

// MARK: - Requests

/// `engine.subscribe`. Subscribing again replaces the subscription, which is how a pedal that comes
/// on screen asks for parameter values too, and one that leaves stops.
struct SubscribeRequest: EngineRequest {
    var id: String = ""
    let method = "engine.subscribe"
    var events: [String]
    var minIntervalMs: Int?
    /// Off: a value this connection moved does not come back to it.
    var echo: Bool
    var documents: Bool

    enum CodingKeys: String, CodingKey {
        case id, method, events, echo, documents
        case minIntervalMs = "min_interval_ms"
    }
}
