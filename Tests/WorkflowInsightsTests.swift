import XCTest
@testable import Pitwall

@MainActor
final class WorkflowInsightsTests: XCTestCase {
    private final class Clock {
        var now = Date(timeIntervalSinceReferenceDate: 817_500_000)
        func advance(_ hours: Int) { now.addTimeInterval(Double(hours) * 3600) }
    }

    private func preferences() -> Prefs {
        let name = "dev.pitwall.insights.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let prefs = Prefs(defaults: defaults)
        prefs.worktreeByDefault = false
        prefs.systemNotifications = false
        return prefs
    }

    private func temporaryFile() -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func waitForReview(_ service: WorkflowInsights) async {
        for _ in 0..<100 where service.reviewing { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(service.reviewing)
    }

    private func eligible(_ service: WorkflowInsights) {
        service.configure { $0.recording = true }
        service.record(.dispatches, 10)
        service.record(.requestedWorktrees, 9)
    }

    func testDisabledStartupDoesNotWriteOrSchedule() {
        let file = temporaryFile()
        let service = WorkflowInsights(file: file)
        service.start()
        service.configure { $0.scheduled = true }
        service.record(.commands)
        service.run()
        service.stop()
        XCTAssertFalse(service.recording)
        XCTAssertFalse(service.options.scheduled)
        XCTAssertNil(service.nextCheck)
        XCTAssertTrue(service.days.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testNoTranscriptOrUnrecognizedNamesInStoredOrModelData() throws {
        let file = temporaryFile()
        let service = WorkflowInsights(file: file)
        service.configure { $0.recording = true }
        var session = WorkflowSessionMetrics()
        session.live = true
        let marker = "PRIVATE_PATH_AND_PROMPT"
        session.received(.user(marker), in: service)
        session.received(.assistant(marker), in: service)
        session.received(.tool(ToolCall(name: marker, summary: marker, result: marker, readPath: marker, status: .failed)), in: service)
        service.stop()
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(stored.contains(marker))
        XCTAssertFalse(service.reviewInput.contains(marker))
        let reopened = WorkflowInsights(file: file)
        XCTAssertEqual(reopened.totals()[.otherTools], 1)
        XCTAssertEqual(reopened.totals()[.failedTools], 1)
        XCTAssertEqual(reopened.reviewInput, service.reviewInput)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        reopened.configure { $0.categories.remove(.tools) }
        reopened.record(.commands)
        XCTAssertTrue(reopened.days.isEmpty)
        XCTAssertFalse(WorkflowInsights(file: file).reviewInput.contains("otherTools"))
    }

    func testReplayAndCumulativeUsage() {
        let service = WorkflowInsights(file: nil)
        service.configure { $0.recording = true }
        var session = WorkflowSessionMetrics()
        let turn = ChatItem.Kind.turnEnd(TurnSummary(seconds: 12, interrupted: true, outputTokens: 48))
        session.received(turn, in: service)
        session.cost(2.25, in: service)
        XCTAssertTrue(service.totals().isEmpty)
        session.live = true
        session.received(turn, in: service)
        session.received(.tool(ToolCall(name: "Bash", summary: "running")), in: service)
        session.received(.tool(ToolCall(name: "Bash", summary: "done", status: .done)), in: service)
        session.cost(3.5, in: service)
        session.cost(3.5, in: service)
        session.processStarted()
        session.cost(0.125, in: service)
        let counts = service.totals()
        XCTAssertEqual(counts[.turns], 1)
        XCTAssertEqual(counts[.turnSeconds], 12)
        XCTAssertEqual(counts[.interrupted], 1)
        XCTAssertEqual(counts[.outputTokens], 48)
        XCTAssertEqual(counts[.commands], 1)
        XCTAssertEqual(counts[.costMicros], 1_375_000)
    }

    func testMinimumEvidenceAndThreshold() {
        let date = Date()
        XCTAssertTrue(WorkflowFinding.detect([.dispatches: 7, .requestedWorktrees: 7], at: date).isEmpty)
        XCTAssertTrue(WorkflowFinding.detect([.claudeChoices: 8, .opusHigh: 6], at: date).isEmpty)
        XCTAssertTrue(WorkflowFinding.detect([.approvals: 9, .longWaits: 3], at: date).isEmpty)
        let findings = WorkflowFinding.detect([.claudeChoices: 9, .sonnetHigh: 7, .approvals: 9, .longWaits: 4], at: date)
        XCTAssertEqual(findings.map(\.id), [.sonnet, .notifications])
    }

    func testReviewRequiresIdleSkipsUnchangedAndDoesNotCatchUpTwice() async {
        let clock = Clock()
        let service = WorkflowInsights(file: nil, prefs: preferences(), clock: { clock.now })
        eligible(service)
        service.configure { $0.scheduled = true; $0.hours = 2 }
        clock.advance(1)
        service.tick(idleSeconds: 500)
        XCTAssertFalse(service.reviewing)
        clock.advance(8)
        service.tick(idleSeconds: 299)
        XCTAssertFalse(service.reviewing)
        service.tick(idleSeconds: 300)
        XCTAssertTrue(service.reviewing)
        service.run()
        service.tick(idleSeconds: 500)
        await waitForReview(service)
        XCTAssertEqual(service.history.count, 1)
        XCTAssertEqual(service.history.first?.scheduled, true)
        XCTAssertEqual(service.findings.map(\.id), [.worktree])
        clock.advance(3)
        service.tick(idleSeconds: 500)
        XCTAssertFalse(service.reviewing)
        XCTAssertEqual(service.history.count, 1)
        XCTAssertEqual(service.nextCheck, clock.now.addingTimeInterval(7200))
    }

    func testApprovalTimingAndRetention() async {
        let clock = Clock()
        let service = WorkflowInsights(file: nil, prefs: preferences(), clock: { clock.now })
        let start = clock.now
        clock.advance(1)
        eligible(service)
        service.approval(start: start, denied: false)
        let enabled = clock.now
        clock.advance(1)
        service.approval(start: enabled, denied: true)
        XCTAssertEqual(service.totals()[.approvals], 1)
        XCTAssertEqual(service.totals()[.denials], 1)
        XCTAssertEqual(service.totals()[.longWaits], 1)
        service.run()
        await waitForReview(service)
        clock.advance(8 * 24)
        service.tick()
        XCTAssertTrue(service.findings.isEmpty)
        XCTAssertTrue(service.totals().isEmpty)
        XCTAssertEqual(service.totals(30)[.longWaits], 1)
        service.configure { $0.retention = 7 }
        XCTAssertTrue(service.history.isEmpty)
        XCTAssertTrue(service.days.isEmpty)
    }

    func testApplyDismissAndUndoNeverOverwriteInterveningChanges() async {
        let prefs = preferences()
        let service = WorkflowInsights(file: nil, prefs: prefs)
        eligible(service)
        service.record(.claudeChoices, 10)
        service.record(.opusHigh, 9)
        service.run()
        await waitForReview(service)
        XCTAssertFalse(prefs.worktreeByDefault)
        XCTAssertNil(prefs.chatModels["claude"])
        service.dismiss(.worktree)
        XCTAssertEqual(service.pending(prefs).map(\.id), [.opus])
        service.undo(.worktree, prefs: prefs)
        service.apply(.worktree, replacing: .toggle(false), prefs: prefs)
        XCTAssertTrue(prefs.worktreeByDefault)
        service.undo(.worktree, prefs: prefs)
        XCTAssertFalse(prefs.worktreeByDefault)
        let previous = WorkflowChange.opus.current(prefs)
        prefs.chatModels["claude"] = "haiku"
        service.apply(.opus, replacing: previous, prefs: prefs)
        XCTAssertEqual(prefs.chatModels["claude"], "haiku")
        service.apply(.opus, replacing: .model("haiku", nil), prefs: prefs)
        XCTAssertEqual(prefs.chatModels["claude"], "opus")
        XCTAssertEqual(prefs.chatEfforts["claude"], "high")
        prefs.chatModels["claude"] = "sonnet"
        service.undo(.opus, prefs: prefs)
        XCTAssertEqual(prefs.chatModels["claude"], "sonnet")
    }

    func testAlreadyAppliedDefaultsAndDismissalCooldown() async {
        let clock = Clock()
        let prefs = preferences()
        let service = WorkflowInsights(file: nil, prefs: prefs, clock: { clock.now })
        eligible(service)
        prefs.worktreeByDefault = true
        service.run()
        await waitForReview(service)
        XCTAssertTrue(service.findings.isEmpty)
        prefs.worktreeByDefault = false
        service.dismiss(.worktree)
        service.run()
        await waitForReview(service)
        XCTAssertTrue(service.findings.isEmpty)
        clock.advance(31 * 24)
        eligible(service)
        service.run()
        await waitForReview(service)
        XCTAssertEqual(service.findings.map(\.id), [.worktree])
    }

    func testClearDuringInferenceDiscardsLateResult() async {
        let file = temporaryFile()
        var resume: CheckedContinuation<[WorkflowChange], Never>?
        let service = WorkflowInsights(file: file, prefs: preferences(), rank: { _, _ in
            await withCheckedContinuation { resume = $0 }
        })
        eligible(service)
        service.configure { $0.ollamaModel = "local" }
        service.run()
        for _ in 0..<50 where resume == nil { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(resume)
        service.clear()
        resume?.resume(returning: [.worktree])
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(service.reviewing)
        XCTAssertTrue(service.findings.isEmpty)
        XCTAssertTrue(service.history.isEmpty)
        XCTAssertTrue(WorkflowInsights(file: file).days.isEmpty)
    }

    func testRejectsRemoteModelsAndInvalidRanking() async {
        let details = ["format": "gguf"]
        XCTAssertTrue(LocalReviewer.isLocal("model:7b", info: ["details": details]))
        XCTAssertFalse(LocalReviewer.isLocal("model:cloud", info: ["details": details]))
        XCTAssertFalse(LocalReviewer.isLocal("alias", info: ["details": details, "remote_host": "example"]))
        XCTAssertFalse(LocalReviewer.isLocal("alias", info: ["details": details, "remote_model": "test"]))
        let service = WorkflowInsights(file: nil, prefs: preferences(), rank: { _, _ in [.sonnet] })
        eligible(service)
        service.configure { $0.ollamaModel = "local" }
        service.run()
        await waitForReview(service)
        XCTAssertEqual(service.history.first?.outcome, .invalid)
        XCTAssertTrue(service.findings.isEmpty)
    }

    func testModelFailureDoesNotFallbackOrChangeSettings() async {
        let prefs = preferences()
        let service = WorkflowInsights(file: nil, prefs: prefs, rank: { _, _ in throw LocalReviewer.Failure.unavailable })
        eligible(service)
        service.configure { $0.ollamaModel = "local"; $0.scheduled = true }
        service.run()
        await waitForReview(service)
        XCTAssertEqual(service.history.first?.outcome, .unavailable)
        XCTAssertTrue(service.findings.isEmpty)
        XCTAssertFalse(prefs.worktreeByDefault)
        service.configure { $0.recording = false }
        XCTAssertFalse(service.options.scheduled)
        XCTAssertNil(service.nextCheck)
    }

    func testLocalReviewerOnlyReordersEligibleSuggestions() async {
        let prefs = preferences()
        let service = WorkflowInsights(file: nil, prefs: prefs, rank: { model, summary in
            XCTAssertEqual(model, "test:7b")
            let input = try JSONSerialization.jsonObject(with: Data(summary.utf8)) as? [String: Any]
            XCTAssertEqual(input?["eligible"] as? [String], ["worktree", "notifications"])
            XCTAssertEqual(input?["days"] as? Int, 7)
            XCTAssertEqual((input?["totals"] as? [String: Int])?["longWaits"], 4)
            return [.notifications, .worktree]
        })
        eligible(service)
        service.record(.approvals, 12)
        service.record(.longWaits, 4)
        service.configure { $0.ollamaModel = "test:7b" }
        service.run()
        await waitForReview(service)
        XCTAssertEqual(service.findings.map(\.id), [.notifications, .worktree])
        XCTAssertEqual(service.findings.first?.count, 4)
        XCTAssertFalse(prefs.systemNotifications)
        XCTAssertFalse(prefs.worktreeByDefault)
        XCTAssertThrowsError(try LocalReviewer.ordered(service.findings, by: [.worktree, .worktree]))
    }

    func testStopRecordingCancelsQueuedModelRequest() async {
        let service = WorkflowInsights(file: nil, prefs: preferences(), rank: { _, _ in
            XCTFail("A cancelled request should not reach the model")
            return []
        })
        eligible(service)
        service.configure { $0.ollamaModel = "test:7b"; $0.scheduled = true }
        service.run()
        service.configure { $0.recording = false }
        await Task.yield()
        XCTAssertFalse(service.reviewing)
        XCTAssertFalse(service.options.scheduled)
        XCTAssertEqual(service.history.first?.outcome, .cancelled)
        XCTAssertTrue(service.findings.isEmpty)
    }
}
