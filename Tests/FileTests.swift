import Foundation

// Files between ljoss and a pedal, and ljoss's old rigs going to one (D17, O8).

private func file(_ relative: String, _ hash: String?, _ kind: AssetKind = .model) -> ComparedFile {
    ComparedFile(kind: kind, relative: relative, sha256: hash, size: 10)
}

func testFileComparison() {
    let local = [file("Fender/Twin.nam", "aa"), file("Marshall/JCM.nam", "bb"), file("Cabs/V30.wav", "cc", .ir),
                 file("Shared.nam", "dd"), file("Unhashed.nam", nil)]
    let pedal = [file("Other place/Twin copy.nam", "aa"), file("Marshall/JCM.nam", "zz"), file("Pedal only.nam", "ee"),
                 file("Shared.wav", "ff")]
    let result = FileComparison.compare(local: local, pedal: pedal, pedalName: "vip", computerName: "Rik's Mac")

    check(!result.toPedal.contains { $0.file.relative == "Fender/Twin.nam" },
          "files: identical content under another name counts as present")
    check(result.toPedal.first { $0.file.relative == "Marshall/JCM.nam" }?.destination == "Marshall/JCM (Rik's Mac).nam",
          "files: a path the pedal has with other content keeps both, the incoming one renamed after its source")
    check(result.toLjoss.first { $0.file.relative == "Marshall/JCM.nam" }?.destination == "Marshall/JCM (vip).nam",
          "files: …and the same the other way, named after the pedal")
    check(result.toPedal.first { $0.file.relative == "Cabs/V30.wav" }?.destination == "Cabs/V30.wav",
          "files: a file the other side lacks goes to the same path")
    check(result.toPedal.first { $0.file.relative == "Shared.nam" }?.destination == "Shared (Rik's Mac).nam",
          "files: an id the other side has under another extension is renamed too, since a rig names the id")
    check(result.toLjoss.map(\.file.relative) == ["Marshall/JCM.nam", "Pedal only.nam", "Shared.wav"],
          "files: everything the pedal has that ljoss hasn't is offered to ljoss")
    check(result.unhashed == 1 && !result.toPedal.contains { $0.file.relative == "Unhashed.nam" },
          "files: a file with no hash yet is counted, not compared")

    var taken = FileComparison.names(of: "A.nam").union(FileComparison.names(of: "A (vip).nam"))
    check(FileComparison.free("A.nam", after: "vip", taken: taken) == "A (vip 2).nam", "files: then (vip 2)")
    taken = FileComparison.names(of: "dir/x.wav")
    check(FileComparison.free("dir/x.wav", after: "vip", taken: taken) == "dir/x (vip).wav", "files: in its folder")
}

func testRigMigration() {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let path = tests.appending(path: "../../pedal.project/devices/common/rootfs/usr/local/lib/pedald/templates.json")
    struct File: Decodable { var blocks: [BlockTemplate] }
    guard let data = try? Data(contentsOf: path), let templates = try? PedalCoding.decoder.decode(File.self, from: data).blocks else {
        print("  skip  migration: no pedal.project beside ljoss"); return
    }
    ActiveBlocks.shared.install(templates: templates, schema: [])
    defer { ActiveBlocks.shared.clear() }

    let root = UUID()
    func entry(_ relative: String, _ kind: AssetKind, _ hash: String) -> AssetEntry {
        AssetEntry(rootID: root, relative: relative, kind: kind, name: relative, make: "", size: 1,
                   modified: Date(), addedAt: Date(), sha256: hash)
    }
    let local = [entry("Fender/Twin.nam", .model, "aa"), entry("Cabs/V30.wav", .ir, "cc")]
    let pedal: [AssetKind: [PedalFileListing.File]] = [
        .model: [PedalFileListing.File(id: "Amps/Twin Reverb", relative: "Amps/Twin Reverb.nam", size: 1, sha256: "aa")],
        .ir: [],
    ]

    let amp = Block(componentID: "amp.cleanblack", values: ["bass": .number(7), "engine.model": .option("Fender/Twin")])
    let cab = Block(componentID: "cab.ir", values: ["engine.ir": .option("Cabs/V30")])
    let drive = Block(componentID: "drive.green")
    let lost = Block(componentID: "amp.tweed", values: ["engine.model": .option("Nowhere/Gone")])
    var lane = Lane(elements: [.block(Block(componentID: "eq.lowcut"))])
    lane.pan = 0.5
    let ab = ParallelSection(lanes: [Lane(), Lane()], splitMode: .aB)
    let chain = SignalChain(name: "Guitar", source: .guitar,
                            elements: [.block(drive), .block(amp), .parallel(ParallelSection(lanes: [lane, Lane()])),
                                       .parallel(ab), .block(cab), .block(lost)])
    let rig = Rig(name: "Old", chains: [chain], createdAt: Date(), modifiedAt: Date())

    let plan = RigMigration.plan(rig, local: local, pedal: pedal)
    check(plan.rig.chains[0].elements.count == 3, "migration: what the pedal can't play is left out")
    check(plan.leftOut.count == 4
          && plan.leftOut.contains { $0.contains("no such block") }
          && plan.leftOut.contains { $0.contains("splits Y only") }
          && plan.leftOut.contains { $0.contains("pan") }
          && plan.leftOut.contains { $0.contains("‘Nowhere/Gone’") },
          "migration: …and each is said: an unplayable block, an A/B split, lane pan, a missing file")
    check(plan.needs.first { $0.kind == .model }?.pedalID == "Amps/Twin Reverb",
          "migration: a file the pedal has under another name is found by its content")
    check(plan.uploads.map(\.reference) == ["Cabs/V30"], "migration: a file the pedal lacks is to be uploaded")

    let ids = ["model/Fender/Twin": "Amps/Twin Reverb", "ir/Cabs/V30": "Cabs/V30"]
    let ready = RigMigration.rewrite(plan.rig, ids: ids)
    guard let document = DocumentEncoder.encode(ready).document else { check(false, "migration: encodes"); return }
    let nodes = document.chains[0].nodes
    check(nodes.contains { $0.params["model"] == .string("Amps/Twin Reverb") },
          "migration: the rig names the pedal's file")
    check(nodes.filter { $0.type != "nc.input" && $0.type != "nc.output" && $0.type != "nc.split" && $0.type != "nc.mix" && $0.type != "nc.gain" }
            .allSatisfy { $0.meta["template"] != nil },
          "migration: every block says its template")
}
