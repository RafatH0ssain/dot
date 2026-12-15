import Foundation
import Network
import XCTest

@testable import DotCore

/// Where a redirect may take a request that carries a key.
///
/// `URLSession` follows a 3xx to whatever address the answer names and sends
/// the request headers there again. It drops `Authorization` when the host
/// changes, but not the custom key headers the speech services use
/// (`xi-api-key`, `api-key`, `Ocp-Apim-Subscription-Key`, `x-api-key`), so a
/// redirect chosen by a service or by a proxy in between would hand the key to
/// a host the person never typed. The trail the stub saw is the evidence: one
/// request, at the address the person gave, and nothing else.
final class RedirectPolicyTests: XCTestCase {
    private let key = "dot-test-key"
    private static let keyHeaders = ["xi-api-key", "api-key", "Ocp-Apim-Subscription-Key", "x-api-key"]

    override func tearDown() {
        RedirectURLProtocol.install(RedirectURLProtocol.Plan(location: ""))
        super.tearDown()
    }

    private func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.protocolClasses = [RedirectURLProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }

    private func keyedRequest(_ address: String) -> URLRequest {
        var request = URLRequest(url: URL(string: address)!)
        request.httpMethod = "POST"
        request.httpBody = Data("audio".utf8)
        for header in Self.keyHeaders {
            request.setValue(key, forHTTPHeaderField: header)
        }
        return request
    }

    private func addresses(_ requests: [URLRequest]) -> [String] {
        requests.map { $0.url?.absoluteString ?? "no address" }
    }

    private func secondRequestCarryingTheKey(_ requests: [URLRequest]) -> URLRequest? {
        requests.dropFirst().first { request in
            Self.keyHeaders.contains { request.value(forHTTPHeaderField: $0) == key }
        }
    }

    // MARK: - A redirect that leaves the address is refused

    func testARedirectToAnotherHostOverHTTPSIsNotFollowed() async {
        RedirectURLProtocol.install(RedirectURLProtocol.Plan(
            location: "https://other.example/v1/speech-to-text"
        ))
        let session = stubSession()
        defer { session.invalidateAndCancel() }
        // The refusal makes the 3xx the answer; a custom protocol cannot hand
        // that response back, so the call may fail and the trail is asserted.
        _ = try? await HTTPTransport.send(
            keyedRequest("https://api.elevenlabs.io/v1/speech-to-text"),
            session: session,
            limit: 4_096
        )

        let requests = RedirectURLProtocol.requests
        XCTAssertEqual(
            addresses(requests),
            ["https://api.elevenlabs.io/v1/speech-to-text"],
            "the redirect to another host over https was followed"
        )
        XCTAssertNil(
            secondRequestCarryingTheKey(requests),
            "the stub saw a second request carrying the key: \(secondRequestCarryingTheKey(requests)?.url?.absoluteString ?? "")"
        )
    }

    func testARedirectToACleartextRemoteAddressIsNotFollowed() async {
        RedirectURLProtocol.install(RedirectURLProtocol.Plan(
            location: "http://192.168.1.5:8765/v1/speech-to-text"
        ))
        let session = stubSession()
        defer { session.invalidateAndCancel() }
        _ = try? await HTTPTransport.send(
            keyedRequest("http://127.0.0.1:8765/v1/speech-to-text"),
            session: session,
            limit: 4_096
        )

        let requests = RedirectURLProtocol.requests
        XCTAssertEqual(
            addresses(requests),
            ["http://127.0.0.1:8765/v1/speech-to-text"],
            "the redirect to http://192.168.1.5 was followed"
        )
        XCTAssertNil(
            secondRequestCarryingTheKey(requests),
            "the stub saw a second request carrying the key: \(secondRequestCarryingTheKey(requests)?.url?.absoluteString ?? "")"
        )
    }

    func testARedirectToAnotherPathOnTheSameHostIsFollowed() async throws {
        RedirectURLProtocol.install(RedirectURLProtocol.Plan(
            location: "https://api.elevenlabs.io/v2/speech-to-text"
        ))
        let session = stubSession()
        defer { session.invalidateAndCancel() }
        let answer = try await HTTPTransport.send(
            keyedRequest("https://api.elevenlabs.io/v1/speech-to-text"),
            session: session,
            limit: 4_096
        )

        XCTAssertEqual(
            addresses(RedirectURLProtocol.requests),
            [
                "https://api.elevenlabs.io/v1/speech-to-text",
                "https://api.elevenlabs.io/v2/speech-to-text",
            ],
            "the redirect to another path on the same host was not followed"
        )
        XCTAssertEqual((answer.response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: answer.data, as: UTF8.self), #"{"ok":true}"#)
    }

    // MARK: - The chat stream follows the same rule

    func testAChatStreamRedirectToAnotherHostIsNotFollowed() async {
        RedirectURLProtocol.install(RedirectURLProtocol.Plan(
            location: "https://other.example/v1/messages"
        ))
        let session = stubSession()
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        do {
            for try await _ in HTTPTransport.eventStream(request, session: session) {}
        } catch {
            // The refused redirect leaves the stream with no events; the error
            // a service's refusal produces is not what this test asserts.
        }

        XCTAssertEqual(
            addresses(RedirectURLProtocol.requests),
            ["https://api.anthropic.com/v1/messages"],
            "the chat stream followed a redirect to another host"
        )
        XCTAssertNil(
            secondRequestCarryingTheKey(RedirectURLProtocol.requests),
            "the chat stream sent the key to another host"
        )
    }

    // MARK: - Through a real connection

    /// `localhost` and `127.0.0.1` are two names for this Mac and two different
    /// hosts, so a redirect from one to the other reaches the same stub: the
    /// request count is what tells a followed redirect from a refused one.
    func testARedirectToADifferentHostIsRefusedAndTheRedirectIsTheAnswer() async throws {
        let server = try RedirectStubServer(location: { port in "http://localhost:\(port)/v1/other" })
        defer { server.stop() }
        let answer = try await HTTPTransport.send(
            keyedRequest("http://127.0.0.1:\(server.port)/v1/audio/transcriptions"),
            session: OpenAICompatibleProvider.makeSession(),
            limit: 4_096
        )

        XCTAssertEqual(
            (answer.response as? HTTPURLResponse)?.statusCode,
            302,
            "the redirect to another host was followed instead of being returned as the answer"
        )
        XCTAssertEqual(server.requests.map(\.path), ["/v1/audio/transcriptions"])
        XCTAssertNil(
            server.requests.dropFirst().first { $0.header("xi-api-key") == key },
            "the key was sent to another host"
        )
    }

    func testARedirectToAnotherPathOnTheSameHostIsFollowedThroughARealConnection() async throws {
        let server = try RedirectStubServer(location: { _ in "/v1/other" })
        defer { server.stop() }
        let answer = try await HTTPTransport.send(
            keyedRequest("http://127.0.0.1:\(server.port)/v1/audio/transcriptions"),
            session: OpenAICompatibleProvider.makeSession(),
            limit: 4_096
        )

        XCTAssertEqual((answer.response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(server.requests.map(\.path), ["/v1/audio/transcriptions", "/v1/other"])
        XCTAssertEqual(
            server.requests.last?.header("xi-api-key"),
            key,
            "the followed redirect did not carry the same request"
        )
    }

    // MARK: - The model list asks under the same rule

    func testAModelListRedirectToAnotherHostIsRefused() async throws {
        let server = try RedirectStubServer(
            location: { port in "http://localhost:\(port)/v1/models" },
            okBody: #"{"data":[{"id":"whisper-1"}]}"#
        )
        defer { server.stop() }
        let models = await ProviderModelCatalog.fetchModels(
            for: ProviderIdentifier.openAI,
            baseURL: URL(string: "http://127.0.0.1:\(server.port)/v1")!,
            apiKey: key,
            session: OpenAICompatibleProvider.makeSession()
        )

        XCTAssertTrue(
            models.isEmpty,
            "the model list was read from the host the redirect pointed at"
        )
        XCTAssertEqual(server.requests.map(\.path), ["/v1/models"])
        XCTAssertNil(server.requests.dropFirst().first { $0.header("Authorization") != nil })
    }
}

/// A `URLProtocol` that answers the first request with a redirect and any later
/// request with a small JSON body.
///
/// `URLSession` does not ask the task delegate about a 3xx that a custom
/// protocol delivers as an ordinary response: `wasRedirectedTo` is what makes
/// it ask, as a real connection does. A followed redirect starts the protocol
/// again for the new address, so the log holds the whole trail, headers
/// included.
final class RedirectURLProtocol: URLProtocol, @unchecked Sendable {
    /// What the stub answers with.
    struct Plan: Sendable {
        /// The `Location` of the 3xx, absolute or relative to the request.
        var location: String
        var status = 302
        var finalBody = Data(#"{"ok":true}"#.utf8)
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var plan = Plan(location: "")
        private var stored: [URLRequest] = []

        func install(_ plan: Plan) {
            lock.lock()
            self.plan = plan
            stored = []
            lock.unlock()
        }

        /// Records one request and returns the plan and the request's place in
        /// the sequence, starting at one.
        func record(_ request: URLRequest) -> (plan: Plan, ordinal: Int) {
            lock.lock()
            defer { lock.unlock() }
            stored.append(request)
            return (plan, stored.count)
        }

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    private static let log = Log()

    static func install(_ plan: Plan) {
        log.install(plan)
    }

    static var requests: [URLRequest] {
        log.requests
    }

    private let finishedLock = NSLock()
    private var finished = false

    /// Marks the protocol finished, answering whether this call is the one that
    /// did it.
    private func markFinished() -> Bool {
        finishedLock.lock()
        defer { finishedLock.unlock() }
        if finished { return false }
        finished = true
        return true
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (plan, ordinal) = Self.log.record(request)
        if ordinal == 1 {
            guard let target = URL(string: plan.location, relativeTo: url)?.absoluteURL else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: plan.status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": plan.location]
            )!
            // The session derives the redirect request from this one, headers
            // included, the way it does for a real connection.
            var next = URLRequest(url: target)
            for (name, value) in request.allHTTPHeaderFields ?? [:] {
                next.setValue(value, forHTTPHeaderField: name)
            }
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // A refused redirect leaves the task parked: the protocol handed
            // the decision over and nothing follows. Finishing after a short
            // pause lets the session complete the task instead of waiting for
            // its timeout. A followed redirect stops this protocol first, and
            // the mark leaves the late finish alone.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.markFinished() else { return }
                self.client?.urlProtocolDidFinishLoading(self)
            }
        } else {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: plan.finalBody)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        _ = markFinished()
    }
}

/// A loopback server for the redirect tests.
///
/// `StubServer` answers with a response fixed when it is built, and a redirect
/// `Location` that names this server's own port cannot be fixed before the
/// listener has a port. This stub builds its answer when the request arrives,
/// which is what lets `localhost:<the same port>` stand in for another host.
final class RedirectStubServer: @unchecked Sendable {
    /// One request the server received.
    struct Received: Sendable {
        var path: String
        var headers: [String: String]

        func header(_ name: String) -> String? {
            headers.first { $0.key.lowercased() == name.lowercased() }?.value
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "dot.redirect.stub")
    private let lock = NSLock()
    private var stored: [Received] = []
    private let location: @Sendable (Int) -> String
    private let okBody: Data
    private(set) var port: Int = 0

    init(location: @escaping @Sendable (Int) -> String, okBody: String = "{}") throws {
        self.location = location
        self.okBody = Data(okBody.utf8)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success, "the redirect stub did not start")
        port = Int(listener.port?.rawValue ?? 0)
    }

    /// The requests the server has received so far.
    var requests: [Received] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func stop() {
        listener.cancel()
    }

    private func record(_ request: Received) -> Int {
        lock.lock()
        defer { lock.unlock() }
        stored.append(request)
        return stored.count
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection: connection, buffer: Data())
    }

    private func read(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var complete = buffer
            if let data { complete.append(data) }
            guard let head = complete.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection: connection, buffer: complete)
                }
                return
            }
            let headText = String(decoding: complete[..<head.lowerBound], as: UTF8.self)
            let contentLength = Self.contentLength(in: headText)
            if complete.count < head.upperBound + contentLength {
                self.read(connection: connection, buffer: complete)
                return
            }
            let ordinal = self.record(Self.parse(headText))
            let answer: Data
            if ordinal == 1 {
                answer = Self.response(
                    status: 302,
                    reason: "Found",
                    extraHeaders: ["Location": self.location(self.port)],
                    body: Data("{}".utf8)
                )
            } else {
                answer = Self.response(status: 200, reason: "OK", extraHeaders: [:], body: self.okBody)
            }
            connection.send(content: answer, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private static func contentLength(in head: String) -> Int {
        for line in head.components(separatedBy: "\r\n") {
            let parts = line.components(separatedBy: ":")
            guard parts.count >= 2, parts[0].lowercased() == "content-length" else { continue }
            return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }

    private static func parse(_ head: String) -> Received {
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.isEmpty ? [] : lines.removeFirst().components(separatedBy: " ")
        let target = requestLine.count >= 2 ? requestLine[1] : ""
        var path = target
        if let mark = target.firstIndex(of: "?") { path = String(target[..<mark]) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return Received(path: path, headers: headers)
    }

    private static func response(
        status: Int,
        reason: String,
        extraHeaders: [String: String],
        body: Data
    ) -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in extraHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
