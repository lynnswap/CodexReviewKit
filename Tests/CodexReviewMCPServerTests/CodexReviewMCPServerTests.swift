import Testing
@_spi(Testing) @testable import CodexReview
import CodexReviewMCPServer
import CodexReviewTesting

@Suite("MCP server adapter")
@MainActor
struct CodexReviewMCPServerTests {
    @Test func reviewStartConvertsToSystemCommand() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )
        let server = CodexReviewMCPServer(store: store)

        async let response = server.handle(.reviewStart(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: nil
        ))
        await backend.yield(.completedReview(summary: "Done", text: "review"))
        let resolved = try await response

        guard case .reviewSnapshot(let read) = resolved else {
            Issue.record("Expected a review snapshot")
            return
        }
        #expect(read.jobID == "job-1")
        #expect(read.core.lifecycle.status == .succeeded)
    }

    @Test func reviewReadDefaultHidesDeveloperLogsWhileAllRetainsThem() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let job = CodexReviewJob.makeForTesting(
            id: "job-1",
            sessionID: "session-1",
            cwd: "/tmp/project",
            targetSummary: "Uncommitted changes",
            status: .failed,
            summary: "Failed",
            logEntries: [
                .init(kind: .diagnostic, text: "Product diagnostic"),
                .init(kind: .diagnostic, text: "Developer diagnostic", audience: .developer),
            ]
        )
        store.loadForTesting(
            serverState: .running,
            workspaces: [.init(cwd: "/tmp/project")],
            jobs: [job]
        )
        let server = CodexReviewMCPServer(store: store)

        let defaultResponse = try await server.handle(.reviewRead(
            sessionID: "session-1",
            jobID: job.id,
            logFilter: .defaultSetting,
            logPage: .default
        ))
        let allResponse = try await server.handle(.reviewRead(
            sessionID: "session-1",
            jobID: job.id,
            logFilter: .all,
            logPage: .default
        ))

        guard case .reviewRead(let defaultRead) = defaultResponse,
              case .reviewRead(let allRead) = allResponse else {
            Issue.record("Expected reviewRead responses")
            return
        }
        #expect(defaultRead.logs.map(\.audience) == [.product])
        #expect(allRead.logs.map(\.audience) == [.product, .developer])
        #expect(defaultRead.rawLogText == allRead.rawLogText)
    }

    @Test func onlyOriginalClientCanFindAndAwaitAnInterruptedReviewAfterRestart() async throws {
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: FakeCodexReviewBackend())
        )
        let record = try RestoredReviewRecord(
            started: .init(
                id: "orphan", recoveryOwnerID: "owner", cwd: "/tmp/project",
                workspaceSortOrder: 0, sortOrder: 0, target: .uncommittedChanges,
                model: nil, acceptedAt: .distantPast
            ),
            terminal: .init(
                id: "orphan", model: nil, terminal: .interrupted(.previousProcessExit),
                endedAt: nil, summary: "Interrupted", canonicalReview: nil, parsedResult: nil
            )
        )
        store.loadForTesting(
            serverState: .running, workspaces: [.init(cwd: "/tmp/project")], jobs: [record.makeRestoredJob()]
        )
        let server = CodexReviewMCPServer(store: store)
        for client in ["owner", "other"] {
            let response = try await server.handle(.reviewList(
                sessionID: client, cwd: nil, statuses: [.failed], limit: nil
            ))
            guard case .reviewList(let list) = response else {
                Issue.record("Expected reviewList response")
                return
            }
            #expect(list.items.map(\.jobID) == (client == "owner" ? ["orphan"] : []))
        }
        let result = try await server.handle(.reviewAwait(sessionID: "owner", jobID: "orphan", waitTimeout: .zero))
        guard case .reviewSnapshot(let job) = result else {
            Issue.record("Expected a review snapshot")
            return
        }
        #expect(job.core.lifecycle.terminal == .interrupted(.previousProcessExit))
        await #expect(throws: CodexReviewAPI.Error.self) {
            try await server.handle(.reviewAwait(sessionID: "other", jobID: "orphan", waitTimeout: .zero))
        }
    }

    @Test func restoredJobRejectsMatchingSessionString() async throws {
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(
                reviewBackend: FakeCodexReviewBackend()
            )
        )
        let restored = CodexReviewJob(
            id: "restored-review",
            sessionID: "session-1",
            cwd: "/tmp/project",
            acceptedAt: .distantPast,
            targetSummary: "Uncommitted changes",
            target: .uncommittedChanges,
            origin: .restoredHistory,
            core: .init(
                lifecycle: .init(status: .running),
                output: .init(summary: "running")
            ),
            logEntries: []
        )
        store.loadForTesting(
            serverState: .running,
            workspaces: [.init(cwd: "/tmp/project")],
            jobs: [restored]
        )
        let server = CodexReviewMCPServer(store: store)

        let list = try await server.handle(.reviewList(
            sessionID: "session-1",
            cwd: nil,
            statuses: nil,
            limit: nil
        ))
        guard case .reviewList(let result) = list else {
            Issue.record("Expected reviewList response")
            return
        }
        #expect(result.items.isEmpty)
        await #expect(throws: CodexReviewAPI.Error.self) {
            try await server.handle(.reviewRead(
                sessionID: "session-1",
                jobID: restored.id,
                logFilter: .defaultSetting,
                logPage: .default
            ))
        }
        await #expect(throws: CodexReviewAPI.Error.self) {
            try await server.handle(.reviewAwait(
                sessionID: "session-1",
                jobID: restored.id,
                waitTimeout: .zero
            ))
        }
        await #expect(throws: CodexReviewAPI.Error.self) {
            try await server.handle(.reviewCancel(
                sessionID: "session-1",
                selector: .init(jobID: restored.id),
                reason: .mcpClient(message: "Stop"),
                waitTimeout: .zero
            ))
        }
    }
}
