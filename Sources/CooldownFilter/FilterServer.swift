import CooldownFilterCore
import Foundation

/// The extension's end of the link to the app: a Mach service named in its Info.plist. Only a
/// process signed as Cooldown by the same team may connect.
final class FilterServer: NSObject, NSXPCListenerDelegate, FilterService, @unchecked Sendable {
    static let shared = FilterServer()
    private var listener: NSXPCListener?

    func start() {
        guard let info = Bundle.main.object(forInfoDictionaryKey: "NetworkExtension") as? [String: Any],
              let name = info["NEMachServiceName"] as? String else {
            Watch.shared.note("filter: no Mach service in Info.plist; Cooldown cannot reach the filter")
            return
        }
        let listener = NSXPCListener(machServiceName: name)
        listener.delegate = self
        listener.resume()
        self.listener = listener
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The app is this extension's bundle id without ".filter".
        let app = (Bundle.main.bundleIdentifier ?? "").replacingOccurrences(of: ".filter", with: "")
        connection.setCodeSigningRequirement(FilterLink.requirement(app))
        connection.exportedInterface = NSXPCInterface(with: FilterService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func configure(_ config: Data, reply: @escaping (Bool) -> Void) {
        guard let config = try? JSONDecoder().decode(FilterConfig.self, from: config) else { return reply(false) }
        Watch.shared.configure(config)
        reply(true)
    }

    func report(after seq: Int, reply: @escaping (Data) -> Void) {
        reply((try? JSONEncoder().encode(Watch.shared.report(after: seq))) ?? Data())
    }
}
