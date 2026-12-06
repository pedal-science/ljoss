import Foundation

// Turn knobs on a real namchaind through the app's own `EngineSession`, the way the
// inspector does, and say whether the engine ramped them or rebuilt.
//
// The unit tests show which edits `EngineEdits` calls ramps and what a patch looks like.
// Whether the engine agrees — that a macro's knob named by element really is ramped, and
// that a drag costs no rebuild — is a claim about two processes, so like `check-device`
// it is a tool. A second connection reads the engine's own counters, because the app's
// status type does not carry them:
//
//   `params_applied`       ramps the render thread applied
//   `transitions_started`  rebuilds, each one two plans rendered for the fade
//
// usage: check-streaming HOST PORT TOKEN-FILE

@main
enum CheckStreaming {

    private static func say(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    private struct CheckFailed: LocalizedError {
        var errorDescription: String?
    }

    private struct PhysicalPatch: EngineRequest {
        var id = ""
        let method = "rig.patch"
        var ops: [PatchOp]
        let live = Source()
        var ifLoad: String
        var chain: String
        struct Source: Encodable, Sendable {
            var request = 1
            var physical = true
        }
        enum CodingKeys: String, CodingKey {
            case id, method, ops, live, chain
            case ifLoad = "if_load"
        }
    }

    private struct LiveOutcomeReplay: EngineRequest {
        var id = ""
        let method = "rig.live.outcomes"
        let engineRunId: String
        let after: Int

        enum CodingKeys: String, CodingKey {
            case id, method, after
            case engineRunId = "engine_run_id"
        }
    }

    @MainActor
    private static func expect(_ description: String, _ satisfied: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if try await satisfied() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw CheckFailed(errorDescription: description)
    }

    /// The fixture's proxy forwards app requests continuously and holds engine-to-app frames
    /// while the marker exists. The physical probe connects directly to the isolated renderer.
    @MainActor
    private static func guarded(host: String, port: UInt16, directPort: UInt16,
                                token: String, marker: URL) async throws {
        guard host == "127.0.0.1" else { throw CheckFailed(errorDescription: "guarded fixture requires loopback") }
        let probe = EngineClient(host: host, port: directPort, token: token, clientName: "fixture-pedal")
        let hello = try await probe.connect()
        var fixture = TestRigs.streaming()
        let crossChain = hello.has("live_cross_chain")
        let secondChainIndex = crossChain ? 1 : 0
        if crossChain {
            fixture.layout = .dual
            var voice = SignalChain(name: "Vocal", source: .vocal)
            voice.elements = [RigFactory.block("util.gain")]
            fixture.chains.append(voice)
        } else if hello.has("live_batches") {
            fixture.chains[0].elements.insert(.block(Block(componentID: "util.gain")), at: 1)
        }
        guard hello.has("live_params"), let document = DocumentEncoder.encode(fixture).document,
              let chain = document.chains.first, let node = chain.nodes.first(where: { $0.type == "nc.gain" }) else {
            throw CheckFailed(errorDescription: "guarded fixture needs a gain and a live_params engine")
        }
        _ = try await probe.call(ApplyRequest(document: document), expecting: ApplyResponse.self)
        let initial = try await probe.callRaw(PlainRequest("rig.get"))
        guard let load = initial["load_id"]?.string else { throw CheckFailed(errorDescription: "missing load scope") }
        let session = EngineSession(settings: EngineSettings(host: host, port: port, token: token), clientName: "ljoss")
        defer {
            session.disconnect()
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: marker.appendingPathExtension("upstream"))
        }
        var observed: JSONValue?
        var observedRig: Rig?
        var blockID: UUID?
        var secondBlockID: UUID?
        session.listener = { news in
            let update: JSONValue
            let seq: Int?
            switch news {
            case .rig(let document, let revision):
                update = document
                seq = revision
            case .event(.replaced(let revision, _, _, let document?, _, _)):
                update = document
                seq = revision
            case .event(.params(let values, _)):
                guard let observed else { return }
                update = observed.applying(values)
                seq = values.compactMap(\.seq).max()
            default:
                return
            }
            let decoded = DocumentDecoder.decode(update, templates: [])
            observed = update
            observedRig = decoded.rig
            blockID = decoded.rig.allBlocks.first?.id
            if crossChain {
                secondBlockID = decoded.rig.chains.dropFirst().first?.elements.first?.id
            } else {
                secondBlockID = decoded.rig.allBlocks.dropFirst().first?.id
            }
            session.adopt(rig: decoded.rig, identity: decoded.identity, document: EngineDocument(json: update), seq: seq)
        }
        await session.connect()
        try await expect("no live permit after the snapshot") { session.liveFeedbackReady && blockID != nil }
        guard let blockID else { throw CheckFailed(errorDescription: "gain block was not decoded") }
        func change(_ value: Double, _ gesture: UUID) throws {
            guard session.changeParameter(value, token: gesture, editRig: { rig in
                rig.mutateBlock(id: blockID) { $0.values["gain_db"] = .number(value) }
            }) else { throw CheckFailed(errorDescription: "gain did not use guarded routing") }
        }
        func visibleGain() -> Double? {
            observed?["chains"]?.array?.first?["nodes"]?.array?
                .first { $0["id"]?.string == node.id }?["gain_db"]?.double
        }

        let first = UUID()
        session.beginParameterGesture(first)
        try change(-8, first)
        guard session.parameterPreview(first) == -8, visibleGain() != -8 else {
            throw CheckFailed(errorDescription: "pending motion replaced the confirmed value")
        }
        try await expect("healthy edit did not reach the confirmed view") {
            visibleGain() == -8 && session.parameterPreview(first) == nil
        }
        for step in 1...120 {
            guard !session.parameterEditsPaused else {
                throw CheckFailed(errorDescription: "a healthy drag paused during permit renewal")
            }
            try change(-8 + Double(step) / 120, first)
            try await Task.sleep(for: .milliseconds(10))
        }
        try await expect("continuous motion did not reach its final value") { visibleGain() == -7 }
        say("healthy-edit: preview followed by the renderer's applied value")

        let move = PhysicalPatch(ops: [.init(target: .node(node.id), param: "gain_db", value: -2)],
                                 ifLoad: load, chain: chain.id)
        _ = try await probe.callRaw(move)
        try await expect("physical value did not reach the app") { visibleGain() == -2 }
        try change(-12, first)
        session.endParameterGesture(first)
        try await Task.sleep(for: .milliseconds(100))
        let afterTakeover = try await engineValue(probe, node: node.id, param: "gain_db")
        guard afterTakeover == -2 else { throw CheckFailed(errorDescription: "the held app gesture retook the control") }
        say("physical-takeover: expression displaced the drag and its later samples")

        if hello.has("live_batches") {
            let otherChain = document.chains[secondChainIndex]
            guard let secondBlockID, let run = hello.engineRunId,
                  let second = otherChain.nodes.filter({ $0.type == "nc.gain" }).dropFirst(crossChain ? 0 : 1).first else {
                throw CheckFailed(errorDescription: "the batch fixture did not decode both gains")
            }
            try await expect("no fresh permit after physical takeover") { session.liveFeedbackReady }
            let before = try await probe.callRaw(PlainRequest("rig.get"))["outcome_cursor"]?.int ?? 0
            let compound = UUID()
            session.beginParameterGesture(compound)
            let handled = session.changeParameter(-6, token: compound) { rig in
                rig.mutateBlock(id: blockID) { $0.values["gain_db"] = .number(-6) }
                rig.mutateBlock(id: secondBlockID) { $0.values["gain_db"] = .number(3) }
            }
            session.endParameterGesture(compound)
            guard handled else { throw CheckFailed(errorDescription: "the compound gesture missed guarded routing") }
            do {
                try await expect("the view never confirmed both values of the compound gesture") {
                    let nodes = observed?["chains"]?.array?.dropFirst(secondChainIndex).first?["nodes"]?.array ?? []
                    return visibleGain() == -6 && nodes.first { $0["id"]?.string == second.id }?["gain_db"]?.double == 3
                }
            } catch {
                let firstValue = try await engineValue(probe, node: node.id, param: "gain_db")
                let secondValue = try await engineValue(probe, node: second.id, param: "gain_db", chain: secondChainIndex)
                throw CheckFailed(errorDescription: "\(error.localizedDescription). Engine values \(String(describing: firstValue)) and \(String(describing: secondValue)). \(session.liveNotice ?? "No refusal reported.")")
            }
            let replay = try await probe.callRaw(LiveOutcomeReplay(engineRunId: run, after: before))
            let results = replay["results"]?.array ?? []
            let changes = results.first?["changes"]?.array ?? []
            guard results.count == 1, results.first?["status"]?.string == "applied",
                  changes.count == 2, Set(changes.compactMap { $0["chain"]?.string }) == Set([chain.id, otherChain.id]) else {
                throw CheckFailed(errorDescription: "the renderer did not report one two-value outcome")
            }
            let caseID = crossChain ? "cross-chain-parameter-batch" : "atomic-parameter-batch"
            say("\(caseID): two values in one engine outcome and confirmed view")
        }

        let stalled = UUID()
        session.beginParameterGesture(stalled)
        try Data().write(to: marker)
        try change(-5, stalled)
        try await expect("ljoss did not pause with only upstream traffic flowing") { session.parameterEditsPaused }
        let beforeRecovery = try await engineValue(probe, node: node.id, param: "gain_db")
        try change(-15, stalled)
        try FileManager.default.removeItem(at: marker)
        try await expect("feedback recovery did not read a fresh snapshot") {
            session.liveFeedbackReady && visibleGain() == beforeRecovery
        }
        try change(-18, stalled)
        session.endParameterGesture(stalled)
        try await Task.sleep(for: .milliseconds(100))
        let recovered = try await engineValue(probe, node: node.id, param: "gain_db")
        guard recovered == beforeRecovery else { throw CheckFailed(errorDescription: "a suspended gesture was replayed") }
        let fresh = UUID()
        session.beginParameterGesture(fresh)
        try change(-3, fresh)
        session.endParameterGesture(fresh)
        try await expect("a fresh gesture did not work after recovery") { visibleGain() == -3 }
        say("feedback-loss: downstream stall paused edits, recovered by reading, and required a new gesture")

        if hello.has("live_documents"), let run = hello.engineRunId {
            try await expect("no current graph permit") { session.documentEditReady }
            guard let base = observedRig else { throw CheckFailed(errorDescription: "no confirmed graph") }
            let cursor = try await probe.callRaw(PlainRequest("rig.get"))["outcome_cursor"]?.int ?? 0
            var edited = base
            edited.chains[0].elements.append(.block(Block(componentID: "util.gain")))
            session.rigDidChange(edited, from: base)
            guard session.documentEditPending, observedRig?.allBlocks.count == base.allBlocks.count else {
                throw CheckFailed(errorDescription: "the pending graph was reported as confirmed")
            }
            try await expect("the confirmed view never adopted the graph edit") {
                !session.documentEditPending && observedRig?.allBlocks.count == base.allBlocks.count + 1
            }
            let replay = try await probe.callRaw(LiveOutcomeReplay(engineRunId: run, after: cursor))
            let outcomes = replay["results"]?.array ?? []
            guard outcomes.count == 1, outcomes[0]["status"]?.string == "applied",
                  outcomes[0]["operation"]?.string == "document" else {
                throw CheckFailed(errorDescription: "the graph edit missed the guarded path")
            }
            say("timely-structural-edit: the editor confirms a renderer-adopted graph")

            try await expect("no permit for the updated graph") { session.documentEditReady }
            guard let current = observedRig else { throw CheckFailed(errorDescription: "no updated graph") }
            let outbound = marker.appendingPathExtension("upstream")
            try Data().write(to: outbound)
            var delayed = current
            delayed.chains[0].elements.append(.block(Block(componentID: "util.gain")))
            session.rigDidChange(delayed, from: current)
            guard session.documentEditPending else { throw CheckFailed(errorDescription: "graph was not submitted") }
            try await Task.sleep(for: .milliseconds(280))
            try FileManager.default.removeItem(at: outbound)
            try await expect("the stale graph was not refused and reconciled") {
                !session.documentEditPending && session.documentEditReady && session.liveNotice != nil
            }
            guard observedRig?.allBlocks.count == current.allBlocks.count else {
                throw CheckFailed(errorDescription: "a delayed graph was applied or replayed")
            }
            say("structural-edit-delivery-timeout: delayed intent never replaced the confirmed graph")

            let beforeDrop = try await probe.callRaw(PlainRequest("rig.get"))["outcome_cursor"]?.int ?? 0
            try Data().write(to: marker)
            session.rigDidChange(delayed, from: current)
            guard session.documentEditPending else { throw CheckFailed(errorDescription: "new graph edit was not submitted") }
            try await expect("graph was not applied while feedback was held") {
                let reply = try await probe.callRaw(LiveOutcomeReplay(engineRunId: run, after: beforeDrop))
                return reply["results"]?.array?.first?["status"]?.string == "applied"
            }
            try await expect("graph edits did not pause while the engine continued") { session.parameterEditsPaused }
            guard observedRig?.allBlocks.count == current.allBlocks.count else {
                throw CheckFailed(errorDescription: "graph changed visibly without confirmation")
            }
            try FileManager.default.removeItem(at: marker)
            try await expect("confirmed graph was not recovered from the pedal") {
                !session.documentEditPending && session.documentEditReady
                    && observedRig?.allBlocks.count == current.allBlocks.count + 1
            }
            let afterDrop = try await probe.callRaw(LiveOutcomeReplay(engineRunId: run, after: beforeDrop))
            guard afterDrop["results"]?.array?.count == 1 else {
                throw CheckFailed(errorDescription: "the outstanding graph edit was sent again")
            }
            say("feedback-loss: the submitted graph was confirmed once when feedback returned")
        }

        let retired = UUID()
        session.beginParameterGesture(retired)
        try change(-9, retired)
        session.disconnect()
        var another = document
        another.name = "D17 second rig"
        _ = try await probe.call(ApplyRequest(document: another), expecting: ApplyResponse.self)
        _ = try await probe.call(ApplyRequest(document: document), expecting: ApplyResponse.self)
        let returned = try await probe.callRaw(PlainRequest("rig.get"))
        guard returned["load_id"]?.string != load else {
            throw CheckFailed(errorDescription: "fixture did not reactivate the first rig")
        }
        let restoredGain = try await engineValue(probe, node: node.id, param: "gain_db")
        await session.connect()
        try await expect("reconnection did not read the returning rig") {
            session.liveFeedbackReady && visibleGain() == restoredGain
        }
        try change(-19, retired)
        try await Task.sleep(for: .milliseconds(100))
        let afterReconnect = try await engineValue(probe, node: node.id, param: "gain_db")
        guard afterReconnect == restoredGain else {
            throw CheckFailed(errorDescription: "an old gesture crossed the rig reactivation")
        }
        say("return-to-rig: a fresh load was observed and the old gesture stayed cancelled")
        await probe.close()
    }

    @MainActor
    private static func managedSelection(host: String, port: UInt16, httpPort: UInt16,
                                         token: String, marker: URL) async throws {
        guard host == "127.0.0.1" else { throw CheckFailed(errorDescription: "selection fixture requires loopback") }
        let client = PedalClient(host: host, port: Int(httpPort), token: token)
        let info = try await client.info()
        let pedal = PedalSession(record: KnownPedal(id: info.id, name: info.name, host: host,
                                                    httpPort: Int(httpPort), enginePort: Int(port)), token: token)
        let bypassMarker = marker.appendingPathExtension("bypass")
        pedal.isShown = true
        pedal.start()
        defer {
            pedal.stop()
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: bypassMarker)
        }
        do {
            try await expect("no selection permit for Clean") {
                pedal.canSelect && pedal.running?.rig == "Clean" && pedal.engine.supportsLiveSelection
            }
        } catch {
            throw CheckFailed(errorDescription: "no selection permit for Clean (pedald: \(pedal.link), "
                              + "renderer: \(pedal.engine.connection), rig: \(pedal.running?.rig ?? "none"), "
                              + "feedback ready: \(pedal.selectionFeedbackReady), "
                              + "timed selection: \(pedal.engine.supportsLiveSelection))")
        }
        let cleanLoad = pedal.engine.loadID
        try Data().write(to: marker)
        pedal.play("Lead")
        guard pedal.selectionPendingName == "Lead", pedal.running?.rig == "Clean" else {
            throw CheckFailed(errorDescription: "the app did not keep the confirmed rig while the request was pending")
        }
        try await Task.sleep(for: .milliseconds(350))
        try FileManager.default.removeItem(at: marker)
        try await expect("the expired click was not refused") {
            pedal.selectionPendingName == nil && pedal.notice?.contains("expired") == true
        }
        guard pedal.running?.rig == "Clean", pedal.engine.loadID == cleanLoad else {
            throw CheckFailed(errorDescription: "a delayed click changed the load")
        }
        try await expect("no fresh permit after expiry") { pedal.canSelect }
        pedal.play("Lead")
        try await expect("a fresh click did not select Lead") {
            pedal.selectionPendingName == nil && pedal.running?.rig == "Lead"
                && pedal.decoded?.rig.name == "Lead" && pedal.engine.loadID != cleanLoad && pedal.notice == nil
        }
        say("app-selection-expires-in-transit: the stale click was refused and a fresh click selected Lead")

        try await expect("no confirmed dry bypass offer") {
            pedal.running?.outputBypass.map { pedal.canSetOutputBypass(from: $0) } == true
        }
        guard let initialRoute = pedal.running?.outputBypass, initialRoute.latched == false else {
            throw CheckFailed(errorDescription: "the bypass fixture must start on the rig route")
        }
        try Data().write(to: bypassMarker)
        try await expect("ljoss still offered dry bypass after route feedback stalled") {
            pedal.bypassFeedbackStalled && !pedal.canSetOutputBypass(from: initialRoute)
        }
        guard pedal.engine.liveFeedbackReady, pedal.canSelect else {
            throw CheckFailed(errorDescription: "unrelated engine and selection feedback lost during the bypass test")
        }
        pedal.setOutputBypass(true, from: initialRoute)
        try FileManager.default.removeItem(at: bypassMarker)
        try await expect("bypass feedback did not recover") {
            pedal.running?.outputBypass.map { pedal.canSetOutputBypass(from: $0) } == true
        }
        let recoveredRoute = try await client.get("/bypass", as: PedalOutputBypass.self)
        guard recoveredRoute.revision == initialRoute.revision, recoveredRoute.latched == false,
              let observed = pedal.running?.outputBypass else {
            throw CheckFailed(errorDescription: "a stale bypass click changed the route after recovery")
        }
        pedal.setOutputBypass(true, from: observed)
        try await expect("a fresh bypass click did not latch dry") {
            pedal.running?.outputBypass?.latched == true
        }
        try await expect("ljoss did not get a fresh offer for the dry route") {
            pedal.running?.outputBypass.map { pedal.canSetOutputBypass(from: $0) } == true
        }
        guard let dry = pedal.running?.outputBypass else {
            throw CheckFailed(errorDescription: "the dry route could not be read")
        }
        pedal.setOutputBypass(false, from: dry)
        try await expect("a fresh bypass click did not clear dry") {
            pedal.running?.outputBypass?.latched == false
        }
        say("bypass feedback loss: ljoss let its offer expire, dropped the stale click and applied a fresh click")

        try await expect("no guarded tuner scope") {
            pedal.engine.pedalOwnsTuner && pedal.engine.documentEditReady
                && pedal.engine.status?.tuner?.revision != nil
        }
        pedal.engine.setTunerVisible(true)
        try await expect("the panel did not activate the pedal tuner") {
            pedal.engine.status?.tuner?.on == true && pedal.engine.tuner.reading.running
                && pedal.engine.documentEditReady
        }
        pedal.engine.setTunerMuted(false)
        try await expect("the pedal did not apply the tuner mute switch") {
            pedal.engine.status?.tuner?.muted == false && pedal.engine.documentEditReady
        }
        pedal.engine.setTunerVisible(false)
        try await expect("the panel did not dismiss the pedal tuner") {
            pedal.engine.status?.tuner?.on == false
        }
        say("guarded tuner: ljoss opened, adjusted and dismissed the observed pedal tuner")

        try await expect("no current permit for create-and-select") { pedal.canSelect }
        let leadLoad = pedal.engine.loadID
        try Data().write(to: marker)
        pedal.newRig(named: "Slow")
        try await Task.sleep(for: .milliseconds(350))
        try FileManager.default.removeItem(at: marker)
        try await expect("the app did not report the split result of the slow commit") {
            pedal.rigs.contains(where: { $0.name == "Slow" })
                && pedal.notice?.contains("The library changed") == true
                && pedal.notice?.contains("too old") == true
        }
        guard pedal.running?.rig == "Lead", pedal.engine.loadID == leadLoad else {
            throw CheckFailed(errorDescription: "a slow create changed the playing preset after expiry")
        }
        say("library-create-commits-after-selection-expires: the app shows the stored preset and keeps Lead confirmed")

        let editor = EngineClient(host: host, port: port, token: token, clientName: "fixture-editor")
        let hello = try await editor.connect()
        guard hello.has("live_history"), let leadLoad else {
            throw CheckFailed(errorDescription: "managed fixture needs retained history on the current load")
        }
        try await expect("Lead's library revision was missing") {
            pedal.rigs.first(where: { $0.name == "Lead" })?.revision != nil
        }
        guard let previousLibraryRevision = pedal.rigs.first(where: { $0.name == "Lead" })?.revision else {
            throw CheckFailed(errorDescription: "Lead's library entry went away")
        }
        try await expect("the playing preset was not bound to history") {
            try await editor.callRaw(PlainRequest("rig.get"))["edit_feed"]?["preset_id"]?.string != nil
        }
        let before = try await editor.callRaw(PlainRequest("rig.get"))
        guard let revision = before["seq"]?.int, let position = before["edit_feed"]?["head"]?.int else {
            throw CheckFailed(errorDescription: "the playing preset lacked a revision or feed position")
        }
        let permit = try await editor.call(LivePermitRequest(ifLoad: leadLoad, ifSeq: revision, ttlMs: 250),
                                           expecting: LivePermitResponse.self)
        let patch = PatchRequest(chain: "main", ops: [PatchOp(target: .node("gain"), param: "gain_db", value: 6)],
                                 ifLoad: leadLoad, live: LivePatch(request: 1, permit: permit.permit,
                                                                  gesture: 1, sample: 1, begin: true))
        _ = try await editor.callRaw(patch)
        try await expect("the other app's retained edit did not become available to Undo") {
            guard pedal.canUndo else { return false }
            let got = try await editor.callRaw(PlainRequest("rig.get"))
            return got["edit_feed"]?["acknowledged"]?.int == position + 1
        }

        let editedHead = pedal.history?.head
        pedal.undo()
        guard pedal.historyStepPending else {
            throw CheckFailed(errorDescription: "Undo did not show a pending history request")
        }
        try await expect("the renderer did not adopt Undo and advance shared history") {
            guard pedal.canRedo, pedal.history?.head != editedHead, pedal.engine.loadID == leadLoad else { return false }
            let got = try await editor.callRaw(PlainRequest("rig.get"))
            guard got["edit_feed"]?["acknowledged"]?.int == position + 2 else { return false }
            return try await engineValue(editor, node: "gain", param: "gain_db") == 0
        }
        let undoneHead = pedal.history?.head
        pedal.redo()
        try await expect("the renderer did not adopt Redo on the same load") {
            guard pedal.canUndo, !pedal.canRedo, pedal.history?.head != undoneHead,
                  pedal.engine.loadID == leadLoad else { return false }
            let got = try await editor.callRaw(PlainRequest("rig.get"))
            guard got["edit_feed"]?["head"]?.int == position + 3 else { return false }
            return try await engineValue(editor, node: "gain", param: "gain_db") == 6
        }
        say("shared history: ljoss undid and redid the other app's edit on the same load")
        await pedal.rename("Lead", to: "Stale rename", revision: previousLibraryRevision)
        guard pedal.notice?.contains("This preset changed") == true,
              pedal.engine.loadID == leadLoad,
              pedal.rigs.contains(where: { $0.name == "Lead" }),
              !pedal.rigs.contains(where: { $0.name == "Stale rename" }) else {
            throw CheckFailed(errorDescription: "stale rename did not leave the newer preset and load intact")
        }
        say("conditional library changes: ljoss reports that another client saved a newer preset")
    }

    private struct Counters: Decodable {
        var paramsApplied: Int?
        var paramsStale: Int?
        var transitionsStarted: Int?
        var generation: Int?
        var audibleGeneration: Int?
        var transitionActive: Bool?
        var rigName: String?
    }

    private struct CountersResponse: Decodable { var status: Counters? }

    private static func counters(_ probe: EngineClient) async throws -> Counters {
        try await probe.call(PlainRequest("engine.status"), expecting: CountersResponse.self).status
            ?? Counters()
    }

    /// The same rig with one value of the block at `index` changed.
    private static func setting(_ rig: Rig, block index: Int, _ key: String, _ value: ParamValue) -> Rig {
        var copy = rig
        guard case .block(var block) = copy.chains[0].elements[index] else { return copy }
        block.values[key] = value
        copy.chains[0].elements[index] = .block(block)
        return copy
    }

    /// The engine's parse of the document it is running. `rig.get` writes every parameter
    /// inline on its node, beside `id`, `type` and `element`, and each of those is a
    /// number, a string or a flag, so a node decodes as a map of `EngineValue`s.
    private struct GetResponse: Decodable {
        struct Document: Decodable { var chains: [Chain]? }
        struct Chain: Decodable { var nodes: [[String: EngineValue]]? }
        var document: Document?
    }

    private static func engineValue(_ probe: EngineClient, node: String, param: String, chain: Int = 0) async throws -> Double? {
        let got = try await probe.call(PlainRequest("rig.get"), expecting: GetResponse.self)
        let found = got.document?.chains?.dropFirst(chain).first?.nodes?.first { $0["id"] == .string(node) }
        guard case .number(let value)? = found?[param] else { return nil }
        return value
    }

    /// D17, O7: edit what the pedal is playing, from its own document, as ljoss does now. Knobs go as
    /// tagged ramps, a bypass as a `bypass` op, and a structural edit made against a document that has
    /// since moved on is refused as `conflict` and read again.
    @MainActor
    static func editThroughThePedal(session: EngineSession, host: String, port: UInt16, token: String) async throws -> [String] {
        var failures: [String] = []
        let watcher = EngineClient(host: host, port: port, token: token, clientName: "check-watch")
        _ = try await watcher.connect()
        _ = try await watcher.call(SubscribeRequest(events: ["rig", "params"], minIntervalMs: 0, echo: true, documents: true),
                                   expecting: EmptyResponse.self)
        let seen = Task { () -> [EngineEvent] in
            var events: [EngineEvent] = []
            for await event in watcher.events { events.append(event) }
            return events
        }

        var conflicts = 0
        var heldDocument: JSONValue?
        session.tagProvider = { "gesture:check-streaming" }
        @discardableResult
        func adopt(_ document: JSONValue, seq: Int?) -> DecodedRig {
            heldDocument = document
            let decoded = DocumentDecoder.decode(document, templates: [])
            session.adopt(rig: decoded.rig, identity: decoded.identity, document: EngineDocument(json: document),
                          seq: seq)
            return decoded
        }
        session.listener = { news in
            switch news {
            case .rig(let document, let seq):
                adopt(document, seq: seq)
            case .event(.params(let values, _)):
                if let heldDocument { adopt(heldDocument.applying(values), seq: values.compactMap(\.seq).max()) }
            case .event(.patched(let seq, _, _, let document?, _, _)),
                 .event(.replaced(let seq, _, _, let document?, _, _)):
                adopt(document, seq: seq)
            case .conflict:
                conflicts += 1
            default:
                break
            }
        }
        session.disconnect()
        session.ownsDocument = false
        await session.connect()
        func readRunning() async throws -> (JSONValue, Int?, String?) {
            let reply = try await watcher.callRaw(PlainRequest("rig.get"))
            return (reply["document"] ?? .null, reply["seq"]?.int, reply["load_id"]?.string)
        }

        let initial = try await readRunning()
        var decoded = adopt(initial.0, seq: initial.1)
        try await expect("the app is still waiting for its snapshot") { !session.parameterEditsPaused }
        guard let again = DocumentEncoder.encode(decoded.rig, identity: decoded.identity).document,
              let held = EngineDocument(json: (try await watcher.callRaw(PlainRequest("rig.get")))["document"] ?? .null),
              again.normalized == held.normalized else {
            return ["the running document doesn't encode back to itself"]
        }
        say("pedal      the running document decodes and encodes back to itself")

        // A knob on the gain block, which the pedal's document holds as an engine block.
        var rig = decoded.rig
        guard case .block(let gainBlock) = rig.chains[0].elements[0] else { return ["no first block"] }
        for step in 0...20 {
            rig.mutateBlock(id: gainBlock.id) { $0.values["gain_db"] = .number(-12 + Double(step) * 0.5) }
            session.rigDidChange(rig)
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))

        // The other way from where it is: a bypass op.
        rig.mutateBlock(id: gainBlock.id) { $0.isEnabled.toggle() }
        session.rigDidChange(rig)
        try await Task.sleep(for: .milliseconds(400))

        // Use the saved preconditions of a structural draft after another app changes the rig.
        // The app watches the new revision, so submit the stale draft explicitly to test refusal.
        let base = try await readRunning()
        decoded = DocumentDecoder.decode(base.0, templates: [])
        rig = decoded.rig
        let chain = decoded.identity.chains[rig.chains[0].id]?.id ?? ""
        let gainNode = decoded.identity.engineNodes[gainBlock.id]?.first?["id"]?.string ?? ""
        let enabled = rig.chains[0].elements.first?.asBlock?.isEnabled ?? true
        _ = try await watcher.call(PatchRequest(chain: chain, ops: [PatchOp(bypass: enabled, node: gainNode)], tag: "other-app"),
                                   expecting: PatchResponse.self)
        rig.chains[0].elements.removeLast()
        if let stale = DocumentEncoder.encode(rig, identity: decoded.identity).document {
            do {
                _ = try await watcher.call(ApplyRequest(document: stale, ifSeq: base.1, ifLoad: base.2),
                                          expecting: ApplyResponse.self)
            } catch let failure as EngineFailure where failure.code == "conflict" {
                conflicts += 1
            }
        }

        seen.cancel()
        await watcher.close()
        let events = await seen.value
        let tagged = events.flatMap { event -> [EngineParamValue] in
            if case .params(let values, _) = event { return values.filter { $0.origin.tag == "gesture:check-streaming" } }
            return []
        }
        let bypassOps = events.filter { event in
            if case .patched(_, _, let ops, _, let origin, _) = event {
                return origin.tag == "gesture:check-streaming" && ops.contains { $0["op"]?.string == "bypass" }
            }
            return false
        }
        say("pedal      \(tagged.count) tagged ramp value(s), \(bypassOps.count) bypass patch(es), \(conflicts) conflict(s)")
        if tagged.isEmpty { failures.append("no knob value arrived tagged with its gesture") }
        if bypassOps.isEmpty { failures.append("the bypass didn't go as a bypass op") }
        if conflicts != 1 { failures.append("a stale structural edit gave \(conflicts) conflict(s), not 1") }
        return failures
    }

    @MainActor
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 3 || arguments.count == 6, let port = UInt16(arguments[1]),
              // FileHandle, not String(contentsOfFile:), which can't open a pipe such as
              // <(ssh host cat token): the token need never be written to a file.
              let data = FileHandle(forReadingAtPath: arguments[2])?.readDataToEndOfFile(),
              let token = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines) else {
            FileHandle.standardError.write(Data("usage: check-streaming HOST PORT TOKEN-FILE\n".utf8))
            exit(2)
        }
        let host = arguments[0]
        if arguments.count == 6 {
            guard let fixturePort = UInt16(arguments[4]) else { exit(2) }
            let marker = URL(fileURLWithPath: arguments[5])
            do {
                switch arguments[3] {
                case "--guarded":
                    try await guarded(host: host, port: port, directPort: fixturePort, token: token, marker: marker)
                case "--managed-selection":
                    try await managedSelection(host: host, port: port, httpPort: fixturePort, token: token, marker: marker)
                default: exit(2)
                }
                exit(0)
            } catch {
                say("FAILED: \(error.localizedDescription)")
                exit(1)
            }
        }

        let session = EngineSession(settings: EngineSettings(host: host, port: port, token: token))
        session.ownsDocument = true
        await session.connect()
        guard session.connection.isOnline else {
            say("FAILED: the session did not come online: \(session.connection)")
            exit(1)
        }
        let probe = EngineClient(host: host, port: port, token: token)

        do {
            let hello = try await probe.connect()

            // The rig goes as a whole document once it has been still for the debounce.
            var rig = TestRigs.streaming()
            session.rigDidChange(rig)
            var settled = false
            for _ in 1...100 {
                try await Task.sleep(for: .milliseconds(50))
                let now = try await counters(probe)
                if now.rigName == rig.name, now.audibleGeneration == now.generation,
                   now.transitionActive != true {
                    settled = true
                    break
                }
            }
            guard settled else {
                say("FAILED: the rig never became audible: \(session.lastFailure?.message ?? "no refusal")")
                exit(1)
            }
            // The apply's own crossfade is counted when the render thread starts it, which can be after the
            // generations agree: the drag is measured from once the counters have stopped moving.
            var before = try await counters(probe)
            for _ in 1...20 {
                try await Task.sleep(for: .milliseconds(100))
                let now = try await counters(probe)
                if now.transitionsStarted == before.transitionsStarted, now.transitionActive != true { break }
                before = now
            }
            say("applied    '\(rig.name)', generation \(before.generation ?? -1), "
                + "\(before.transitionsStarted ?? 0) rebuild(s) so far")

            // A drag of two seconds, one step every 10 ms, turning three knobs at once: a
            // primitive and two macros.
            let steps = 200
            for step in 0...steps {
                let t = Double(step) / Double(steps)
                rig = setting(rig, block: 0, "gain", .number(-12 + 12 * t))
                rig = setting(rig, block: 1, "lowgain", .number(-6 + 12 * t))
                rig = setting(rig, block: 2, "mix", .number(10 + 50 * t))
                session.rigDidChange(rig)
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(300))
            let after = try await counters(probe)
            let ramps = (after.paramsApplied ?? 0) - (before.paramsApplied ?? 0)
            let rebuilds = (after.transitionsStarted ?? 0) - (before.transitionsStarted ?? 0)
            let stale = (after.paramsStale ?? 0) - (before.paramsStale ?? 0)
            say("drag       \(steps + 1) steps of three knobs: \(ramps) ramps applied, "
                + "\(rebuilds) rebuild(s), \(stale) stale")
            if rebuilds != 0, let status = try? await probe.callRaw(PlainRequest("engine.status")) {
                say("           last transitions: \(String(decoding: (status["status"]?["last_transitions"] ?? .null).data(), as: UTF8.self))")
            }

            // The engine's document has followed the ramps to the final values, which is
            // what a later structural edit is built from.
            let ids = rig.chains[0].elements.map { $0.id.uuidString }
            let gain = try await engineValue(probe, node: "\(ids[0])-gain", param: "gain_db")
            let band = try await engineValue(probe, node: "\(ids[1])-eq", param: "gain1")
            let mix = try await engineValue(probe, node: "\(ids[2])-delay", param: "mix")
            say("engine     gain_db \(gain.map { "\($0)" } ?? "?"), gain1 \(band.map { "\($0)" } ?? "?"), "
                + "mix \(mix.map { "\($0)" } ?? "?")")
            let landed = gain.map { abs($0 - 0) < 1e-9 } == true
                && band.map { abs($0 - 6) < 1e-9 } == true
                && mix.map { abs($0 - 0.6) < 1e-9 } == true

            // A bypass goes as the whole document. An engine with `bypass_ramp` sees that
            // only the flag moved and crossfades the block in the plan it is playing, so it
            // rebuilds nothing; an older one rebuilds once.
            let bypassRamps = hello.has("bypass_ramp")
            if case .block(var block) = rig.chains[0].elements[0] {
                block.isEnabled = false
                rig.chains[0].elements[0] = .block(block)
            }
            session.rigDidChange(rig)
            try await Task.sleep(for: .milliseconds(700))
            let bypassed = try await counters(probe)
            let bypassRebuilds = (bypassed.transitionsStarted ?? 0) - (after.transitionsStarted ?? 0)
            say("bypass     \(bypassRebuilds) rebuild(s)" + (bypassRamps ? " (the engine ramps a bypass)" : ""))

            var failures: [String] = []
            failures += try await editThroughThePedal(session: session, host: host, port: port, token: token)
            if rebuilds != 0 { failures.append("the drag rebuilt \(rebuilds) time(s)") }
            if ramps < steps / 2 { failures.append("only \(ramps) ramps reached the engine") }
            if !landed { failures.append("the engine's document did not end at the final values") }
            let expected = bypassRamps ? 0 : 1
            if bypassRebuilds != expected {
                failures.append("the bypass rebuilt \(bypassRebuilds) time(s), not \(expected)")
            }
            if let failure = session.lastFailure { failures.append("the engine refused: \(failure.message)") }
            if failures.isEmpty {
                say("OK")
                exit(0)
            }
            say("FAILED: " + failures.joined(separator: "; "))
            exit(1)
        } catch {
            say("FAILED: \(error)")
            exit(1)
        }
    }
}
