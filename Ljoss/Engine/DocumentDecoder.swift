import Foundation

// The pedal's document, as ljoss draws it (D17, O6).
//
// ljoss no longer owns a rig: it shows what the pedal is playing. This turns the engine's document —
// the one `rig.get` returns and every `rig.replaced`/`rig.patched` carries — back into the `Rig` tree
// the canvas draws, using the pedal's block templates (`GET /catalogue`) to name blocks and give them
// their 0–10 knobs again.
//
// The rules are rigpa's (`src/rig/RigDocument.cpp`, `Templates.cpp`), so the two apps read one
// document the same way:
//
// - The chain is walked from `nc.input` to `nc.output`. Consecutive nodes sharing an `element` are
//   one block. An `nc.split` opens a section that its `nc.mix` closes (the mix with the split's
//   element, else the first one reached along lane 0), lane i leaving the split's port i.
// - A block whose first node says `meta.template` is that template's block, if its nodes and values
//   fit it: the template's node types by slot, its fixed values, and every other parameter one of
//   its controls, inside the control's range. Anything else is an **engine block**, named by its node
//   types, with its parameters as they are. Nothing is guessed: a document ljoss wrote before
//   templates has no `meta.template`, and shows as engine blocks, as it does on rigpa.
// - A lane's own gain is the last node of a lane whose `meta.kind` is `lane_gain`, or, with no
//   template on it, an `nc.gain` whose id is its element plus `-gain` (ljoss's old encoding). An
//   output level is an `nc.gain` just before `nc.output` sharing its element.
// - A node a client mounted around its own view (`meta.ephemeral`, the tuner's) is passed through.
//
// Every id in the document is kept (`origins`): a UUID element keeps its UUID, and anything else is
// given one derived from it, so the same document always decodes to the same ids and an edit can
// name the node it came from (O7). A graph that can't be drawn this way — a branch that isn't a
// split, more chains than a rig has — is decoded as far as it goes and `problem` says why; such a rig
// is shown and never edited.
//
// Foundation only, so it compiles into the test runner.

// MARK: - Block templates

/// One block the pedal offers: pedald's `templates.json`, written from ljoss's own playable blocks
/// (`Tools/export-templates`), served by `GET /catalogue`.
struct BlockTemplate: Decodable, Sendable, Hashable, Identifiable {
    var id: String
    var name: String
    var subtitle: String?
    var category: String?
    var symbol: String?
    var sources: [String]?
    var nodes: [Node]
    var controls: [Control]

    struct Node: Decodable, Sendable, Hashable {
        var slot: String
        var type: String
        /// Parameters the block always sets to the same value.
        var fixed: [String: JSONValue] = [:]
        /// Parameters that name a file: the engine parameter, and `model` or `ir`.
        var assets: [String: String] = [:]
    }

    struct Control: Decodable, Sendable, Hashable {
        var id: String
        var name: String?
        /// `continuous`, `stepped`, `options` or `toggle`.
        var kind: String
        var min: Double?
        var max: Double?
        var options: [String]?
        var `default`: JSONValue?
        var slot: String
        var param: String
        var transform: TemplateTransform
        var unit: String?
        /// The engine's own bounds, when tighter than the knob's: a value outside is refused by name.
        var engineRange: [Double]?

        enum CodingKeys: String, CodingKey {
            case id, name, kind, min, max, options, `default`, slot, param, transform, unit
            case engineRange = "engine_range"
        }
    }

    func control(slot: String, param: String) -> Control? {
        controls.first { $0.slot == slot && $0.param == param }
    }
}

/// How a control's value becomes the engine's, and back: pedald's `catalogue.py` and rigpa's
/// `Templates::toEngine`/`fromEngine`, which this must agree with.
struct TemplateTransform: Decodable, Sendable, Hashable {
    var kind: String
    var span: Double?
    var top: Double?
    var floor: Double?
    var by: Double?
    var map: [String: String]?

    func toEngine(_ value: JSONValue) -> JSONValue? {
        switch kind {
        case "option":
            guard let picked = value.string, let engine = map?[picked] else { return nil }
            return .string(engine)
        default:
            guard let v = value.double else { return value.bool.map(JSONValue.bool) }
            switch kind {
            case "knob_decibels": return .number((v - 5) / 5 * (span ?? 0))
            case "knob_fraction": return .number(v / 10 * (top ?? 0))
            case "knob_attenuation": return .number((floor ?? 0) - v / 10 * (floor ?? 0))
            case "multiplied": return .number(v * (by ?? 1))
            default: return .number(v)
            }
        }
    }

    func fromEngine(_ value: JSONValue) -> JSONValue? {
        switch kind {
        case "option":
            let engine = value.string ?? value.double.map(TemplateTransform.plain)
            return map?.first { $0.value == engine }.map { .string($0.key) }
        default:
            guard let v = value.double else { return value.bool.map(JSONValue.bool) }
            switch kind {
            case "knob_decibels": return (span ?? 0) == 0 ? nil : .number(v / span! * 5 + 5)
            case "knob_fraction": return (top ?? 0) == 0 ? nil : .number(v / top! * 10)
            case "knob_attenuation": return (floor ?? 0) == 0 ? nil : .number((floor! - v) / floor! * 10)
            case "multiplied": return (by ?? 0) == 0 ? nil : .number(v / by!)
            default: return .number(v)
            }
        }
    }

    /// A number as the engine writes an option value: `12`, not `12.0`.
    static func plain(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}

// MARK: - The decoded document

struct DecodedRig: Sendable, Hashable {
    var rig: Rig
    /// Why the document can't be drawn as it is: shown, and the rig is never edited. Nil when it can.
    var problem: String?
    /// Every id the document gave what ljoss made of it, so an edit encodes back to the same document
    /// with only the edit changed (O7).
    var identity = DocumentIdentity()
    /// What each document element is called on screen: a template's name, or an engine block's
    /// types. Keyed by the document's `element`, for naming what a footswitch toggled.
    var titles: [String: String] = [:]

    /// The document's own id for each element ljoss made: the `element` of a block, section or lane,
    /// the `id` of a chain.
    var origins: [UUID: String] { identity.elements }
    /// The engine blocks' nodes as the document has them, by block.
    var engineNodes: [UUID: [JSONValue]] { identity.engineNodes }
}

/// The ids and the other things a document holds that a `Rig` has no place for: what `DocumentEncoder`
/// needs to write a decoded rig back as the same document (D17, O7). Without it every element would
/// be renamed and every node re-identified, and the pedal would see every edit as a new rig.
struct DocumentIdentity: Sendable, Hashable {
    /// The document's `element` (or chain `id`) for each id ljoss made.
    var elements: [UUID: String] = [:]
    /// The id of each node, by its element and its role in it: a block's slot, `split` and `mix` for
    /// a section, `gain` for a lane, `level` for an output, and "" for an input or output node.
    var nodeIDs: [String: [String: String]] = [:]
    /// Each node as the document had it, by `<chain id>/<node id>`, for what ljoss doesn't model (`meta`).
    var originals: [String: JSONValue] = [:]
    /// Each chain's id and channels.
    var chains: [UUID: Chain] = [:]
    /// The engine blocks' nodes, by block.
    var engineNodes: [UUID: [JSONValue]] = [:]

    struct Chain: Sendable, Hashable {
        var id: String
        var inputChannel: Int?
        var outputChannel: Int?
        var meta: JSONValue?
    }

    func element(_ id: UUID) -> String { elements[id] ?? id.uuidString }

    func nodeID(_ element: String, _ role: String) -> String? { nodeIDs[element]?[role] }

    func original(chain: String, node: String) -> JSONValue? { originals["\(chain)/\(node)"] }
}

enum DocumentDecoder {

    /// The component id an engine block gets: `engine:` and its node types, joined with `+`.
    static let enginePrefix = "engine:"

    static func decode(_ document: JSONValue, templates: [BlockTemplate]) -> DecodedRig {
        var state = State(templates: Dictionary(templates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
        let name = document["name"]?.string ?? "Untitled"
        // A one-chain document may put its graph at the top level (the engine's own `default-rig.json`).
        let chainsJSON = document["chains"]?.array ?? (document["nodes"] != nil ? [document] : [])

        var chains: [SignalChain] = []
        for (index, chainJSON) in chainsJSON.enumerated() {
            let chainName = chainJSON["name"]?.string ?? "Chain \(index + 1)"
            var chain = SignalChain(name: chainName, source: source(of: chainJSON, named: chainName))
            let chainID = chainJSON["id"]?.string ?? "chain-\(index)"
            chain.id = state.uuid(for: chainID, kind: "chain")
            state.identity.chains[chain.id] = DocumentIdentity.Chain(
                id: chainID, inputChannel: chainJSON["input_channel"]?.int,
                outputChannel: chainJSON["output_channel"]?.int, meta: chainJSON["meta"])
            do {
                try state.walk(chainJSON, id: chainID, into: &chain)
            } catch let failure as Failure {
                state.note("\(chainName): \(failure.why)")
            } catch {}
            chains.append(chain)
        }
        if chains.count > RigLayout.dual.chainCount {
            state.note("The rig has \(chains.count) chains, and ljoss shows \(RigLayout.dual.chainCount).")
            chains = Array(chains.prefix(RigLayout.dual.chainCount))
        }
        if chains.isEmpty {
            chains = [SignalChain(name: "Guitar", source: .guitar)]
        }

        let epoch = Date(timeIntervalSince1970: 0)
        let rig = Rig(id: state.uuid(for: name, kind: "rig"), name: name,
                      layout: chains.count > 1 ? .dual : .single,
                      chains: chains, createdAt: epoch, modifiedAt: epoch)
        return DecodedRig(rig: rig, problem: state.problems.isEmpty ? nil : state.problems.joined(separator: " "),
                          identity: state.identity, titles: state.titles)
    }

    /// Redraw a decoded lone `nc.nam` block as the library's gear block when the model it names
    /// belongs to one: the palette's block is the gear, and the pedal only stores its node.
    ///
    /// The block keeps its values and its element, so what comes back encodes to the same
    /// document; only what the canvas calls it, and the picker it shows, change.
    static func adoptingGear(_ decoded: DecodedRig,
                             gear: (String) -> (componentID: String, name: String)?) -> DecodedRig {
        let engineNAM = enginePrefix + "nc.nam"
        var rig = decoded.rig
        var titles = decoded.titles
        var changed = false
        for block in rig.allBlocks where block.componentID == engineNAM {
            guard let model = block.values[AssetValueKey.model]?.optionValue,
                  let found = gear(model) else { continue }
            rig.mutateBlock(id: block.id) { $0.componentID = found.componentID }
            if let element = decoded.origins[block.id] { titles[element] = found.name }
            changed = true
        }
        guard changed else { return decoded }
        var adopted = decoded
        adopted.rig = rig
        adopted.titles = titles
        return adopted
    }

    /// What a chain is for. The document's `meta.source` says, when a client wrote one; otherwise its
    /// name, as ljoss names chains.
    static func source(of chain: JSONValue, named name: String) -> SourceKind {
        if let said = chain["meta"]?["source"]?.string, let kind = SourceKind(rawValue: said) { return kind }
        let lower = name.lowercased()
        if lower.contains("voc") || lower.contains("mic") { return .vocal }
        if lower.contains("bass") { return .bass }
        return .guitar
    }

    // MARK: - Engine blocks

    /// What an engine block is called: its node types, shortened (`NAM + Tone Stack`).
    static func engineName(_ componentID: String) -> String {
        componentID.dropFirst(enginePrefix.count).split(separator: "+").map { typeName(String($0)) }
            .joined(separator: " + ")
    }

    static func typeName(_ type: String) -> String {
        switch type {
        case "nc.nam": return "NAM"
        case "nc.gain": return "Gain"
        case "fx.amp.tonestack": return "Tone Stack"
        case "fx.cab.ir", "nc.cab.ir": return "IR"
        case "fx.eq.bands": return "EQ"
        case "nc.eq.flow": return "Flow EQ"
        case "nc.tuner": return "Tuner"
        default:
            let last = type.split(separator: ".").last.map(String.init) ?? type
            return last.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func engineCategory(_ componentID: String) -> ComponentCategory {
        let types = componentID.dropFirst(enginePrefix.count).split(separator: "+").map(String.init)
        if types.contains("nc.nam") { return .amp }
        if types.contains(where: { $0.contains("cab") }) { return .cab }
        if types.contains(where: { $0.contains("eq") }) { return .eq }
        if types.contains(where: { $0.contains("delay") }) { return .delay }
        if types.contains(where: { $0.contains("reverb") }) { return .reverb }
        if types.contains(where: { $0.contains("drive") || $0.contains("dist") }) { return .drive }
        return .utility
    }

    // MARK: - Walking

    struct Failure: Error { var why: String }

    private struct Edge {
        var to: String
        var fromPort: Int
        var toPort: Int
    }

    private struct Group {
        var element: String
        var nodes: [JSONValue]
    }

    private static let reservedKeys: Set<String> = EngineNode.reservedKeys

    private struct State {
        let templates: [String: BlockTemplate]
        var identity = DocumentIdentity()
        var titles: [String: String] = [:]
        var problems: [String] = []

        // Per chain.
        var nodes: [String: JSONValue] = [:]
        var next: [String: [Edge]] = [:]
        var visited: Set<String> = []

        init(templates: [String: BlockTemplate]) { self.templates = templates }

        mutating func note(_ problem: String) { problems.append(problem) }

        /// The element's own UUID if it is one, else one derived from it, so a document always decodes
        /// to the same ids. `kind` keeps a lane and a block that share an element apart.
        mutating func uuid(for element: String, kind: String) -> UUID {
            let id = UUID(uuidString: element) ?? DocumentDecoder.derivedUUID("\(kind):\(element)")
            identity.elements[id] = element
            return id
        }

        mutating func record(_ node: String, element: String, role: String) {
            identity.nodeIDs[element, default: [:]][role] = node
        }

        mutating func walk(_ chain: JSONValue, id chainID: String, into out: inout SignalChain) throws {
            nodes = [:]
            next = [:]
            visited = []
            for node in chain["nodes"]?.array ?? [] {
                guard let id = node["id"]?.string else { throw Failure(why: "a node has no id") }
                nodes[id] = node
                identity.originals["\(chainID)/\(id)"] = node
            }
            for connection in chain["connections"]?.array ?? [] {
                guard let from = connection["from"]?.string, let to = connection["to"]?.string else { continue }
                next[from, default: []].append(Edge(to: to, fromPort: connection["from_port"]?.int ?? 0,
                                                    toPort: connection["to_port"]?.int ?? 0))
            }
            for key in next.keys { next[key]?.sort { $0.fromPort < $1.fromPort } }

            let inputs = nodes.values.filter { $0["type"]?.string == "nc.input" }
            let outputs = nodes.values.filter { $0["type"]?.string == "nc.output" }
            guard inputs.count == 1, let input = inputs.first, let inputID = input["id"]?.string else {
                throw Failure(why: "it has \(inputs.count) inputs, and ljoss draws a chain with one")
            }
            guard outputs.count == 1, let output = outputs.first, let outputID = output["id"]?.string else {
                throw Failure(why: "it has \(outputs.count) outputs, and ljoss draws a chain with one")
            }
            let inputElement = input["element"]?.string ?? inputID
            let outputElement = output["element"]?.string ?? outputID
            out.input.id = uuid(for: inputElement, kind: "input")
            out.output.id = uuid(for: outputElement, kind: "output")
            record(inputID, element: inputElement, role: "")
            record(outputID, element: outputElement, role: "")
            visited.insert(inputID)

            let outs = next[inputID] ?? []
            guard outs.count == 1 else { throw Failure(why: "its input leads to \(outs.count) nodes") }
            var groups = try series(from: outs[0].to, until: outputID)

            // The output's level: an nc.gain just before the output, sharing its element.
            if let last = groups.last, last.nodes.count == 1, let node = last.nodes.first,
               node["type"]?.string == "nc.gain", node["meta"]?["template"] == nil,
               let element = output["element"]?.string, last.element == element {
                if let db = node["gain_db"]?.double { out.output.values["level"] = .number(db) }
                if let id = node["id"]?.string { record(id, element: element, role: "level") }
                groups.removeLast()
            }
            out.elements = try elements(groups)
        }

        /// The series from `start` up to (not including) `stop`, grouped into blocks and sections.
        mutating func series(from start: String, until stop: String) throws -> [Group] {
            var groups: [Group] = []
            var current = start
            while current != stop {
                guard let node = nodes[current] else { throw Failure(why: "'\(current)' is not a node") }
                guard !visited.contains(current) else { throw Failure(why: "'\(current)' is reached twice") }
                visited.insert(current)
                let type = node["type"]?.string ?? ""
                let outs = next[current] ?? []

                if type == "nc.split" {
                    let (group, after) = try section(node, id: current, outs: outs)
                    groups.append(group)
                    current = after
                    continue
                }
                if type == "nc.input" || type == "nc.output" || type == "nc.mix" {
                    throw Failure(why: "'\(current)' (\(type)) is in the middle of the chain")
                }
                guard outs.count == 1 else {
                    throw Failure(why: "'\(current)' leads to \(outs.count) nodes, and only a split may branch")
                }
                if node["meta"]?["ephemeral"] != nil {
                    current = outs[0].to
                    continue
                }
                let element = node["element"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? current
                if let last = groups.indices.last, groups[last].element == element,
                   groups[last].nodes.first?["type"]?.string != "nc.split" {
                    groups[last].nodes.append(node)
                } else {
                    groups.append(Group(element: element, nodes: [node]))
                }
                current = outs[0].to
            }
            return groups
        }

        /// A split, its lanes and its mix. The group carries the split, a marker per lane and the mix
        /// as nodes, and the lanes' own groups are decoded straight away into `sections`.
        mutating func section(_ split: JSONValue, id: String, outs: [Edge]) throws -> (Group, String) {
            let element = split["element"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? id
            guard let mix = findMix(split, element: element, outs: outs) else {
                throw Failure(why: "the split '\(id)' has no mix")
            }
            if let extra = split.object?.keys.first(where: {
                !reservedKeys.contains($0) && $0 != "outputs" && $0 != "mode" }) {
                throw Failure(why: "its split has '\(extra)', and ljoss draws a plain split")
            }
            if let mode = split["mode"]?.string, mode != "parallel", mode != "y" {
                throw Failure(why: "its split is '\(mode)', and ljoss draws a plain split")
            }
            var lanes: [Lane] = []
            for (index, edge) in outs.enumerated() {
                var groups = edge.to == mix ? [] : try series(from: edge.to, until: mix)
                var lane = Lane()
                var laneElement = "\(element)#\(index)"
                if let last = groups.last, isLaneGain(last) {
                    let node = last.nodes[0]
                    laneElement = last.element
                    if let gainID = node["id"]?.string { record(gainID, element: laneElement, role: "gain") }
                    let gain = node["gain"]?.double ?? node["gain_db"].flatMap { $0.double.map { pow(10, $0 / 20) } } ?? 1
                    lane.isMuted = gain == 0
                    lane.invertPhase = gain < 0
                    if gain != 0 { lane.level = 20 * log10(abs(gain)) }
                    groups.removeLast()
                }
                lane.id = uuid(for: laneElement, kind: "lane")
                lane.elements = try elements(groups)
                lanes.append(lane)
            }
            visited.insert(mix)
            let after = next[mix] ?? []
            guard after.count == 1 else { throw Failure(why: "the mix '\(mix)' doesn't lead on to one node") }
            var section = ParallelSection(lanes: lanes)
            section.id = uuid(for: element, kind: "section")
            record(id, element: element, role: "split")
            record(mix, element: element, role: "mix")
            titles[element] = "Split"
            pendingSections[element] = section
            return (Group(element: element, nodes: [split]), after[0].to)
        }

        var pendingSections: [String: ParallelSection] = [:]

        func findMix(_ split: JSONValue, element: String, outs: [Edge]) -> String? {
            if let paired = nodes.first(where: { $0.value["type"]?.string == "nc.mix"
                                                 && $0.value["element"]?.string == element }) {
                return paired.key
            }
            var current = outs.first?.to
            var seen: Set<String> = []
            while let id = current, !seen.contains(id) {
                seen.insert(id)
                if nodes[id]?["type"]?.string == "nc.mix" { return id }
                current = next[id]?.first?.to
            }
            return nil
        }

        func isLaneGain(_ group: Group) -> Bool {
            guard group.nodes.count == 1, let node = group.nodes.first else { return false }
            if node["meta"]?["kind"]?.string == "lane_gain" { return true }
            if node["meta"]?["template"] != nil { return false }
            return node["type"]?.string == "nc.gain" && node["id"]?.string == group.element + "-gain"
        }

        mutating func elements(_ groups: [Group]) throws -> [ChainElement] {
            groups.map { group in
                if group.nodes.first?["type"]?.string == "nc.split",
                   let section = pendingSections.removeValue(forKey: group.element) {
                    return .parallel(section)
                }
                return .block(block(group))
            }
        }

        mutating func block(_ group: Group) -> Block {
            let id = uuid(for: group.element, kind: "block")
            let enabled = !group.nodes.allSatisfy { $0["bypass"]?.bool == true }
            if let name = group.nodes.first?["meta"]?["template"]?.string, let template = templates[name],
               let values = DocumentDecoder.values(of: group.nodes, element: group.element, as: template) {
                var block = Block(componentID: template.id, isEnabled: enabled, values: values)
                block.id = id
                titles[group.element] = template.name
                for (index, spec) in template.nodes.enumerated() {
                    let node = DocumentDecoder.node(for: spec, at: index, in: group.nodes, element: group.element)
                    if let nodeID = node["id"]?.string { record(nodeID, element: group.element, role: spec.slot) }
                }
                return block
            }
            let types = group.nodes.map { $0["type"]?.string ?? "?" }
            let componentID = DocumentDecoder.enginePrefix + types.joined(separator: "+")
            var block = Block(componentID: componentID, isEnabled: enabled,
                              values: DocumentDecoder.engineValues(group.nodes, element: group.element))
            block.id = id
            titles[group.element] = DocumentDecoder.engineName(componentID)
            identity.engineNodes[id] = group.nodes
            return block
        }
    }

    // MARK: - Values

    /// A node's slot in its block: `meta.slot`, else what follows the element in its id (ljoss's
    /// `<element>-<slot>`), else nil.
    static func slot(of node: JSONValue, element: String) -> String? {
        if let slot = node["meta"]?["slot"]?.string { return slot }
        if let id = node["id"]?.string, id.hasPrefix(element + "-") {
            return String(id.dropFirst(element.count + 1))
        }
        return nil
    }

    /// A template block's values, or nil when the nodes don't fit the template: a node missing or of
    /// another type, a fixed value changed, a parameter no control covers, or a value outside its
    /// control's range. Values at their default are left out, as a block ljoss made would have them.
    static func values(of nodes: [JSONValue], element: String, as template: BlockTemplate) -> [String: ParamValue]? {
        guard nodes.count == template.nodes.count else { return nil }
        var values: [String: ParamValue] = [:]
        for (index, spec) in template.nodes.enumerated() {
            let node = Self.node(for: spec, at: index, in: nodes, element: element)
            guard node["type"]?.string == spec.type, let fields = node.object else { return nil }
            for (key, value) in fields where !reservedKeys.contains(key) {
                if let fixed = spec.fixed[key] {
                    guard same(fixed, value) else { return nil }
                } else if let kind = spec.assets[key] {
                    guard let file = value.string else { return nil }
                    values["engine.\(kind)"] = .option(file)
                } else if let control = template.control(slot: spec.slot, param: key) {
                    guard let shown = control.transform.fromEngine(value),
                          let param = paramValue(shown, for: control) else { return nil }
                    if let fallback = control.default, same(fallback, shown) { continue }
                    values[control.id] = param
                } else {
                    return nil
                }
            }
        }
        return values
    }

    private static func paramValue(_ value: JSONValue, for control: BlockTemplate.Control) -> ParamValue? {
        switch control.kind {
        case "options":
            guard let picked = value.string, control.options?.contains(picked) ?? true else { return nil }
            return .option(picked)
        case "toggle":
            return value.bool.map(ParamValue.flag)
        default:
            guard var number = value.double else { return nil }
            let tolerance = 1e-6 * max(1, abs(control.max ?? 1), abs(control.min ?? 1))
            if let low = control.min {
                if number < low - tolerance { return nil }
                number = max(number, low)
            }
            if let high = control.max {
                if number > high + tolerance { return nil }
                number = min(number, high)
            }
            // A knob read back through a transform lands a hair off its grid (4.999999…): what the
            // canvas shows and what an edit sends again should be the value that was set.
            return .number((number * 1e6).rounded() / 1e6)
        }
    }

    /// The node a template's slot is: the one whose slot says so, else the one at its position.
    static func node(for spec: BlockTemplate.Node, at index: Int, in nodes: [JSONValue], element: String) -> JSONValue {
        nodes.first { slot(of: $0, element: element) == spec.slot } ?? nodes[min(index, nodes.count - 1)]
    }

    /// The parameters of an engine type that name a file: the schema's, when a pedal's is installed,
    /// and the ones every engine has.
    static func fileParams(_ type: String) -> [String: AssetKind] {
        var params = ActiveBlocks.shared.engineAssets(type)
        switch type {
        case "nc.nam": params["model"] = .model
        case "nc.cab.ir", "fx.cab.ir": params["ir"] = .ir
        default: break
        }
        return params
    }

    /// The key an engine block's parameter has in `Block.values`: the parameter's own id for a block
    /// of one node (so the schema's controls edit it), `<slot>.<param>` for one of several, and
    /// `engine.model`/`engine.ir` for a file, so the canvas names it and the picker chooses it.
    static func engineKey(_ param: String, type: String, slot: String, nodes: Int) -> String {
        if let kind = fileParams(type)[param] { return kind.valueKey }
        return nodes == 1 ? param : "\(slot).\(param)"
    }

    /// An engine block's parameters as values (`engineKey`).
    static func engineValues(_ nodes: [JSONValue], element: String) -> [String: ParamValue] {
        var values: [String: ParamValue] = [:]
        for node in nodes {
            let prefix = slot(of: node, element: element) ?? node["id"]?.string ?? "?"
            let type = node["type"]?.string ?? ""
            for (key, value) in node.object ?? [:] where !reservedKeys.contains(key) {
                let param: ParamValue? = switch value {
                case .number(let n): .number(n)
                case .string(let s): .option(s)
                case .bool(let b): .flag(b)
                default: nil
                }
                guard let param else { continue }
                values[engineKey(key, type: type, slot: prefix, nodes: nodes.count)] = param
            }
        }
        return values
    }

    private static func same(_ a: JSONValue, _ b: JSONValue) -> Bool {
        if let x = a.double, let y = b.double { return abs(x - y) < 1e-9 }
        if let x = a.string, let y = b.string { return x == y }
        if let x = a.double, let y = b.string { return TemplateTransform.plain(x) == y }
        if let x = a.string, let y = b.double { return x == TemplateTransform.plain(y) }
        return a == b
    }

    // MARK: - Stable ids

    /// A UUID made from a string, the same every time: two FNV-1a hashes, with the version and
    /// variant bits set as a name-based UUID's are.
    static func derivedUUID(_ name: String) -> UUID {
        func fnv(_ seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in name.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            return hash
        }
        let a = fnv(0xcbf29ce484222325), b = fnv(0x84222325cbf29ce4)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * UInt64(i)))
            bytes[i + 8] = UInt8(truncatingIfNeeded: b >> (8 * UInt64(i)))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

// MARK: - Saying what another app changed

enum ChangeText {

    /// Clients whose changes are said better elsewhere, or not at all: pedald's are footswitch and MIDI
    /// actions, which its own `action` events describe; the engine's are nobody's; and ljoss's own
    /// are this app's.
    static let quiet: Set<String> = ["", "pedald", "namchaind", PedalClient.clientName]

    /// "Rigpa: Black Panel Clean · Bass 7.0" for a value another app moved, as rigpa says it: the
    /// block's title, the control's name, and the knob's value through the template. Nil for a value
    /// from a quiet client, or one whose node the document doesn't have.
    static func describe(_ value: EngineParamValue, in document: JSONValue,
                         templates: [BlockTemplate], titles: [String: String]) -> String? {
        guard let client = value.origin.client, !quiet.contains(client), let nodeID = value.node,
              let node = node(nodeID, chain: value.chain, in: document) else { return nil }
        return describe(param: value.param, value: value.value, node: node, client: client,
                        templates: templates, titles: titles)
    }

    /// The same for a patch: its last `set_param`, or a bypass ("Rigpa → Drive off").
    static func describe(ops: [JSONValue], chain: String?, origin: EngineOrigin, in document: JSONValue,
                         templates: [BlockTemplate], titles: [String: String]) -> String? {
        guard let client = origin.client, !quiet.contains(client), let op = ops.last else { return nil }
        let who = client.capitalisedFirst
        let target = op["node"]?.string.flatMap { chainNode($0, chain: chain, in: document) }
        let element = op["element"]?.string ?? target?["element"]?.string
        if op["op"]?.string == "set_param", let param = op["param"]?.string, let value = op["value"],
           let node = target ?? element.flatMap({ firstNode(of: $0, in: document) }) {
            return describe(param: param, value: value, node: node, client: client, templates: templates, titles: titles)
        }
        // `{"op": "bypass"}` with no `bypass` field means on (namchain src/graph/patch.cpp).
        if op["op"]?.string == "bypass" {
            let bypass = op["bypass"]?.bool ?? true
            let title = element.flatMap { titles[$0] } ?? element ?? "a block"
            return "\(who) → \(title) \(bypass ? "off" : "on")"
        }
        return nil
    }

    private static func describe(param: String, value: JSONValue, node: JSONValue, client: String,
                                 templates: [BlockTemplate], titles: [String: String]) -> String {
        let who = client.capitalisedFirst
        let element = node["element"]?.string ?? ""
        let title = titles[element]
        var name = param
        var shown = value
        if let id = node["meta"]?["template"]?.string, let template = templates.first(where: { $0.id == id }),
           let slot = DocumentDecoder.slot(of: node, element: element),
           let control = template.control(slot: slot, param: param) {
            name = control.name ?? control.id
            shown = control.transform.fromEngine(value) ?? value
        }
        let text: String = switch shown {
        case .number(let n): String(format: "%.1f", n)
        case .string(let s): s
        case .bool(let b): b ? "on" : "off"
        default: "?"
        }
        return title.map { "\(who): \($0) · \(name) \(text)" } ?? "\(who): \(name) \(text)"
    }

    private static func node(_ id: String, chain: String, in document: JSONValue) -> JSONValue? {
        chainNode(id, chain: chain, in: document)
    }

    private static func chainNode(_ id: String, chain: String?, in document: JSONValue) -> JSONValue? {
        let chains = document["chains"]?.array ?? [document]
        for c in chains where chain == nil || c["id"]?.string == chain {
            if let node = c["nodes"]?.array?.first(where: { $0["id"]?.string == id }) { return node }
        }
        return nil
    }

    private static func firstNode(of element: String, in document: JSONValue) -> JSONValue? {
        for c in document["chains"]?.array ?? [document] {
            if let node = c["nodes"]?.array?.first(where: { $0["element"]?.string == element }) { return node }
        }
        return nil
    }
}
