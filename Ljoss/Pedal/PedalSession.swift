import Foundation
import Observation

// One pedal, as ljoss sees it (D17, O6).
//
// Two connections, as the pedal has two endpoints: pedald's HTTP API and event stream (the library,
// the banks, what each press did), and the engine's own control connection (`EngineSession`, which
// subscribes and reads the running document). Neither owns anything: this holds what the pedal last
// said, and shows it.
//
// ljoss keeps a live connection to every known pedal it can reach and shows one. A pedal that isn't
// on screen asks the engine for rig and state events only; the one on screen asks for every value
// as it moves (`isShown`).

@MainActor
@Observable
final class PedalSession: Identifiable {

    enum Link: Equatable {
        case offline
        case connecting
        case online
        /// Something went wrong that may come right: it is being tried again.
        case failed(String)
        /// The token was refused, or another pedal answered at this address. Not retried.
        case refused(String)

        var isOnline: Bool { self == .online }
    }

    nonisolated let id: String
    private(set) var record: KnownPedal
    private(set) var link: Link = .offline
    let engine: EngineSession

    // What pedald says.
    private(set) var running: PedalRunning?
    private(set) var engineState: PedalEngineState?
    private(set) var banks = PedalBanks()
    private(set) var rigs: [PedalRigListing.Entry] = []
    private(set) var templates: [BlockTemplate] = []
    private(set) var refusedTemplates: [PedalCatalogue.Refused] = []
    private(set) var models: [PedalFileListing.File] = []
    private(set) var irs: [PedalFileListing.File] = []
    private(set) var saved: PedalSaved?
    private(set) var history: PedalHistoryState?

    /// What last changed and who changed it, as the play line says it.
    private(set) var lastChange: String?
    private(set) var lastChangeAt: Date?

    // What the engine says.
    private(set) var document: JSONValue?
    private(set) var seq: Int?
    /// The running document as ljoss draws it. Nil until the engine has been read.
    private(set) var decoded: DecodedRig?

    /// Whether this pedal is the one on screen: the engine is then asked for every value as it moves.
    var isShown = false {
        didSet {
            guard isShown != oldValue else { return }
            let events = isShown ? ["rig", "params", "state", "assets"] : ["rig", "state"]
            Task { await engine.setSubscription(events) }
        }
    }

    /// Told when the pedal says who it is, so the fleet can remember it.
    @ObservationIgnored var onInfo: ((PedalInfo) -> Void)?

    @ObservationIgnored private var token: String
    @ObservationIgnored private var runner: Task<Void, Never>?
    @ObservationIgnored private var lastEventID: String?
    @ObservationIgnored private var attempts = 0

    private static let retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]

    init(record: KnownPedal, token: String) {
        self.id = record.id
        self.record = record
        self.token = token
        self.engine = EngineSession(settings: EngineSettings(host: record.host, port: UInt16(clamping: record.enginePort),
                                                             token: token),
                                    clientName: PedalClient.clientName)
        engine.listener = { [weak self] news in self?.engineNews(news) }
    }

    var name: String { record.name }

    private var client: PedalClient { PedalClient(host: record.host, port: record.httpPort, token: token) }

    // MARK: - Connecting

    func start() {
        guard runner == nil else { return }
        attempts = 0
        runner = Task { [weak self] in await self?.run() }
    }

    func stop() {
        runner?.cancel()
        runner = nil
        engine.disconnect()
        link = .offline
    }

    /// A new address or token: start again with it.
    func update(host: String? = nil, token: String? = nil) {
        if let host { record.host = host }
        if let token { self.token = token }
        stop()
        engine.settings = EngineSettings(host: record.host, port: UInt16(clamping: record.enginePort), token: self.token)
        start()
    }

    private func run() async {
        while !Task.isCancelled {
            link = .connecting
            do {
                let info = try await client.info()
                guard info.id == record.id else {
                    link = .refused("Another pedal (\(info.name)) answers at \(record.host).")
                    return
                }
                adopt(info)
                attempts = 0
                link = .online
                Task { await refreshAll() }
                if !engine.connection.isOnline, engine.connection != .connecting {
                    Task { await engine.connect() }
                }
                for try await event in client.events(after: lastEventID) {
                    if let id = event.id { lastEventID = id }
                    if let decoded = PedalEvent.decode(event) { handle(decoded) }
                }
                throw PedalError.transport("The pedal closed its event stream.")
            } catch is CancellationError {
                return
            } catch PedalError.unauthorized {
                link = .refused(PedalError.unauthorized.message)
                engine.disconnect()
                return
            } catch {
                guard !Task.isCancelled else { return }
                link = .failed((error as? PedalError)?.message ?? error.localizedDescription)
            }
            let delay = Self.retryDelays[min(attempts, Self.retryDelays.count - 1)]
            attempts += 1
            try? await Task.sleep(for: delay)
        }
    }

    private func adopt(_ info: PedalInfo) {
        record.name = info.name
        if let port = info.engine?.port, port != record.enginePort {
            record.enginePort = port
            engine.settings.port = UInt16(clamping: port)
        }
        onInfo?(info)
    }

    // MARK: - Reading

    /// Everything pedald holds that the event stream only says has changed.
    private func refreshAll() async {
        async let rigs: Void = refreshRigs()
        async let catalogue: Void = refreshCatalogue()
        async let files: Void = refreshFiles()
        _ = await (rigs, catalogue, files)
    }

    private func refreshRigs() async {
        guard let listing = try? await client.get("/library/rigs", as: PedalRigListing.self) else { return }
        rigs = listing.rigs
    }

    private func refreshCatalogue() async {
        guard let catalogue = try? await client.get("/catalogue", as: PedalCatalogue.self) else { return }
        templates = catalogue.templates
        refusedTemplates = catalogue.refused
        redecode()
    }

    private func refreshFiles() async {
        if let listing = try? await client.get("/library/models", as: PedalFileListing.self) { models = listing.files }
        if let listing = try? await client.get("/library/irs", as: PedalFileListing.self) { irs = listing.files }
    }

    // MARK: - pedald's events

    private func handle(_ event: PedalEvent) {
        switch event {
        case .hello(let hello):
            if let pedal = hello.pedal { record.name = pedal.name }
            running = hello.running
            engineState = hello.engine
            if let bank = hello.bank { banks = bank }
        case .resync:
            running = nil
            Task { await refreshAll() }
        case .action(let action):
            if let text = action.describe(title: { [decoded] in decoded?.titles[$0] }) { say(text) }
        case .running(let now):
            running = now
        case .engine(let state):
            engineState = state
        case .bank(let bank):
            banks = bank
        case .library(let change):
            switch change.library {
            case "rigs": Task { await refreshRigs() }
            case "models", "irs": Task { await refreshFiles() }
            default: break
            }
        case .pedal(let identity):
            record.name = identity.name
        case .saved(let saved):
            self.saved = saved
        case .history(let history):
            self.history = history
        case .other:
            break
        }
    }

    // MARK: - The engine's events

    private func engineNews(_ news: EngineSession.News) {
        switch news {
        case .rig(let document, let seq):
            show(document, seq: seq)
        case .event(let event):
            switch event {
            case .replaced(let seq, _, let name, let document, let origin):
                if let document { show(document, seq: seq) }
                if let client = origin.client, !ChangeText.quiet.contains(client), let name {
                    say("\(client.capitalisedFirst) → \(name)")
                }
            case .patched(let seq, let chain, let ops, let document, let origin):
                if let document { show(document, seq: seq) }
                if let document, let text = ChangeText.describe(ops: ops, chain: chain, origin: origin, in: document,
                                                                templates: templates,
                                                                titles: decoded?.titles ?? [:]) {
                    say(text)
                }
            case .params(let values):
                guard let current = document else { return }
                let moved = current.applying(values)
                show(moved, seq: values.compactMap(\.seq).max() ?? seq)
                if let last = values.last(where: { $0.origin.client.map { !ChangeText.quiet.contains($0) } ?? false }),
                   let text = ChangeText.describe(last, in: moved, templates: templates, titles: decoded?.titles ?? [:]) {
                    say(text)
                }
            default:
                break
            }
        }
    }

    private func show(_ document: JSONValue, seq: Int?) {
        self.document = document
        self.seq = seq
        redecode()
    }

    private func redecode() {
        guard let document else { return }
        let fresh = DocumentDecoder.decode(document, templates: templates)
        if fresh != decoded { decoded = fresh }
    }

    private func say(_ text: String) {
        lastChange = text
        lastChangeAt = Date()
    }
}
