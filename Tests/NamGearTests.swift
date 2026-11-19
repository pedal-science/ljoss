import Foundation

// NAM gear blocks: the palette built from the user's library (Catalogue/NamGear.swift).

private func modelEntry(
    _ id: String,
    name: String,
    make: String,
    model: String?,
    gearType: String? = nil,
    toneType: String? = nil,
    hash: String? = nil,
    architecture: String = "WaveNet",
    root: UUID = UUID()
) -> AssetEntry {
    AssetEntry(rootID: root, relative: "\(id).nam", kind: .model,
               name: name, make: make, model: model, gearType: gearType, toneType: toneType,
               architecture: architecture, sampleRate: 48000, channels: nil, frames: nil,
               size: 1, modified: Date(timeIntervalSince1970: 1),
               addedAt: Date(timeIntervalSince1970: 1), sha256: hash)
}

private func pedalFile(_ id: String, hash: String? = nil) -> PedalFileListing.File {
    PedalFileListing.File(id: id, relative: id + ".nam", size: 1, sha256: hash)
}

func testNamGearGroupsTheLibrary() {
    print("NAM gear: the palette's blocks")

    let entries = [
        modelEntry("a", name: "Comp 3", make: "Diamond Compressor", model: "Diamond Compressor",
                   gearType: "pedal", toneType: "compressor", hash: "h1"),
        modelEntry("b", name: "Comp 9", make: "Diamond Compressor", model: "Diamond Compressor",
                   gearType: "pedal", toneType: "compressor", hash: "h2"),
        modelEntry("c", name: "ORNG-V30-421", make: "Orange", model: "Orange Rockerverb mk3",
                   gearType: "amp_cab", toneType: "crunch", hash: "h3"),
        modelEntry("d", name: "SLO Lead", make: "Soldano", model: "SLO Pedal",
                   gearType: "pedal", toneType: "crunch", hash: "h4"),
        modelEntry("e", name: "Deluxe Reverb", make: "Unknown", model: nil, hash: "h5"),
    ]
    let pedal = [
        pedalFile("Diamond/Comp 3", hash: "h1"),
        pedalFile("Diamond/Comp 9", hash: "h2"),
        pedalFile("Orange/ORNG-V30-421", hash: "h3"),
        pedalFile("Soldano/SLO Lead", hash: "h4"),
        pedalFile("000 Unsorted/Deluxe Reverb", hash: "h5"),
    ]

    let groups = NamGear.groups(entries: entries, pedalModels: pedal)
    check(groups.count == 4, "gear: one block per make and model, four here")
    let diamond = groups.first { $0.name == "Diamond Compressor" }
    check(diamond?.models.map(\.id) == ["Diamond/Comp 3", "Diamond/Comp 9"],
          "gear: the same gear's captures are one block, sorted by capture name")
    check(diamond?.category == .dynamics, "gear: a compressor pedal is a dynamics block")
    check(groups.first { $0.name == "Orange Rockerverb mk3" }?.category == .amp,
          "gear: an amp_cab capture is an amp block")
    check(groups.first { $0.name == "Soldano SLO Pedal" }?.category == .drive,
          "gear: a crunch pedal is a drive block")
    let bare = groups.first { $0.name == "Deluxe Reverb" }
    check(bare?.models.map(\.id) == ["000 Unsorted/Deluxe Reverb"] && bare?.category == .amp,
          "gear: a capture with no make or model is a block of its own, named after the capture")

    check(NamGear.displayName(make: "Diamond Compressor", model: "Diamond Compressor") == "Diamond Compressor"
          && NamGear.displayName(make: "Orange", model: "Orange Rockerverb mk3") == "Orange Rockerverb mk3"
          && NamGear.displayName(make: "Soldano", model: "SLO Pedal") == "Soldano SLO Pedal"
          && NamGear.displayName(make: "", model: "Deluxe Reverb") == "Deluxe Reverb",
          "gear: a name doesn't say the make twice")

    check(NamGear.category(captures: [(gearType: "full-rig", toneType: "black metal"),
                                      (gearType: "pedal", toneType: "rock")]) == .drive,
          "gear: a pedal captured through a rig is still the pedal, so it is a drive")
    check(NamGear.category(captures: [(gearType: "pedal", toneType: "compressor"),
                                      (gearType: "full-rig", toneType: "tube")]) == .dynamics,
          "gear: and a compressor pedal is dynamics whatever else it was captured through")
    check(NamGear.category(gearType: "amp", toneType: nil) == .amp
          && NamGear.category(gearType: "amp_cab", toneType: "T3K-Null") == .amp
          && NamGear.category(gearType: "full-rig", toneType: "bass") == .amp
          && NamGear.category(gearType: "pedal", toneType: "chorus") == .modulation
          && NamGear.category(gearType: "pedal", toneType: "overdrive") == .drive
          && NamGear.category(gearType: nil, toneType: nil) == .amp,
          "gear: gear_type and tone_type choose the category")
}

func testNamGearOnlyOffersWhatThePedalHas() {
    print("NAM gear: only the pedal's captures")

    let entries = [
        modelEntry("a", name: "Same", make: "Fender", model: "Twin", hash: "same"),
        modelEntry("b", name: "Moved", make: "Marshall", model: "JCM", hash: "moved"),
        modelEntry("Unhashed", name: "Unhashed", make: "Vox", model: "AC30"),
        modelEntry("d", name: "Missing", make: "Hiwatt", model: "DR", hash: "missing"),
    ]
    let pedal = [
        // Same content under another path: matched by hash.
        pedalFile("pedal/same", hash: "same"),
        // The local file was uploaded under its own id and has no hash yet: matched by id.
        pedalFile("Unhashed", hash: nil),
        // "Missing" is not on the pedal at all.
    ]

    let matched = NamGear.matchedModels(entries: entries, pedalModels: pedal)
    check(matched.map(\.1) == ["pedal/same", "Unhashed"],
          "gear: a local model is offered when the pedal has it, by content or by path")

    let groups = NamGear.groups(entries: entries, pedalModels: pedal)
    check(groups.flatMap(\.models).allSatisfy { ["pedal/same", "Unhashed"].contains($0.id) },
          "gear: a model the pedal lacks makes no block")
}

func testNamGearBlocksAreThePalette() {
    print("NAM gear: the blocks, their picker and their mapping")

    let group = NamGearGroup(
        id: "nam.orange-orange-rockerverb-mk3",
        name: "Orange Rockerverb mk3",
        subtitle: "NAM · amp + cab",
        category: .amp,
        symbol: "amplifier",
        models: [NamGearModel(id: "Orange/a", name: "ORNG A"),
                 NamGearModel(id: "Orange/b", name: "ORNG B")])

    let amp = BlockTemplate(
        id: "amp.cleanblack", name: "Black Panel Clean", subtitle: nil, category: "amp",
        symbol: nil, sources: ["guitar"],
        nodes: [BlockTemplate.Node(slot: "nam", type: "nc.nam", assets: ["model": "model"])],
        controls: [])
    let gain = BlockTemplate(
        id: "util.gain", name: "Gain", subtitle: nil, category: "utility",
        symbol: nil, sources: ["guitar", "bass"],
        nodes: [BlockTemplate.Node(slot: "gain", type: "nc.gain")],
        controls: [])

    ActiveBlocks.shared.install(templates: [amp, gain], schema: [], gear: [group])
    defer { ActiveBlocks.shared.clear() }

    let offered = Catalogue.offered.map(\.id)
    check(offered.first == group.id && offered.contains("util.gain") && !offered.contains("amp.cleanblack"),
          "gear: the palette is the gear block and the blocks that don't need a model")
    check(Catalogue.resolve(group.id).name == "Orange Rockerverb mk3"
          && Catalogue.resolve(group.id).gearModels == ["Orange/a", "Orange/b"],
          "gear: the block is named after the gear and knows its captures")
    check(BlockMappings.mapping(for: group.id)?.requiredAssets == [.model]
          && BlockMappings.mapping(for: "amp.cleanblack")?.fromTemplate == true,
          "gear: the gear block needs one model; an old amp template still maps")
    check(ActiveBlocks.shared.gearComponentID(forModel: "Orange/b") == group.id,
          "gear: a decoded model finds the block it belongs to")

    let block = Block(componentID: group.id)
    check(block.values[AssetValueKey.model] == .option("Orange/a"),
          "gear: a new block starts on its first capture")
    ActiveBlocks.shared.clear()
}

func testNamGearBlocksRoundTrip() {
    print("NAM gear: a gear block's node and back")

    let group = NamGearGroup(
        id: "nam.orange-orange-rockerverb-mk3",
        name: "Orange Rockerverb mk3",
        subtitle: "NAM · amp + cab",
        category: .amp,
        symbol: "amplifier",
        models: [NamGearModel(id: "Orange/a", name: "ORNG A"),
                 NamGearModel(id: "Orange/b", name: "ORNG B")])
    ActiveBlocks.shared.install(templates: [], schema: [], gear: [group])
    defer { ActiveBlocks.shared.clear() }

    let block = Block(componentID: group.id)
    let rig = Rig(name: "G", chains: [SignalChain(name: "Guitar", source: .guitar,
                                                  elements: [.block(block)])],
                  createdAt: Date(), modifiedAt: Date())
    guard let document = DocumentEncoder.encode(rig).document else {
        check(false, "gear: encodes"); return
    }
    let nam = document.chains[0].nodes.first { $0.type == "nc.nam" }
    check(nam?.params["model"] == .string("Orange/a") && nam?.meta["template"] == nil,
          "gear: the block is one nc.nam node naming the chosen capture, with no template meta")

    let decoded = DocumentDecoder.decode(document.json, templates: [])
    check(decoded.rig.allBlocks.first?.componentID == DocumentDecoder.enginePrefix + "nc.nam",
          "gear: the pedal's document alone decodes as a bare NAM node")

    let adopted = DocumentDecoder.adoptingGear(decoded) { model in
        model == "Orange/a" ? (group.id, group.name) : nil
    }
    check(adopted.rig.allBlocks.first?.componentID == group.id
          && adopted.rig.allBlocks.first?.values[AssetValueKey.model] == .option("Orange/a"),
          "gear: the model it names makes it the gear's block again, with the capture kept")
    check(adopted.titles.values.contains("Orange Rockerverb mk3"),
          "gear: what a footswitch did is said with the gear's name")

    let again = DocumentEncoder.encode(adopted.rig, identity: adopted.identity).document
    check(again?.normalized == document.normalized,
          "gear: and it encodes back to the same document, ids and all")
}
