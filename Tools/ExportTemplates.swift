import Foundation

// Writes the playable blocks as data: what `Tools/export-templates` runs.
//
// The pedal serves them from `pedal.project/devices/common/rootfs/usr/local/lib/pedald/templates.json`
// (`GET /catalogue`), so ljoss and rigpa offer the same blocks. That file is their one home from now
// on, and the format is written up in pedal.project's `docs/pedal-service.md`, "The catalogue".
//
// A control is a catalogue parameter that reaches the engine. A parameter named in `outOfBand` is
// interface-only and is left out, so nothing on the pedal has a knob that does nothing.

@main
struct ExportTemplates {

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("export-templates: \(message)\n".utf8))
        exit(1)
    }

    static func engineValue(_ value: EngineValue) -> Any {
        switch value {
        case .number(let n): n
        case .string(let s): s
        default: fail("a fixed value is neither a number nor a string: \(value)")
        }
    }

    static func transform(_ transform: ParamTransform) -> [String: Any] {
        switch transform {
        case .direct: ["kind": "direct"]
        case .knobDecibels(let span): ["kind": "knob_decibels", "span": span]
        case .knobFraction(let top): ["kind": "knob_fraction", "top": top]
        case .knobAttenuation(let floor): ["kind": "knob_attenuation", "floor": floor]
        case .multiplied(let factor): ["kind": "multiplied", "by": factor]
        case .option(let map): ["kind": "option", "map": map]
        }
    }

    /// One parameter and its route. The range is cut to what the engine takes when the knob's number
    /// is the engine's number, and an option the engine doesn't have isn't offered: a control on the
    /// pedal can't reach a value the pedal would refuse.
    static func control(_ spec: ParamSpec, in block: String, slot: String, route: ParamRoute) -> [String: Any] {
        var out: [String: Any] = [
            "id": spec.id, "name": spec.name, "slot": slot, "param": route.to,
            "transform": transform(route.transform),
            "unit": spec.unit ?? NSNull(),
            "engine_range": route.engineRange.map { [$0.lowerBound, $0.upperBound] } ?? NSNull(),
        ]
        func numeric(_ low: Double, _ high: Double) {
            var low = low, high = high
            if case .direct = route.transform, let range = route.engineRange {
                low = max(low, range.lowerBound)
                high = min(high, range.upperBound)
            }
            guard low < high, let value = spec.defaultValue.doubleValue else {
                fail("\(block).\(spec.id): nothing left of its range, or its default isn't a number")
            }
            out["min"] = low
            out["max"] = high
            out["default"] = min(max(value, low), high)
        }
        switch spec.kind {
        case .continuous(let low, let high):
            out["kind"] = "continuous"
            numeric(low, high)
        case .stepped(let low, let high, let step):
            out["kind"] = "stepped"
            out["step"] = step
            numeric(low, high)
        case .options(let options):
            guard case .option(let map) = route.transform, let picked = spec.defaultValue.optionValue else {
                fail("\(block).\(spec.id): a choice whose route isn't an option map")
            }
            let offered = options.filter { map[$0] != nil }
            guard let first = offered.first else { fail("\(block).\(spec.id): the engine has none of its options") }
            out["kind"] = "options"
            out["options"] = offered
            out["default"] = offered.contains(picked) ? picked : first
        case .toggle:
            fail("\(block).\(spec.id): a switch with a route; no transform carries one")
        }
        return out
    }

    static func block(_ spec: ComponentSpec, _ mapping: BlockMapping) -> [String: Any] {
        var controls: [[String: Any]] = []
        var routed: [String: String] = [:]
        for node in mapping.nodes {
            for (parameter, _) in node.routes { routed[parameter] = node.suffix }
        }
        for parameter in spec.params {
            guard let slot = routed.removeValue(forKey: parameter.id) else {
                if mapping.outOfBand[parameter.id] == nil {
                    fail("\(spec.id).\(parameter.id) neither reaches the engine nor says why")
                }
                continue
            }
            let node = mapping.nodes.first { $0.suffix == slot }!
            controls.append(control(parameter, in: spec.id, slot: slot, route: node.routes[parameter.id]!))
        }
        if let stray = routed.keys.sorted().first { fail("\(spec.id): a route from \(stray), which it doesn't have") }
        return [
            "id": spec.id, "name": spec.name, "subtitle": spec.subtitle,
            "category": spec.category.rawValue,
            "sources": spec.sources.map(\.rawValue).sorted(),
            "symbol": spec.symbol,
            "nodes": mapping.nodes.map { node -> [String: Any] in
                [
                    "slot": node.suffix, "type": node.type,
                    "fixed": node.fixed.mapValues(engineValue),
                    "assets": node.assets.mapValues(\.rawValue),
                ]
            },
            "controls": controls,
        ]
    }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else { fail("usage: export-templates <file>") }
        let blocks = Catalogue.allComponents.compactMap { spec in
            BlockMappings.mapping(for: spec.id).map { block(spec, $0) }
        }
        guard blocks.count == BlockMappings.mappedIDs.count else {
            fail("\(BlockMappings.mappedIDs.count) mappings and \(blocks.count) blocks: a mapping has no block")
        }
        let document: [String: Any] = ["format": 1, "blocks": blocks]
        let data = try JSONSerialization.data(withJSONObject: document,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
        print("\(blocks.count) blocks")
    }
}
