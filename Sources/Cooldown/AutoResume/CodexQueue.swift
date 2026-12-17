import Foundation

/// Messages into a Codex conversation, the official way: into Codex's own queue for it
/// (`thread/queue/add`, what `codex queue` does), then the app is told to take them
/// (`codex://threads/wake/…`, without coming to the front). Codex apps since December 2026 have
/// no local socket for other programs (`CodexIPCConnection`); this is what they offer instead.
/// Each message carries its own id, so it is known whether it arrived, and one that Codex did
/// not take is taken back: never two, never a late surprise.
enum CodexQueue {
    /// Codex did not take the message and it is out of the queue again: surely not sent.
    struct NotTaken: LocalizedError {
        var errorDescription: String? { L("Codex не принял сообщение.") }
    }

    /// This Codex has the queue. Asked about a conversation that does not exist: an older one
    /// does not know the question, a newer one does not know the conversation.
    static func supported() -> Bool {
        guard let official = try? CodexOfficial() else { return false }
        defer { official.close() }
        do { _ = try official.queued("00000000-0000-4000-8000-000000000000"); return true }
        catch CodexError.server(let message) { return !message.contains("unknown variant") }
        catch { return false }
    }

    /// Sends one message and returns the turn it started. Throws `NotTaken` when it surely did
    /// not go out; any other error leaves that open.
    static func send(_ id: String, text: String, messageId: String, through official: CodexOfficial, wait: TimeInterval = 25) throws -> String {
        let entry: String
        do { entry = try official.enqueue(id, text: text, messageId: messageId) }
        catch CodexError.server(let message) {
            AgentActivity.trace("codex queue \(id): refused: \(message.prefix(200))")
            throw NotTaken()
        }
        DispatchQueue.main.async { CodexApp.wake(thread: id) }
        var deadline = Date().addingTimeInterval(wait)
        var withdrawn = false
        while true {
            Thread.sleep(forTimeInterval: 0.7)
            let waiting = try official.queued(id).contains { $0["id"] as? String == entry }
            if !waiting, let turn = ResumeRules.turn(with: messageId, in: try official.readThread(id)) { return turn }
            guard Date() >= deadline else { continue }
            if waiting, !withdrawn {
                if try official.unqueue(id, entry: entry) { throw NotTaken() }
            }
            // Taken at the last moment: a little longer for its turn to show.
            if withdrawn { throw CodexError.timeout }
            withdrawn = true
            deadline = Date().addingTimeInterval(5)
        }
    }
}
