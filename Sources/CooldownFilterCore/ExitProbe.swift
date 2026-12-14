import Foundation
import Network
import Security

/// One check of an exit for the traffic filter.
public struct Probed: Equatable, Sendable {
    /// nil: no answer, or one that says nothing about the exit.
    public var exit: RouteExit?
    /// Asked along the flow's own address, not along whatever its host's name leads to.
    public var atAddress: Bool
    public init(_ exit: RouteExit?, atAddress: Bool) { self.exit = exit; self.atAddress = atAddress }
}

/// Asks a service where requests come from: Cloudflare's trace, or Google's view at YouTube.
public enum ExitProbe {
    /// One try more when the first gets no answer: a TLS handshake through the VPN now and then
    /// stalls for seconds (seen on ~5 % of checks) while the route itself is fine; one lost answer
    /// must not drop a burst of the agent's connections.
    ///
    /// With an `address`, `host` is asked there and nowhere else: a router may send the real
    /// address another way than the name (seen: a fake address through the VPN, OpenAI's real one
    /// straight out). Only if a server of somebody else's sits there (`byNameElsewhere`: a file
    /// store behind a service's name, which has no trace to ask) does the name decide.
    public static func run(_ host: String, at address: String?, byNameElsewhere: Bool, _ done: @escaping (Probed) -> Void) {
        guard let address else { return twice({ named(host, $0) }) { done(Probed($0.exit, atAddress: false)) } }
        twice({ direct(host, at: address, $0) }) { answer in
            if case .elsewhere = answer, byNameElsewhere { return run(host, at: nil, byNameElsewhere: false, done) }
            done(Probed(answer.exit, atAddress: true))
        }
    }

    enum Answer: Equatable {
        case exit(RouteExit)
        /// The server there is not the host's: its certificate is for other names.
        case elsewhere
        case none
        var exit: RouteExit? { if case .exit(let exit) = self { return exit } else { return nil } }
    }

    private static func twice(_ once: @escaping (@escaping (Answer) -> Void) -> Void, _ done: @escaping (Answer) -> Void) {
        once { $0 == .none ? once(done) : done($0) }
    }

    private static func path(_ host: String) -> String { host == "www.youtube.com" ? "/sw.js_data" : "/cdn-cgi/trace" }

    private static func parse(_ host: String, _ text: String) -> Answer {
        (host == "www.youtube.com" ? RouteExit.parseGoogle(text) : RouteExit.parse(text)).map(Answer.exit) ?? .none
    }

    /// `host` wherever its name leads.
    private static func named(_ host: String, _ done: @escaping (Answer) -> Void) {
        guard !host.isEmpty, let url = URL(string: "https://\(host)\(path(host))") else { return done(.none) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        config.waitsForConnectivity = false
        config.connectionProxyDictionary = [:] // the direct route, like the agents' own requests
        config.httpAdditionalHeaders = ["User-Agent": "curl/8.7.1", "Accept": "*/*"]
        let session = URLSession(configuration: config)
        session.dataTask(with: url) { data, response, _ in
            session.finishTasksAndInvalidate()
            guard let data, (response as? HTTPURLResponse)?.statusCode == 200 else { return done(.none) }
            done(parse(host, String(decoding: data, as: UTF8.self)))
        }.resume()
    }

    /// `host` at this very address (URLSession cannot: it always looks the name up).
    private static func direct(_ host: String, at address: String, _ done: @escaping (Answer) -> Void) {
        let queue = DispatchQueue(label: "cooldown.filter.probe")
        let tls = NWProtocolTLS.Options()
        // Also the name the certificate is checked against.
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let parameters = NWParameters(tls: tls)
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(address), port: 443, using: parameters)
        var pending: ((Answer) -> Void)? = done // used on `queue` only
        func finish(_ answer: Answer) {
            guard let done = pending else { return }
            pending = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            done(answer)
        }
        func read(_ sofar: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                let all = sofar + (data ?? Data())
                if complete || error != nil || all.count > 65536 { finish(body(all).map { parse(host, $0) } ?? .none) } else { read(all) }
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let request = "GET \(path(host)) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: curl/8.7.1\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(request.utf8), completion: .contentProcessed { if $0 != nil { finish(.none) } })
                read(Data())
            case .waiting(let error), .failed(let error): finish(foreign(error) ? .elsewhere : .none)
            case .cancelled: finish(.none)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 4) { finish(.none) }
    }

    /// A certificate for other names (reported as a bad one). Anything else (a reset, a timeout,
    /// no network) is no answer.
    static func foreign(_ error: NWError) -> Bool {
        if case .tls(let status) = error { return status == errSSLBadCert || status == errSSLHostNameMismatch } else { return false }
    }

    /// The body of a 200 answer. ponytail: a chunked body keeps its chunk sizes; both parsers
    /// look past them.
    public static func body(_ reply: Data) -> String? {
        guard let end = reply.range(of: Data("\r\n\r\n".utf8)),
              String(decoding: reply[..<end.lowerBound], as: UTF8.self).split(separator: " ", maxSplits: 2).dropFirst().first == "200" else { return nil }
        return String(decoding: reply[end.upperBound...], as: UTF8.self)
    }
}
