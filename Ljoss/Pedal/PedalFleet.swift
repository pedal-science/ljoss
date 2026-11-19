import Foundation
import Observation

// Every pedal ljoss knows, and the one it shows (D17, O6).
//
// A known pedal is one that has answered `GET /pedal` with a token ljoss holds. Each gets a
// `PedalSession`, connected while it can be reached. Pedals found over Bonjour that match no known
// pedal are listed as new: adding one asks for its token once ("Add Pedal…"). A pedal that matches a
// known one by name or address is tried with that pedal's token only.

@MainActor
@Observable
final class PedalFleet {

    private(set) var registry: PedalRegistry
    private(set) var sessions: [String: PedalSession] = [:]
    /// Announced on the network and not known yet.
    private(set) var newPedals: [FoundPedal] = []

    var selectedID: String? {
        didSet {
            guard selectedID != oldValue else { return }
            UserDefaults.standard.set(selectedID, forKey: Self.selectedKey)
            for session in sessions.values { session.isShown = session.id == selectedID }
            installBlocks()
        }
    }

    /// Whether the list shows pedals that aren't connected. Off by default (D17).
    var showDisconnected: Bool {
        didSet { UserDefaults.standard.set(showDisconnected, forKey: Self.showDisconnectedKey) }
    }

    /// A sheet the window should show for a pedal (O8).
    enum Request: Identifiable, Hashable {
        case compareFiles(String)
        case copyRigs(String)
        var id: Self { self }
        var pedal: String {
            switch self { case .compareFiles(let id), .copyRigs(let id): id }
        }
    }

    var request: Request?

    /// Pedals whose files have been compared once: the first meeting brings the comparison up by itself.
    private static let comparedKey = "pedals.compared"

    /// What the window binds to when no pedal is selected: never connected, so every view that reads
    /// an engine sees an offline one.
    let offlineEngine = EngineSession(settings: EngineSettings(), clientName: PedalClient.clientName)

    @ObservationIgnored private var discovery: PedalDiscovery?
    @ObservationIgnored private var found: [FoundPedal] = []
    @ObservationIgnored private var started = false

    private static let selectedKey = "pedals.selected"
    private static let showDisconnectedKey = "pedals.showDisconnected"

    init() {
        registry = PedalRegistryStore.load()
        showDisconnected = UserDefaults.standard.bool(forKey: Self.showDisconnectedKey)
        selectedID = UserDefaults.standard.string(forKey: Self.selectedKey)
    }

    var selected: PedalSession? { selectedID.flatMap { sessions[$0] } }

    /// The engine the window binds to: the selected pedal's, or one that is never connected.
    var engine: EngineSession { selected?.engine ?? offlineEngine }

    /// The pedals the list shows, by name: connected ones, and the rest while `showDisconnected` is on.
    /// The selected pedal is always shown, so the list never hides what the detail is showing.
    var listed: [PedalSession] {
        sessions.values
            .filter { showDisconnected || $0.link.isOnline || $0.id == selectedID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var hiddenCount: Int { sessions.count - listed.count }

    // MARK: - Starting

    func start() {
        guard !started else { return }
        started = true
        for record in registry.pedals {
            guard let token = PedalTokens.token(for: record.id) else { continue }
            open(record, token: token)
        }
        if selected == nil { selectedID = registry.pedals.first?.id }
        for session in sessions.values { session.isShown = session.id == selectedID }

        let discovery = PedalDiscovery { [weak self] found in self?.found(found) }
        discovery.start()
        self.discovery = discovery

        Task { await adoptLegacyToken() }
    }

    func pause() { for session in sessions.values { session.engine.pause() } }
    func resume() { for session in sessions.values { session.engine.resume() } }

    private func open(_ record: KnownPedal, token: String) {
        let session = PedalSession(record: record, token: token)
        session.onInfo = { [weak self] info in self?.remember(info, host: session.record.host) }
        session.onOnline = { [weak self] in self?.met(record.id) }
        session.onBlocks = { [weak self, weak session] in
            guard let self, let session, session.id == self.selectedID else { return }
            self.installBlocks()
        }
        sessions[record.id] = session
        session.start()
    }

    /// The first time ljoss meets a pedal, its files are compared (D17, O8). Once per pedal id.
    private func met(_ id: String) {
        var compared = Set(UserDefaults.standard.stringArray(forKey: Self.comparedKey) ?? [])
        guard !compared.contains(id), request == nil else { return }
        compared.insert(id)
        UserDefaults.standard.set(Array(compared), forKey: Self.comparedKey)
        request = .compareFiles(id)
    }

    /// The local library, which is where a NAM capture's gear comes from. The palette's NAM blocks
    /// are one per make and model among the models the selected pedal also has (`NamGear`).
    private(set) var assetEntries: [AssetEntry] = []

    /// Bumped whenever `ActiveBlocks` is rebuilt. `ActiveBlocks` is a plain global, so the palette
    /// reads this to know its blocks changed — a pedal's models arriving, or a library scan.
    private(set) var blocksVersion = 0

    /// Told the library's list by the window when it has scanned or rescanned.
    func setAssetEntries(_ entries: [AssetEntry]) {
        guard entries != assetEntries else { return }
        assetEntries = entries
        installBlocks()
    }

    /// The selected pedal's blocks become the palette's, the inspector's and the encoder's (`ActiveBlocks`).
    private func installBlocks() {
        guard let pedal = selected else {
            ActiveBlocks.shared.clear()
            blocksVersion &+= 1
            return
        }
        let gear = NamGear.groups(entries: assetEntries, pedalModels: pedal.models)
        if !pedal.templates.isEmpty || !pedal.schema.isEmpty || !gear.isEmpty {
            ActiveBlocks.shared.install(templates: pedal.templates, schema: pedal.schema, gear: gear)
        } else {
            ActiveBlocks.shared.clear()
        }
        blocksVersion &+= 1
        // A rig opened before the pedal's model listing (or the library's scan) arrived was drawn
        // without the gear blocks; now there are some, draw it again.
        selected?.redecode()
    }

    private func remember(_ info: PedalInfo, host: String) {
        registry.merge(info, host: host)
        PedalRegistryStore.save(registry)
        updateNewPedals()
    }

    // MARK: - Finding

    private func found(_ found: [FoundPedal]) {
        self.found = found
        // A known pedal that turns up at a new address is told it, if it can't be reached at the old one.
        for pedal in found {
            guard let known = registry.match(pedal), let session = sessions[known.id] else { continue }
            if !session.link.isOnline, !PedalRegistry.sameHost(known.host, pedal.host) {
                session.update(host: pedal.host)
            }
        }
        updateNewPedals()
    }

    private func updateNewPedals() {
        let fresh = found.filter { registry.match($0) == nil }
        if fresh != newPedals { newPedals = fresh }
    }

    // MARK: - Adding and forgetting

    /// Ask the pedal at `host` who it is, with `token`. On an answer it is remembered, its token kept,
    /// and it becomes the selected pedal. Returns why not, otherwise nil.
    func add(host: String, port: Int = PedalRegistry.defaultHTTPPort, token: String) async -> String? {
        let host = host.trimmingCharacters(in: .whitespaces)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return "The pedal needs a host name or address." }
        guard token.count >= EngineSettings.minimumTokenLength else {
            return "The token is \(token.count) characters; a pedal refuses anything under \(EngineSettings.minimumTokenLength)."
        }
        let info: PedalInfo
        do {
            info = try await PedalClient(host: host, port: port, token: token).info()
        } catch let error as PedalError {
            return error.message
        } catch {
            return error.localizedDescription
        }
        if let complaint = PedalTokens.setToken(token, for: info.id) { return complaint }
        let record = registry.merge(info, host: host)
        PedalRegistryStore.save(registry)
        if let session = sessions[info.id] {
            session.update(host: host, token: token)
        } else {
            open(record, token: token)
        }
        selectedID = info.id
        updateNewPedals()
        return nil
    }

    /// Forget a pedal: its record, its token and its connection. Nothing on the pedal changes.
    func forget(_ id: String) {
        sessions.removeValue(forKey: id)?.stop()
        registry.forget(id: id)
        PedalRegistryStore.save(registry)
        PedalTokens.setToken(nil, for: id)
        if selectedID == id { selectedID = registry.pedals.first?.id }
        updateNewPedals()
    }

    /// A new token for a known pedal, after it refused the old one.
    func replaceToken(_ token: String, for id: String) async -> String? {
        guard let session = sessions[id] else { return "ljoss doesn't know that pedal." }
        return await add(host: session.record.host, port: session.record.httpPort, token: token)
    }

    // MARK: - The old single device

    /// ljoss used to know one device: a host and a token. The token moves to the first pedal that
    /// answers at that host, once, and the old entry goes (O6).
    private func adoptLegacyToken() async {
        guard let legacy = PedalTokens.legacy() else { return }
        if registry.pedals.contains(where: { PedalRegistry.sameHost($0.host, legacy.host) }) {
            PedalTokens.retireLegacy()
            return
        }
        for host in Set([legacy.host, "\(PedalRegistry.hostKey(legacy.host)).local"]) {
            if await add(host: host, token: legacy.token) == nil {
                PedalTokens.retireLegacy()
                return
            }
        }
    }
}
