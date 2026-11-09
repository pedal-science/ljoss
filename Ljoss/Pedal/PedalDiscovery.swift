import Foundation
import Network

// Pedals announcing themselves on the LAN: pedald's `_pedal._tcp` (pedal.project
// `etc/systemd/dnssd/pedal.dnssd`), served by systemd-resolved under the host's name, with TXT
// `api=2 engine=47810` and the HTTP port in the SRV record.
//
// Only names come from here. Nothing is asked of a pedal until `PedalFleet` has matched it to a
// known one (whose token it then tries) or the user has added it with its token.

@MainActor
final class PedalDiscovery {
    private var browser: NWBrowser?
    private let onChange: ([FoundPedal]) -> Void

    init(onChange: @escaping ([FoundPedal]) -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_pedal._tcp", domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(Self.found)
            Task { @MainActor in self?.onChange(found) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            // A browser that failed (the local network permission, a dead mDNS responder) is started
            // again after a while, rather than leaving the list empty for the rest of the run.
            if case .failed = state {
                Task { @MainActor in
                    self?.stop()
                    try? await Task.sleep(for: .seconds(10))
                    self?.start()
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    nonisolated private static func found(_ result: NWBrowser.Result) -> FoundPedal? {
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        var enginePort = PedalRegistry.defaultEnginePort
        if case .bonjour(let txt) = result.metadata, let port = txt["engine"].flatMap(Int.init) {
            enginePort = port
        }
        // The SRV port needs a resolve; pedald's is fixed in its config and announced as such, so the
        // default is what a pedal answers on, and `GET /pedal` says otherwise if it does.
        return FoundPedal(name: name, host: "\(name).local", httpPort: PedalRegistry.defaultHTTPPort,
                          enginePort: enginePort)
    }
}
