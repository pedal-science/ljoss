import Foundation
import Observation

// The app's view of the pedal's running document and connection. A guarded
// parameter has a pending preview until the pedal confirms its applied value.
//
// How an edit reaches the device depends on what the engine does with it
// (`EngineEdits`). A control whose parameter the engine ramps is **streamed** as it
// moves: `rig.patch` `set_param`, no more often than `streamInterval`, one patch in
// flight at a time, and the last value always sent. Anything else is the whole
// document, once the rig has been still for `applyDebounce`.

@MainActor
@Observable
final class EngineSession {

    enum Connection: Equatable, Sendable {
        case offline
        case connecting
        case online
        case failed(String)

        var isOnline: Bool { self == .online }
    }

    /// How long a structural edit waits for the rig to be still before it goes as one
    /// `rig.apply`. The burst an edit produces becomes one rebuild, and a control whose
    /// parameter cannot ramp behaves as commit-on-release. Shorter than the 400 ms disk
    /// debounce because this one is what the player hears.
    private static let applyDebounce = Duration.milliseconds(250)

    /// The most often a ramped parameter is sent while its control moves.
    private static let streamInterval = Duration.milliseconds(10)

    /// A few hertz, as docs/ui-integration-plan.md §6.3 asks for. There is no
    /// telemetry subscription to replace it with yet.
    private static let statusInterval = Duration.milliseconds(500)

    /// The waits between tries while a connection is wanted: short at first, for a device
    /// that is still starting or a permission just granted, then every 30 s.
    private static let retryDelays: [Duration] = [
        .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30),
    ]

    // MARK: State the UI reads

    /// The device's audio levels, polled at their own rate and kept out of `status`.
    ///
    /// A separate object because `status` is read by every block on the canvas: putting levels
    /// in it would invalidate the whole rig twenty times a second to move a few bars
    /// (EngineLevels has the reasoning). This session owns its lifetime, so pausing the app or
    /// losing the device stops the meter polling too.
    let levels = EngineLevelsModel()

    /// The tuner's reading, polled only while the tuner panel is visible. Its own object for the
    /// same reason `levels` is (EngineLevels has the reasoning): a value that changes at needle
    /// rate must not be in `status`, which every block on the canvas reads.
    let tuner = TunerModel()

    private(set) var connection: Connection = .offline
    private(set) var hello: EngineHello?
    private(set) var status: EngineStatus?
    private(set) var assets = AssetsResponse()

    /// What the device has been asked about the rigs in the library, for this connection.
    /// Observed, because a verdict arriving is what marks a rig unusable in the list and tells
    /// the editor why nothing is playing.
    private(set) var costVerdicts = CostVerdicts()

    /// Why the current rig cannot be sent. Empty when it can.
    private(set) var refusals: [EncodeRefusal] = []

    /// The device's own words for the last thing it would not do. Shown verbatim:
    /// the message names the node and lists the alternatives, and re-deriving it
    /// here is how two clients end up disagreeing.
    private(set) var lastFailure: EngineFailure?

    private(set) var isSending = false

    /// A connection is wanted and will be tried again: what a failure says is not final.
    private(set) var isRetrying = false

    var settings: EngineSettings

    // MARK: Following the pedal (D17)

    /// What the session hears from the engine, for whoever shows the pedal (`PedalSession`).
    enum News {
        /// The running document as `rig.get` read it: on connecting, after a `resync`, and after a
        /// conflict.
        case rig(JSONValue, seq: Int?)
        case event(EngineEvent)
        /// This app's own edit landed, and this is the document the pedal now holds. Not echoed back
        /// by the engine (the subscription leaves this connection's events out).
        case sent(EngineDocument, seq: Int?)
        /// A structural edit was refused because the pedal's document had moved on (`if_seq`). Its
        /// document is read again and arrives as `.rig`.
        case conflict
        /// The engine's schema, for the palette (`ActiveBlocks`).
        case schema([SchemaNode])
    }

    /// The pedal's document's ids, kept so an edit encodes back to the same document (D17, O7).
    @ObservationIgnored private(set) var identity: DocumentIdentity?

    /// The document sequence this app last saw: from the engine's replies and from what the pedal
    /// says. A structural edit carries it as `if_seq`.
    @ObservationIgnored private(set) var knownSeq: Int?
    private(set) var loadID: String?
    @ObservationIgnored private var confirmedRig: Rig?
    @ObservationIgnored private var confirmedDocument: EngineDocument?

    /// The tag an edit carries now (`gesture:<uuid>`), so the pedal makes one gesture one undo step.
    @ObservationIgnored var tagProvider: (() -> String?)?

    /// Told every `News`, in order, on the main actor.
    @ObservationIgnored var listener: ((News) -> Void)?

    /// The name this app gives the engine, which it puts in the `origin` of every change this
    /// connection makes. Nil sends none.
    @ObservationIgnored let clientName: String?

    /// Which events to subscribe to: everything while the pedal is on screen, rig and state only
    /// when it isn't (`setSubscription`).
    @ObservationIgnored private(set) var subscription: [String] = ["rig", "params", "state", "assets"]

    /// True for the one caller that still owns a document and sends it on connecting: the video's
    /// scripted run (`DemoMode`). A pedal's own rig is read, never overwritten (D17).
    @ObservationIgnored var ownsDocument = false

    @ObservationIgnored private var eventReader: Task<Void, Never>?

    // MARK: Private

    // Plumbing, not state any view shows, so not observed. `rigDidChange` reads and writes
    // most of it, and a view that calls it while building its body would otherwise be
    // invalidated by its own write and rebuild forever.
    @ObservationIgnored private var client: EngineClient?

    /// Whether the tuner panel is visible. While it is, every document this session publishes has
    /// a tuner node after each chain's input, so the rig is silent (namchain docs/tuner.md), and
    /// the reading is polled. A viewing state, never saved: the app never starts muted.
    private(set) var tunerVisible = false

    /// The tuner's switch: true means the mounted node's output is silence. Kept for the session and
    /// never saved — a real pedal's switch stays where it was pushed, and `mute` is the node's
    /// default, so the app always starts with the tuner silent.
    private(set) var tunerMuted = true

    /// Every document this app publishes goes through here, so the tuner node is in all of them or
    /// in none. That matters for `baseline` as much as for the wire: it is the document an edit is
    /// diffed against, and an encode with the node compared against a baseline without it would
    /// make every edit structural and kill the ramp path.
    private func encode(_ rig: Rig) -> EncodeResult {
        DocumentEncoder.encode(rig, tuner: tunerVisible && !pedalOwnsTuner, tunerMute: tunerMuted, identity: identity)
    }

    /// What the pedal is playing, as it said (D17, O7): the document edits are compared against, the
    /// rig they start from, and the ids they keep. Taken only while nothing of this app's is waiting or
    /// on its way; a change of its own that lands later is compared with what it was made against, and
    /// a structural one is refused if the pedal moved on meanwhile (`if_seq`).
    func adopt(rig: Rig, identity: DocumentIdentity, document: EngineDocument?, seq: Int?) {
        if let seq { knownSeq = max(knownSeq ?? seq, seq) }
        confirmedRig = rig
        confirmedDocument = document
        guard applying == 0, debounce == nil, sender == nil, pending.isEmpty else { return }
        self.identity = identity
        latest = rig
        if let document { baseline = document }
        if refusals.isEmpty == false { refusals = [] }
    }

    /// The pedal's document can't be edited: nothing is compared with it, and nothing is sent.
    func forgetDocument() {
        identity = nil
        latest = nil
        baseline = nil
        confirmedRig = nil
        confirmedDocument = nil
        if supportsLiveParameters { suspendLiveParameters() }
    }

    private func noteSeq(_ seq: Int?) {
        guard let seq else { return }
        knownSeq = max(knownSeq ?? seq, seq)
    }

    private var tag: String? { tagProvider?() }
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var latest: Rig?

    /// What the engine ramps, from `engine.schema`. Nil when the device did not say, and
    /// then every edit goes as a whole document, as it always did before streaming.
    @ObservationIgnored private var catalogue: EngineCatalogue?

    /// The document the engine will hold once everything already sent, or waiting in
    /// `pending`, has landed. Each new rig is compared with it. Nil until a whole document
    /// has been applied on this connection, or once the two may have drifted apart.
    @ObservationIgnored private var baseline: EngineDocument?

    /// The chains the last apply muted as hidden.
    @ObservationIgnored private var baselineHidden: [String] = []

    /// Ramps not yet sent, and the task sending them. At most one patch is in flight.
    @ObservationIgnored private var pending = PendingEdits()
    @ObservationIgnored private var gate = StreamGate(interval: EngineSession.streamInterval)
    @ObservationIgnored private var sender: Task<Void, Never>?

    /// A whole document waiting out `applyDebounce`, and what the rig encoded to when the
    /// wait last started.
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var debounced: EngineDocument?

    /// Whole documents on their way. Whatever changes meanwhile is looked at when they land.
    @ObservationIgnored private var applying = 0

    /// A tuner toggle that arrived while a whole document was on its way. Re-routed when it lands,
    /// because `scheduleDocument` will not start a second one.
    @ObservationIgnored private var tunerNeedsPublish = false

    /// Whether the app should be connected: from `connect()` until the player's
    /// `disconnect()`. While it is, a connection that fails or drops is tried again, so a
    /// device that is still booting or restarts, or a permission granted after the first
    /// try, needs nothing from the player.
    @ObservationIgnored private var wantsConnection = false
    @ObservationIgnored private var reconnect: Task<Void, Never>?
    @ObservationIgnored private var attempts = 0

    /// An engine that answered `unknown_method` to `rig.cost`. Asking it per rig would be a
    /// round trip per click for the same answer, and an older engine is not a broken one: the
    /// rigs go as they always did and the engine's own refusal is the backstop.
    @ObservationIgnored private var costUnsupported = false

    /// The table the cost verdicts were asked against, so a re-measured one is noticed.
    @ObservationIgnored private var costTable = CostTableKey(status: nil)

    /// In the background nothing is polled, and nothing is retried either.
    @ObservationIgnored private var paused = false

    private static let permitDuration = Duration.milliseconds(250)
    private static let permitRefreshInterval = Duration.milliseconds(80)
    private static let permitRenewalWindow = Duration.milliseconds(110)
    private var liveEdits = LiveParameterEdits()
    private(set) var liveFeedbackReady = false
    private(set) var liveNotice: String?
    @ObservationIgnored private var livePermit: LiveParameterEdits.Permit?
    @ObservationIgnored private var outcomeCursor: Int?
    @ObservationIgnored private var feedbackEpoch = 0
    @ObservationIgnored private var liveFeedback: Task<Void, Never>?
    @ObservationIgnored private var renewingPermit = false
    @ObservationIgnored private var leaseExpiry: Task<Void, Never>?
    @ObservationIgnored private var liveDispatch: Task<Void, Never>?
    @ObservationIgnored private var outcomeWait: Task<Void, Never>?
    @ObservationIgnored private var outcomeQuery: Task<Void, Never>?
    @ObservationIgnored private var outputRequestInFlight = false
    @ObservationIgnored private var tunerOpening: (LiveDocument, ContinuousClock.Instant, EngineClient)?
    @ObservationIgnored private var liveGate = StreamGate(interval: EngineSession.streamInterval)
    private var liveDocument: LiveOutcomeRequest?

    private var supportsLiveParameters: Bool { !ownsDocument && hello?.has("live_params") == true }
    var supportsLiveDocuments: Bool { !ownsDocument && hello?.has("live_documents") == true }
    var supportsLiveSelection: Bool { !ownsDocument && hello?.has("live_selection") == true }
    var pedalOwnsTuner: Bool { hello?.has("pedal_tuner") == true }
    var supportsLiveHistory: Bool { !ownsDocument && hello?.has("live_history") == true }
    var parameterEditsPaused: Bool { supportsLiveParameters && !liveFeedbackReady }
    var documentEditPending: Bool { liveDocument != nil }
    var documentEditReady: Bool {
        liveFeedbackReady && !documentEditPending && applying == 0 && liveEdits.inFlight == nil
            && !liveEdits.hasWaiting && livePermit.map {
                $0.load == loadID && $0.seq == knownSeq && $0.deadline > .now
            } == true
    }

    init(settings: EngineSettings = EngineSettingsStore.load(), clientName: String? = nil) {
        self.settings = settings
        self.clientName = clientName
    }

    // MARK: - Connecting

    func connect() async {
        if let missing = settings.whatIsMissing {
            connection = .failed(missing)
            return
        }
        wantsConnection = true
        attempts = 0
        await open()
    }

    private func open() async {
        reconnect?.cancel(); reconnect = nil
        close()
        connection = .connecting
        // A new connection may be to an engine that restarted, whose `seq` began again at 1. The
        // number from before would make every structural edit stale (`if_seq` conflict) until
        // ljoss itself restarted, since `knownSeq` only moves forward within a connection. The
        // read below takes the engine's current number.
        knownSeq = nil

        let client = EngineClient(host: settings.host, port: settings.port, token: settings.token,
                                  clientName: clientName)
        self.client = client
        listen(to: client)

        do {
            let negotiated = try await client.connect()
            guard self.client === client else { return }
            hello = negotiated
            connection = .online
            attempts = 0
            if isRetrying { isRetrying = false }
            lastFailure = nil
            // The catalogue is small and static except for the library-backed
            // options, so one fetch per connection is the documented story.
            let available = (try? await client.call(AssetsRequest(refresh: false),
                                                    expecting: AssetsResponse.self)) ?? AssetsResponse()
            guard self.client === client else { return }
            assets = available
            // What the engine ramps. A device that does not say gets every edit as a whole
            // document: slower to hear and a rebuild each time, but never wrong.
            if hello?.has("schema") == true,
               let schema = try? await client.call(PlainRequest("engine.schema"),
                                                   expecting: SchemaResponse.self) {
                guard self.client === client else { return }
                if hello?.has("smooth_params") == true { catalogue = EngineCatalogue(schema: schema) }
                listener?(.schema(schema.nodes ?? []))
            }
            guard self.client === client else { return }
            startPolling()
            // The meters, only if this engine says it measures levels: an older one is not a
            // broken one, and `start` says so once rather than refusing every 50 ms.
            levels.start(using: client, supported: hello?.has("levels") ?? false)
            // The tuner needs two things: the node type in the schema, and `node_state` for the
            // reading. Without both, the panel's button stays disabled rather than publishing a
            // document the engine would refuse -- which would leave the rig playing while the
            // screen said it was muted.
            tuner.start(using: client,
                        supported: pedalOwnsTuner || ((hello?.has("node_state") ?? false)
                            && catalogue?.types.contains(DocumentEncoder.tunerNodeType) == true),
                        pedalOwned: pedalOwnsTuner)
            // The panel may still be open from before the drop: `close` stops the poller, and
            // nothing else would start it again.
            if tunerVisible { tuner.setWatching(true) }
            // Follow the pedal: subscribe, then read what it is playing. The subscription goes
            // first so nothing that changes between the two is missed; a change the read already
            // includes arrives again as an event and changes nothing.
            if hello?.has("events") == true {
                _ = try? await client.call(subscribeRequest, expecting: EmptyResponse.self)
            }
            await readRig(using: client)
            guard self.client === client else { return }
            startLiveFeedback()
            // Only a caller that owns its document sends it (the scripted demo). Nothing else
            // overwrites what the pedal is playing (D17: "my document wins" is gone).
            if ownsDocument, let latest { await apply(latest) }
        } catch {
            // A refusal, such as a wrong token or a protocol the device does not speak,
            // will not change by itself. Anything else is the network or the device, and
            // might.
            lost(describe(error), on: client, retrying: !(error is EngineFailure))
        }
    }

    /// The player's disconnect. Nothing reconnects until `connect()` is called again.
    func disconnect() {
        wantsConnection = false
        reconnect?.cancel(); reconnect = nil
        if isRetrying { isRetrying = false }
        close()
        connection = .offline
    }

    // MARK: - Events

    private var subscribeRequest: SubscribeRequest {
        let followsMotion = supportsLiveParameters && subscription.contains("params")
        return SubscribeRequest(events: followsMotion ? subscription + ["outcomes"] : subscription,
                                minIntervalMs: followsMotion ? 0 : 50, echo: followsMotion, documents: true)
    }

    /// Change what the engine sends: a pedal on screen wants every value as it moves, one in the
    /// list only what it is playing and how it is. Sent at once when connected, and on every connect.
    func setSubscription(_ events: [String]) async {
        guard events != subscription else { return }
        suspendLiveParameters()
        liveFeedback?.cancel()
        liveFeedback = nil
        subscription = events
        guard connection.isOnline, let client, hello?.has("events") == true else { return }
        _ = try? await client.call(subscribeRequest, expecting: EmptyResponse.self)
        guard self.client === client, subscription == events else { return }
        if events.contains("params") {
            await readRig(using: client)
            startLiveFeedback()
        }
    }

    /// Read the running document and say so. Also what a `resync` asks for.
    private func readRig(using client: EngineClient) async {
        guard let reply = try? await client.callRaw(PlainRequest("rig.get"),
                                                   timeout: supportsLiveParameters ? .milliseconds(350) : nil),
              self.client === client, let document = reply["document"] else { return }
        let seq = reply["seq"]?.int
        if let seq, let knownSeq, seq < knownSeq { return }
        let load = reply["load_id"]?.string
        if let loadID, load != loadID { suspendLiveParameters() }
        loadID = load
        if let cursor = reply["outcome_cursor"]?.int { outcomeCursor = max(outcomeCursor ?? cursor, cursor) }
        listener?(.rig(document, seq: seq))
        if let seq { liveEdits.observe(seq) }
        if let request = liveEdits.inFlight,
           request.connection != hello?.connection || request.run != hello?.engineRunId {
            lookupOutcome(using: client)
        }
        if let request = liveDocument,
           request.connection != hello?.connection || request.engineRunId != hello?.engineRunId {
            lookupOutcome(using: client)
        }
    }

    /// One task per client, reading its events in the order they came.
    private func listen(to client: EngineClient) {
        eventReader?.cancel()
        eventReader = Task { [weak self] in
            for await event in client.events {
                guard let self, self.client === client else { return }
                if event == .resync {
                    self.suspendLiveParameters()
                    await self.readRig(using: client)
                } else {
                    await self.receive(event, using: client)
                }
            }
        }
    }

    /// Let go of the connection and everything that belonged to it.
    private func close() {
        tunerOpening = nil
        suspendLiveParameters()
        liveFeedback?.cancel(); liveFeedback = nil
        outcomeWait?.cancel(); outcomeWait = nil
        outcomeQuery?.cancel(); outcomeQuery = nil
        loadID = nil
        confirmedRig = nil
        confirmedDocument = nil
        eventReader?.cancel(); eventReader = nil
        levels.stop()
        tuner.stop()
        poller?.cancel(); poller = nil
        debounce?.cancel(); debounce = nil
        debounced = nil
        sender?.cancel(); sender = nil
        pending.removeAll()
        baseline = nil
        catalogue = nil
        costUnsupported = false
        // A verdict is about one device's table, and this is no longer that device.
        costVerdicts.removeAll()
        costTable = CostTableKey(status: nil)
        let client = self.client
        self.client = nil
        Task { await client?.close() }
        status = nil
        hello = nil
    }

    /// The connection failed or went away. While one is wanted, it is tried again after a
    /// wait. Only the current connection's failure counts: closing it fails whatever else
    /// was waiting on it too, and those would otherwise replace the reason with their own.
    private func lost(_ why: String, on client: EngineClient?, retrying: Bool = true) {
        if let client, self.client !== client { return }
        close()
        connection = .failed(why)
        if retrying {
            scheduleReconnect()
        } else {
            wantsConnection = false
            if isRetrying { isRetrying = false }
        }
    }

    private func scheduleReconnect() {
        guard wantsConnection, !paused, reconnect == nil else { return }
        let delay = Self.retryDelays[min(attempts, Self.retryDelays.count - 1)]
        attempts += 1
        if !isRetrying { isRetrying = true }
        reconnect = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.reconnect = nil
            await self.open()
        }
    }

    /// Nothing is polled or retried while the app is in the background. A device that went
    /// away meanwhile is noticed on the next call rather than by a timer nobody watched,
    /// and a connection still wanted is tried again as soon as the app is back.
    func pause() {
        paused = true
        suspendLiveParameters()
        liveFeedback?.cancel()
        liveFeedback = nil
        levels.pause()
        tuner.pause()
        poller?.cancel()
        poller = nil
        reconnect?.cancel()
        reconnect = nil
    }

    func resume() {
        paused = false
        if connection.isOnline {
            if poller == nil { startPolling() }
            startLiveFeedback()
            // The levels poller is not restarted here (a known gap, not a decision); the tuner's is,
            // because a panel that came back from the background showing a frozen note would be
            // read as one that is still hearing it.
            if tunerVisible, tuner.isWatching == false, let client {
                tuner.start(using: client, supported: tuner.isSupported, pedalOwned: pedalOwnsTuner)
                tuner.setWatching(true)
            }
        } else if wantsConnection, connection != .connecting {
            attempts = 0
            scheduleReconnect()
        }
    }

    // MARK: - Guarded live parameters

    func beginParameterGesture(_ token: UUID) { liveEdits.begin(token) }
    func endParameterGesture(_ token: UUID) { liveEdits.end(token) }
    func parameterPreview(_ token: UUID) -> Double? { liveEdits.preview(for: token) }

    /// True when this intent has been handled by the guarded path, including when it has expired.
    func changeParameter(_ value: Double, token: UUID, editRig: (inout Rig) -> Void) -> Bool {
        guard supportsLiveParameters else { return false }
        guard liveEdits.hasGesture(token), !documentEditPending, applying == 0, debounce == nil, sender == nil,
              let before = confirmedDocument, var candidate = confirmedRig,
              let permit = livePermit, permit.deadline > .now else { return true }
        editRig(&candidate)
        guard let after = encode(candidate).document, let catalogue else { return true }
        let batches = hello?.has("live_batches") == true
        var controls: [LiveParameterEdits.Control] = []
        switch EngineEdits.change(from: before, to: after, catalogue: catalogue) {
        case .ramps(let edits) where batches || (edits.count == 1 && catalogue.guards(edits[0])):
            guard let chain = edits.first?.chain, edits.count <= 16 else { return false }
            if hello?.has("live_cross_chain") != true && edits.contains(where: { $0.chain != chain }) {
                return false
            }
            for edit in edits {
                guard let id = after.chains.first(where: { $0.id == edit.chain })?.nodes.first(where: { node in
                    switch edit.target {
                    case .node(let id): return node.id == id
                    case .element(let element): return node.element == element && node.type == edit.type
                    }
                })?.id else { return true }
                controls.append(.init(edit: edit, node: id))
            }
        case .none:
            break
        default:
            return false
        }
        if let previous = liveEdits.controls(for: token) {
            let keys = Set(previous.map(\.edit.key))
            guard controls.allSatisfy({ keys.contains($0.edit.key) }) else {
                liveEdits.interrupt(token)
                return true
            }
            // Continue the same set even when a value returns to its confirmed position.
            controls = previous.compactMap { control in
                guard case .number(let number)? = after.chains.first(where: { $0.id == control.edit.chain })?
                    .nodes.first(where: { $0.id == control.node })?.params[control.edit.param] else { return nil }
                var updated = control
                updated.edit.value = number
                return updated
            }
            guard controls.count == previous.count else { return true }
        }
        liveEdits.enqueue(controls, value: value, token: token, permit: permit)
        pumpLive()
        return true
    }

    private func startLiveFeedback() {
        guard liveFeedback == nil, supportsLiveParameters, !paused,
              subscription.contains("params"), let client else { return }
        liveFeedback = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.client === client else { return }
                if self.subscription.contains("params") { await self.refreshLivePermit(using: client) }
                do { try await Task.sleep(for: Self.permitRefreshInterval) }
                catch { return }
            }
        }
    }

    private func refreshLivePermit(using client: EngineClient) async {
        guard !renewingPermit, liveEdits.inFlight == nil, !documentEditPending else { return }
        if let livePermit, livePermit.deadline > .now + Self.permitRenewalWindow,
           !supportsLiveDocuments || liveEdits.hasWaiting || livePermit.seq == knownSeq { return }
        renewingPermit = true
        defer { renewingPermit = false }
        if outcomeCursor == nil { await readRig(using: client) }
        guard self.client === client, !Task.isCancelled, !paused, subscription.contains("params"),
              outcomeCursor != nil, let seq = knownSeq, let load = loadID, confirmedDocument != nil else { return }
        let epoch = feedbackEpoch
        let deadline = ContinuousClock.now + Self.permitDuration
        let request = LivePermitRequest(ifLoad: load, ifSeq: seq, ttlMs: 250)
        guard let reply = try? await client.call(request, expecting: LivePermitResponse.self, timeout: .milliseconds(180)),
              self.client === client, !Task.isCancelled, feedbackEpoch == epoch, deadline > .now else { return }
        livePermit = .init(number: reply.permit, load: load, deadline: deadline, seq: seq)
        liveFeedbackReady = true
        leaseExpiry?.cancel()
        leaseExpiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard let self, self.livePermit?.number == reply.permit else { return }
            self.suspendLiveParameters()
        }
        if liveDispatch == nil {
            Task { [weak self] in self?.pumpLive() }
        }
    }

    private func suspendLiveParameters() {
        feedbackEpoch += 1
        liveFeedbackReady = false
        livePermit = nil
        outcomeCursor = nil
        liveDispatch?.cancel()
        liveDispatch = nil
        leaseExpiry?.cancel()
        leaseExpiry = nil
        liveEdits.suspend()
        if supportsLiveParameters {
            pending.removeAll()
            sender?.cancel()
            debounce?.cancel()
            debounce = nil
            debounced = nil
        }
    }

    private func pumpLive() {
        guard liveDispatch == nil, !renewingPermit, !documentEditPending, liveEdits.hasWaiting, liveEdits.inFlight == nil,
              let livePermit, liveFeedbackReady,
              let client, let run = hello?.engineRunId, let connection = hello?.connection else { return }
        if livePermit.deadline <= .now + Self.permitRenewalWindow {
            // Renew between applied samples so this connection doesn't advance the revision
            // while its renewal is in flight. Queued samples retain their original permit.
            liveDispatch = Task { [weak self] in
                guard let self, self.client === client, !Task.isCancelled else { return }
                await self.refreshLivePermit(using: client)
                guard self.client === client, !Task.isCancelled else { return }
                self.liveDispatch = nil
                if let deadline = self.livePermit?.deadline, deadline > .now + Self.permitRenewalWindow {
                    self.pumpLive()
                }
            }
            return
        }
        let wait = liveGate.wait(at: .now)
        liveDispatch = Task { [weak self] in
            do { try await Task.sleep(for: wait) }
            catch { return }
            guard let self, self.client === client else { return }
            self.liveDispatch = nil
            guard self.liveFeedbackReady,
                  let request = self.liveEdits.take(run: run, connection: connection, now: .now) else { return }
            self.liveGate.sent(at: .now)
            await self.sendLive(request, using: client)
        }
    }

    private func sendLive(_ request: LiveParameterEdits.Request, using client: EngineClient) async {
        outcomeWait?.cancel()
        outcomeWait = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(330)) }
            catch { return }
            guard let self, self.client === client else { return }
            self.lookupOutcome(using: client)
        }
        do {
            let reply = try await client.callRaw(request.patch, timeout: .milliseconds(350))
            guard self.client === client else { return }
            if let outcome = LiveOutcome(reply), outcome.status != "queued" {
                finishLive(request, outcome: outcome)
            }
        } catch let failure as EngineFailure {
            guard self.client === client else { return }
            if failure.code == "stale_load" || failure.code == "expired" { suspendLiveParameters() }
            finishLive(request, message: failure.code == "superseded" ? "Another control took over." : failure.message)
        } catch {
            // A lost receipt does not tell us whether the renderer applied the request.
            if self.client === client { lookupOutcome(using: client) }
        }
    }

    private func lookupOutcome(using client: EngineClient) {
        guard outcomeQuery == nil else { return }
        let parameter = liveEdits.inFlight
        guard let query = liveDocument ?? parameter.map({
            LiveOutcomeRequest(engineRunId: $0.run, connection: $0.connection, request: $0.number)
        }) else { return }
        outcomeQuery = Task { [weak self] in
            let reply = try? await client.callRaw(query, timeout: .milliseconds(350))
            guard let self, self.client === client, !Task.isCancelled else { return }
            self.outcomeQuery = nil
            let message = "The pedal could not confirm what happened to the edit."
            let terminal = reply.flatMap(LiveOutcome.init).flatMap { $0.status == "queued" ? nil : $0 }
            if self.liveDocument?.request == query.request {
                self.finishLiveDocument(query.request, using: client, outcome: terminal,
                                        message: terminal == nil ? message : nil)
            } else if let request = parameter, self.liveEdits.inFlight?.number == request.number,
                      let outcome = terminal {
                self.finishLive(request, outcome: outcome)
            } else if let request = parameter, self.liveEdits.inFlight?.number == request.number {
                self.suspendLiveParameters()
                self.finishLive(request, message: message)
            }
        }
    }

    private func finishLive(_ request: LiveParameterEdits.Request, outcome: LiveOutcome? = nil, message: String? = nil) {
        guard liveEdits.inFlight?.number == request.number else { return }
        outcomeWait?.cancel()
        outcomeWait = nil
        let applied = outcome?.status == "applied"
        let seq = applied && outcome?.load == loadID ? outcome?.seq : nil
        liveEdits.finish(request, confirmedAt: seq, rejected: !applied)
        if let knownSeq { liveEdits.observe(knownSeq) }
        if let message { liveNotice = message }
        else if applied { liveNotice = nil }
        else if outcome?.load == loadID {
            liveNotice = outcome?.status == "superseded" ? "Another control took over." : "The pedal did not apply the edit."
        }
        pumpLive()
    }

    private func receive(_ event: EngineEvent, using client: EngineClient) async {
        switch event {
        case .outcome(let outcome):
            if let cursor = outcome.cursor, let previous = outcomeCursor, cursor > previous {
                if cursor != previous + 1 {
                    suspendLiveParameters()
                    lookupOutcome(using: client)
                } else {
                    outcomeCursor = cursor
                    if outcome.status == "applied", outcome.sourceClass == "performance", outcome.load == loadID {
                        var interrupted = false
                        for change in outcome.changes {
                            if liveEdits.takeOver(change) { interrupted = true }
                        }
                        if interrupted {
                            // The previous permit predates the physical claim. Keep the observations
                            // and renew it so the next deliberate gesture can use the confirmed state.
                            livePermit = nil
                            liveFeedbackReady = false
                            leaseExpiry?.cancel()
                            leaseExpiry = nil
                            Task { [weak self] in await self?.refreshLivePermit(using: client) }
                        }
                    }
                }
            }
            if let request = liveEdits.inFlight, request.run == hello?.engineRunId,
               request.connection == outcome.connection, request.number == outcome.request {
                finishLive(request, outcome: outcome)
            }
            if let request = liveDocument, request.engineRunId == hello?.engineRunId,
               request.connection == outcome.connection, request.request == outcome.request {
                finishLiveDocument(request.request, using: client, outcome: outcome)
            }
        case .replaced(let seq, _, _, _, _, let load), .patched(let seq, _, _, _, _, let load):
            if let seq, let knownSeq, seq <= knownSeq { return }
            if supportsLiveParameters { suspendLiveParameters() }
            loadID = load ?? loadID
            listener?(.event(event))
            if supportsLiveParameters && subscription.contains("params") { await readRig(using: client) }
        case .params(let values, let load):
            if let load, load != loadID { return }
            let previous = knownSeq
            let fresh = values.filter { value in
                guard let previous, let seq = value.seq else { return true }
                return seq > previous
            }
            guard !fresh.isEmpty else { return }
            listener?(.event(.params(fresh, load: load)))
            if let knownSeq { liveEdits.observe(knownSeq) }
        case .mute, .tuner:
            listener?(.event(event))
            await refreshStatus()
        default:
            listener?(.event(event))
        }
    }

    // MARK: - Sending

    /// Called from `RigEditor.rig.didSet`, beside the library's own write: once per
    /// drop on the canvas, and at every step of a knob.
    func rigDidChange(_ rig: Rig, from before: Rig? = nil) {
        if supportsLiveDocuments {
            submitLiveDocument(rig, from: before)
            return
        }
        guard !parameterEditsPaused else { return }
        latest = rig
        // Encoded even when offline, so the canvas can badge what this device could
        // not play before anyone tries to send it.
        let encoded = encode(rig)
        if encoded.refusals != refusals { refusals = encoded.refusals }

        // A verdict is about the document it was asked about, and any edit is a new document.
        // Dropped only when there is one to drop: this runs at every step of a knob, and writing
        // an observed property per step would redraw the library for nothing. Compared here
        // rather than per row, because a list draws a row far more often than a rig is sent; an
        // unusable rig is asked about again by the debounce below, since it can never be sent and
        // so never takes the ramp path.
        if costVerdicts.known(rig.id) != nil { costVerdicts.forget(rig.id) }

        guard connection.isOnline else { return }
        route(encoded)
    }

    private func submitLiveDocument(_ rig: Rig, from before: Rig?) {
        guard rig != confirmedRig else { return }
        guard let before, before == confirmedRig else {
            restoreConfirmedRig("The pedal changed while you were editing.")
            return
        }
        guard documentEditReady, let client, let run = hello?.engineRunId, let connection = hello?.connection,
              let load = loadID, let seq = knownSeq, let permit = livePermit else {
            restoreConfirmedRig("The pedal is catching up. Try the edit again.")
            return
        }
        var encoded = encode(rig)
        encoded.refusals.append(contentsOf: channelRefusals(for: encoded))
        refusals = encoded.refusals
        guard let document = encoded.document, refusals.isEmpty else {
            restoreConfirmedRig(refusals.first?.message ?? "This rig could not be edited.")
            return
        }
        guard document != confirmedDocument else { return }

        liveEdits.suspend()
        costVerdicts.forget(rig.id)
        let number = liveEdits.takeRequestNumber()
        liveDocument = .init(engineRunId: run, connection: connection, request: number)
        liveNotice = nil
        let wire = ApplyRequest(document: document, tag: tag, ifSeq: seq, ifLoad: load,
                                live: .init(request: number, permit: permit.number))
        outcomeWait = Task { [weak self] in
            do { try await Task.sleep(until: permit.deadline + .milliseconds(80), clock: .continuous) }
            catch { return }
            guard let self, self.client === client else { return }
            self.lookupOutcome(using: client)
        }
        Task { [weak self] in
            guard let self, self.client === client, self.liveDocument?.request == number else { return }
            guard self.liveFeedbackReady, self.knownSeq == seq, self.loadID == load,
                  permit.deadline > .now, !self.paused else {
                self.finishLiveDocument(number, using: client, message: "The edit arrived too late.")
                return
            }
            do {
                let reply = try await client.callRaw(wire, timeout: .milliseconds(350))
                guard self.client === client else { return }
                if let outcome = LiveOutcome(reply), outcome.status != "queued" {
                    self.finishLiveDocument(number, using: client, outcome: outcome)
                }
            } catch let failure as EngineFailure {
                guard self.client === client, failure.code != "outcome_unknown" else { return }
                self.finishLiveDocument(number, using: client, message: failure.message)
            } catch {
                // The lookup timer or a new connection resolves the original request.
            }
        }
    }

    private func restoreConfirmedRig(_ message: String) {
        liveNotice = message
        if let confirmedDocument { listener?(.rig(confirmedDocument.json, seq: knownSeq)) }
    }

    private func finishLiveDocument(_ number: Int, using client: EngineClient,
                                    outcome: LiveOutcome? = nil, message: String? = nil) {
        guard liveDocument?.request == number else { return }
        liveDocument = nil
        outcomeWait?.cancel()
        outcomeWait = nil
        suspendLiveParameters()
        if let message { restoreConfirmedRig(message) }
        else if outcome?.status == "applied" { liveNotice = nil }
        else if outcome?.status == "superseded" { restoreConfirmedRig("Another control took over.") }
        else if outcome?.status == "expired" { restoreConfirmedRig("The edit arrived too late.") }
        else { restoreConfirmedRig(outcome?.message ?? "The pedal did not apply the edit.") }
        Task { [weak self] in
            guard let self, self.client === client else { return }
            await self.readRig(using: client)
            await self.refreshLivePermit(using: client)
            if self.tunerNeedsPublish, self.liveFeedbackReady, let latest = self.latest {
                self.tunerNeedsPublish = false
                self.route(self.encode(latest))
            }
        }
    }

    /// Re-send the whole document. The recovery path when the device and this app
    /// have drifted apart — another client, an operator's reload, a failed node.
    func resend() async {
        guard ownsDocument || !supportsLiveParameters else {
            if let client { await readRig(using: client) }
            return
        }
        guard let latest else { return }
        debounce?.cancel(); debounce = nil
        debounced = nil
        await apply(latest)
    }

    /// Stream the change if the engine can ramp all of it. Otherwise send the whole
    /// document, once the rig has been still for `applyDebounce`.
    private func route(_ encoded: EncodeResult) {
        guard connection.isOnline, !parameterEditsPaused else { return }
        if debounce == nil, applying == 0, let bypasses = bypasses(to: encoded) {
            sendBypasses(bypasses, reaching: encoded.document)
            return
        }
        if debounce == nil, applying == 0, let edits = ramps(to: encoded) {
            queue(edits, reaching: encoded.document)
            return
        }
        scheduleDocument(encoded.document)
    }

    /// The bypass ops that take the engine from `baseline` to this rig, when a flag is all that moved.
    private func bypasses(to encoded: EncodeResult) -> [BypassEdit]? {
        guard let baseline, let document = encoded.document, encoded.hiddenChainIDs == baselineHidden,
              case .bypass(let edits) = EngineEdits.change(from: baseline, to: document,
                                                            catalogue: catalogue ?? EngineCatalogue(rampable: [:], macros: []))
        else { return nil }
        return edits
    }

    /// A bypass as `bypass` ops (D17, O7), one patch per chain. A refusal puts the two back in step
    /// with the whole document.
    private func sendBypasses(_ edits: [BypassEdit], reaching document: EngineDocument?) {
        guard let client, let document else { return }
        baseline = document
        let tag = self.tag
        let load = loadID
        let guarded = supportsLiveParameters
        applying += 1
        Task { [weak self] in
            defer { self?.applying -= 1 }
            do {
                for request in edits.requests {
                    var tagged = request
                    tagged.tag = tag
                    tagged.ifLoad = load
                    guard let self, self.client === client, !self.parameterEditsPaused else { return }
                    let reply = try await client.call(tagged, expecting: PatchResponse.self)
                    if !guarded { self.noteSeq(reply.seq) }
                }
                guard let self, self.client === client else { return }
                if guarded { await self.readRig(using: client) }
                else { self.listener?(.sent(document, seq: self.knownSeq)) }
            } catch let failure as EngineFailure {
                self?.lastFailure = failure
                self?.resynchronise()
            } catch {
                self?.lost(self?.describe(error) ?? "", on: client)
            }
        }
    }

    /// The ramps that take the engine from `baseline` to this rig: empty when nothing
    /// it holds differs, nil when only a whole document will do.
    private func ramps(to encoded: EncodeResult) -> [ParamEdit]? {
        guard let baseline, let catalogue, let document = encoded.document,
              encoded.hiddenChainIDs == baselineHidden,
              channelRefusals(for: encoded).isEmpty else { return nil }
        switch EngineEdits.change(from: baseline, to: document, catalogue: catalogue) {
        case .none: return []
        case .ramps(let edits): return edits
        case .bypass, .structural: return nil
        }
    }

    private func queue(_ edits: [ParamEdit], reaching document: EngineDocument?) {
        guard !edits.isEmpty, let document else { return }
        baseline = document
        pending.add(edits)
        pump()
    }

    // MARK: Ramps

    /// Send what `pending` holds, no sooner than `streamInterval` after the last patch
    /// and never while one is on its way. Whatever is waiting goes when that time
    /// comes, so the last value of a drag is always sent.
    private func pump() {
        guard sender == nil, !pending.isEmpty, let client else { return }
        let wait = gate.wait(at: .now)
        sender = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            await self?.flush(using: client)
        }
    }

    private func flush(using client: EngineClient) async {
        // A reconnect since this was scheduled has started over with its own state.
        guard self.client === client else { return }
        if Task.isCancelled {
            sender = nil
            return
        }
        await sendPending(using: client)
        guard self.client === client else { return }
        sender = nil
        pump()
    }

    /// Everything waiting, one patch per chain.
    private func sendPending(using client: EngineClient) async {
        guard connection.isOnline, !parameterEditsPaused else {
            pending.removeAll()
            return
        }
        let tag = self.tag
        let load = loadID
        for batch in pending.take() {
            guard !Task.isCancelled, self.client === client, !parameterEditsPaused, load == loadID else { return }
            gate.sent(at: .now)
            do {
                var request = batch.request(tag: tag)
                request.ifLoad = load
                let reply = try await client.call(request, expecting: PatchResponse.self)
                guard self.client === client else { return }
                if supportsLiveParameters { await readRig(using: client) }
                else {
                    noteSeq(reply.seq)
                    if let baseline { listener?(.sent(baseline, seq: knownSeq)) }
                }
                if reply.kind == "structural" {
                    // The engine rebuilt for a parameter the schema says ramps. Streaming it
                    // would be a rebuild at every step, so it goes back to whole documents.
                    for edit in batch.edits { catalogue?.stopRamping(edit.type, edit.param) }
                }
            } catch let failure as EngineFailure {
                // A refused patch leaves the engine as it was, so the two now disagree, and
                // the whole document puts them back in step.
                lastFailure = failure
                resynchronise()
                return
            } catch {
                lost(describe(error), on: client)
                return
            }
        }
    }

    private func resynchronise() {
        baseline = nil
        pending.removeAll()
        if !ownsDocument, let client {
            suspendLiveParameters()
            Task { await readRig(using: client) }
        } else if let latest { scheduleDocument(encode(latest).document) }
    }

    // MARK: Whole documents

    /// Send the whole document once the rig has been still for `applyDebounce`.
    ///
    /// A change the engine could reach from the waiting document by ramps alone does not
    /// restart the wait: the document is encoded when it goes, so it will carry that
    /// change too. That is what lets a knob whose first step adds a node — a lane or
    /// output level leaving 0 dB — be heard 250 ms into the drag rather than after it.
    private func scheduleDocument(_ document: EngineDocument?) {
        guard applying == 0, !parameterEditsPaused else { return }
        if debounce != nil, let debounced, let document, let catalogue,
           EngineEdits.change(from: debounced, to: document, catalogue: catalogue) != .structural {
            return
        }
        debounced = document
        let load = loadID
        let seq = knownSeq
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: Self.applyDebounce)
            guard !Task.isCancelled else { return }
            await self?.debounceElapsed(load: load, seq: seq)
        }
    }

    private func debounceElapsed(load: String?, seq: Int?) async {
        debounce = nil
        debounced = nil
        guard let latest else { return }
        if supportsLiveParameters, (load != loadID || seq != knownSeq) {
            listener?(.conflict)
            if let client { await readRig(using: client) }
            return
        }
        // The rig may have come back within reach of ramps while it waited: a toggle
        // turned off again costs nothing.
        let encoded = encode(latest)
        if let bypasses = bypasses(to: encoded) {
            sendBypasses(bypasses, reaching: encoded.document)
            return
        }
        if let edits = ramps(to: encoded) {
            queue(edits, reaching: encoded.document)
            return
        }
        await apply(latest)
    }

    /// Send the whole document, and then look again at whatever changed on the way.
    ///
    /// **The device's verdict comes before the document does** (P5, D6). A rig the cost table
    /// would refuse is never sent, so the rig that is playing keeps playing and the reason is
    /// the editor's to show rather than something the player has to find in Settings. It is
    /// asked here rather than at the click, because this is the one funnel every whole document
    /// goes through: the debounced edit, a reconnect, and the resend button alike.
    ///
    /// A ramp cannot change a rig's cost — a rampable parameter is a number inside a node, and
    /// what is charged for is the units: the models, the IRs and the node types — so the
    /// streamed path above needs no gate.
    private func apply(_ rig: Rig) async {
        let base = (load: loadID, seq: knownSeq)
        let target = client
        guard !parameterEditsPaused else { return }
        if let document = encode(rig).document,
           let report = await cost(of: rig, document: document), report.isOver {
            return
        }
        applying += 1
        if target === client, !Task.isCancelled, !parameterEditsPaused {
            await send(rig, load: base.load, seq: base.seq)
        }
        applying -= 1
        guard applying == 0, connection.isOnline, let latest else { return }
        if tunerNeedsPublish {
            tunerNeedsPublish = false
            route(encode(latest))
        } else if latest != rig {
            route(encode(latest))
        }
    }

    // MARK: - Cost

    /// What the device says a rig would cost, asked before it is played and kept for the
    /// session.
    ///
    /// D9 gives the engine the table, the fit check and the refusal, and this app the showing
    /// and the refusal to activate; so this asks rather than adding costs up here, which would
    /// be the second cost model D9 rules out. Nothing is published or compiled by the question,
    /// which is what makes it safe to ask about a rig nobody has played.
    ///
    /// Nil is "no verdict", and it is not a refusal: an engine too old to know the method, a
    /// document it will not parse, a device that has gone away, or an asset the rig names that
    /// the device has not got. All of those leave the rig to go exactly as it did before, and
    /// the engine's own `over_budget` refusal is the backstop.
    func cost(of rig: Rig, document: EngineDocument) async -> RigCostReport? {
        guard connection.isOnline, let client, !costUnsupported else { return nil }
        let table = CostTableKey(status: status?.cost)
        if let known = costVerdicts.report(for: rig.id, document: document, table: table) {
            return known
        }

        do {
            let reply = try await client.call(CostRequest(document: document), expecting: CostResponse.self)
            guard let cost = reply.cost else { return nil }
            let report = RigCostReport(cost: cost, slimmedModels: reply.slimmedModels ?? [])
            costVerdicts.store(report, for: rig.id, document: document, table: table)
            return report
        } catch let failure as EngineFailure {
            if failure.code == "unknown_method" { costUnsupported = true }
            return nil
        } catch {
            lost(describe(error), on: client)
            return nil
        }
    }

    /// What the device has already said about a rig, for the library to mark and the editor to
    /// explain. Nil until it has been asked, and after an edit — see `rigDidChange`.
    func costReport(for rig: UUID) -> RigCostReport? { costVerdicts.known(rig) }

    private func send(_ rig: Rig, load: String?, seq: Int?) async {
        guard let client, connection.isOnline else { return }

        var result = encode(rig)
        result.refusals.append(contentsOf: channelRefusals(for: result))
        refusals = result.refusals

        guard result.refusals.isEmpty, let document = result.document else { return }

        isSending = true
        defer { isSending = false }

        do {
            // Ramps still waiting go first. They are relative to what the engine holds
            // now, and one sent after the document would name what it replaced.
            await sendPending(using: client)
            guard self.client === client, connection.isOnline, !parameterEditsPaused, !Task.isCancelled else { return }

            // Against what the pedal said it was playing: if another app changed it meanwhile, this is
            // refused as `conflict` and the pedal's own document is read again (D17's default).
            let applied = try await client.call(ApplyRequest(document: document, tag: tag,
                                                             ifSeq: ownsDocument ? nil : seq, ifLoad: load),
                                                expecting: ApplyResponse.self)
            guard self.client === client else { return }
            if !supportsLiveParameters { noteSeq(applied.seq) }
            lastFailure = nil
            baseline = document
            baselineHidden = result.hiddenChainIDs
            if supportsLiveParameters { await readRig(using: client) }
            else if identity != nil { listener?(.sent(document, seq: knownSeq)) }

            // A hidden chain is sent and then muted, visibly: `layout` is a viewing
            // preference, and a layout tap that silently changed what is audible is
            // the failure the grow-only layout was designed to avoid.
            let hidden = Set(result.hiddenChainIDs)
            for chain in document.chains {
                _ = try? await client.call(
                    MuteRequest(mute: hidden.contains(chain.id), chain: chain.id),
                    expecting: EmptyResponse.self)
            }
            await refreshStatus()
        } catch let failure as EngineFailure {
            // A refusal is a normal answer: the connection stays open and the running
            // plan is untouched.
            if failure.code == "conflict" || failure.code == "stale_load" {
                baseline = nil
                listener?(.conflict)
                await readRig(using: client)
                return
            }
            lastFailure = failure
        } catch {
            lost(describe(error), on: client)
        }
    }

    /// A chain bound to a channel the device does not have is refused at load, naming
    /// the chain. Saying so first is the same answer with somewhere to go.
    private func channelRefusals(for result: EncodeResult) -> [EncodeRefusal] {
        guard let document = result.document, let status else { return [] }
        let capture = status.captureChannels ?? 1
        let playback = status.playbackChannels ?? 1

        return document.chains.compactMap { chain in
            if chain.inputChannel >= capture {
                return EncodeRefusal(
                    chain: chain.name, subject: nil,
                    message: "needs input channel \(chain.inputChannel + 1), and the device is "
                           + "configured for \(capture)")
            }
            if chain.outputChannel >= playback {
                return EncodeRefusal(
                    chain: chain.name, subject: nil,
                    message: "needs output channel \(chain.outputChannel + 1), and the device is "
                           + "configured for \(playback)")
            }
            return nil
        }
    }

    /// The tuner panel is up, or down. While it is up every document this session publishes carries
    /// a tuner node after each chain's input, so the rig is silent (namchain docs/tuner.md), and the
    /// reading is polled.
    ///
    /// One structural apply per change -- one crossfade -- and never one per poll: the node's
    /// presence is a document property, not a stream. A refusal leaves the flag where it is: the
    /// panel reads `running` from the engine, so it says "the rig is not muted" rather than
    /// pretending, and the next publish tries again.
    func setTunerVisible(_ on: Bool) {
        guard on != tunerVisible else { return }
        tunerVisible = on
        tuner.setWatching(on)
        if pedalOwnsTuner {
            if !on, let opening = tunerOpening, opening.1 > .now, client === opening.2 {
                tunerOpening = nil
                let request = liveEdits.takeRequestNumber()
                let wire = TunerRequest(on: false, muted: status?.tuner?.muted ?? true,
                                        live: .init(request: request, permit: opening.0.permit, dismiss: opening.0.request))
                Task { [weak self] in
                    await self?.dismissTunerOpening(wire, using: opening.2, deadline: opening.1)
                }
                return
            }
            if !on, outputRequestInFlight {
                liveNotice = "The pedal could not confirm tuner dismissal."
                return
            }
            if status?.tuner?.on == on { return }
            requestPedalTuner(on: on, muted: status?.tuner?.muted ?? true, followsPanel: true)
            return
        }
        guard let latest else { return }
        if applying > 0 || documentEditPending {
            // A document is on its way: `scheduleDocument` will not start a second, so this goes
            // when that one lands (see `apply`).
            tunerNeedsPublish = true
            return
        }
        route(encode(latest))
    }

    func dismissClosedPedalTuner() {
        tunerOpening = nil
        tunerVisible = false
        tuner.setWatching(false)
    }

    /// Stomp the tuner's switch. One `rig.patch` per chain, because a patch names the chain it
    /// applies to; the answer is `smooth`, so the node fades the pass-through and nothing rebuilds.
    /// A refusal puts the switch back where it was.
    func setTunerMuted(_ muted: Bool) {
        if pedalOwnsTuner {
            guard tuner.reading.running, status?.tuner?.on == true else { return }
            tunerOpening = nil
            requestPedalTuner(on: true, muted: muted, followsPanel: false)
            return
        }
        Task { [weak self] in await self?.setLegacyTunerMuted(muted) }
    }

    private func requestPedalTuner(on: Bool, muted: Bool, followsPanel: Bool) {
        guard let scope = outputScope() else { return }
        let needsRevision = hello?.has("tuner_revision_guard") == true
        let revision = needsRevision ? status?.tuner?.revision : nil
        if needsRevision, revision == nil {
            liveNotice = "The pedal is catching up. Try the tuner switch again."
            return
        }
        Task { [weak self] in
            guard let self, !followsPanel || self.tunerVisible == on else { return }
            await self.submitOutputChange(scope, opensTuner: followsPanel && on) { live, _ in
                TunerRequest(on: on, muted: muted, live: live, ifTunerRevision: revision)
            }
        }
    }

    private func setLegacyTunerMuted(_ muted: Bool) async {
        guard muted != tunerMuted, let latest, let client else { return }
        tunerMuted = muted
        for (index, chain) in latest.chains.enumerated() {
            // The node id is the one the encoder gave this chain, so the two cannot drift.
            let op = PatchOp(target: .node("tuner-\(index)"),
                             param: DocumentEncoder.tunerMuteParam,
                             value: muted ? 1 : 0)
            do {
                let reply = try await client.call(PatchRequest(chain: identity?.chains[chain.id]?.id ?? chain.id.uuidString, ops: [op]),
                                                  expecting: PatchResponse.self)
                // A `structural` answer means the engine rebuilt instead of ramping -- it still
                // moved the switch, so there is nothing to undo, but the reading restarts.
                _ = reply.kind
            } catch {
                // Put the switch back: the node did not move, so neither should the button.
                tunerMuted = !muted
                lastFailure = error as? EngineFailure
                return
            }
        }
    }

    func setMuted(_ muted: Bool, chain: String?) async {
        guard let client else { return }
        if !ownsDocument, hello?.has("live_mute") == true {
            guard let scope = outputScope() else { return }
            await submitOutputChange(scope) { live, load in
                MuteRequest(mute: muted, chain: chain, ifLoad: load, live: live)
            }
        } else {
            _ = try? await client.call(MuteRequest(mute: muted, chain: chain), expecting: EmptyResponse.self)
            await refreshStatus()
        }
    }

    private func dismissTunerOpening(_ wire: TunerRequest, using client: EngineClient,
                                    deadline: ContinuousClock.Instant) async {
        guard let run = hello?.engineRunId, let connection = hello?.connection else { return }
        repeat {
            guard self.client === client, !paused, !Task.isCancelled else { return }
            if .now >= deadline { break }
            do {
                let receipt = try await client.callRaw(wire, timeout: .milliseconds(180))
                if receipt["status"]?.string == "queued" {
                    let query = LiveOutcomeRequest(engineRunId: run, connection: connection, request: wire.live.request)
                    repeat {
                        guard self.client === client, !Task.isCancelled else { return }
                        let outcome = try await client.callRaw(query, timeout: .milliseconds(180))
                        if let status = outcome["status"]?.string, status != "queued" {
                            liveNotice = status == "applied" ? nil : "The pedal did not apply tuner dismissal."
                            await refreshStatus()
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(10))
                    } while .now < deadline + .milliseconds(80)
                    liveNotice = "The pedal could not confirm tuner dismissal."
                }
                return
            } catch let failure as EngineFailure where failure.code == "busy" {
                try? await Task.sleep(for: .milliseconds(10))
            } catch {
                if self.client === client { liveNotice = "The pedal could not confirm tuner dismissal." }
                return
            }
        } while .now < deadline
        if self.client === client { liveNotice = "The tuner dismissal expired." }
    }

    private struct OutputScope {
        let client: EngineClient
        let permit: LiveParameterEdits.Permit
        let run: String
        let connection: Int
    }

    private func outputScope() -> OutputScope? {
        guard let client, !outputRequestInFlight, !paused, documentEditReady,
              let permit = livePermit, let run = hello?.engineRunId, let connection = hello?.connection else {
            liveNotice = "The pedal is catching up. Try the output switch again."
            return nil
        }
        return OutputScope(client: client, permit: permit, run: run, connection: connection)
    }

    private func submitOutputChange<Request: EngineRequest>(_ scope: OutputScope, opensTuner: Bool = false,
                                                            _ build: (LiveDocument, String) -> Request) async {
        let (client, permit) = (scope.client, scope.permit)
        guard self.client === client, !Task.isCancelled, !outputRequestInFlight, !paused,
              documentEditReady, permit.deadline > .now, permit.load == loadID, permit.seq == knownSeq else {
            if self.client === client {
                liveNotice = "The pedal is catching up. Try the output switch again."
            }
            return
        }
        outputRequestInFlight = true
        defer { outputRequestInFlight = false }
        let number = liveEdits.takeRequestNumber()
        let live = LiveDocument(request: number, permit: permit.number)
        if opensTuner, hello?.has("tuner_dismiss_open") == true {
            tunerOpening = (live, permit.deadline, client)
        }
        let wire = build(live, permit.load)
        let query = LiveOutcomeRequest(engineRunId: scope.run, connection: scope.connection, request: number)
        let unknown = "The pedal could not confirm the output change."
        do {
            _ = try await client.callRaw(wire, timeout: .milliseconds(350))
        } catch let failure as EngineFailure where failure.code != "outcome_unknown" {
            if self.client === client {
                if livePermit?.number == permit.number { livePermit = nil }
                liveNotice = failure.message
                if failure.code == "conflict" { await refreshStatus() }
            }
            return
        } catch {
            // The original request may have reached the renderer. Look up its outcome once
            // its permit window has elapsed, without resending the write.
        }
        if livePermit?.number == permit.number { livePermit = nil }
        let confirmBy = permit.deadline + .milliseconds(80)
        repeat {
            guard self.client === client, !Task.isCancelled else { return }
            let reply = try? await client.callRaw(query, timeout: .milliseconds(180))
            guard self.client === client else { return }
            if let outcome = reply.flatMap(LiveOutcome.init), outcome.status != "queued" {
                let cancelledOpening = opensTuner && !tunerVisible && outcome.status == "superseded"
                liveNotice = outcome.status == "applied" || cancelledOpening ? nil
                    : (outcome.message ?? "The output change expired or lost its target.")
                await refreshStatus()
                return
            }
            try? await Task.sleep(for: .milliseconds(15))
        } while .now < confirmBy
        if self.client === client {
            liveNotice = unknown
        }
    }

    func refreshAssets() async {
        guard let client else { return }
        if let fresh = try? await client.call(AssetsRequest(refresh: true), expecting: AssetsResponse.self) {
            assets = fresh
            // A rescan can find a model that was replaced on the device, and a node is charged
            // for the family and size the *file* declares: the table has not moved, and every
            // verdict about a rig naming that model has.
            costVerdicts.removeAll()
        }
    }

    // MARK: - Status

    private func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                try? await Task.sleep(for: Self.statusInterval)
            }
        }
    }

    private func refreshStatus() async {
        guard let client else { return }
        do {
            let fresh = try await client.call(PlainRequest("engine.status"),
                                              expecting: StatusResponse.self).status
            // The table is the one thing outside this app that a verdict depends on, and it is
            // re-measured on the device (D2, P1): a table that has moved retires every verdict
            // asked against the old one, which is also what unmarks a rig in the list.
            let table = CostTableKey(status: fresh?.cost)
            if table.isKnown, table != costTable {
                costTable = table
                costVerdicts.removeAll()
            }
            status = fresh
        } catch let error as EngineTransportError {
            lost(error.message, on: client)
        } catch {
            // A protocol-level refusal to a status call is odd but not fatal.
            lastFailure = error as? EngineFailure
        }
    }

    // MARK: - What the UI shows

    /// `ok`, `warn` or `error` — one field, derived by the engine from its issues so
    /// the light and the list cannot disagree.
    var health: String {
        guard connection.isOnline else { return "offline" }
        return status?.health ?? "warn"
    }

    var issues: [EngineIssue] { status?.issues ?? [] }

    /// Why a block plays as bypassed on the device: its model or IR isn't there. Nil
    /// offline, and for every block the device has what it needs for.
    func missingAsset(for block: UUID) -> EngineIssue? {
        guard connection.isOnline else { return nil }
        return status?.missingAsset(element: block)
    }

    /// True while the device is still crossfading into what was last sent.
    var isAdopting: Bool { status.map { !$0.isAdopted } ?? false }

    /// Whether this device can play a block at all. Unknown when offline, which is
    /// why it is an optional rather than a false.
    func canPlay(_ componentID: String) -> Bool? {
        guard connection.isOnline else { return nil }
        // A block read from the pedal's own document is one it is playing.
        if componentID.hasPrefix(DocumentDecoder.enginePrefix) { return true }
        return BlockMappings.isMapped(componentID)
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case let transport as EngineTransportError: transport.message
        case let failure as EngineFailure: failure.message
        default: String(describing: error)
        }
    }
}
