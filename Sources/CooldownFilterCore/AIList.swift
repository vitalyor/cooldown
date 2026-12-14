import CryptoKit
import Darwin
import Foundation

/// Which destinations are AI services: networks they own, the DNS names they use, fronts shared
/// with other sites (where only the name in the TLS handshake tells), and the fake addresses a
/// router or VPN app hands out for names it carries (sing-box and Clash "fakeip").
///
/// A base list is built in. Updates come signed (the same Ed25519 key as the relay list, kept off
/// every server) and can only add to the base: a tampered or stale list can never open a hole.
public struct AIList: Codable, Equatable, Sendable {
    public var seq: Int64
    /// Marks a filter list: a relay list signed with the same key is not taken for one.
    public var kind: String
    /// Service ("anthropic", "openai", "google") → networks it owns.
    public var networks: [String: [String]]
    /// Service → DNS domains (a domain covers its subdomains).
    public var domains: [String: [String]]
    /// Shared fronts (Cloudflare, Google): the name decides whether a flow is AI.
    public var shared: [String]
    /// Fake addresses (the router's sing-box, a VPN app's TUN mode): the name decides the service.
    public var fake: [String]

    public init(seq: Int64, kind: String, networks: [String: [String]], domains: [String: [String]], shared: [String], fake: [String]) {
        (self.seq, self.kind, self.networks, self.domains, self.shared, self.fake) = (seq, kind, networks, domains, shared, fake)
    }

    public static let kindName = "cooldown-ai-list"
    public static let publicKey = "fOQhz3uscj/piWpIUtzEx6lOT0I2DTUUhu+6MyPBbW4="
    /// Reachable even if Cooldown's own servers are down; the signature is what's trusted.
    public static let updateURL = URL(string: "https://raw.githubusercontent.com/vitalyor/cooldown/main/ai-list.json")!

    // ponytail: the shared fronts are wide (all of Cloudflare's and Google's main ranges): every
    // flow there is peeked once for its name, then let go. Narrow them through the signed list if
    // that costs anything measurable.
    public static let base = AIList(
        seq: 1, kind: kindName,
        networks: ["anthropic": ["160.79.104.0/21", "153.61.208.0/20", "2607:6bc0::/48"]],
        domains: ["anthropic": ["anthropic.com", "claude.ai", "claude.com", "claudeusercontent.com"],
                  "openai": ["openai.com", "chatgpt.com", "chat.com", "oaiusercontent.com", "oaistatic.com", "oaistatsig.com"],
                  "google": ["generativelanguage.googleapis.com", "cloudcode-pa.googleapis.com", "gemini.google.com",
                             "aistudio.google.com", "antigravity.google"]],
        shared: ["104.16.0.0/12", "172.64.0.0/13", "162.159.0.0/16", "8.6.112.0/24", "8.47.69.0/24", "2606:4700::/32",
                 "142.250.0.0/15", "172.217.0.0/16", "216.58.192.0/19", "74.125.0.0/16", "2a00:1450::/32", "2607:f8b0::/32"],
        fake: ["198.18.0.0/15", "fc00::/18"])

    struct Signed: Codable { var payload: String; var sig: String }

    /// A signed list, or nil if the signature, the kind or the contents are wrong.
    public static func verify(_ data: Data, key: String = publicKey) -> AIList? {
        guard let signed = try? JSONDecoder().decode(Signed.self, from: data),
              let payload = Data(base64Encoded: signed.payload), let sig = Data(base64Encoded: signed.sig),
              let raw = Data(base64Encoded: key), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              pub.isValidSignature(sig, for: payload),
              let list = try? JSONDecoder().decode(AIList.self, from: payload), list.kind == kindName, list.seq > 0,
              (list.networks.values.joined() + list.shared + list.fake).allSatisfy({ CIDR($0) != nil })
        else { return nil }
        return list
    }

    /// This list with an update's additions (never fewer entries than this one).
    public func adding(_ update: AIList?) -> AIList {
        guard let update else { return self }
        func merge(_ a: [String: [String]], _ b: [String: [String]]) -> [String: [String]] {
            a.merging(b) { old, new in old + new.filter { !old.contains($0) } }
        }
        return AIList(seq: max(seq, update.seq), kind: kind, networks: merge(networks, update.networks), domains: merge(domains, update.domains),
                      shared: shared + update.shared.filter { !shared.contains($0) }, fake: fake + update.fake.filter { !fake.contains($0) })
    }

    public func service(forName name: String) -> String? {
        let name = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return domains.first { $0.value.contains { name == $0 || name.hasSuffix("." + $0) } }?.key
    }

    public func service(forAddress ip: String) -> String? {
        networks.first { $0.value.contains { CIDR($0)?.contains(ip) == true } }?.key
    }

    public func isFake(_ ip: String) -> Bool { fake.contains { CIDR($0)?.contains(ip) == true } }
    public func isShared(_ ip: String) -> Bool { shared.contains { CIDR($0)?.contains(ip) == true } }
}

/// A list with its networks parsed once: the filter asks it about every flow, and the list
/// changes only with an update.
public struct AIMatcher: Sendable {
    public let list: AIList
    private let networks: [(service: String, cidrs: [CIDR])]
    private let shared: [CIDR]
    private let fake: [CIDR]

    public init(_ list: AIList) {
        self.list = list
        networks = list.networks.sorted { $0.key < $1.key }.map { ($0.key, $0.value.compactMap(CIDR.init)) }
        shared = list.shared.compactMap(CIDR.init)
        fake = list.fake.compactMap(CIDR.init)
    }

    public func service(forName name: String) -> String? { list.service(forName: name) }

    /// An address as bytes (`CIDR.bytes`), parsed once per flow.
    public func service(forAddress bytes: [UInt8]) -> String? {
        networks.first { $0.cidrs.contains { $0.contains(bytes: bytes) } }?.service
    }

    public func isFake(_ bytes: [UInt8]) -> Bool { fake.contains { $0.contains(bytes: bytes) } }
    public func isShared(_ bytes: [UInt8]) -> Bool { shared.contains { $0.contains(bytes: bytes) } }
}

/// "160.79.104.0/21" or "2607:6bc0::/48".
public struct CIDR: Equatable, Sendable {
    public let address: String
    public let prefix: Int
    let bytes: [UInt8]

    public init?(_ text: String) {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), let bytes = CIDR.bytes(String(parts[0])),
              prefix >= 0, prefix <= bytes.count * 8 else { return nil }
        (address, self.prefix, self.bytes) = (String(parts[0]), prefix, bytes)
    }

    public func contains(_ ip: String) -> Bool {
        CIDR.bytes(ip).map(contains(bytes:)) ?? false
    }

    public func contains(bytes other: [UInt8]) -> Bool {
        guard other.count == bytes.count else { return false }
        var left = prefix
        for (a, b) in zip(bytes, other) where left > 0 {
            let mask: UInt8 = left >= 8 ? 0xFF : ~(0xFF >> UInt8(left))
            if a & mask != b & mask { return false }
            left -= 8
        }
        return true
    }

    /// 4 bytes for IPv4 (an IPv4-mapped IPv6 address counts as IPv4), 16 for IPv6.
    public static func bytes(_ ip: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, ip.split(separator: "%").first.map(String.init) ?? ip, &v6) == 1 else { return nil }
        let all = withUnsafeBytes(of: &v6) { Array($0) }
        return all[0..<12] == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] ? Array(all[12...]) : all
    }
}
