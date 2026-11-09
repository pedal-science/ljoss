import Foundation

// "Copy ljoss's rigs to this pedal…" (D17, O8), one rig at a time.
//
// A rig ljoss saved before it stopped owning rigs is made into a document the pedal can play: what the
// pedal can't play is taken out and said, each file the rig names is found on the pedal by its
// content (or uploaded first), and the rest is encoded with the pedal's templates, so every block says
// which template it is (`meta.template`). The rig is then created on the pedal with
// `POST /library/rigs {name, document}`. ljoss's old file is left exactly as it was.
//
// The planning is pure, so it compiles into the test runner; `PedalSession.migrate` does the uploads
// and the request.

enum RigMigration {

    /// One file a rig names, and where it is.
    struct Need: Hashable, Sendable, Identifiable {
        var kind: AssetKind
        /// What the rig says: a library id (the path without its extension).
        var reference: String
        /// ljoss's own copy, when it has one.
        var local: AssetEntry?
        /// The pedal's id for the same content, when it has it. Nil means it has to be uploaded.
        var pedalID: String?
        var id: String { "\(kind.rawValue)/\(reference)" }
    }

    struct Plan: Sendable {
        /// The rig as it will go: what the pedal can't play taken out.
        var rig: Rig
        /// What was taken out, and why, in words to show.
        var leftOut: [String] = []
        var needs: [Need] = []

        var uploads: [Need] { needs.filter { $0.pedalID == nil } }
    }

    /// Plan a rig against the pedal's blocks (`ActiveBlocks`) and files.
    static func plan(_ rig: Rig, local: [AssetEntry], pedal: [AssetKind: [PedalFileListing.File]]) -> Plan {
        var plan = Plan(rig: rig)
        var needs: [String: Need] = [:]

        func need(_ kind: AssetKind, _ reference: String) -> Need? {
            if let known = needs["\(kind.rawValue)/\(reference)"] { return known }
            let files = pedal[kind] ?? []
            let mine = local.first { $0.kind == kind && $0.libraryID == reference }
            var found = Need(kind: kind, reference: reference, local: mine)
            if let hash = mine?.sha256, let there = files.first(where: { $0.sha256 == hash }) {
                found.pedalID = there.id
            } else if mine == nil, files.contains(where: { $0.id == reference }) {
                // ljoss hasn't got it to compare, and the pedal has a file by that name: the rig was
                // made against this pedal's library, which is where its names came from.
                found.pedalID = reference
            } else if mine == nil {
                return nil
            }
            needs[found.id] = found
            return found
        }

        func keep(_ elements: [ChainElement], in chain: String) -> [ChainElement] {
            elements.compactMap { element in
                switch element {
                case .block(let block):
                    let spec = Catalogue.resolve(block.componentID)
                    guard let mapping = BlockMappings.mapping(for: block.componentID) else {
                        plan.leftOut.append("\(chain) · \(spec.name): this pedal has no such block")
                        return nil
                    }
                    for kind in mapping.requiredAssets {
                        guard case .option(let reference)? = block.values[kind.valueKey], !reference.isEmpty else {
                            plan.leftOut.append("\(chain) · \(spec.name): no \(kind.noun) was chosen")
                            return nil
                        }
                        guard need(kind, reference) != nil else {
                            plan.leftOut.append("\(chain) · \(spec.name): its \(kind.noun) ‘\(reference)’ is neither in ljoss's library nor on the pedal")
                            return nil
                        }
                    }
                    return .block(block)
                case .parallel(var section):
                    guard section.splitMode == .yCable else {
                        plan.leftOut.append("\(chain) · a \(section.splitMode.displayName) split and its lanes: this pedal splits Y only")
                        return nil
                    }
                    for index in section.lanes.indices {
                        if section.lanes[index].pan != 0 {
                            plan.leftOut.append("\(chain) · lane \(index + 1)'s pan: the engine is mono end to end")
                            section.lanes[index].pan = 0
                        }
                        section.lanes[index].elements = keep(section.lanes[index].elements, in: chain)
                    }
                    return .parallel(section)
                }
            }
        }

        for index in plan.rig.chains.indices {
            let chain = plan.rig.chains[index]
            plan.rig.chains[index].elements = keep(chain.elements, in: chain.name)
        }
        plan.needs = needs.values.sorted { $0.id < $1.id }
        return plan
    }

    /// The rig with each file reference changed to the pedal's id for it: `ids` is keyed by `Need.id`.
    static func rewrite(_ rig: Rig, ids: [String: String]) -> Rig {
        func rewrite(_ elements: [ChainElement]) -> [ChainElement] {
            elements.map { element in
                switch element {
                case .block(var block):
                    for kind in AssetKind.allCases {
                        if case .option(let reference)? = block.values[kind.valueKey],
                           let id = ids["\(kind.rawValue)/\(reference)"] {
                            block.values[kind.valueKey] = .option(id)
                        }
                    }
                    return .block(block)
                case .parallel(var section):
                    for index in section.lanes.indices {
                        section.lanes[index].elements = rewrite(section.lanes[index].elements)
                    }
                    return .parallel(section)
                }
            }
        }
        var copy = rig
        for index in copy.chains.indices { copy.chains[index].elements = rewrite(copy.chains[index].elements) }
        return copy
    }
}
