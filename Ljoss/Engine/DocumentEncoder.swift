import Foundation

// The rig tree, flattened into the graph namchain runs.
//
// The split of work is fixed by docs/ui-integration-plan.md §1.9 and must not drift:
// **this app flattens the topology, the engine lowers the blocks.** A parallel
// section becomes one `nc.split`, the lanes, and one `nc.mix`; a block becomes one or
// two engine nodes and the engine expands those into biquads and gains itself.
//
// The convention the engine's tests are written against:
//
//   a parallel section is one `nc.split` with `outputs = lane count`, one `nc.mix`
//   with `inputs = lane count`, lane i on port i, the parallel element id on both.
//
// No SwiftUI here: this file is in the source list of `Tests/run-model-tests.sh`.

// MARK: - Refusals

/// Why a rig cannot be sent, in words that name the thing to change.
///
/// Refusals are collected rather than thrown at the first one: a player who has to
/// pick a model for three amps should be told about all three at once.
struct EncodeRefusal: Hashable, Sendable {
    var chain: String
    var subject: String?
    var message: String

    var text: String {
        if let subject {
            "\(chain) · \(subject) \(message)"
        } else {
            "\(chain): \(message)"
        }
    }
}

struct EncodeResult: Sendable {
    /// Nil when anything was refused. A half-encodable rig is not a rig to send.
    var document: EngineDocument?
    var refusals: [EncodeRefusal]

    /// Chains the current layout does not draw. They are **sent anyway** — `layout`
    /// is a viewing preference and a layout tap must not silently change what is
    /// audible — and then muted with `engine.mute`, visibly.
    var hiddenChainIDs: [String]

    var isSendable: Bool { document != nil }
}

// MARK: - The encoder

enum DocumentEncoder {

    /// Where a signal currently is: a node id and one of its output ports.
    private struct Port {
        var node: String
        var index: Int
    }

    /// The node a client mounts around its own view (namchain docs/tuner.md).
    ///
    /// Not a block, and never in the `Rig`: the engine's `nc.tuner` outputs silence, so putting one
    /// after each chain's input is how a tuner mutes the rig while the player tunes. `tuner` here is
    /// the UI's state, not the rig's -- it reaches the wire and nothing else, so it is not drawn on
    /// the canvas, not saved in the library and not in any export.
    static let tunerNodeType = "nc.tuner"
    /// The marker in `meta` that says *this* node is a client's, not a hand-written one. The engine
    /// keeps `meta` verbatim and hands it back from `rig.get`.
    static let tunerMarker = "tuner"
    /// The element a mounted node carries, so a reader can tell where it came from.
    static let tunerElement = "tuner"
    /// The node's switch: 0 lets the input through, 1 (the engine's default) is silence.
    static let tunerMuteParam = "mute"

    /// `identity` is what the pedal's document said (`DocumentDecoder`): with it, what was decoded
    /// encodes back to that document exactly, ids, channels and `meta` included, and only an edit
    /// changes anything (D17, O7). Without it, ids are made from this app's UUIDs, as they always were.
    static func encode(_ rig: Rig, tuner: Bool = false, tunerMute: Bool = true,
                       identity: DocumentIdentity? = nil) -> EncodeResult {
        var refusals: [EncodeRefusal] = []
        var chains: [EngineChain] = []

        for (index, chain) in rig.chains.enumerated() {
            var context = Context(identity: identity, chain: identity?.chains[chain.id]?.id ?? chain.id.uuidString)
            chains.append(encode(chain, at: index, tuner: tuner, tunerMute: tunerMute,
                                 context: &context, refusals: &refusals))
        }

        let visible = rig.activeChains.map { $0.id }
        let hidden = rig.chains.filter { !visible.contains($0.id) }.map { identity?.chains[$0.id]?.id ?? $0.id.uuidString }

        return EncodeResult(
            document: refusals.isEmpty ? EngineDocument(name: rig.name, chains: chains) : nil,
            refusals: refusals,
            hiddenChainIDs: hidden)
    }

    // MARK: One chain

    /// What one chain's encoding needs to know about the document it came from.
    private struct Context {
        var identity: DocumentIdentity?
        var chain: String

        func element(_ id: UUID) -> String { identity?.element(id) ?? id.uuidString }

        func node(_ element: String, _ role: String, otherwise: String) -> String {
            identity?.nodeID(element, role) ?? otherwise
        }

        func original(_ node: String) -> JSONValue? { identity?.original(chain: chain, node: node) }

        /// The `meta` the document's node had, kept: ljoss writes `template` and `slot` into it and
        /// leaves the rest as another client wrote it.
        func meta(_ node: String) -> [String: JSONValue] { original(node)?["meta"]?.object ?? [:] }
    }

    private static func encode(_ chain: SignalChain,
                               at index: Int,
                               tuner: Bool,
                               tunerMute: Bool,
                               context: inout Context,
                               refusals: inout [EncodeRefusal]) -> EngineChain {
        var nodes: [EngineNode] = []
        var connections: [EngineConnection] = []

        let inElement = context.element(chain.input.id)
        let inID = context.node(inElement, "", otherwise: "in")
        nodes.append(EngineNode(id: inID, type: "nc.input", element: inElement, meta: context.meta(inID)))
        var here = Port(node: inID, index: 0)

        // The tuner, in the one place it belongs: immediately after the input, so everything the
        // input fed now hangs off a node whose output is silence. Everything below is emitted from
        // `here`, so this needs no special case for a parallel section or an empty chain. The id is
        // per chain (`in`/`out` are the only ids the app reuses) and the element is stable, so a
        // `rig.get` read back names one node.
        if tuner {
            let id = "tuner-\(index)"
            // The switch, only when it is open: the node's default is silence, so a muted tuner says
            // nothing and an open one has to say so (namchain docs/tuner.md, "The switch").
            nodes.append(EngineNode(id: id, type: tunerNodeType, element: tunerElement,
                                    params: tunerMute ? [:] : [tunerMuteParam: .number(0)],
                                    meta: ["ephemeral": .string(tunerMarker)]))
            connections.append(EngineConnection(from: inID, fromPort: 0, to: id))
            here = Port(node: id, index: 0)
        }

        here = emit(chain.elements,
                    from: here,
                    into: &nodes,
                    connections: &connections,
                    chain: chain.name,
                    context: context,
                    refusals: &refusals)

        let outElement = context.element(chain.output.id)

        // The output fader is a node, not a parameter on `nc.output`: the plan's
        // output *is* the buffer feeding `nc.output`, which another consumer may also
        // read, so a gain on that node would scale a shared buffer in place
        // (docs/ui-integration-plan.md §6, sub-decision 7).
        if let level = IOMapping.outputLevel(of: chain.output), level != 0 {
            let id = context.node(outElement, "level", otherwise: "\(outElement)-level")
            nodes.append(EngineNode(id: id, type: "nc.gain",
                                    element: outElement,
                                    params: ["gain_db": .number(level)], meta: context.meta(id)))
            connections.append(EngineConnection(from: here.node, fromPort: here.index, to: id))
            here = Port(node: id, index: 0)
        }

        let outID = context.node(outElement, "", otherwise: "out")
        nodes.append(EngineNode(id: outID, type: "nc.output", element: outElement, meta: context.meta(outID)))
        connections.append(EngineConnection(from: here.node, fromPort: here.index, to: outID))

        // One chain per device channel, by position, unless the pedal's document said otherwise. A
        // chain naming a channel the device does not have is refused by the daemon, naming the
        // chain; the app pre-flights that against `engine.status` before it sends.
        let said = context.identity?.chains[chain.id]
        return EngineChain(id: context.chain,
                           name: chain.name,
                           inputChannel: said?.inputChannel ?? index,
                           outputChannel: said?.outputChannel ?? index,
                           nodes: nodes,
                           connections: connections)
    }

    // MARK: A series of elements

    private static func emit(_ elements: [ChainElement],
                             from source: Port,
                             into nodes: inout [EngineNode],
                             connections: inout [EngineConnection],
                             chain: String,
                             context: Context,
                             refusals: inout [EncodeRefusal]) -> Port {
        var here = source
        for element in elements {
            switch element {
            case .block(let block):
                here = emit(block, from: here, into: &nodes, connections: &connections,
                            chain: chain, context: context, refusals: &refusals)
            case .parallel(let section):
                here = emit(section, from: here, into: &nodes, connections: &connections,
                            chain: chain, context: context, refusals: &refusals)
            }
        }
        return here
    }

    // MARK: One block

    private static func emit(_ block: Block,
                             from source: Port,
                             into nodes: inout [EngineNode],
                             connections: inout [EngineConnection],
                             chain: String,
                             context: Context,
                             refusals: inout [EncodeRefusal]) -> Port {
        let spec = Catalogue.resolve(block.componentID)
        let element = context.element(block.id)

        if block.componentID.hasPrefix(DocumentDecoder.enginePrefix) {
            return emitEngineBlock(block, element: element, from: source, into: &nodes,
                                   connections: &connections, chain: chain, context: context, refusals: &refusals)
        }

        guard let mapping = BlockMappings.mapping(for: block.componentID) else {
            refusals.append(EncodeRefusal(
                chain: chain, subject: spec.name,
                message: "has no engine equivalent on this device"))
            // The signal passes straight through, so the rest of the graph still
            // builds and the rest of its problems are still reported.
            return source
        }

        var here = source
        for template in mapping.nodes {
            let id = context.node(element, template.suffix, otherwise: "\(element)-\(template.suffix)")
            let original = context.original(id)
            var params = template.fixed

            for (engineParam, asset) in template.assets {
                guard case .option(let identifier)? = block.values[asset.valueKey],
                      !identifier.isEmpty else {
                    refusals.append(EncodeRefusal(
                        chain: chain, subject: spec.name,
                        message: "needs an \(asset.noun) chosen from the device's library"))
                    continue
                }
                params[engineParam] = .string(identifier)
            }

            for (sourceParam, route) in template.routes {
                // A control at its default that the pedal's node never had stays off it: what was
                // decoded encodes back to the same document.
                if block.values[sourceParam] == nil, let original, original[route.to] == nil { continue }
                guard let stored = effectiveValue(sourceParam, of: block, spec: spec) else { continue }
                switch route.transform.apply(stored) {
                case .refused(let why):
                    refusals.append(EncodeRefusal(
                        chain: chain, subject: "\(spec.name) · \(label(sourceParam, in: spec))",
                        message: why))
                case .value(let value):
                    if case .number(let n) = value, let range = route.engineRange, !range.contains(n) {
                        refusals.append(EncodeRefusal(
                            chain: chain, subject: "\(spec.name) · \(label(sourceParam, in: spec))",
                            message: "is \(trimmed(n)), and the engine takes "
                                   + "\(trimmed(range.lowerBound)) to \(trimmed(range.upperBound))"))
                        continue
                    }
                    params[route.to] = same(value, as: original?[route.to])
                }
            }

            var meta = context.meta(id)
            if mapping.fromTemplate {
                meta["template"] = .string(block.componentID)
                meta["slot"] = .string(template.suffix)
            }
            nodes.append(EngineNode(id: id, type: template.type,
                                    element: element,
                                    // A bypassed node keeps running and passes its dry
                                    // input, so its state stays warm: dimmed, not off.
                                    bypass: !block.isEnabled,
                                    params: params, meta: meta))
            connections.append(EngineConnection(from: here.node, fromPort: here.index, to: id))
            here = Port(node: id, index: 0)
        }
        return here
    }

    // MARK: One parallel section

    private static func emit(_ section: ParallelSection,
                             from source: Port,
                             into nodes: inout [EngineNode],
                             connections: inout [EngineConnection],
                             chain: String,
                             context: Context,
                             refusals: inout [EncodeRefusal]) -> Port {
        // Only a Y split is routing. A/B is two mixer gains, a crossover is a
        // Linkwitz-Riley, and a dynamic split reads a detector — all DSP the engine
        // has not built, so they are refused by name rather than quietly flattened
        // into a Y, which would look like it worked.
        guard section.splitMode == .yCable else {
            refusals.append(EncodeRefusal(
                chain: chain, subject: "a \(section.splitMode.displayName) split",
                message: "is not built on this device; only a Y split is"))
            return source
        }

        let element = context.element(section.id)
        let splitID = context.node(element, "split", otherwise: "\(element)-split")
        let mixID = context.node(element, "mix", otherwise: "\(element)-mix")
        let lanes = section.lanes.count

        nodes.append(EngineNode(id: splitID, type: "nc.split", element: element,
                                params: ["outputs": .number(Double(lanes))], meta: context.meta(splitID)))
        connections.append(EngineConnection(from: source.node, fromPort: source.index, to: splitID))

        let mix = EngineNode(id: mixID, type: "nc.mix", element: element,
                             params: ["inputs": .number(Double(lanes))], meta: context.meta(mixID))

        for (index, lane) in section.lanes.enumerated() {
            // An empty lane is the dry path — this app's wet/dry split — so it is
            // wired straight from the split to the mixer. It is *not* left
            // unconnected: an unconnected mixer input is bound to silence, which is a
            // different thing and not what the canvas is showing.
            var here = emit(lane.elements,
                            from: Port(node: splitID, index: index),
                            into: &nodes, connections: &connections,
                            chain: chain, context: context, refusals: &refusals)

            if let gain = laneGain(lane) {
                let laneElement = context.element(lane.id)
                let id = context.node(laneElement, "gain", otherwise: "\(laneElement)-gain")
                var meta = context.meta(id)
                // Said, for a reader that hasn't ljoss's naming rule (pedal-service.md, "The catalogue").
                if context.identity != nil { meta["kind"] = .string("lane_gain") }
                nodes.append(EngineNode(id: id, type: "nc.gain",
                                        element: laneElement,
                                        params: ["gain": same(.number(gain), as: context.original(id)?["gain"])],
                                        meta: meta))
                connections.append(EngineConnection(from: here.node, fromPort: here.index, to: id))
                here = Port(node: id, index: 0)
            }

            connections.append(EngineConnection(from: here.node, fromPort: here.index,
                                                to: mixID, toPort: index))
        }

        // Appended after the lanes so the graph reads in signal order in a dump.
        nodes.append(mix)
        return Port(node: mixID, index: 0)
    }

    /// A lane's level, mute and polarity as one linear gain.
    ///
    /// The mixer's per-port level, mute and polarity are **runtime** state and a
    /// document cannot set them (docs/schema.md), so the lane carries a `nc.gain` of
    /// its own instead. Linear rather than dB because polarity needs the sign, and
    /// the engine's linear `gain` reaches down to -8.
    ///
    /// `pan` is not here: the engine declares one channel per port and refuses more.
    private static func laneGain(_ lane: Lane) -> Double? {
        guard lane.level != 0 || lane.isMuted || lane.invertPhase else { return nil }
        let magnitude = lane.isMuted ? 0 : pow(10, lane.level / 20)
        return lane.invertPhase ? -magnitude : magnitude
    }

    // MARK: Engine blocks

    /// A block the pedal's document has that no template describes, or one made from an engine type in
    /// the palette: its nodes as they are, with the block's values and bypass written over them.
    private static func emitEngineBlock(_ block: Block,
                                        element: String,
                                        from source: Port,
                                        into nodes: inout [EngineNode],
                                        connections: inout [EngineConnection],
                                        chain: String,
                                        context: Context,
                                        refusals: inout [EncodeRefusal]) -> Port {
        let spec = Catalogue.resolve(block.componentID)
        var made: [EngineNode] = []

        if let originals = context.identity?.engineNodes[block.id], !originals.isEmpty {
            for json in originals {
                guard let id = json["id"]?.string, let type = json["type"]?.string else { continue }
                let slot = DocumentDecoder.slot(of: json, element: element) ?? id
                var params: [String: EngineValue] = [:]
                for (key, value) in json.object ?? [:] where !EngineNode.reservedKeys.contains(key) {
                    let named = DocumentDecoder.engineKey(key, type: type, slot: slot, nodes: originals.count)
                    if let changed = block.values[named].flatMap(engineValue) {
                        params[key] = same(changed, as: value)
                    } else if let kept = Templates.engineValue(value) {
                        params[key] = kept
                    }
                }
                // A value set on this block that the node didn't have: a control left at its default
                // on a node the palette made, then moved.
                if originals.count == 1 {
                    for (key, value) in block.values where !key.hasPrefix("engine.") && params[key] == nil {
                        if let engine = engineValue(value) { params[key] = engine }
                    }
                }
                made.append(EngineNode(id: id, type: type, element: element, bypass: !block.isEnabled,
                                       params: params, meta: json["meta"]?.object ?? [:]))
            }
        } else {
            let type = String(block.componentID.dropFirst(DocumentDecoder.enginePrefix.count))
            guard !type.contains("+") else {
                refusals.append(EncodeRefusal(chain: chain, subject: spec.name,
                                              message: "is several engine nodes this app can't make again"))
                return source
            }
            var params: [String: EngineValue] = [:]
            for (key, value) in block.values where !key.hasPrefix("engine.") {
                if let engine = engineValue(value) { params[key] = engine }
            }
            for (param, kind) in DocumentDecoder.fileParams(type) {
                guard case .option(let file)? = block.values[kind.valueKey], !file.isEmpty else {
                    refusals.append(EncodeRefusal(chain: chain, subject: spec.name,
                                                  message: "needs an \(kind.noun) chosen from the device's library"))
                    continue
                }
                params[param] = .string(file)
            }
            made.append(EngineNode(id: element, type: type, element: element, bypass: !block.isEnabled, params: params))
        }

        var here = source
        for node in made {
            nodes.append(node)
            connections.append(EngineConnection(from: here.node, fromPort: here.index, to: node.id))
            here = Port(node: node.id, index: 0)
        }
        return here
    }

    private static func engineValue(_ value: ParamValue) -> EngineValue? {
        switch value {
        case .number(let n): .number(n)
        case .option(let s): .string(s)
        case .flag(let b): .flag(b)
        }
    }

    /// The document's own value when the new one is the same number to within rounding: a knob read
    /// back through its transform (4.8 → 7 → 4.800000000000001) must not count as a change.
    private static func same(_ value: EngineValue, as original: JSONValue?) -> EngineValue {
        guard case .number(let new) = value, let old = original?.double,
              abs(new - old) <= 1e-9 * max(1, abs(old)) else { return value }
        return .number(old)
    }

    // MARK: Reading a block's values

    /// A block stores only what the user changed, so an absent value falls back to
    /// the catalogue's default — the *effective* value is what the engine must be
    /// told about, not just the overrides.
    private static func effectiveValue(_ id: String, of block: Block, spec: ComponentSpec) -> ParamValue? {
        block.values[id] ?? spec.params.first { $0.id == id }?.defaultValue
    }

    private static func label(_ id: String, in spec: ComponentSpec) -> String {
        spec.params.first { $0.id == id }?.name ?? id
    }

    private static func trimmed(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%g", value)
    }
}

// MARK: - The fixed endpoints

/// What the chain endpoints send, and what they deliberately do not.
///
/// Phantom power, a pad, an input impedance and an output destination are **hardware**
/// (decision 7): they are remembered in the document and labelled as out-of-band, and
/// never sent as engine parameters. A knob that looks live and is not is the failure
/// this whole integration is written to avoid.
enum IOMapping {

    static let inputOutOfBand: [String: String] = [
        "source": "which socket the signal arrives on is set on the device",
        "gain": "a preamp gain is analogue and lives on the interface, not in the graph",
        "impedance": "input impedance is a property of the socket",
        "pad": "a pad is analogue, ahead of the converter",
        "phantom": "phantom power is the interface's to supply",
        "lowcut": "the preamp's high-pass is analogue; use a Low Cut block for a digital one",
    ]

    static let outputOutOfBand: [String: String] = [
        "destination": "where the output goes is the device's routing, not the rig's",
        "pan": "the engine is mono end to end and declares one channel per port",
        "mono": "there is nothing to sum: the engine is mono end to end",
    ]

    /// The one output parameter that does reach the engine, as a `nc.gain`.
    static func outputLevel(of output: IONode) -> Double? {
        guard let value = output.values["level"] ?? Catalogue.outputParams.first(where: { $0.id == "level" })?.defaultValue,
              let level = value.doubleValue else { return nil }
        return (-60...24).contains(level) ? level : nil
    }
}
