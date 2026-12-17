import Foundation
import XCTest
@testable import Cooldown

/// Against the running Codex app, on throwaway conversations. Skipped unless named:
/// COOLDOWN_LIVE_THREAD (stands still) and COOLDOWN_LIVE_LIMITED (its last turn failed on the limit).
final class LiveCodexTests: XCTestCase {
    private func thread(_ name: String) throws -> String {
        guard let id = ProcessInfo.processInfo.environment[name] else { throw XCTSkip("no \(name)") }
        return id
    }

    private func saved(_ id: String) throws -> [String: Any] {
        let official = try CodexOfficial()
        defer { official.close() }
        return try official.state(id)
    }

    func testReplyArrivesOnceAndBusyIsRefused() async throws {
        let id = try thread("COOLDOWN_LIVE_THREAD")
        XCTAssertTrue(CodexQueue.supported())
        let before = (try saved(id)["turns"] as? [Any])?.count ?? 0
        try await AutoResume.shared.reply(id, text: "Выполни команду: sleep 8. Потом ответь одним словом: готово") // l10n:skip
        XCTAssertEqual((try saved(id)["turns"] as? [Any])?.count, before + 1)
        do {
            try await AutoResume.shared.answerQuestion(id, text: "нет") // l10n:skip
            XCTFail("sent into a working chat")
        } catch { XCTAssertTrue(error is CodexBusy, "\(error)") }
        XCTAssertEqual(try AutoResume.inspect(id).taskState, "running")
        for _ in 0..<30 where ResumeRules.decide(try saved(id), thread: id).taskState == "running" { try await Task.sleep(for: .seconds(2)) }
        XCTAssertEqual(try AutoResume.inspect(id).taskState, "idle")
        XCTAssertEqual((try saved(id)["turns"] as? [Any])?.count, before + 1)
    }

    func testAutoContinueSendsOnce() async throws {
        let id = try thread("COOLDOWN_LIVE_LIMITED")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let resume = AutoResume(store: ResumeStore(folder: folder, legacy: nil))
        let before = (try saved(id)["turns"] as? [Any])?.count ?? 0
        XCTAssertEqual(try AutoResume.inspect(id).taskState, "quota_limited")
        try await resume.start(id, maxResumes: 1)
        var statuses: [String] = []
        for _ in 0..<60 {
            try await Task.sleep(for: .seconds(1))
            guard let watch = await resume.watches().first(where: { $0.threadId == id }) else { continue }
            if statuses.last != watch.status { statuses.append(watch.status); print("watch:", watch.status, watch.reason, "attempts", watch.attempts) }
            if statuses.contains("resumed"), watch.status != "resumed" { break }
        }
        XCTAssertTrue(statuses.contains("resumed"), "\(statuses)")
        XCTAssertEqual((try saved(id)["turns"] as? [Any])?.count, before + 1)
        try await resume.stop(id)
    }
}
