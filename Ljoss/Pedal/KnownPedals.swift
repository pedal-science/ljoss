import Foundation

// The pedals this app has met, and how a pedal found on the network is matched to one of them.
//
// A pedal is known by the id pedald generated once and keeps under /var/lib/pedal (docs/pedal-service.md,
// "Identity"): a restored card is the same pedal, a fresh card a new one. Its name and address are
// what it last said, and change. The token is not here: it is a secret, kept in the keychain under
// the pedal's id (`PedalTokens`).
//
// Foundation only, so the matching and merging rules compile into the test runner.

struct KnownPedal: Codable, Hashable, Sendable, Identifiable {
    /// pedald's id. Records are merged by it.
    var id: String
    var name: String
    /// The address it last answered at: a Bonjour host name (`vip.local`) or an IP address.
    var host: String
    var httpPort: Int = PedalRegistry.defaultHTTPPort
    var enginePort: Int = PedalRegistry.defaultEnginePort
    var lastSeen: Date?
}

/// A pedal announcing itself over Bonjour (`_pedal._tcp`), before anything has been asked of it.
struct FoundPedal: Hashable, Sendable, Identifiable {
    /// The service instance name, which pedald sets to the host's name (`%H`).
    var name: String
    /// Where to reach it: the instance name on `.local`, which is how systemd-resolved announces it.
    var host: String
    var httpPort: Int
    var enginePort: Int
    var id: String { name }
}

struct PedalRegistry: Codable, Hashable, Sendable {
    static let defaultHTTPPort = 47820
    static let defaultEnginePort = 47810

    private(set) var pedals: [KnownPedal] = []

    init(pedals: [KnownPedal] = []) { self.pedals = pedals }

    func pedal(id: String) -> KnownPedal? { pedals.first { $0.id == id } }

    /// Remember what a pedal said about itself at `host`. A pedal already known by its id is
    /// updated in place (it may have been renamed, or moved address); a new id is added. Returns
    /// the record as it now stands.
    @discardableResult
    mutating func merge(_ info: PedalInfo, host: String, at date: Date = Date()) -> KnownPedal {
        var record = pedal(id: info.id) ?? KnownPedal(id: info.id, name: info.name, host: host)
        record.name = info.name
        record.host = host
        if let port = info.http?.port { record.httpPort = port }
        if let port = info.engine?.port { record.enginePort = port }
        record.lastSeen = date
        if let index = pedals.firstIndex(where: { $0.id == info.id }) {
            pedals[index] = record
        } else {
            pedals.append(record)
        }
        return record
    }

    mutating func forget(id: String) { pedals.removeAll { $0.id == id } }

    /// The known pedal a Bonjour announcement is, if any: by its name, or by the address it was
    /// remembered at. Only a match gets a known pedal's token (the plan's default: a token is tried
    /// only on a host whose Bonjour name or address matches that pedal), so two pedals called
    /// differently never swap secrets.
    func match(_ found: FoundPedal) -> KnownPedal? {
        let name = Self.hostKey(found.name)
        let host = Self.hostKey(found.host)
        return pedals.first { Self.hostKey($0.name) == name }
            ?? pedals.first { Self.hostKey($0.host) == host || Self.hostKey($0.host) == name }
    }

    /// Whether an address the old single-device settings named is this host: `vip`, `vip.local`,
    /// `vip.fritz.box` and `VIP.` are one machine. An IP address must match exactly.
    static func sameHost(_ a: String, _ b: String) -> Bool {
        let a = hostKey(a), b = hostKey(b)
        return !a.isEmpty && a == b
    }

    /// A host name reduced to what identifies it on a LAN: lower case, no trailing dot, and only
    /// its first label (the rest is whatever domain the router or Bonjour added). An IP address is
    /// kept whole.
    static func hostKey(_ host: String) -> String {
        var host = host.trimmingCharacters(in: .whitespaces).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") || host.contains(":") { return host }               // IPv6
        let labels = host.split(separator: ".")
        if labels.count == 4, labels.allSatisfy({ UInt8($0) != nil }) { return host }  // IPv4
        return labels.first.map(String.init) ?? ""
    }
}

// MARK: - Storage

/// The registry in preferences. Nothing in it is secret: names, addresses and ports.
enum PedalRegistryStore {
    private static let key = "pedals.known"

    static func load(_ defaults: UserDefaults = .standard) -> PedalRegistry {
        guard let data = defaults.data(forKey: key),
              let registry = try? JSONDecoder().decode(PedalRegistry.self, from: data) else { return PedalRegistry() }
        return registry
    }

    static func save(_ registry: PedalRegistry, _ defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(registry) else { return }
        defaults.set(data, forKey: key)
    }
}
