import Foundation

// The palette's NAM blocks, built from the user's own library (D17: a rig names a file on the
// pedal, so only models the pedal has are offered).
//
// ljoss's own catalogue has eleven invented amps whose model is chosen from the device's whole
// library. The library itself says what the captures are — `metadata.gear_make`,
// `gear_model`, `gear_type` and `tone_type` — so the palette shows one block per **piece of
// gear** instead: every capture of the same make and model sits behind one block named after
// it, and the block's editor chooses which capture is in use.
//
// The gear fields live in the local `.nam` files, not on the pedal, so the local library is
// where a group comes from; the pedal's listing is what says which of those files it can play.
// A local file is matched to a pedal id by content (`sha256`, how Compare Files matches), and
// by path id when the file has not been hashed yet.
//
// Foundation only: this is in the model tests' source list.

/// One capture of a piece of gear: the id a document names on the pedal, and what to call it.
struct NamGearModel: Hashable, Sendable, Identifiable {
    var id: String
    var name: String
}

/// One palette block: every capture of one make and model.
struct NamGearGroup: Hashable, Sendable, Identifiable {
    /// The palette's component id, `nam.<make>-<model>`.
    var id: String
    /// What the block is called: `gear_make` and `gear_model`, or the capture's own name when
    /// the file declared neither.
    var name: String
    var subtitle: String
    var category: ComponentCategory
    var symbol: String
    /// Sorted by name. Never empty.
    var models: [NamGearModel]
}

enum NamGear {

    /// One block per make and model among the local library's models that the pedal has.
    ///
    /// A model the file gives no `gear_make`/`gear_model` for is a block of its own, named
    /// after the capture: grouping by nothing would put unrelated amps together.
    static func groups(entries: [AssetEntry], pedalModels: [PedalFileListing.File]) -> [NamGearGroup] {
        struct Bucket {
            var make: String
            var model: String
            var name: String
            /// What the captures of this gear say they are, in library order. One gear can be
            /// captured both as a pedal and through a rig, so the category is decided over all
            /// of them rather than by whichever file came first.
            var gearTypes: [String?] = []
            var toneTypes: [String?] = []
            var models: [NamGearModel]
        }

        let matched = matchedModels(entries: entries, pedalModels: pedalModels)

        var buckets: [String: Bucket] = [:]
        var order: [String] = []

        for (entry, pedal) in matched {
            let make = entry.make.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = (entry.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = model.isEmpty
                ? "capture:\(entry.id)"
                : "gear:\(fold(make))|\(fold(model))"
            let name = model.isEmpty ? entry.name : displayName(make: make, model: model)

            if buckets[key] == nil {
                buckets[key] = Bucket(make: make, model: model, name: name, models: [])
                order.append(key)
            }
            buckets[key]?.gearTypes.append(nonEmpty(entry.gearType))
            buckets[key]?.toneTypes.append(nonEmpty(entry.toneType))

            // The same capture can reach the pedal under two local names (a copy with the same
            // content): one model in the drop-down, not two entries for one id.
            if !(buckets[key]?.models.contains { $0.id == pedal } ?? false) {
                buckets[key]?.models.append(NamGearModel(id: pedal, name: entry.name))
            }
        }

        var seen = Set<String>()
        return order.compactMap { key -> NamGearGroup? in
            guard let bucket = buckets[key], !bucket.models.isEmpty else { return nil }
            let captured = Array(zip(bucket.gearTypes, bucket.toneTypes))
            let category = category(captures: captured)
            return NamGearGroup(
                id: uniqueID(make: bucket.make, model: bucket.model, name: bucket.name, seen: &seen),
                name: bucket.name,
                subtitle: subtitle(gearTypes: bucket.gearTypes),
                category: category,
                symbol: symbol(for: category),
                models: bucket.models.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) })
        }
        .sorted { lhs, rhs in
            let a = ComponentCategory.allCases.firstIndex(of: lhs.category) ?? .max
            let b = ComponentCategory.allCases.firstIndex(of: rhs.category) ?? .max
            return a == b ? lhs.name.lowercased() < rhs.name.lowercased() : a < b
        }
    }

    /// The local models the pedal has, with the pedal's id for each.
    ///
    /// Content decides first, as it does for Compare Files; an entry that has not been hashed
    /// yet falls back to its path id, which is what a document names when both sides have the
    /// file at the same place.
    static func matchedModels(entries: [AssetEntry],
                              pedalModels: [PedalFileListing.File]) -> [(AssetEntry, String)] {
        var byHash: [String: String] = [:]
        var byID: [String: String] = [:]
        for file in pedalModels {
            if let hash = file.sha256, !hash.isEmpty { byHash[hash] = file.id }
            byID[file.id] = file.id
        }

        var matched: [(AssetEntry, String)] = []
        var used = Set<String>()
        for entry in entries where entry.isModel {
            if entry.architecture == NAMSniff.irArchitecture { continue }
            let pedal: String?
            if let hash = entry.sha256, let id = byHash[hash] {
                pedal = id
            } else if let id = byID[entry.libraryID] {
                pedal = id
            } else {
                pedal = nil
            }
            guard let pedal, used.insert(pedal).inserted else { continue }
            matched.append((entry, pedal))
        }
        return matched
    }

    private static let ampFamilies: Set<String> = ["amp", "amp_cab", "ampcab", "full-rig", "fullrig"]
    private static let compressorTones: Set<String> = ["compressor", "comp"]
    private static let modulationTones: Set<String> = ["chorus", "modulation", "vibrato", "flanger", "phaser", "tremolo"]
    private static let driveTones: Set<String> = ["overdrive", "distortion", "fuzz", "drive"]

    /// The palette category one gear's captures belong in.
    ///
    /// A pedal capture outranks a full-rig one: the same overdrive captured through an amp is
    /// still the pedal, and a pedal's `tone_type` (compressor, chorus) is what separates it from
    /// a drive. With no pedal among them, an amp, an amp + cab or a full rig is an Amp. A capture
    /// that declares neither is treated as an Amp, which is what a NAM library mostly is.
    static func category(captures: [(gearType: String?, toneType: String?)]) -> ComponentCategory {
        let pedalTones = captures.filter { fold($0.gearType ?? "") == "pedal" }.map(\.toneType)
        if !pedalTones.isEmpty {
            if pedalTones.contains(where: { compressorTones.contains(fold($0 ?? "")) }) { return .dynamics }
            if pedalTones.contains(where: { modulationTones.contains(fold($0 ?? "")) }) { return .modulation }
            return .drive
        }
        if captures.contains(where: { ampFamilies.contains(fold($0.gearType ?? "")) }) { return .amp }
        return category(gearType: captures.first?.gearType ?? nil, toneType: captures.first?.toneType ?? nil)
    }

    /// One capture's category, for a group with no pedal and no amp family to decide it.
    static func category(gearType: String?, toneType: String?) -> ComponentCategory {
        let type = fold(gearType ?? "")
        let tone = fold(toneType ?? "")
        if type == "pedal" {
            if compressorTones.contains(tone) { return .dynamics }
            if modulationTones.contains(tone) { return .modulation }
            return .drive
        }
        if ampFamilies.contains(type) { return .amp }
        // Nothing says what it is: the tone can still say (a compressor is not an amp).
        if compressorTones.contains(tone) { return .dynamics }
        if modulationTones.contains(tone) { return .modulation }
        if driveTones.contains(tone) { return .drive }
        return .amp
    }

    // MARK: - Names

    /// `gear_make` and `gear_model`, without repeating a make the model already carries:
    /// "Diamond Compressor", not "Diamond Compressor Diamond Compressor".
    static func displayName(make: String, model: String) -> String {
        let make = make.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !make.isEmpty else { return model }
        guard !model.isEmpty else { return make }
        if fold(model) == fold(make) || fold(model).hasPrefix(fold(make) + " ") { return model }
        return "\(make) \(model)"
    }

    /// A stable, readable palette id from the gear's name.
    static func componentID(make: String, model: String, name: String) -> String {
        let slug = slug(model.isEmpty ? name : "\(make) \(model)")
        return "nam." + (slug.isEmpty ? "gear" : slug)
    }

    private static func uniqueID(make: String, model: String, name: String, seen: inout Set<String>) -> String {
        let base = componentID(make: make, model: model, name: name)
        var id = base
        var n = 2
        while !seen.insert(id).inserted {
            id = "\(base)-\(n)"
            n += 1
        }
        return id
    }

    private static func slug(_ text: String) -> String {
        var out = ""
        for character in fold(text) {
            if character.isLetter || character.isNumber {
                out.append(character)
            } else if !out.hasSuffix("-") {
                out.append("-")
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func fold(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private static func subtitle(gearTypes: [String?]) -> String {
        if gearTypes.contains(where: { fold($0 ?? "") == "pedal" }) { return "NAM · pedal" }
        switch fold(gearTypes.compactMap({ $0 }).first ?? "") {
        case "amp": return "NAM · amp"
        case "amp_cab", "ampcab": return "NAM · amp + cab"
        case "full-rig", "fullrig": return "NAM · full rig"
        default: return "NAM"
        }
    }

    private static func symbol(for category: ComponentCategory) -> String {
        switch category {
        case .amp: return "amplifier"
        case .drive: return "flame"
        case .dynamics: return "waveform.path.ecg"
        case .modulation: return "water.waves"
        case .cab: return "hifispeaker.2"
        case .eq: return "slider.vertical.3"
        case .delay: return "timer"
        case .reverb: return "aqi.medium"
        case .pitch: return "tuningfork"
        case .filter: return "camera.filters"
        case .vocal: return "music.mic"
        case .utility: return "wrench.and.screwdriver"
        }
    }
}
