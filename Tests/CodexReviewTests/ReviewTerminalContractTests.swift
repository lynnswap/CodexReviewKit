import Foundation
import Testing
@testable import CodexReview
import CodexReviewTesting

@Suite("review terminal contract")
@MainActor
struct ReviewTerminalContractTests {
    @Test func oldLifecycleInitializerKeepsItsExactFunctionReferenceShape() {
        let initializer: (
            ReviewJobState,
            Int?,
            Date?,
            Date?,
            ReviewCancellation?,
            String?
        ) -> ReviewJobCore.Lifecycle = ReviewJobCore.Lifecycle.init(
            status:exitCode:startedAt:endedAt:cancellation:errorMessage:
        )

        let lifecycle = initializer(.failed, 1, nil, nil, nil, "old failure")
        #expect(lifecycle.status == .failed)
        #expect(lifecycle.errorMessage == "old failure")
        #expect(lifecycle.terminal == nil)
    }

    @Test func oldLifecyclePayloadWithoutTerminalDecodesToNil() throws {
        let payload = Data(#"{"status":"succeeded","exitCode":0,"errorMessage":null}"#.utf8)

        let lifecycle = try JSONDecoder().decode(
            ReviewJobCore.Lifecycle.self,
            from: payload
        )

        #expect(lifecycle.status == .succeeded)
        #expect(lifecycle.terminal == nil)
    }

    @Test func lifecycleRejectsNewTerminalAndLegacyStatusMismatch() throws {
        let lifecycle = ReviewJobCore.Lifecycle(
            terminal: .completed
        )
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(lifecycle)) as? [String: Any]
        )
        object["status"] = ReviewJobState.failed.rawValue
        let mismatched = try JSONSerialization.data(withJSONObject: object)

        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ReviewJobCore.Lifecycle.self, from: mismatched)
        }
    }

    @Test func terminalKindsAndStatusesSurviveLifecycleCoding() throws {
        let cancellation = ReviewCancellation.mcpClient(message: "Stop")
        let values: [ReviewTerminalRecord] = [
            .completed,
            .interrupted(.requested(cancellation)),
            .interrupted(.server(message: nil)),
            .interrupted(.transport(message: "Disconnected")),
            .interrupted(.previousProcessExit),
            .failed(message: nil),
        ]

        let restored = try values.map { terminal in
            let encoded = try JSONEncoder().encode(ReviewJobCore.Lifecycle(terminal: terminal))
            return try JSONDecoder().decode(ReviewJobCore.Lifecycle.self, from: encoded)
        }
        #expect(restored.compactMap(\.terminal) == values)
        #expect(restored.map(\.status) == [.succeeded, .cancelled, .failed, .failed, .failed, .failed])
        #expect(values.map(\.kind) == [
            .completed,
            .interrupted,
            .interrupted,
            .interrupted,
            .interrupted,
            .failed,
        ])
    }

    @Test func explicitCompletedResultCommitsOneTypedTerminal() async throws {
        let (store, backend) = makeStore()
        async let started = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        await backend.waitForStartReview()
        await backend.yield(.completedReview(summary: "Succeeded.", text: "No findings."))

        let result = try await started
        #expect(result.core.lifecycle.status == .succeeded)
        #expect(result.core.lifecycle.terminal == .completed)
        #expect(result.core.reviewText == "No findings.")
        #expect(result.core.output.hasFinalReview)
    }

    @Test func fullMarkerSuppressesTypedAssistantCompanionToOneVisibleFinalRow() async throws {
        let (store, backend) = makeStore()
        async let started = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        await backend.waitForStartReview()
        await backend.yield(.logEntry(
            kind: .agentMessage,
            text: "Complete non-final message",
            groupID: "non-final",
            replacesGroup: true
        ))
        await backend.yield(.logEntry(
            kind: .agentMessage,
            text: "Partial final",
            groupID: "assistant-final",
            replacesGroup: true
        ))
        await backend.yield(.logEntry(
            kind: .agentMessage,
            text: "Complete final",
            groupID: "assistant-final",
            replacesGroup: true
        ))
        await backend.yield(.logEntry(
            kind: .agentMessage,
            text: "No findings.",
            groupID: "review-result",
            replacesGroup: true,
            metadata: .init(sourceType: "exitedReviewMode")
        ))
        let final = try ReviewFinalResult(
            validating: "No findings.",
            source: .exitedReviewMode(itemID: "review-result"),
            suppressedAgentMessageItemIDs: ["assistant-final"]
        )
        await backend.yield(.completed(summary: "Succeeded.", result: final))

        let result = try await started
        let visibleAgentRows = try store.readReview(jobID: result.jobID).logs.filter { $0.kind == .agentMessage }
        #expect(visibleAgentRows.map(\.groupID) == ["non-final", "review-result"])
        #expect(visibleAgentRows.map(\.text) == ["Complete non-final message", "No findings."])
        #expect(visibleAgentRows.contains { $0.groupID == "assistant-final" } == false)
    }

    @Test func sparseSummaryPromotesItsExistingRowWithoutAppendingAnotherFinalRow() async throws {
        let (store, backend) = makeStore()
        async let started = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        await backend.waitForStartReview()
        await backend.yield(.agentMessageDelta("No findings.", itemID: "assistant-final"))
        let final = try ReviewFinalResult(validating: "No findings.", source: .turnSummary(itemID: "assistant-final"))
        await backend.yield(.completed(summary: "Succeeded.", result: final))

        let result = try await started
        let visibleFinalRows = try store.readReview(jobID: result.jobID).logs.filter { $0.kind == .agentMessage }
        #expect(visibleFinalRows.count == 1)
        #expect(visibleFinalRows.first?.groupID == "assistant-final")
        #expect(visibleFinalRows.first?.text == "No findings.")
    }

    @Test func missingFinalReviewFailureDoesNotUseLastMessage() async throws {
        let (store, backend) = makeStore()
        async let started = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        await backend.waitForStartReview()
        await backend.yield(.logEntry(kind: .agentMessage, text: "arbitrary last message"))
        await backend.yield(.failed(ReviewIngestionError.missingFinalReview.localizedDescription))

        let result = try await started
        #expect(result.core.lifecycle.status == .failed)
        #expect(result.core.lifecycle.terminal?.kind == .failed)
        #expect(result.core.lifecycle.errorMessage?.contains("canonical final review") == true)
        #expect(result.core.output.hasFinalReview == false)
        #expect(result.core.reviewText.contains("canonical final review"))
        #expect(result.core.reviewText != "arbitrary last message")
    }

    @Test func streamEOFFailsWithoutAnAuthoritativeTerminal() async throws {
        let (store, backend) = makeStore()
        async let started = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        await backend.waitForStartReview()
        await backend.finishEvents()

        let result = try await started
        #expect(result.core.lifecycle.status == .failed)
        #expect(result.core.lifecycle.terminal?.kind == .failed)
        #expect(result.core.lifecycle.errorMessage?.contains("authoritative terminal") == true)
    }

    @Test func spontaneousInterruptionMapsToLegacyFailedAndRetainsCause() async throws {
        let (store, backend) = makeStore()
        async let started = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        await backend.waitForStartReview()
        await backend.yield(.cancelled("Server stopped the review"))

        let result = try await started
        #expect(result.core.lifecycle.status == .failed)
        #expect(result.core.lifecycle.cancellation == nil)
        #expect(result.core.lifecycle.terminal == .interrupted(
            .server(message: "Server stopped the review")
        ))
    }

    @Test func requestedInterruptionMapsToLegacyCancelledAndRetainsAuthority() async throws {
        let (store, backend) = makeStore()
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        let cancellation = ReviewCancellation.mcpClient(message: "Stop")
        _ = try #require(await StoreSnapshotProbe(store: store).waitUntilRunAttempt(
            "attempt-1",
            jobID: running.jobID
        ))
        guard case .active(let active) = store.reviewAttemptOwnerships[running.jobID] else {
            Issue.record("Review did not publish its exact active attempt.")
            return
        }
        try await active.admission.recordCanonicalTerminal(
            .interrupted(.requested(cancellation)),
            for: active.run
        )

        try store.completeCancellationLocally(
            jobID: running.jobID,
            sessionID: "session-1",
            cancellation: cancellation
        )
        let local = try store.readReview(jobID: running.jobID).job
        #expect(local.core.lifecycle.status == .cancelled)
        #expect(local.core.lifecycle.terminal == .interrupted(.requested(cancellation)))

        await store.waitForHistoryTerminalCommitIfNeeded(jobID: running.jobID)
        let result = try store.readReview(sessionID: "session-1", jobID: running.jobID).job
        #expect(result.core.lifecycle == local.core.lifecycle)
        await store.cancelAndDrainReviewWorkersForTesting()
    }

    private func makeStore() -> (CodexReviewStore, FakeCodexReviewBackend) {
        let backend = FakeCodexReviewBackend()
        let storeBackend = TestingCodexReviewStoreBackend(reviewBackend: backend)
        let store = CodexReviewStore.makeTestingStore(
            backend: storeBackend,
            idGenerator: .init(next: { "job-1" })
        )
        return (store, backend)
    }
}
