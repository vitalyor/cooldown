import Foundation

/// The app ↔ filter extension link (XPC over the extension's Mach service, named in its
/// Info.plist under NetworkExtension → NEMachServiceName). Both sides check the other's signature.
@objc public protocol FilterService {
    /// The guard's settings and the signed list update, as JSON of `FilterConfig`.
    func configure(_ config: Data, reply: @escaping (Bool) -> Void)
    /// Log lines after `seq` and the filter's health, as JSON of `FilterReport`.
    func report(after seq: Int, reply: @escaping (Data) -> Void)
}

/// What the filter needs from the app's VPN guard to judge an exit the same way.
public struct FilterConfig: Codable, Equatable, Sendable {
    public var forbidden: [String]
    public var refused: [String]
    /// Exit addresses the person allowed.
    public var known: [String]
    public var holdNew: Bool
    /// The last signed list update the app fetched (verified again in the extension).
    public var list: Data?
    // Added later, optional both ways: an older extension ignores them, and from an older app
    // they are missing (the guard taken as on, nothing allowed once).
    /// Service → addresses the person allowed "only now" (until Cooldown restarts).
    public var allowedOnce: [String: [String]]?
    /// The VPN guard is switched on in Cooldown.
    public var guardOn: Bool?
    /// The guard is paused until then (the extension sees the pause end by itself).
    public var pausedUntil: Date?
    /// Services the guard is switched off for.
    public var off: [String]?

    public init(forbidden: [String], refused: [String], known: [String], holdNew: Bool, list: Data?,
                allowedOnce: [String: [String]]? = nil, guardOn: Bool? = nil, pausedUntil: Date? = nil, off: [String]? = nil) {
        (self.forbidden, self.refused, self.known, self.holdNew, self.list) = (forbidden, refused, known, holdNew, list)
        (self.allowedOnce, self.guardOn, self.pausedUntil, self.off) = (allowedOnce, guardOn, pausedUntil, off)
    }

    /// Whether the guard checks `service` now: on, not paused, not switched off for it. Without
    /// a word from the app, it does.
    public func guards(_ service: String, now: Date = Date()) -> Bool {
        if guardOn == false { return false }
        if let until = pausedUntil, now < until { return false }
        return !(off ?? []).contains(service)
    }
}

public struct FilterReport: Codable, Sendable {
    public var lines: [String]
    /// The number of the last line (ask for lines after it next time).
    public var last: Int
    /// When the canary last came through the filter.
    public var canary: Date?
    public var listSeq: Int64
    public var started: Date
    public var configured: Bool

    public init(lines: [String], last: Int, canary: Date?, listSeq: Int64, started: Date, configured: Bool) {
        (self.lines, self.last, self.canary, self.listSeq, self.started, self.configured) = (lines, last, canary, listSeq, started, configured)
    }
}

public enum FilterLink {
    /// The canary: a documentation address (TEST-NET-1) nobody uses. The app opens a connection
    /// to it now and then; the filter's rules include it, so a filter that still sees new flows
    /// notes it (and drops it). No note means flows no longer reach the filter.
    public static let canaryHost = "192.0.2.1"
    public static let canaryPort: UInt16 = 9
    public static let signer = "anchor apple generic and certificate leaf[subject.OU] = \"PB68QTT4YR\""

    /// Only Cooldown itself may talk to the filter, and only the filter answers Cooldown.
    public static func requirement(_ identifier: String) -> String { "identifier \"\(identifier)\" and \(signer)" }
}
