import Foundation

// pedald's HTTP API, for one pedal (pedal.project docs/pedal-service.md).
//
// Every request carries the pedal's bearer token and `Pedal-Client: ljoss`, which pedald puts in the
// cause of whatever the request does, so the other apps can say "Ljoss → Clean". The event stream is
// Server-Sent Events, read here a line at a time into `SSEParser`.

enum PedalError: Error, Sendable, Equatable {
    /// The token was refused: 401. Retrying won't change it.
    case unauthorized
    case status(Int, String)
    case transport(String)
    case malformed(String)

    var message: String {
        switch self {
        case .unauthorized: "The pedal refused the token."
        case .status(let code, let message): message.isEmpty ? "The pedal answered \(code)." : message
        case .transport(let why): why
        case .malformed(let why): "The pedal sent something unreadable: \(why)."
        }
    }
}

struct PedalClient: Sendable {
    static let clientName = "ljoss"

    let host: String
    let port: Int
    let token: String

    /// A pedald that has sent nothing for this long has gone: it sends a keep-alive after 15 s.
    static let quietTimeout: TimeInterval = 40

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }()

    private func url(_ path: String) -> URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.percentEncodedPath = path
        return components.url
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        guard let url = url(path) else { throw PedalError.transport("'\(host)' is not an address.") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.clientName, forHTTPHeaderField: "Pedal-Client")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    // MARK: - Calls

    func get<T: Decodable>(_ path: String, as type: T.Type, timeout: TimeInterval? = nil) async throws -> T {
        var request = try request(path)
        if let timeout { request.timeoutInterval = timeout }
        let data = try await send(request)
        do {
            return try PedalCoding.decoder.decode(T.self, from: data)
        } catch {
            throw PedalError.malformed(String(describing: error))
        }
    }

    /// `GET /pedal`: who this is. The first thing asked of any pedal, and the token's test.
    func info() async throws -> PedalInfo { try await get("/pedal", as: PedalInfo.self) }

    /// A command: `method` on `path` with a JSON body, answered with JSON (or nothing).
    @discardableResult
    func send(_ method: String, _ path: String, body: JSONValue? = nil,
              timeout: TimeInterval? = nil) async throws -> JSONValue? {
        var request = try request(path, method: method, body: body.map { $0.data() })
        if let timeout { request.timeoutInterval = timeout }
        let data = try await send(request)
        return data.isEmpty ? nil : JSONValue.parse(data)
    }

    // MARK: - Files (O8)

    /// For a model or IR being sent or fetched: a capture is megabytes, over WiFi.
    private static let fileSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// `/library/models/<path>` or `/library/irs/<path>`, each segment percent-encoded.
    static func filePath(_ kind: AssetKind, _ relative: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        let segments = relative.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
        return "/library/\(kind == .model ? "models" : "irs")/" + segments.joined(separator: "/")
    }

    /// Put a file on the pedal at `relative`, never replacing one (`If-None-Match: *`): an existing path
    /// is 412 and an id another file has is 409, and the caller renames. Answers what pedald stored.
    func upload(_ kind: AssetKind, to relative: String, from file: URL) async throws -> JSONValue? {
        var request = try request(Self.filePath(kind, relative), method: "PUT")
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.fileSession.upload(for: request, fromFile: file)
        } catch {
            throw PedalError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw PedalError.transport("not HTTP") }
        if http.statusCode == 401 { throw PedalError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            let said = JSONValue.parse(data)?["error"]?.string
            throw PedalError.status(http.statusCode, said ?? "")
        }
        return JSONValue.parse(data)
    }

    /// Fetch one of the pedal's files to `destination`, which must not exist yet.
    func download(_ kind: AssetKind, _ relative: String, to destination: URL) async throws {
        let request = try request(Self.filePath(kind, relative))
        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await Self.fileSession.download(for: request)
        } catch {
            throw PedalError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw PedalError.status((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// A path with a rig's name in it, the name percent-encoded as one segment.
    static func rigPath(_ name: String, _ suffix: String = "") -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return "/library/rigs/" + (name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name) + suffix
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            throw PedalError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw PedalError.transport("not HTTP") }
        if http.statusCode == 401 { throw PedalError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            let said = JSONValue.parse(data)?["error"]?.string
            throw PedalError.status(http.statusCode, said ?? "")
        }
        return data
    }

    // MARK: - Events

    /// `GET /events`, from after `lastEventID` when there is one. Ends when the connection does, or
    /// throws why; the caller reconnects.
    func events(after lastEventID: String?) -> AsyncThrowingStream<SSEEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = try request("/events")
                    request.timeoutInterval = Self.quietTimeout
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let lastEventID { request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID") }
                    let (bytes, response) = try await Self.session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw PedalError.transport("not HTTP") }
                    if http.statusCode == 401 { throw PedalError.unauthorized }
                    guard http.statusCode == 200 else { throw PedalError.status(http.statusCode, "") }

                    var parser = SSEParser()
                    var line = Data()
                    for try await byte in bytes {
                        line.append(byte)
                        guard byte == 0x0A else { continue }
                        for event in parser.feed(line) { continuation.yield(event) }
                        line.removeAll(keepingCapacity: true)
                    }
                    continuation.finish()
                } catch let error as PedalError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: Task.isCancelled ? CancellationError()
                                                                    : PedalError.transport(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
