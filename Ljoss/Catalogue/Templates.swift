import Foundation

// The pedal's blocks, as ljoss's palette, inspector and encoder see them (D17, O7).
//
// A pedal serves its block templates (`GET /catalogue`): the 27 of ljoss's own blocks the engine can
// play, written out by `Tools/export-templates`, with their names and 0–10 knobs. While a pedal is
// being edited every template becomes a `ComponentSpec` and a `BlockMapping`, so a rig that already
// holds one still opens and still edits. The palette offers only the ones that don't need a NAM
// capture: the eleven invented amps and the engine's own `nc.nam` type are left out, because the
// palette's NAM blocks are the user's own gear, one per make and model (`NamGear`). The engine's
// other palette types are offered as engine blocks with the schema's parameters when they need no
// capture either.
//
// `ActiveBlocks` holds the set the selected pedal offers. `Catalogue` and `BlockMappings` look there
// first, so the views and the encoder need no pedal of their own. With no set installed (the video's
// scripted run, the model tests) everything is as it was.
//
// Foundation only, so it compiles into the test runner.

enum Templates {

    /// Whether a template needs a NAM capture chosen before it can play: the eleven invented amps.
    /// Those are not offered any more; the palette's NAM blocks are the library's own gear
    /// (`NamGear`), one per make and model.
    static func requiresModel(_ template: BlockTemplate) -> Bool {
        template.nodes.contains { node in
            node.assets.values.contains(AssetKind.model.rawValue)
        }
    }

    /// A template as a palette component. Its controls are its knobs; a knob the engine has nothing
    /// for is not one of them (D17: interface-only knobs are hidden, not shown as dead).
    static func spec(_ template: BlockTemplate) -> ComponentSpec {
        let sources = (template.sources ?? []).compactMap(SourceKind.init(rawValue:))
        return ComponentSpec(template.id, template.name, template.subtitle ?? "",
                             category(template.category), sources.isEmpty ? SourceKind.allCases : sources,
                             template.symbol ?? "square", template.controls.compactMap(param))
    }

    static func param(_ control: BlockTemplate.Control) -> ParamSpec? {
        let name = control.name ?? control.id
        switch control.kind {
        case "options":
            let options = control.options ?? []
            return ParamSpec(control.id, name, .options(options),
                             .option(control.default?.string ?? options.first ?? ""), unit: control.unit)
        case "toggle":
            return ParamSpec(control.id, name, .toggle, .flag(control.default?.bool ?? false), unit: control.unit)
        default:
            guard let low = control.min, let high = control.max else { return nil }
            return ParamSpec(control.id, name, .continuous(min: low, max: high),
                             .number(control.default?.double ?? low), unit: control.unit)
        }
    }

    /// A template as the encoder's mapping: its nodes by slot, its fixed values, its file parameters,
    /// and each control's route through its transform.
    static func mapping(_ template: BlockTemplate) -> BlockMapping {
        let nodes = template.nodes.map { node in
            var routes: [String: ParamRoute] = [:]
            for control in template.controls where control.slot == node.slot {
                let range = control.engineRange.flatMap { $0.count == 2 ? $0[0]...$0[1] : nil }
                routes[control.id] = ParamRoute(to: control.param, transform: transform(control.transform),
                                                engineRange: range)
            }
            return NodeTemplate(suffix: node.slot, type: node.type,
                                fixed: node.fixed.compactMapValues(engineValue),
                                routes: routes,
                                assets: node.assets.compactMapValues(AssetKind.init(rawValue:)))
        }
        return BlockMapping(nodes: nodes, outOfBand: [:], fromTemplate: true)
    }

    static func transform(_ transform: TemplateTransform) -> ParamTransform {
        switch transform.kind {
        case "knob_decibels": .knobDecibels(span: transform.span ?? 0)
        case "knob_fraction": .knobFraction(top: transform.top ?? 0)
        case "knob_attenuation": .knobAttenuation(floor: transform.floor ?? 0)
        case "multiplied": .multiplied(by: transform.by ?? 1)
        case "option": .option(transform.map ?? [:])
        default: .direct
        }
    }

    static func engineValue(_ value: JSONValue) -> EngineValue? {
        switch value {
        case .number(let n): .number(n)
        case .string(let s): .string(s)
        case .bool(let b): .flag(b)
        default: nil
        }
    }

    static func category(_ name: String?) -> ComponentCategory {
        guard let name else { return .utility }
        if let known = ComponentCategory(rawValue: name) { return known }
        switch name {
        case "io", "routing": return .utility
        case "distortion", "overdrive": return .drive
        default: return .utility
        }
    }

    // MARK: - The engine's own types

    /// Types a palette never offers: the chain's ends, the routing ljoss draws as a split, and the
    /// tuner, which a client mounts around its own view.
    static let structural: Set<String> = ["nc.input", "nc.output", "nc.split", "nc.mix", "nc.tuner"]

    /// An engine type as a block, if its schema says it belongs in a palette.
    static func engineSpec(_ node: SchemaNode) -> ComponentSpec? {
        guard node.flags?.inPalette ?? true, !structural.contains(node.id), node.category != "io" else { return nil }
        let id = DocumentDecoder.enginePrefix + node.id
        let params = (node.params ?? []).compactMap(engineParam)
        return ComponentSpec(id, node.name ?? DocumentDecoder.typeName(node.id), node.id,
                             category(node.category), SourceKind.allCases, "cpu", params)
    }

    /// A schema parameter as an inspector control. A hidden parameter, and one whose value is a file
    /// (`options_from`), are not knobs: the file is picked like a template block's.
    static func engineParam(_ param: SchemaParam) -> ParamSpec? {
        guard param.hidden != true, param.optionsFrom == nil else { return nil }
        let name = param.name ?? param.id
        switch param.kind {
        case "option":
            let values = (param.options ?? []).compactMap { $0.value?.string ?? $0.value?.double.map(TemplateTransform.plain) }
            guard !values.isEmpty else { return nil }
            let fallback = param.default?.string ?? param.default?.double.map(TemplateTransform.plain)
            return ParamSpec(param.id, name, .options(values),
                             .option(fallback.flatMap { values.contains($0) ? $0 : nil } ?? values[0]), unit: param.unit)
        case "bool":
            return ParamSpec(param.id, name, .toggle, .flag(param.default?.bool ?? false), unit: param.unit)
        case "number":
            guard let low = param.min, let high = param.max else { return nil }
            return ParamSpec(param.id, name, .continuous(min: low, max: high),
                             .number(param.default?.double ?? low), unit: param.unit)
        default:
            return nil
        }
    }

    /// The parameters of an engine type that name a file, and which kind: the schema's `options_from`.
    static func engineAssets(_ node: SchemaNode) -> [String: AssetKind] {
        var assets: [String: AssetKind] = [:]
        for param in node.params ?? [] {
            switch param.optionsFrom {
            case "models": assets[param.id] = .model
            case "irs": assets[param.id] = .ir
            default: break
            }
        }
        return assets
    }
}

// MARK: - The set in use

/// The blocks the pedal being edited offers. Read from any thread (the encoder runs wherever its
/// caller does), written on the main actor when the selected pedal's catalogue or schema arrives.
final class ActiveBlocks: @unchecked Sendable {
    static let shared = ActiveBlocks()

    private let lock = NSLock()
    private var specs: [String: ComponentSpec] = [:]
    private var mappings: [String: BlockMapping] = [:]
    private var order: [String] = []
    private var assets: [String: [String: AssetKind]] = [:]
    /// The model a gear block is using, back to the block: what a decoded `nc.nam` node with that
    /// model is drawn as, so a rig reopened shows the gear's block and its picker, not a bare NAM node.
    private var gearByModel: [String: String] = [:]
    private var active = false

    init() {}

    /// Install a pedal's blocks: the library's gear blocks, then its templates that don't need a
    /// NAM capture, then the engine's own palette types that don't either.
    func install(templates: [BlockTemplate], schema: [SchemaNode], gear: [NamGearGroup] = []) {
        var specs: [String: ComponentSpec] = [:]
        var mappings: [String: BlockMapping] = [:]
        var order: [String] = []
        var assets: [String: [String: AssetKind]] = [:]
        var gearByModel: [String: String] = [:]

        for group in gear {
            specs[group.id] = ComponentSpec(group.id, group.name, group.subtitle, group.category,
                                            [.guitar, .bass], group.symbol, [],
                                            gearModels: group.models.map(\.id))
            mappings[group.id] = Self.gearMapping
            order.append(group.id)
            for model in group.models { gearByModel[model.id] = group.id }
        }

        for template in templates {
            // Every template stays readable and encodable, so a rig already holding one of the
            // eleven invented amps still opens and still edits; only the palette leaves them out.
            specs[template.id] = Templates.spec(template)
            mappings[template.id] = Templates.mapping(template)
            if !Templates.requiresModel(template) { order.append(template.id) }
        }
        for node in schema {
            let files = Templates.engineAssets(node)
            guard let spec = Templates.engineSpec(node) else { continue }
            specs[spec.id] = spec
            // A `nc.nam` type is not offered: the library's gear blocks are the NAM blocks now.
            if !files.values.contains(.model) { order.append(spec.id) }
            if !files.isEmpty { assets[node.id] = files }
        }

        lock.withLock {
            self.specs = specs
            self.mappings = mappings
            self.order = order
            self.assets = assets
            self.gearByModel = gearByModel
            self.active = true
        }
    }

    /// How a gear block lowers: one `nc.nam` node, whose model is the block's chosen capture.
    private static let gearMapping = BlockMapping(
        nodes: [NodeTemplate(suffix: "nam", type: "nc.nam", assets: ["model": .model])],
        outOfBand: [:])

    /// Back to ljoss's own table: no pedal is being edited.
    func clear() {
        lock.withLock {
            specs = [:]; mappings = [:]; order = []; assets = [:]
            gearByModel = [:]
            active = false
        }
    }

    var isActive: Bool { lock.withLock { active } }

    func spec(_ id: String) -> ComponentSpec? { lock.withLock { specs[id] } }

    func mapping(for id: String) -> BlockMapping? { lock.withLock { mappings[id] } }

    /// Every block offered, templates first, in the pedal's order.
    var components: [ComponentSpec] { lock.withLock { order.compactMap { specs[$0] } } }

    /// The file parameters of an engine type (`nc.nam`'s `model`), from its schema.
    func engineAssets(_ type: String) -> [String: AssetKind] { lock.withLock { assets[type] ?? [:] } }

    /// The gear block a model belongs to, for a decoded document naming that model.
    func gearComponentID(forModel model: String) -> String? { lock.withLock { gearByModel[model] } }
}
