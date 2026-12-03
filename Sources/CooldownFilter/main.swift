import Foundation
import NetworkExtension

// Cooldown's traffic filter: a Network Extension content filter running as a system extension.
// Stage 1 only watches: every new AI flow is let through at once, and the log says what the
// filter would have done with it (see FilterDataProvider).
autoreleasepool { NEProvider.startSystemExtensionMode() }
FilterServer.shared.start()
dispatchMain()
