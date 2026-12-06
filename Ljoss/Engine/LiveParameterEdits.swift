import Foundation

/// Pending motion and request identity for one pedal. The confirmed rig stays in the session.
struct LiveParameterEdits {
    struct Permit {
        var number: Int
        var load: String
        var deadline: ContinuousClock.Instant
        var seq: Int? = nil
    }

    struct Request {
        let number: Int
        let run: String
        let connection: Int
        let sample: Sample
        let begin: Bool

        var patch: PatchRequest {
            let firstChain = sample.controls[0].edit.chain
            let crossChain = sample.controls.contains { $0.edit.chain != firstChain }
            let ops = sample.controls.map { control in
                var op = control.edit.op
                if crossChain { op.chain = control.edit.chain }
                return op
            }
            return PatchRequest(chain: crossChain ? nil : firstChain, ops: ops,
                                tag: "gesture:\(sample.token.uuidString)", ifLoad: sample.permit.load,
                                live: LivePatch(request: number, permit: sample.permit.number, gesture: sample.gesture,
                                                sample: sample.number, begin: begin))
        }
    }

    struct Control {
        var edit: ParamEdit
        let node: String
    }

    struct Sample {
        let token: UUID
        let gesture: Int
        let number: Int
        let controls: [Control]
        let permit: Permit
    }

    private struct Gesture {
        var number = 0
        var samples = 0
        var control: Sample?
    }

    private struct Preview {
        let value: Double
        let sample: Int
        var confirmedAt: Int?
    }

    private var gestures: [UUID: Gesture] = [:]
    private var previews: [UUID: Preview] = [:]
    private var waiting: [Sample] = []
    private var nextGesture = 0
    private var nextRequest = 0
    private var startedGesture = 0
    private(set) var inFlight: Request?

    var hasWaiting: Bool { !waiting.isEmpty }

    mutating func takeRequestNumber() -> Int {
        nextRequest += 1
        return nextRequest
    }

    func preview(for token: UUID) -> Double? { previews[token]?.value }
    func hasGesture(_ token: UUID) -> Bool { gestures[token] != nil }
    func controls(for token: UUID) -> [Control]? { gestures[token]?.control?.controls }

    mutating func begin(_ token: UUID) {
        gestures[token] = Gesture()
    }

    mutating func end(_ token: UUID) {
        gestures.removeValue(forKey: token)
    }

    mutating func enqueue(_ controls: [Control], value: Double, token: UUID, permit: Permit) {
        guard !controls.isEmpty, var gesture = gestures[token] else { return }
        if gesture.number == 0 {
            nextGesture += 1
            gesture.number = nextGesture
        }
        gesture.samples += 1
        let sample = Sample(token: token, gesture: gesture.number, number: gesture.samples,
                            controls: controls, permit: permit)
        gesture.control = sample
        gestures[token] = gesture
        let keys = Set(controls.map(\.edit.key))
        let replaced = waiting.filter { $0.token != token && $0.controls.contains { keys.contains($0.edit.key) } }
        for other in replaced { interrupt(other.token) }
        if let at = waiting.firstIndex(where: { $0.token == token }) {
            waiting[at] = sample
        } else {
            waiting.append(sample)
        }
        previews[token] = Preview(value: value, sample: sample.number)
    }

    mutating func take(run: String, connection: Int, now: ContinuousClock.Instant) -> Request? {
        guard inFlight == nil else { return nil }
        while !waiting.isEmpty {
            let sample = waiting.removeFirst()
            guard sample.permit.deadline > now else {
                interrupt(sample.token)
                continue
            }
            let request = Request(number: takeRequestNumber(), run: run, connection: connection,
                                  sample: sample, begin: sample.gesture > startedGesture)
            startedGesture = max(startedGesture, sample.gesture)
            inFlight = request
            return request
        }
        return nil
    }

    mutating func finish(_ request: Request, confirmedAt: Int?, rejected: Bool) {
        guard inFlight?.number == request.number else { return }
        inFlight = nil
        let token = request.sample.token
        if rejected {
            interrupt(token)
        } else if previews[token]?.sample == request.sample.number {
            previews[token]?.confirmedAt = confirmedAt
            if confirmedAt == nil { previews.removeValue(forKey: token) }
        }
    }

    mutating func observe(_ seq: Int) {
        previews = previews.filter { $0.value.confirmedAt.map { $0 > seq } ?? true }
    }

    @discardableResult
    mutating func takeOver(_ change: EngineParamValue) -> Bool {
        func matches(_ sample: Sample) -> Bool {
            sample.controls.contains {
                $0.node == change.node && $0.edit.chain == change.chain
                    && ($0.edit.param == change.param || $0.edit.param == change.removeParam)
            }
        }
        let active = gestures.compactMap { token, gesture in gesture.control.map(matches) == true ? token : nil }
        let queued = waiting.filter(matches).map(\.token)
        var interrupted = Set(active + queued)
        if let sample = inFlight?.sample, matches(sample) { interrupted.insert(sample.token) }
        for token in interrupted { interrupt(token) }
        return !interrupted.isEmpty
    }

    mutating func interrupt(_ token: UUID) {
        gestures.removeValue(forKey: token)
        previews.removeValue(forKey: token)
        waiting.removeAll { $0.token == token }
    }

    mutating func suspend() {
        gestures.removeAll()
        previews.removeAll()
        waiting.removeAll()
        // Keep the identity of the submitted request for a read-only lookup.
    }
}
