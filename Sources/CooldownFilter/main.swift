import Foundation
import NetworkExtension

// Cooldown's traffic filter: a Network Extension content filter running as a system extension.
// Every new AI flow waits for a check of its exit and goes out only if the VPN guard would let
// it; while `Watch.enforcing` is off, the log only says so (see FilterDataProvider).
autoreleasepool { NEProvider.startSystemExtensionMode() }
FilterServer.shared.start()
dispatchMain()
