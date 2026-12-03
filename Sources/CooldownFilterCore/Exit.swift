import Foundation

/// Where requests leave for a service, as the service sees them. Shared by the VPN guard (in the
/// app) and the traffic filter (in its system extension), so both judge an exit the same way.
public struct RouteExit: Codable, Equatable, Sendable {
    public var ip: String
    public var country: String
    public var colo: String

    public init(ip: String, country: String, colo: String) {
        self.ip = ip
        self.country = country
        self.colo = colo
    }

    /// `ip=…`, `loc=…`, `colo=…` lines of a Cloudflare trace.
    public static func parse(_ text: String) -> RouteExit? {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { fields[parts[0]] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        guard let ip = fields["ip"], !ip.isEmpty, let country = fields["loc"], country.count == 2 else { return nil }
        return RouteExit(ip: ip, country: country.uppercased(), colo: fields["colo"] ?? "")
    }

    /// `[["yt.sw.adr",null,[[["ru","RU",null,"95.27.150.254",…`: the language, country and
    /// address Google sees.
    public static func parseGoogle(_ text: String) -> RouteExit? {
        let pattern = #"\["yt\.sw\.adr",null,\[\[\["[^"]*","([A-Za-z]{2})",null,"([0-9A-Fa-f.:]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let country = Range(match.range(at: 1), in: text), let ip = Range(match.range(at: 2), in: text) else { return nil }
        return RouteExit(ip: String(text[ip]), country: text[country].uppercased(), colo: "")
    }
}

public enum RouteVerdict: String, Sendable {
    case ok
    /// The service sees a country it does not serve.
    case forbidden
    /// An address the person said no to.
    case refused
    /// An address never seen before: held until the person says it is theirs (when they asked for that).
    case unknown
    /// No answer: the route could not be checked.
    case unchecked

    public static func judge(_ exit: RouteExit?, forbidden: Set<String>, refused: Set<String>) -> RouteVerdict {
        guard let exit else { return .unchecked }
        if forbidden.contains(exit.country) { return .forbidden }
        if refused.contains(exit.ip) { return .refused }
        return .ok
    }
}
