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
    check(blocks.first?.isEnabled == false && blocks.first?.values["g1.gain_db"] == .number(24),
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
