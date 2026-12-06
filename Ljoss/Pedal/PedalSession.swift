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
    private var historyAttempt: UUID?
    var historyStepPending: Bool { historyAttempt != nil }
    private(set) var selectionPendingName: String?
    private(set) var selectionFeedbackLoad: String?
    private(set) var selectionFeedbackBank: String?
    @ObservationIgnored private var selectionOffer: (offer: PedalSelectionOffer, expires: ContinuousClock.Instant)?
    @ObservationIgnored private var selectionExpiry: Task<Void, Never>?
    @ObservationIgnored private var selectionAttempt: UUID?
    private var bypassOffer: (route: PedalOutputBypass, expires: ContinuousClock.Instant)?
    private(set) var bypassFeedbackStalled = false
    @ObservationIgnored private var bypassFeedback: Task<Void, Never>?

    /// What last changed and who changed it, as the play line says it.
    private(set) var lastChange: String?
    private(set) var lastChangeAt: Date?

    // What the engine says.
    private(set) var document: JSONValue?
    private(set) var seq: Int?
    private(set) var snapshotVersion = 0
    /// The running document as ljoss draws it. Nil until the engine has been read.
    private(set) var decoded: DecodedRig?

    /// Whether this pedal is the one on screen: the engine is then asked for every value as it moves.
    var isShown = false {
        didSet {
            guard isShown != oldValue else { return }
            let events = isShown ? ["rig", "params", "state", "assets"] : ["rig", "state"]
            Task { await engine.setSubscription(events) }
            if isShown { startBypassFeedback() } else { stopBypassFeedback() }
        }
    }

    /// Told when the pedal says who it is, so the fleet can remember it.
    @ObservationIgnored var onInfo: ((PedalInfo) -> Void)?

    /// Told when the blocks this pedal offers change (its templates or its engine's schema), so the
    /// fleet can install them while this pedal is the one being edited.
    @ObservationIgnored var onBlocks: (() -> Void)?

    /// Told when pedald answers, each time it connects.
    @ObservationIgnored var onOnline: (() -> Void)?

    /// The engine's schema, for the palette.
    @ObservationIgnored private(set) var schema: [SchemaNode] = []

    /// Something to say that isn't a change: a conflict, a refused command.
    private(set) var notice: String?

    /// How far undo and redo can go for the running rig, as pedald says.
    var canUndo: Bool { historyReady && (history?.undo ?? 0) > 0 }
    var canRedo: Bool { historyReady && (history?.redo ?? 0) > 0 }

    private var historyReady: Bool {
        guard link.isOnline, engine.connection.isOnline, !historyStepPending, history?.pending != true else {
            return false
        }
        return !engine.supportsLiveHistory || (selectionFeedbackReady && history?.head != nil
            && history?.loadID == engine.loadID && seq != nil)
    }

    /// Whether the rig on screen can be edited: a connected pedal, its document read, and nothing in
    /// it ljoss can't draw.
    var canEdit: Bool { link.isOnline && engine.connection.isOnline && decoded != nil && decoded?.problem == nil }
    var selectionFeedbackReady: Bool {
        !engine.supportsLiveSelection || (selectionFeedbackLoad != nil && selectionFeedbackLoad == engine.loadID
            && selectionFeedbackBank == banks.revision)
    }
    var canSelect: Bool {
        link.isOnline && engine.connection.isOnline && selectionFeedbackReady &&
            selectionPendingName == nil && running?.selectionPending != true
    }

    /// The gesture an edit belongs to. A new one after a pause, so a knob turned in one movement is one
    /// undo step on the pedal and the next movement another (D17: pedald groups by `gesture:` tag).
    @ObservationIgnored private var gesture = UUID()
    @ObservationIgnored private var lastEditAt = Date.distantPast

    @ObservationIgnored private var token: String
    @ObservationIgnored private var runner: Task<Void, Never>?
    @ObservationIgnored private var lastEventID: String?
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var rigsRead: UUID?

    private static let retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]

    init(record: KnownPedal, token: String) {
        self.id = record.id
        self.record = record
        self.token = token
        self.engine = EngineSession(settings: EngineSettings(host: record.host, port: UInt16(clamping: record.enginePort),
                                                             token: token),
                                    clientName: PedalClient.clientName)
        engine.listener = { [weak self] news in self?.engineNews(news) }
        engine.tagProvider = { [weak self] in self?.gestureTag() }
    }

    private func gestureTag() -> String {
        let now = Date()
        if now.timeIntervalSince(lastEditAt) > 0.8 { gesture = UUID() }
        lastEditAt = now
        return "gesture:\(gesture.uuidString.lowercased())"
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
        clearSelectionFeedback()
        stopBypassFeedback()
        selectionAttempt = nil
        selectionPendingName = nil
        historyAttempt = nil
        history = nil
        rigsRead = nil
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
            clearSelectionFeedback()
            do {
                let info = try await client.info()
                guard info.id == record.id else {
                    link = .refused("Another pedal (\(info.name)) answers at \(record.host).")
                    return
                }
                adopt(info)
                attempts = 0
                link = .online
                startBypassFeedback()
                Task {
                    await refreshAll()
                    onOnline?()
                }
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
                stopBypassFeedback()
                return
            } catch {
                guard !Task.isCancelled else { return }
                link = .failed((error as? PedalError)?.message ?? error.localizedDescription)
            }
            stopBypassFeedback()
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
        async let running: Void = refreshRunning()
        _ = await (rigs, catalogue, files, running)
    }

    private func refreshRunning() async {
        guard let reply = try? await client.get("/running", as: PedalRunningReply.self) else { return }
        history = PedalHistoryState(rig: reply.rig, undo: reply.undo, redo: reply.redo,
                                    loadID: reply.loadID, head: reply.historyHead, pending: reply.historyPending)
    }

    private func refreshRigs() async {
        let read = UUID()
        rigsRead = read
        guard let listing = try? await client.get("/library/rigs", as: PedalRigListing.self),
              rigsRead == read else { return }
        rigs = listing.rigs
    }

    private func refreshCatalogue() async {
        guard let catalogue = try? await client.get("/catalogue", as: PedalCatalogue.self) else { return }
        templates = catalogue.templates
        refusedTemplates = catalogue.refused
        onBlocks?()
        redecode()
    }

    private func refreshFiles() async {
        if let listing = try? await client.get("/library/models", as: PedalFileListing.self) { models = listing.files }
        if let listing = try? await client.get("/library/irs", as: PedalFileListing.self) { irs = listing.files }
        // The palette's NAM blocks are the library's gear the pedal has, so a new listing can change
        // them even when the templates did not.
        onBlocks?()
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
            clearSelectionFeedback()
            bypassOffer = nil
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
            case "rigs":
                clearSelectionFeedback()
                Task { await refreshRigs() }
            case "models", "irs": Task { await refreshFiles() }
            default: break
            }
        case .pedal(let identity):
            record.name = identity.name
        case .saved(let saved):
            self.saved = saved
            Task { await refreshRigs() }
        case .history(let history):
            self.history = history
        case .selection(let offer):
            receiveSelectionOffer(offer)
        case .other:
            break
        }
    }

    // MARK: - The engine's events

    private func engineNews(_ news: EngineSession.News) {
        switch news {
        case .rig(let document, let seq):
            show(document, seq: seq)
            snapshotVersion += 1
        case .sent(let document, let seq):
            // This app's own edit, which the engine doesn't echo: the pedal holds it now.
            show(document.json, seq: seq)
        case .conflict:
            notice = "\(name) changed while you were editing, so ljoss shows its version and your last change wasn't made."
        case .schema(let nodes):
            schema = nodes
            onBlocks?()
        case .event(let event):
            switch event {
            case .replaced(let seq, _, let name, let document, let origin, _):
                if let document { show(document, seq: seq) }
                if let client = origin.client, !ChangeText.quiet.contains(client), let name {
                    say("\(client.capitalisedFirst) → \(name)")
                }
            case .patched(let seq, let chain, let ops, let document, let origin, _):
                if let document { show(document, seq: seq) }
                if let document, let text = ChangeText.describe(ops: ops, chain: chain, origin: origin, in: document,
                                                                templates: templates,
                                                                titles: decoded?.titles ?? [:]) {
                    say(text)
                }
            case .params(let values, _):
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

    func redecode() {
        guard let document else { return }
        let fresh = adoptingGearBlocks(DocumentDecoder.decode(document, templates: templates))
        if fresh != decoded { decoded = fresh }
        // The engine edits against this, unless it can't be drawn (and so isn't edited).
        if fresh.problem == nil {
            engine.adopt(rig: fresh.rig, identity: fresh.identity, document: EngineDocument(json: document), seq: seq)
        } else {
            engine.forgetDocument()
        }
    }

    /// A lone `nc.nam` node whose model is one of the palette's gear captures is drawn as that
    /// gear's block, not as a bare NAM node: the block is the library's, and the pedal only stores
    /// the node. Everything else is left exactly as decoded, so the document still round-trips.
    private func adoptingGearBlocks(_ decoded: DecodedRig) -> DecodedRig {
        // `ActiveBlocks` is the selected pedal's: another pedal's rig must not take its gear names.
        guard isShown, ActiveBlocks.shared.isActive else { return decoded }
        return DocumentDecoder.adoptingGear(decoded) { model in
            guard let id = ActiveBlocks.shared.gearComponentID(forModel: model) else { return nil }
            return (id, Catalogue.resolve(id).name)
        }
    }

    // MARK: - Commands (pedald)

    /// Play a rig: what a footswitch does, with the cause `app` (D17: picking a rig plays it).
    func play(_ rig: String) {
        guard canSelect else { return }
        let attempt = UUID()
        var body: [String: JSONValue] = ["rig": .string(rig)]
        let timed = engine.supportsLiveSelection
        if timed {
            let scope = selectionScope(intent: attempt)
            guard !scope.isEmpty else { return }
            body.merge(scope) { _, value in value }
        }
        let target = client
        selectionAttempt = attempt
        selectionPendingName = rig
        notice = nil
        Task { [weak self] in
            do {
                _ = try await target.send("PUT", "/running", body: .object(body), timeout: timed ? 1 : nil)
            } catch {
                guard self?.selectionAttempt == attempt else { return }
                self?.notice = "Couldn’t confirm \(rig): \((error as? PedalError)?.message ?? error.localizedDescription)"
            }
            guard self?.selectionAttempt == attempt else { return }
            self?.selectionPendingName = nil
            self?.selectionAttempt = nil
        }
    }

    private func selectionScope(intent: UUID = UUID()) -> [String: JSONValue] {
        guard link.isOnline, engine.connection.isOnline, let selectionOffer, selectionOffer.expires > .now,
              selectionOffer.offer.loadID == engine.loadID,
              selectionOffer.offer.bankRevision == banks.revision else { return [:] }
        return ["permit": .string(selectionOffer.offer.permit), "if_load": .string(selectionOffer.offer.loadID),
                "intent": .string(intent.uuidString)]
    }

    private func receiveSelectionOffer(_ offer: PedalSelectionOffer) {
        guard (1...1000).contains(offer.ttlMs) else { return }
        selectionOffer = (offer, .now.advanced(by: .milliseconds(offer.ttlMs)))
        if selectionFeedbackLoad != offer.loadID { selectionFeedbackLoad = offer.loadID }
        if selectionFeedbackBank != offer.bankRevision { selectionFeedbackBank = offer.bankRevision }
        guard selectionExpiry == nil else { return }
        selectionExpiry = Task { [weak self] in
            while let expires = self?.selectionOffer?.expires {
                do { try await Task.sleep(until: expires, clock: .continuous) }
                catch { return }
                if self?.selectionOffer?.expires == expires {
                    self?.clearSelectionFeedback()
                    return
                }
            }
        }
    }

    private func clearSelectionFeedback() {
        selectionExpiry?.cancel()
        selectionExpiry = nil
        selectionOffer = nil
        selectionFeedbackLoad = nil
        selectionFeedbackBank = nil
    }

    private func startBypassFeedback() {
        guard isShown, link.isOnline, bypassFeedback == nil else { return }
        let source = client
        bypassFeedback = Task { [weak self] in
            while !Task.isCancelled {
                if self?.engine.connection.isOnline == true, self?.engine.parameterEditsPaused == false,
                   self?.running?.outputBypass?.engineRunID != nil {
                    // Count the permit's lifetime from before the round trip. A delayed
                    // GET can never extend it, and it cannot supply a waiting button press.
                    let expires = ContinuousClock.now + .milliseconds(500)
                    let route = try? await source.get("/bypass", as: PedalOutputBypass.self, timeout: 0.2)
                    guard !Task.isCancelled else { return }
                    self?.bypassFeedbackStalled = route == nil || expires <= .now
                    if let route, route.available, route.permit != nil, expires > .now {
                        self?.bypassOffer = (route, expires)
                    } else {
                        self?.bypassOffer = nil
                    }
                } else {
                    self?.bypassOffer = nil
                }
                do { try await Task.sleep(for: .milliseconds(150)) }
                catch { return }
            }
        }
    }

    private func stopBypassFeedback() {
        bypassFeedback?.cancel()
        bypassFeedback = nil
        bypassOffer = nil
        bypassFeedbackStalled = false
    }

    func canSetOutputBypass(from observed: PedalOutputBypass) -> Bool {
        link.isOnline && engine.connection.isOnline && !engine.parameterEditsPaused && observed.available
            && observed.engineRunID != nil && observed.revision != nil
            && bypassOffer.map { $0.expires > .now && $0.route.revision == observed.revision
                && $0.route.engineRunID == observed.engineRunID } == true
    }

    func setOutputBypass(_ on: Bool, from observed: PedalOutputBypass) {
        guard canSetOutputBypass(from: observed), let permit = bypassOffer?.route.permit else { return }
        bypassOffer = nil
        let target = client
        Task { [weak self] in
            do {
                _ = try await target.send("PUT", "/bypass", body: .object(["on": .bool(on), "permit": .string(permit)]),
                                          timeout: 1)
            } catch {
                self?.notice = "Could not confirm the output change. Check the pedal’s displayed route."
            }
        }
    }

    func undo() { if canUndo { stepHistory("undo") } }
    func redo() { if canRedo { stepHistory("redo") } }

    private func stepHistory(_ direction: String) {
        let attempt = UUID()
        let target = client
        let load = engine.loadID
        var body: [String: JSONValue] = [:]
        if let load { body["if_load"] = .string(load) }
        if let seq { body["if_seq"] = .number(Double(seq)) }
        if engine.supportsLiveHistory {
            let scope = selectionScope(intent: attempt)
            guard !scope.isEmpty, let head = history?.head else { return }
            body.merge(scope) { _, value in value }
            body["if_history"] = .string(head)
        }
        historyAttempt = attempt
        Task { [weak self] in
            do {
                _ = try await target.send("POST", "/\(direction)", body: .object(body), timeout: 1.5)
                if self?.historyAttempt == attempt, self?.engine.loadID == load { self?.notice = nil }
            } catch {
                if self?.historyAttempt == attempt, self?.engine.loadID == load {
                    switch error {
                    case PedalError.status(let code, let message) where code < 500:
                        self?.notice = "Couldn’t \(direction). \(message)"
                    default:
                        self?.notice = "Couldn’t confirm \(direction). Check the pedal’s current state."
                        self?.history = nil
                        await self?.refreshRunning()
                    }
                }
            }
            if self?.historyAttempt == attempt { self?.historyAttempt = nil }
        }
    }

    /// A new empty rig, placed after the running one and played.
    func newRig(named name: String) {
        libraryAction("POST", "/library/rigs", ["name": .string(name), "from": .null, "load": .bool(true)],
                      doing: "make \(name)")
    }

    func duplicate(_ rig: String, as name: String, revision: String?) {
        var body: [String: JSONValue] = ["name": .string(name), "from": .string(rig), "load": .bool(true)]
        if let revision { body["from_revision"] = .string(revision) }
        libraryAction("POST", "/library/rigs", body,
                      doing: "copy \(rig)")
    }

    func rename(_ rig: String, to name: String, revision: String?) async {
        var body: [String: JSONValue] = ["to": .string(name)]
        if let revision { body["if_revision"] = .string(revision) }
        await command("POST", PedalClient.rigPath(rig, "/rename"), body, doing: "rename \(rig)")
    }

    /// Delete a rig. Deleting the playing one moves the pedal to its bank neighbour (pedald's rule).
    func delete(_ rig: String, revision: String?) {
        let body = revision.map { ["if_revision": JSONValue.string($0)] } ?? [:]
        libraryAction("DELETE", PedalClient.rigPath(rig), body, doing: "delete \(rig)")
    }

    private func libraryAction(_ method: String, _ path: String, _ fields: [String: JSONValue], doing what: String) {
        var body = fields
        if engine.supportsLiveSelection || !engine.connection.isOnline {
            body["selection"] = .object(selectionScope())
        }
        Task { [weak self] in
            await self?.command(method, path, body.isEmpty ? nil : body, doing: what)
        }
    }

    /// The banks in footswitch order: at most 8 rigs each, none empty, every rig one the pedal has.
    func setBanks(_ banks: [[String]], from revision: String?) async {
        var body: [String: JSONValue] = ["banks": .array(banks.map { .array($0.map(JSONValue.string)) })]
        if let revision { body["if_bank_revision"] = .string(revision) }
        await command("PUT", "/bank", body, doing: "reorder the banks")
    }

    /// A name no rig has yet: `base`, else `base 2`, `base 3`…
    func freeName(_ base: String) -> String {
        let taken = Set(rigs.map(\.name))
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    func dismissNotice() { notice = nil }

    // MARK: - Files and migration (O8)

    /// The pedal's files, for comparing: models and IRs, with their hashes.
    var files: [ComparedFile] {
        models.map { ComparedFile(kind: .model, relative: $0.relative ?? $0.id, sha256: $0.sha256, size: $0.size) }
            + irs.map { ComparedFile(kind: .ir, relative: $0.relative ?? $0.id, sha256: $0.sha256, size: $0.size) }
    }

    /// Read the pedal's file listings again.
    func reloadFiles() async { await refreshFiles() }

    /// Send a file to the pedal at `relative`, or, when that path or its id is taken there, at the same
    /// path renamed after this computer (`(Rik's Mac)`, then `(Rik's Mac 2)`). Answers the id pedald gave it.
    func upload(_ kind: AssetKind, from file: URL, to relative: String, computerName: String) async throws -> String {
        var destination = relative
        var tried = FileComparison.names(of: relative)
        for _ in 0..<6 {
            do {
                let stored = try await client.upload(kind, to: destination, from: file)
                return stored?["id"]?.string ?? FileComparison.stem(destination)
            } catch PedalError.status(let code, _) where code == 412 || code == 409 {
                destination = FileComparison.free(relative, after: computerName, taken: tried)
                tried.formUnion(FileComparison.names(of: destination))
            }
        }
        throw PedalError.status(412, "every name tried for '\(relative)' was taken")
    }

    /// Fetch one of the pedal's files into `folder`, at `relative` under it, keeping its sub-folders.
    func download(_ kind: AssetKind, _ relative: String, into folder: URL, as name: String) async throws {
        try await client.download(kind, relative, to: folder.appending(path: name, directoryHint: .notDirectory))
    }

    struct Migration: Sendable {
        var name: String
        var leftOut: [String] = []
        var uploaded: [String] = []
        var error: String?
    }

    /// Copy one of ljoss's old rigs to this pedal (D17, O8): what it can't play left out and said, its
    /// files found by content or uploaded, created with `POST /library/rigs {name, document}`. Not played.
    func migrate(_ rig: Rig, local: [AssetEntry], fileURL: (AssetEntry) -> URL?, computerName: String) async -> Migration {
        await refreshFiles()
        let plan = RigMigration.plan(rig, local: local, pedal: [.model: models, .ir: irs])
        var result = Migration(name: freeName(rig.name), leftOut: plan.leftOut)
        var ids: [String: String] = [:]
        for need in plan.needs {
            if let id = need.pedalID {
                ids[need.id] = id
                continue
            }
            guard let local = need.local, let url = fileURL(local) else {
                result.error = "ljoss can't find its own copy of ‘\(need.reference)’"
                return result
            }
            do {
                ids[need.id] = try await upload(need.kind, from: url, to: local.relative, computerName: computerName)
                result.uploaded.append(local.relative)
            } catch {
                result.error = "Couldn't send ‘\(local.relative)’: \((error as? PedalError)?.message ?? error.localizedDescription)"
                return result
            }
        }
        var ready = RigMigration.rewrite(plan.rig, ids: ids)
        ready.name = result.name
        let encoded = DocumentEncoder.encode(ready)
        guard let document = encoded.document else {
            result.error = encoded.refusals.map(\.text).joined(separator: "; ")
            return result
        }
        do {
            try await client.send("POST", "/library/rigs", body: .object([
                "name": .string(result.name), "document": document.json,
            ]))
        } catch {
            result.error = (error as? PedalError)?.message ?? error.localizedDescription
        }
        return result
    }

    private func command(_ method: String, _ path: String, _ body: [String: JSONValue]?, doing what: String) async {
        do {
            let response = try await client.send(method, path, body: body.map(JSONValue.object))
            let bank = response?["bank"]?["status"]?.string
            let selection = response?["selection"]?["status"]?.string
            if bank == "failed" || bank == "unknown" {
                notice = "The library changed. Check the bank order on the pedal."
            } else if selection == "refused" || selection == "unknown" || selection == "skipped" {
                let detail = response?["selection"]?["message"]?.string ?? "the pedal could not confirm a switch"
                notice = "The library changed. Preset selection: \(detail)"
            } else {
                notice = nil
            }
        } catch let error as PedalError {
            notice = "Couldn't \(what): \(error.message)"
            if case .status(412, _) = error { await refreshRigs() }
        } catch {
            notice = "Couldn't \(what): \(error.localizedDescription)"
        }
    }

    private func say(_ text: String) {
        lastChange = text
        lastChangeAt = Date()
    }
}
