import Foundation

// DocumentDecoder: the pedal's document, as ljoss draws it (D17, O6).

/// The pedal's templates, read from pedal.project beside this checkout, as the pedal serves them.
/// Nil when that checkout isn't there, and the tests that need them say so and skip.
private let pedalTemplates: [BlockTemplate]? = {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let file = tests.appending(path: "../../pedal.project/devices/common/rootfs/usr/local/lib/pedald/templates.json")
    // The file pedald reads holds them as `blocks`; `GET /catalogue` serves them as `templates`.
    struct File: Decodable { var blocks: [BlockTemplate] }
    guard let data = try? Data(contentsOf: file),
          let read = try? PedalCoding.decoder.decode(File.self, from: data) else { return nil }
    return read.blocks
}()

private let defaultRigFile: URL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appending(path: "../../pedal.project/devices/common/rootfs/etc/pedal/default-rig.json")

private func json(_ text: String) -> JSONValue { JSONValue.parse(Data(text.utf8)) ?? .null }

private func document(_ document: EngineDocument) -> JSONValue {
    JSONValue.parse((try? document.jsonData()) ?? Data()) ?? .null
}

/// What a template-aware encoder writes (O7), added to what today's encoder writes: on every node of a
/// block, `meta.template` and `meta.slot`; on a lane's gain, `meta.kind`.
private func withMeta(_ doc: JSONValue, blocks: [UUID: String], lanes: Set<UUID>) -> JSONValue {
    guard case .object(var top) = doc, var chains = top["chains"]?.array else { return doc }
    for c in chains.indices {
        guard case .object(var chain) = chains[c], var nodes = chain["nodes"]?.array else { continue }
        for n in nodes.indices {
            guard case .object(var node) = nodes[n], let element = node["element"]?.string,
                  let id = UUID(uuidString: element), let nodeID = node["id"]?.string else { continue }
            if let component = blocks[id] {
                node["meta"] = .object(["template": .string(component),
                                        "slot": .string(String(nodeID.dropFirst(element.count + 1)))])
            } else if lanes.contains(id) {
                node["meta"] = .object(["kind": .string("lane_gain")])
            }
            nodes[n] = .object(node)
        }
        chain["nodes"] = .array(nodes)
        chains[c] = .object(chain)
    }
    top["chains"] = .array(chains)
    return .object(top)
}

func testDecoderReadsBackAnOldRigEncodedWithMeta() {
    guard let templates = pedalTemplates else { print("  skip  decoder: no pedal.project beside ljoss"); return }

    var amp = Block(componentID: "amp.cleanblack", values: ["bass": .number(7), "engine.model": .option("Fender/Twin")])
    amp.isEnabled = false
    let cab = Block(componentID: "cab.ir", values: ["level": .number(-3), "engine.ir": .option("Cabs/V30")])
    let cut = Block(componentID: "eq.lowcut", values: ["slope": .option("24 dB")])
    var wet = Lane(elements: [.block(cut)])
    wet.level = -6
    var dry = Lane()
    dry.isMuted = true
    var chain = SignalChain(name: "Guitar", source: .guitar,
                            elements: [.block(amp), .parallel(ParallelSection(lanes: [wet, dry])), .block(cab)])
    chain.output.values["level"] = .number(-2)
    let rig = Rig(name: "Twin", chains: [chain], createdAt: Date(), modifiedAt: Date())

    guard let encoded = DocumentEncoder.encode(rig).document else { check(false, "decoder: the rig encodes"); return }
    let doc = withMeta(document(encoded), blocks: [amp.id: amp.componentID, cab.id: cab.componentID, cut.id: cut.componentID],
                       lanes: [wet.id, dry.id])
    let decoded = DocumentDecoder.decode(doc, templates: templates)

    check(decoded.problem == nil, "decoder: an encoded rig has nothing it can't show (\(decoded.problem ?? ""))")
    let back = decoded.rig.chains.first
    check(back?.id == chain.id && back?.input.id == chain.input.id && back?.output.id == chain.output.id,
          "decoder: the chain and its endpoints keep their ids")
    check(back?.output.values["level"] == .number(-2), "decoder: the output level")
    guard let elements = back?.elements, elements.count == 3 else { check(false, "decoder: three elements"); return }
    check(elements[0] == .block(amp), "decoder: a template block comes back as it was, bypass and model included")
    check(elements[2] == .block(cab), "decoder: an IR block, its level and its file")
    guard case .parallel(let section) = elements[1] else { check(false, "decoder: a section"); return }
    check(section.lanes.map(\.id) == [wet.id, dry.id], "decoder: the lanes, in port order, keep their ids")
    check(section.lanes[0].elements == [.block(cut)], "decoder: an option control reads back as its option")
    check(abs(section.lanes[0].level - -6) < 1e-9 && !section.lanes[0].isMuted, "decoder: a lane's level")
    check(section.lanes[1].isMuted && section.lanes[1].elements.isEmpty, "decoder: a muted dry lane")
    check(decoded.titles[amp.id.uuidString] == "Black Panel Clean", "decoder: a block's title, for naming it")

    check(DocumentDecoder.decode(doc, templates: templates) == decoded, "decoder: the same document decodes the same")
}

func testDecoderShowsRawNodesAsEngineBlocks() {
    let templates = pedalTemplates ?? []
    // As rigpa makes them with no template, and as Bob.json on vip has them: one element, two nodes, no meta.
    let doc = json("""
    {"name": "Bob", "chains": [{"id": "8326DAFA-6C73-42C9-9628-5D30B3B854CE", "name": "Guitar",
      "nodes": [{"id": "in", "type": "nc.input", "element": "in"},
        {"id": "g1", "type": "nc.gain", "element": "g1", "gain_db": 24, "bypass": true},
        {"id": "E-nam", "type": "nc.nam", "element": "E", "model": "Orange/V30"},
        {"id": "E-tone", "type": "fx.amp.tonestack", "element": "E", "bass": 17.331},
        {"id": "T", "type": "fx.amp.tonestack", "element": "T", "bass": 17.331,
         "meta": {"template": "amp.cleanblack", "slot": "tone"}},
        {"id": "out", "type": "nc.output", "element": "out"}],
      "connections": [{"from": "in", "to": "g1"}, {"from": "g1", "to": "E-nam"}, {"from": "E-nam", "to": "E-tone"},
        {"from": "E-tone", "to": "T"}, {"from": "T", "to": "out"}]}]}
    """)
    let decoded = DocumentDecoder.decode(doc, templates: templates)
    check(decoded.problem == nil, "raw: nothing it can't show")
    let blocks = decoded.rig.chains.first?.elements.compactMap(\.asBlock) ?? []
    check(blocks.map(\.componentID) == ["engine:nc.gain", "engine:nc.nam+fx.amp.tonestack", "engine:fx.amp.tonestack"],
          "raw: blocks with no template, and one whose nodes don't fit its template, are engine blocks")
    check(blocks.first?.isEnabled == false && blocks.first?.values["gain_db"] == .number(24),
          "raw: an engine block's bypass and its parameters")
    check(blocks.dropFirst().first?.values["engine.model"] == .option("Orange/V30"), "raw: the model it names")
    check(Catalogue.resolve(blocks[1].componentID).name == "NAM + Tone Stack", "raw: named by its node types")
    check(decoded.titles["E"] == "NAM + Tone Stack", "raw: and titled so")
    check(decoded.origins[blocks[1].id] == "E" && decoded.origins[blocks[0].id] == "g1",
          "raw: an element that isn't a UUID keeps its own id")
}

func testDecoderReadsTheDefaultRig() {
    guard let data = try? Data(contentsOf: defaultRigFile), let doc = JSONValue.parse(data) else {
        print("  skip  decoder: no pedal.project beside ljoss"); return
    }
    let decoded = DocumentDecoder.decode(doc, templates: pedalTemplates ?? [])
    check(decoded.problem == nil, "default rig: a one-chain document with its graph at the top level")
    check(decoded.rig.chains.count == 1
          && decoded.rig.chains[0].elements.compactMap(\.asBlock).map(\.componentID) == ["engine:nc.nam", "engine:nc.cab.ir"],
          "default rig: its amp and its cab")
}

func testDecoderSaysWhatItCannotShow() {
    let branch = json("""
    {"name": "Y", "chains": [{"id": "c", "name": "Guitar", "nodes": [
      {"id": "in", "type": "nc.input"}, {"id": "a", "type": "nc.gain"}, {"id": "b", "type": "nc.gain"},
      {"id": "out", "type": "nc.output"}],
      "connections": [{"from": "in", "to": "a"}, {"from": "a", "to": "b"}, {"from": "a", "to": "out", "from_port": 1},
        {"from": "b", "to": "out"}]}]}
    """)
    let decoded = DocumentDecoder.decode(branch, templates: [])
    check(decoded.problem?.contains("only a split may branch") == true, "unshowable: a branch that isn't a split")

    let many = json("""
    {"name": "Many", "chains": [
      {"id": "1", "nodes": [{"id": "in", "type": "nc.input"}, {"id": "out", "type": "nc.output"}], "connections": [{"from": "in", "to": "out"}]},
      {"id": "2", "nodes": [{"id": "in", "type": "nc.input"}, {"id": "out", "type": "nc.output"}], "connections": [{"from": "in", "to": "out"}]},
      {"id": "3", "nodes": [{"id": "in", "type": "nc.input"}, {"id": "out", "type": "nc.output"}], "connections": [{"from": "in", "to": "out"}]}]}
    """)
    let three = DocumentDecoder.decode(many, templates: [])
    check(three.rig.chains.count == 2 && three.problem?.contains("3 chains") == true, "unshowable: more chains than a rig has")

    let tuner = json("""
    {"name": "T", "chains": [{"id": "c", "nodes": [{"id": "in", "type": "nc.input"},
      {"id": "tuner-0", "type": "nc.tuner", "element": "tuner", "meta": {"ephemeral": "tuner"}},
      {"id": "out", "type": "nc.output"}], "connections": [{"from": "in", "to": "tuner-0"}, {"from": "tuner-0", "to": "out"}]}]}
    """)
    let mounted = DocumentDecoder.decode(tuner, templates: [])
    check(mounted.problem == nil && mounted.rig.chains[0].elements.isEmpty, "decoder: a client's tuner node is passed through")
}

func testTemplateTransformsBothWays() {
    let decibels = TemplateTransform(kind: "knob_decibels", span: 12)
    check(abs((decibels.toEngine(.number(7))?.double ?? 0) - 4.8) < 1e-12
          && abs((decibels.fromEngine(.number(4.8))?.double ?? 0) - 7) < 1e-12,
          "transform: knob decibels")
    let attenuation = TemplateTransform(kind: "knob_attenuation", floor: -60)
    check(attenuation.toEngine(.number(10)) == .number(0) && attenuation.fromEngine(.number(-60)) == .number(0),
          "transform: knob attenuation")
    let option = TemplateTransform(kind: "option", map: ["12 dB": "12", "24 dB": "24"])
    check(option.toEngine(.string("24 dB")) == .string("24") && option.fromEngine(.number(24)) == .string("24 dB"),
          "transform: an option, from a string or a number")
    check(option.fromEngine(.string("36")) == nil, "transform: an option the map doesn't have")
}

func testChangesAreSaidAsRigpaSaysThem() {
    guard let templates = pedalTemplates else { print("  skip  change text: no pedal.project beside ljoss"); return }
    let doc = json("""
    {"name": "R", "chains": [{"id": "c", "nodes": [{"id": "in", "type": "nc.input"},
      {"id": "A-tone", "type": "fx.amp.tonestack", "element": "A", "bass": 0, "meta": {"template": "amp.cleanblack", "slot": "tone"}},
      {"id": "g", "type": "nc.gain", "element": "g", "gain_db": 0},
      {"id": "out", "type": "nc.output"}],
      "connections": [{"from": "in", "to": "A-tone"}, {"from": "A-tone", "to": "g"}, {"from": "g", "to": "out"}]}]}
    """)
    let titles = ["A": "Black Panel Clean", "g": "Gain"]
    let knob = EngineParamValue(chain: "c", node: "A-tone", param: "bass", value: .number(4.8),
                                origin: EngineOrigin(client: "rigpa"))
    check(ChangeText.describe(knob, in: doc, templates: templates, titles: titles) == "Rigpa: Black Panel Clean · Bass 7.0",
          "change text: a template knob, by its control's name and value")
    let raw = EngineParamValue(chain: "c", node: "g", param: "gain_db", value: .number(-3), origin: EngineOrigin(client: "rigpa"))
    check(ChangeText.describe(raw, in: doc, templates: templates, titles: titles) == "Rigpa: Gain · gain_db -3.0",
          "change text: an engine block's parameter as the engine names it")
    var mine = knob
    mine.origin.client = "ljoss"
    check(ChangeText.describe(mine, in: doc, templates: templates, titles: titles) == nil,
          "change text: this app's own, and pedald's, are not said")
    let bypass = ChangeText.describe(ops: [.object(["op": .string("bypass"), "element": .string("A"), "bypass": .bool(true)])],
                                     chain: "c", origin: EngineOrigin(client: "rigpa"), in: doc,
                                     templates: templates, titles: titles)
    check(bypass == "Rigpa → Black Panel Clean off", "change text: a bypass patch")
}

// MARK: - Encoding back (O7)

func testEncodingFromTheTemplatesRoundTrips() {
    guard let templates = pedalTemplates else { print("  skip  templates: no pedal.project beside ljoss"); return }
    ActiveBlocks.shared.install(templates: templates, schema: [])
    defer { ActiveBlocks.shared.clear() }

    check(Catalogue.offered.map(\.id) == templates.filter { !Templates.requiresModel($0) }.map(\.id),
          "templates: the palette is the pedal's blocks without the ones that need a NAM capture, in its order")
    let amp = Catalogue.resolve("amp.cleanblack")
    check(amp.params.map(\.id) == ["bass", "mid", "treble"],
          "templates: a block's knobs are its controls, and interface-only knobs are gone")
    check(Catalogue.offered.allSatisfy { $0.id != "amp.britplexi" }
          && BlockMappings.mapping(for: "amp.britplexi")?.fromTemplate == true,
          "templates: an amp the palette no longer offers still maps, so a rig holding one still edits")
    check(BlockMappings.mapping(for: "drive.green") == nil,
          "templates: a block the pedal doesn't offer has no mapping while it is active")

    // Every transform both ways, at the knob's grid points and at the engine's range.
    for template in templates {
        for control in template.controls where control.kind == "continuous" {
            let mapping = Templates.transform(control.transform)
            for knob in stride(from: control.min ?? 0, through: control.max ?? 10, by: max(((control.max ?? 10) - (control.min ?? 0)) / 10, 1e-9)) {
                guard case .value(let engine) = mapping.apply(.number(knob)),
                      let back = mapping.invert(engine)?.doubleValue else {
                    check(false, "templates: \(template.id).\(control.id) at \(knob) both ways"); continue
                }
                if abs(back - knob) > 1e-9 { check(false, "templates: \(template.id).\(control.id) at \(knob) comes back \(back)") }
                if let range = control.engineRange, range.count == 2, case .number(let n) = engine,
                   n < range[0] - 1e-9 || n > range[1] + 1e-9 {
                    check(false, "templates: \(template.id).\(control.id) at \(knob) is \(n), outside \(range)")
                }
            }
        }
    }
    check(true, "templates: every continuous control, both ways, at its grid points and inside the engine's range")

    var cut = Block(componentID: "eq.lowcut", values: ["slope": .option("24 dB")])
    cut.isEnabled = false
    let ampBlock = Block(componentID: "amp.cleanblack", values: ["bass": .number(7), "engine.model": .option("F/Twin")])
    let rig = Rig(name: "T", chains: [SignalChain(name: "Guitar", source: .guitar,
                                                  elements: [.block(ampBlock), .block(cut)])],
                  createdAt: Date(), modifiedAt: Date())
    guard let document = DocumentEncoder.encode(rig).document else { check(false, "templates: encodes"); return }
    let nodes = document.chains[0].nodes
    check(nodes.filter { $0.element == ampBlock.id.uuidString }.map { $0.meta["slot"]?.string } == ["nam", "tone"]
          && nodes.allSatisfy { $0.type.hasPrefix("nc.input") || $0.type.hasPrefix("nc.output") || $0.meta["template"] != nil },
          "encoder: every node of a template block says its template and slot")

    let decoded = DocumentDecoder.decode(document.json, templates: templates)
    check(decoded.rig.chains[0].elements == rig.chains[0].elements, "encoder: what it wrote decodes back to the rig")
    let again = DocumentEncoder.encode(decoded.rig, identity: decoded.identity).document
    check(again?.normalized == document.normalized, "encoder: and that encodes back to the same document, ids and all")

    // An edit to one knob is one ramp, not a new document.
    var moved = decoded.rig
    moved.mutateBlock(id: ampBlock.id) { $0.values["bass"] = .number(8) }
    let catalogue = EngineCatalogue(rampable: ["fx.amp.tonestack": ["bass", "mid", "treble"]], macros: ["fx.amp.tonestack"])
    if let after = DocumentEncoder.encode(moved, identity: decoded.identity).document,
       case .ramps(let edits) = EngineEdits.change(from: document, to: after, catalogue: catalogue) {
        check(edits.count == 1 && edits[0].param == "bass", "encoder: a knob moved on a decoded rig is one ramp")
    } else {
        check(false, "encoder: a knob moved on a decoded rig is one ramp")
    }
}

func testEncodingRigpasNodesRoundTrips() {
    // vip's Bob, as rigpa and an older ljoss left it: no meta, ids that aren't UUIDs, a node order of its own.
    let original = json("""
    {"name": "Bob", "chains": [{"id": "8326DAFA-6C73-42C9-9628-5D30B3B854CE", "name": "Guitar", "input_channel": 0, "output_channel": 0,
      "nodes": [{"id": "out", "type": "nc.output", "element": "out"}, {"id": "in", "type": "nc.input", "element": "in"},
        {"id": "g1", "type": "nc.gain", "element": "g1", "gain_db": 24, "bypass": true, "meta": {"note": "rigpa"}},
        {"id": "E-nam", "type": "nc.nam", "element": "E", "model": "Orange/V30"},
        {"id": "E-tone", "type": "fx.amp.tonestack", "element": "E", "bass": 17.331, "mid_freq": 800.69}],
      "connections": [{"from": "in", "to": "g1"}, {"from": "g1", "to": "E-nam"}, {"from": "E-nam", "to": "E-tone"},
        {"from": "E-tone", "to": "out"}]}]}
    """)
    let decoded = DocumentDecoder.decode(original, templates: pedalTemplates ?? [])
    let again = DocumentEncoder.encode(decoded.rig, identity: decoded.identity).document
    check(again?.normalized == EngineDocument(json: original)?.normalized,
          "encoder: rigpa's nodes encode back as they were, meta and ids kept")

    var off = decoded.rig
    if case .block(var gain) = off.chains[0].elements[0] {
        gain.isEnabled = true
        off.chains[0].elements[0] = .block(gain)
    }
    if let before = EngineDocument(json: original), let after = DocumentEncoder.encode(off, identity: decoded.identity).document,
       case .bypass(let edits) = EngineEdits.change(from: before, to: after, catalogue: EngineCatalogue(rampable: [:], macros: [])) {
        check(edits == [BypassEdit(chain: "8326DAFA-6C73-42C9-9628-5D30B3B854CE", node: "g1", bypass: false)],
              "encoder: switching an engine block on is one bypass op on its node")
    } else {
        check(false, "encoder: switching an engine block on is one bypass op on its node")
    }
}
