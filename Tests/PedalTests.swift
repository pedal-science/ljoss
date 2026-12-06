import Foundation

// Talking to pedald and following the engine (D17, O6): the event stream's format, pedald's
// answers, which known pedal an announcement is, and the engine's own event frames.

// MARK: - SSEParser

func testSSEParserJoinsWhatArrivesInPieces() {
    var parser = SSEParser()
    var events = parser.feed(Data("id: r-1\nevent: hel".utf8))
    check(events.isEmpty, "SSE: nothing is dispatched before the blank line")
    events += parser.feed(Data("lo\ndata: {\"a\":\r\ndata: 1}\r\n\r\n: ka\n\nevent: resync\ndata: {}\n\n".utf8))
    check(events.count == 2, "SSE: two events, the comment and its blank line dispatch nothing")
    check(events.first?.name == "hello" && events.first?.id == "r-1", "SSE: name and id across the split")
    check(events.first?.data == "{\"a\":\n1}", "SSE: data lines join with a newline, CRLF or LF")
    check(events.last?.name == "resync" && events.last?.id == "r-1",
          "SSE: an event without an id carries the last one, as the format says")
    check(parser.lastEventID == "r-1", "SSE: Last-Event-ID is the last id seen")

    var lone = SSEParser()
    check(lone.feed(Data("data: x\r".utf8)).isEmpty, "SSE: a CR at the end waits for a possible LF")
    let rest = lone.feed(Data("\n\n".utf8))
    check(rest.first?.data == "x" && rest.first?.name == "message", "SSE: CRLF split across reads, default name")
}

// MARK: - PedalProtocol

/// What vip sent on 2026-11-09 as its first event.
private let vipHello = """
{"running": {"rig": "Test", "bank": 0, "position": 1, "bank_size": 2, "next": "Bob", "bypass": false, "modified": false, "performance": []}, "engine": {"reachable": true, "state": "running", "health": "warn", "mute": false, "protocol": 2}, "bank": {"banks": [["Bob", "Standard"]], "bank": 0}, "pedal": {"id": "43fdbd44-fa03-40cc-aebb-7c7cb21b3260", "name": "vip", "api": 2}}
"""

func testPedalEventsDecode() {
    guard case .hello(let hello)? = PedalEvent.decode(SSEEvent(id: "x-1", name: "hello", data: vipHello)) else {
        check(false, "pedal: hello decodes"); return
    }
    check(hello.pedal?.name == "vip" && hello.pedal?.id.hasPrefix("43fdbd44") == true, "pedal: hello's identity")
    check(hello.running?.rig == "Test" && hello.running?.bankSize == 2 && hello.running?.next == "Bob",
          "pedal: hello's running rig, with bank_size")
    check(hello.bank?.banks == [["Bob", "Standard"]], "pedal: hello's banks")
    check(hello.engine?.health == "warn", "pedal: hello's engine")

    check(PedalEvent.decode(SSEEvent(id: nil, name: "resync", data: "{}")) == .resync, "pedal: resync")
    check(PedalEvent.decode(SSEEvent(id: nil, name: "later", data: "{}")) == .other("later"),
          "pedal: an event this build doesn't know is kept by name")
    check(PedalEvent.decode(SSEEvent(id: nil, name: "running", data: "[1]")) == nil,
          "pedal: an event whose data is the wrong shape is dropped")
    let offer = PedalEvent.decode(SSEEvent(id: nil, name: "selection",
                                         data: #"{"permit":"token","load_id":"run:1","bank_revision":"bank-1","ttl_ms":250}"#))
    check(offer == .selection(PedalSelectionOffer(permit: "token", loadID: "run:1", bankRevision: "bank-1", ttlMs: 250)),
          "pedal: selection offers are scoped to a load and expire")

    let saved = PedalEvent.decode(SSEEvent(id: nil, name: "saved", data: "{\"rig\": \"Bob\", \"seq\": 4}"))
    check(saved == .saved(PedalSaved(rig: "Bob", seq: 4)), "pedal: saved")
    let scopedSave = PedalEvent.decode(SSEEvent(id: nil, name: "saved",
                                               data: #"{"rig":"Bob","seq":4,"load_id":"run:2"}"#))
    check(scopedSave == .saved(PedalSaved(rig: "Bob", seq: 4, loadID: "run:2")),
          "pedal: a save acknowledgement identifies its load")
    let recovered = PedalEvent.decode(SSEEvent(id: nil, name: "running",
                                               data: #"{"load_id":"run:3","recovery":"unverified"}"#))
    if case let .running(running)? = recovered {
        check(running.loadID == "run:3" && running.recovery == "unverified",
              "pedal: playback recovery is tied to its load")
    } else {
        check(false, "pedal: playback recovery decodes")
    }
    let pendingRoute = """
    {"output_bypass":{"requested":true,"active":false,"render_route":"rig",
    "engine_run_id":"run-1","revision":2,"resolved_revision":1,"expired":false}}
    """
    if case let .running(running)? = PedalEvent.decode(SSEEvent(id: nil, name: "running", data: pendingRoute)) {
        check(running.outputBypass?.pending == true && running.outputBypass?.available == false
              && running.outputBypass?.active == false,
              "pedal: requested bypass stays pending until renderer confirmation")
    } else {
        check(false, "pedal: output bypass decodes")
    }
}

private func action(_ json: String) -> PedalAction? {
    try? PedalCoding.decoder.decode(PedalAction.self, from: Data(json.utf8))
}

func testPedalActionsSayWhatCausedThem() {
    let press = action("""
    {"cause": {"source": "footswitch", "kind": "cc", "a": 81, "b": 127, "label": "footswitch 2"},
     "action": {"action": "load", "rig": "Clean"}, "result": {"ok": true, "rig": "Clean", "how": "warm"}}
    """)
    check(press?.describe() == "Footswitch 2 → Clean", "cause: a footswitch that loaded a rig")

    let app = action("""
    {"cause": {"source": "app", "client": "rigpa"}, "action": {"action": "bypass", "on": true}, "result": {"ok": true}}
    """)
    check(app?.describe() == "Rigpa → requested dry bypass", "cause: an app, named by its client")

    let block = action("""
    {"cause": {"source": "midi", "label": "CC 20"}, "action": {"action": "block", "element": "E1"},
     "result": {"ok": true, "element": "E1", "bypass": true}}
    """)
    check(block?.describe(title: { $0 == "E1" ? "Drive" : nil }) == "CC 20 → Drive off",
          "cause: a block toggle, named by the block's title")

    let refused = action("""
    {"cause": {"source": "footswitch", "label": "footswitch 3"}, "action": {"action": "load", "rig": "Huge"},
     "result": {"ok": false, "reason": "over budget"}}
    """)
    check(refused?.describe() == "Footswitch 3 → nothing (over budget)", "cause: an action that could not")
}

func testPedalCatalogueKeepsEngineNames() {
    let json = """
    {"format": 1, "checked": true, "refused": [{"id": "x", "reason": "no type"}],
     "templates": [{"id": "eq.parametric", "name": "Parametric EQ",
       "nodes": [{"slot": "eq", "type": "fx.eq.bands", "fixed": {"bands": 4}, "assets": {}}],
       "controls": [{"id": "low_gain", "kind": "continuous", "min": 0, "max": 10, "default": 5,
         "slot": "eq", "param": "low_gain_db", "transform": {"kind": "knob_decibels", "span": 12},
         "engine_range": null}]}]}
    """
    let catalogue = try? PedalCoding.decoder.decode(PedalCatalogue.self, from: Data(json.utf8))
    check(catalogue?.templates.first?.controls.first?.param == "low_gain_db",
          "catalogue: an engine parameter name arrives exactly as written")
    check(catalogue?.templates.first?.nodes.first?.fixed["bands"] == .number(4), "catalogue: fixed values")
    check(catalogue?.refused.first?.reason == "no type", "catalogue: what the engine can't play")
}

// MARK: - KnownPedals

func testPedalRegistry() {
    var registry = PedalRegistry()
    let info = PedalInfo(id: "A", name: "vip", api: 2, service: nil,
                         engine: .init(port: 47811, protocol: 2), http: .init(port: 47821))
    registry.merge(info, host: "vip.local")
    var renamed = info
    renamed.name = "Stage"
    let record = registry.merge(renamed, host: "192.0.2.9")
    check(registry.pedals.count == 1, "registry: records are merged by id")
    check(record.name == "Stage" && record.host == "192.0.2.9" && record.enginePort == 47811 && record.httpPort == 47821,
          "registry: a merge takes the new name, address and ports")

    let other = PedalInfo(id: "B", name: "zap", api: 2, service: nil, engine: nil, http: nil)
    registry.merge(other, host: "zap.local")
    check(registry.pedals.count == 2 && registry.pedal(id: "B")?.enginePort == PedalRegistry.defaultEnginePort,
          "registry: a new id is added, with the default ports")

    check(registry.match(FoundPedal(name: "zap", host: "zap.local.", httpPort: 47820, enginePort: 47810))?.id == "B",
          "registry: an announcement matches a known pedal by name")
    check(registry.match(FoundPedal(name: "unknown", host: "192.0.2.9", httpPort: 47820, enginePort: 47810))?.id == "A",
          "registry: …or by the address it was remembered at")
    check(registry.match(FoundPedal(name: "piv", host: "piv.local", httpPort: 47820, enginePort: 47810)) == nil,
          "registry: and anything else matches nothing, so no token is tried on it")

    check(PedalRegistry.sameHost("vip", "VIP.fritz.box") && PedalRegistry.sameHost("vip.local.", "vip"),
          "registry: one host under several names")
    check(!PedalRegistry.sameHost("192.0.2.9", "192.0.2.90") && PedalRegistry.sameHost("192.0.2.9", "192.0.2.9"),
          "registry: an IP address matches only itself")
    check(!PedalRegistry.sameHost("", ""), "registry: nothing is not a host")

    let defaults = UserDefaults(suiteName: "ljoss.tests.\(UUID().uuidString)")!
    registry.forget(id: "B")
    PedalRegistryStore.save(registry, defaults)
    check(PedalRegistryStore.load(defaults) == registry, "registry: stored and read back")
}

// MARK: - EngineEvents

func testEngineEventsParse() {
    let reply = Data(#"{"ok": true, "id": "3", "seq": 1}"#.utf8)
    check(EngineEvent.parse(reply) == nil, "events: a reply is not an event")

    let replaced = Data(#"""
    {"event": "rig.replaced", "seq": 12, "why": "switch", "name": "Crunch",
     "origin": {"connection": 3, "client": "pedald", "tag": "footswitch:81"},
     "document": {"name": "Crunch", "chains": [{"id": "c", "input_channel": 0,
       "nodes": [{"id": "g", "type": "nc.gain", "gain_db": -3}]}]}}
    """#.utf8)
    guard case .replaced(let seq, let why, let name, let document, let origin, _)? = EngineEvent.parse(replaced) else {
        check(false, "events: rig.replaced parses"); return
    }
    check(seq == 12 && why == "switch" && name == "Crunch", "events: rig.replaced's fields")
    check(origin == EngineOrigin(connection: 3, client: "pedald", tag: "footswitch:81"), "events: who caused it")
    check(document?["chains"]?.array?.first?["input_channel"] == .number(0)
          && document?["chains"]?.array?.first?["nodes"]?.array?.first?["gain_db"] == .number(-3),
          "events: the document's keys arrive as the engine wrote them")

    let params = Data(#"""
    {"event": "rig.params", "values": [
      {"chain": "c", "node": "g", "param": "gain_db", "value": 6, "seq": 13, "origin": {"client": "rigpa"}},
      {"chain": "c", "node": null, "param": "level", "value": 0.5, "seq": 13}]}
    """#.utf8)
    guard case .params(let values, _)? = EngineEvent.parse(params) else { check(false, "events: rig.params parses"); return }
    check(values.count == 2 && values[0].origin.client == "rigpa" && values[1].node == nil,
          "events: values, their origin, and runtime state with no node")
    let moved = document!.applying(values)
    check(moved["chains"]?.array?.first?["nodes"]?.array?.first?["gain_db"] == .number(6),
          "events: a value lands on its node in the document held")
    check(document!.applying([]) == document!, "events: no values change nothing")

    check(EngineEvent.parse(Data(#"{"event": "resync"}"#.utf8)) == .resync, "events: resync")
}

func testSubscribeEncoding() throws {
    var request = SubscribeRequest(events: ["rig", "state"], minIntervalMs: 50, echo: false, documents: true)
    request.id = "7"
    let json = String(decoding: try EngineCoding.encoder.encode(request), as: UTF8.self)
    check(json.contains("\"method\":\"engine.subscribe\"") && json.contains("\"min_interval_ms\":50")
          && json.contains("\"echo\":false"), "events: the subscription as the engine reads it")
}

func testAdoptionFollowsTheTargetGeneration() {
    func status(_ json: String) -> EngineStatus? {
        try? EngineCoding.decoder.decode(EngineStatus.self, from: Data(json.utf8))
    }
    // What vip reported after a warm switch: the document's generation ahead, nothing in flight.
    let warm = status(#"{"generation": 2, "audible_generation": 1, "target_generation": 1, "transition_active": false}"#)
    check(warm?.isAdopted == true, "adoption: after a warm switch, audible has reached the target")
    let fading = status(#"{"generation": 2, "audible_generation": 1, "target_generation": 2, "transition_active": true}"#)
    check(fading?.isAdopted == false, "adoption: a fade towards a newer target is not adopted")
}
