import Foundation

// Talk to a real namchaind with the app's own client, and say what happened.
//
// This is the one link the unit tests cannot cover: `EngineFraming` is asserted against
// bytes and `DocumentEncoder` against documents, but whether `EngineClient` completes a
// handshake with a daemon and gets a rig adopted is a claim about two processes. It needs
// a daemon, so it is a tool rather than a test — the same shape as namchainctl, and for
// the same reason.
//
// usage: check-device HOST PORT TOKEN [RIG] [tuner]

@main
enum CheckDevice {

    private static func say(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    /// Follow the pedal without changing it: the subscription ljoss makes, the document it reads, and
    /// the events that arrive. The engine sends `engine.state` straight after a subscription, so a
    /// subscription that works shows at least that one event without anyone touching the pedal.
    static func watch(host: String, port: UInt16, token: String, seconds: Double) async -> Never {
        let client = EngineClient(host: host, port: port, token: token, clientName: "ljoss-check")
        do {
            let hello = try await client.connect()
            say("hello      protocol \(hello.protocol ?? -1), connection \(hello.connection ?? -1), "
                + "events \(hello.has("events") ? "yes" : "NO")")
            guard hello.has("events") else { say("FAILED: this engine has no events"); exit(1) }

            let reader = Task { () -> [EngineEvent] in
                var seen: [EngineEvent] = []
                for await event in client.events {
                    seen.append(event)
                    switch event {
                    case .replaced(let seq, let why, let name, _, let origin, _):
                        say("event      rig.replaced seq \(seq ?? -1), \(why ?? "?"), \(name ?? "?"), by \(origin.client ?? "?")")
                    case .patched(let seq, _, let ops, _, let origin, _):
                        let said = ops.map { String(decoding: $0.data(), as: UTF8.self) }.joined(separator: " ")
                        say("event      rig.patched seq \(seq ?? -1), by \(origin.client ?? "?"): \(said)")
                    case .params(let values, _):
                        say("event      rig.params \(values.map { "\($0.param)=\($0.value.double ?? 0) by \($0.origin.client ?? "?")" })")
                    case .state(let frame):
                        say("event      engine.state \(frame["state"]?.string ?? "?"), health \(frame["health"]?.string ?? "?")")
                    default:
                        say("event      \(event)")
                    }
                }
                return seen
            }

            _ = try await client.call(SubscribeRequest(events: ["rig", "params", "state"], minIntervalMs: 50,
                                                       echo: false, documents: true),
                                      expecting: EmptyResponse.self)
            say("subscribed rig, params, state")
            let reply = try await client.callRaw(PlainRequest("rig.get"))
            guard let document = reply["document"] else { say("FAILED: rig.get has no document"); exit(1) }
            let decoded = DocumentDecoder.decode(document, templates: [])
            say("rig.get    seq \(reply["seq"]?.int ?? -1), '\(decoded.rig.name)'")
            for chain in decoded.rig.chains {
                let names = chain.elements.map { element -> String in
                    switch element {
                    case .block(let block): Catalogue.resolve(block.componentID).name
                    case .parallel(let section): "split(\(section.lanes.count))"
                    }
                }
                say("chain      \(chain.name): \(names.joined(separator: " → "))")
            }
            if let problem = decoded.problem { say("cannot     \(problem)") }

            try await Task.sleep(for: .seconds(seconds))
            reader.cancel()
            await client.close()
            let seen = await reader.value
            guard seen.contains(where: { if case .state = $0 { true } else { false } }) else {
                say("FAILED: no engine.state after subscribing")
                exit(1)
            }
            say("OK         \(seen.count) event(s) in \(Int(seconds)) s")
            exit(0)
        } catch {
            say("FAILED: \(error)")
            exit(1)
        }
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count >= 3, let port = UInt16(arguments[1]) else {
            FileHandle.standardError.write(Data(
                "usage: check-device HOST PORT TOKEN [\(TestRigs.names)]\n".utf8))
            exit(2)
        }
        let rigName = arguments.count > 3 ? arguments[3] : "gain0"
        let tuner = arguments.count > 4 && arguments[4] == "tuner"
        if rigName == "watch" {
            let seconds = arguments.count > 4 ? Double(arguments[4]) ?? 5 : 5
            await watch(host: arguments[0], port: port, token: arguments[2], seconds: seconds)
        }

        let client = EngineClient(host: arguments[0], port: port, token: arguments[2])
        do {
            let hello = try await client.connect()
            say("hello      protocol \(hello.protocol ?? -1), \(hello.role ?? "?") \(hello.version ?? "?"), \(hello.transport ?? "?"), authenticated \(hello.authenticated ?? false)")
            say("features   \((hello.features ?? []).joined(separator: ", "))")

            let before = try await client.call(PlainRequest("engine.status"), expecting: StatusResponse.self)
            let status = before.status
            say("device     \(status?.state ?? "?") on \(status?.backend ?? "?"), "
                + "\(status?.captureChannels ?? 0) in / \(status?.playbackChannels ?? 0) out "
                + "at \(status?.sampleRate ?? 0) Hz, period \(status?.periodSize ?? 0)")
            say("health     \(status?.health ?? "?"), issues "
                + "\((status?.issues ?? []).map { $0.code })")

            guard let make = TestRigs.byName[rigName] else {
                say("FAILED: no rig called '\(rigName)'; try one of \(TestRigs.names)")
                exit(2)
            }
            let encoded = DocumentEncoder.encode(make(), tuner: tuner)
            for refusal in encoded.refusals { say("refused    \(refusal.chain): \(refusal.message)") }
            guard let document = encoded.document else { exit(1) }

            say("applying   '\(rigName)' — \(document.chains[0].nodes.count) nodes, "
                + "\(document.chains[0].connections.count) connections")
            let applied = try await client.call(ApplyRequest(document: document),
                                                expecting: ApplyResponse.self)
            say("applied    generation \(applied.generation ?? -1)")

            // A response is an acknowledgement, not a fact about what is being heard. The engine
            // adopts asynchronously, so the question is answered by `audible_generation` catching
            // up — which is the whole reason that field exists (docs/daemon.md).
            for attempt in 1...40 {
                let status = try await client.call(PlainRequest("engine.status"),
                                                   expecting: StatusResponse.self)
                let audible = status.status?.audibleGeneration ?? -1
                if audible >= (applied.generation ?? 0) {
                    say("audible    generation \(audible) after \(attempt) poll(s)")
                    say("xruns      \(status.status?.xruns ?? 0), failed nodes \(status.status?.failedNodes ?? 0)")
                    if tuner {
                        let state = try await client.call(PlainRequest("rig.state"),
                                                         expecting: StateResponse.self)
                        let reading = TunerReading.decoding(state)
                        say("tuner      running \(reading.running), valid \(reading.valid), "
                            + "note '\(reading.noteText)', cents '\(reading.centsText)', "
                            + "'\(reading.hzText)', level '\(reading.levelText)'")
                        if let status = reading.status.isEmpty ? nil : reading.status {
                            say("tuner      \(status)")
                        }
                        guard reading.running else {
                            say("FAILED: the document was accepted but the engine runs no tuner node")
                            exit(1)
                        }

                        // The panel's switch, with the request the session sends: one `set_param`
                        // per chain, answered `smooth` (the node fades, nothing rebuilds).
                        for (index, chain) in document.chains.enumerated() {
                            let op = PatchOp(target: .node("tuner-\(index)"),
                                             param: DocumentEncoder.tunerMuteParam, value: 0)
                            let reply = try await client.call(
                                PatchRequest(chain: chain.id, ops: [op]), expecting: PatchResponse.self)
                            say("switch     chain \(index): \(reply.kind ?? "?")")
                        }
                        var switched = false
                        for _ in 0..<200 {
                            if switched { break }
                            let state = try await client.call(PlainRequest("rig.state"),
                                                             expecting: StateResponse.self)
                            let nodes = state.nodes ?? []
                            switched = !nodes.isEmpty && nodes.allSatisfy { node in
                                (node.state?[DocumentEncoder.tunerMuteParam]?.bool ?? true) == false
                            }
                            if !switched { try await Task.sleep(for: .milliseconds(5)) }
                        }
                        say("switch     the engine reports the rig \(switched ? "audible" : "still muted")")
                        guard switched else {
                            say("FAILED: the patch was accepted but rig.state still says the rig is muted")
                            exit(1)
                        }
                    }
                    say("OK")
                    exit(0)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            say("FAILED: the engine acknowledged the rig but never made it audible")
            exit(1)
        } catch {
            say("FAILED: \(error)")
            exit(1)
        }
    }
}
