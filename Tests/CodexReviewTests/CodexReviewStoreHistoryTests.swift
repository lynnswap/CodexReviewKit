import Foundation
import Testing
@_spi(Testing) @testable import CodexReview
@_spi(ApplicationHostSupport) import CodexReview
import CodexReviewTesting

@Suite("review history store", .serialized)
@MainActor
struct CodexReviewStoreHistoryTests {
    @Test func startupJoinsUpdateThatBeganWhileHistoryWasLoading() async throws {
        let loadEntered = AsyncGate()
        let loadRelease = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(loadEntered: loadEntered, loadRelease: loadRelease)
        let backend = TestingCodexReviewStoreBackend(reviewBackend: FakeCodexReviewBackend())
        let store = CodexReviewStore.makeTestingStore(backend: backend, historyPersistence: history)
        let startup = Task { await store.start() }
        await loadEntered.wait()
        let installEntered = AsyncGate()
        let installRelease = AsyncGate()
        let update = Task { try await store.updateCodex(when: .immediately) {
            await installEntered.open()
            await installRelease.wait()
        } }
        await installEntered.wait()
        await loadRelease.open()
        try #require(await waitUntil { store.historyLoadWasApplied })
        #expect(backend.startRequests.isEmpty)
        await installRelease.open()
        try await update.value
        await startup.value
        #expect(backend.startRequests.count == 1)
        #expect(store.serverState == .running)
        await store.stop()
    }

    @Test func deferredUpdateContinuesWhenAnotherCompletedReviewIsDeleted() async throws {
        let history = ReviewHistoryPersistenceProbe()
        let backend = FakeCodexReviewBackend()
        let runs = (0..<2).map { CodexReviewBackendModel.Review.Run(threadID: "thread-\($0)", turnID: "turn-\($0)") }
        await backend.scriptReviewRuns(runs)
        let store = makeStore(history: history, backend: backend)
        await store.start()
        for index in 0..<2 {
            _ = try await store.startReview(sessionID: "client", request: .init(cwd: "/tmp/\(index)", target: .uncommittedChanges), waitTimeout: .zero)
        }
        try #require(await waitUntil { store.jobs.count == 2 && store.jobs.allSatisfy { $0.core.run.threadID != nil } })
        var installs = 0
        let update = Task { try await store.updateCodex(when: .afterCurrentReviews) { installs += 1 } }
        try #require(await waitUntil { store.reviewTerminalWaiters.isEmpty == false })
        let awaitedID = try #require(store.reviewTerminalWaiters.keys.first)
        let other = try #require(store.jobs.first { $0.id != awaitedID })
        let otherRun = try #require(runs.first { $0.threadID == other.core.run.threadID })
        let awaitedRun = try #require(runs.first { $0.threadID == store.job(id: awaitedID)?.core.run.threadID })
        await backend.yield(.completedReview(summary: "Done", text: "No findings."), for: otherRun)
        try #require(await waitUntil { other.isTerminal && store.reviewWorkerTasks[other.id] == nil })
        await store.deleteReviewHistory(withIDs: [other.id])
        #expect(store.job(id: other.id) == nil)
        await backend.yield(.completedReview(summary: "Done", text: "No findings."), for: awaitedRun)
        try await update.value
        #expect(installs == 1)
        await store.stop()
    }

    @Test func updateKeepsRequestAcceptedDuringHistoryWriteInTheQueue() async throws {
        let acceptedEntered = AsyncGate()
        let acceptedRelease = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(startedWriteEntered: acceptedEntered, startedWriteRelease: acceptedRelease)
        let backend = FakeCodexReviewBackend()
        let store = makeStore(history: history, backend: backend)
        await store.start()
        let request = Task { try await store.startReview(
            sessionID: "client", request: .init(cwd: "/tmp/queued", target: .uncommittedChanges), waitTimeout: .zero
        ) }
        await acceptedEntered.wait()
        let installEntered = AsyncGate()
        let installRelease = AsyncGate()
        let update = Task { try await store.updateCodex(when: .afterCurrentReviews) {
            await installEntered.open()
            await installRelease.wait()
        } }
        await installEntered.wait()
        await acceptedRelease.open()
        let queued = try await request.value
        #expect(queued.core.lifecycle.status == .queued)
        #expect(queued.core.lifecycle.startedAt == nil)
        #expect(await backend.recordedCommands().contains { if case .startReview = $0 { true } else { false } } == false)
        await installRelease.open()
        try await update.value
        try await backend.waitForStartReview(timeout: .seconds(2))
        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        #expect(try await store.awaitReview(sessionID: "client", jobID: queued.jobID).core.lifecycle.status == .succeeded)
        await store.stop()
    }

    @Test func executionPersistenceFailureReturnsTheAcceptedJobWithoutDispatch() async throws {
        let history = ReviewHistoryPersistenceProbe(executionWriteFailure: "Execution start could not be saved.")
        let backend = FakeCodexReviewBackend()
        let store = makeStore(history: history, backend: backend)
        let result = try await store.startReview(
            sessionID: "session", request: .init(cwd: "/tmp/queued", target: .uncommittedChanges)
        )
        #expect(result.core.lifecycle.status == .failed)
        #expect(result.core.lifecycle.errorMessage == "Execution start could not be saved.")
        #expect(result.core.lifecycle.startedAt == nil)
        #expect(result.elapsedSeconds == nil)
        #expect(await history.startedRecords().first?.startedAt == nil)
        #expect(store.queuedReviewStarts.isEmpty)
        #expect(await backend.recordedCommands().isEmpty)
        #expect(await history.terminalRecords().map(\.id) == [result.jobID])
    }

    @Test func suspensionDuringAcceptancePersistenceKeepsTheRequestQueued() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(startedWriteEntered: entered, startedWriteRelease: release)
        let backend = FakeCodexReviewBackend()
        let store = makeStore(history: history, backend: backend)
        let request = Task {
            try await store.startReview(
                sessionID: "session", request: .init(cwd: "/tmp/queued", target: .uncommittedChanges),
                waitTimeout: .zero
            )
        }
        await entered.wait()
        store.suspendReviewStarts()
        await release.open()
        let queued = try await request.value
        #expect(queued.core.lifecycle.status == .queued)
        #expect(queued.core.lifecycle.startedAt == nil)
        #expect(await backend.recordedCommands().isEmpty)
        let record = try #require(await history.startedRecords().first)
        let job = try #require(store.job(id: queued.jobID))
        #expect(job.acceptedAt == record.acceptedAt)
        _ = try await store.cancelReview(jobID: queued.jobID, sessionID: "session")
    }

    @Test func loadOnceRestoresCompactApplicationHistoryWithoutSessionAuthority() async throws {
        let startedAt = Date(timeIntervalSince1970: 100)
        let history = ReviewHistoryPersistenceProbe(records: [
            try historyRecord(
                id: "old-review",
                cwd: "/tmp/project",
                workspaceSortOrder: 4,
                sortOrder: 7,
                target: .baseBranch("main"),
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: startedAt
                ),
                output: .init(summary: "Interrupted by previous process.")
            ),
        ])
        let store = makeStore(history: history)

        await store.loadReviewHistoryIfNeeded()
        await store.loadReviewHistoryIfNeeded()

        #expect(store.historyAvailability == .available)
        #expect(await history.loadCallCount() == 1)
        let job = try #require(store.job(id: "old-review"))
        #expect(job.origin == .restoredHistory)
        #expect(job.target == .baseBranch("main"))
        #expect(job.logEntries.count == 1)
        #expect(job.logEntries[0].timestamp == startedAt)
        #expect(try store.readReview(jobID: job.id).job.elapsedSeconds == nil)
        #expect(store.listReviews(sessionID: "history:old-review").items.isEmpty)
        #expect(throws: CodexReviewAPI.Error.self) {
            try store.readReview(
                sessionID: "history:old-review",
                jobID: job.id
            )
        }
    }

    @Test func loadRestoresWorkspaceRepositoryMetadataWithoutReadingTheCheckout() async throws {
        let metadata = ReviewWorkspaceMetadata(
            repositoryIdentity: "git-common:/removed/CodexReviewKit/.git",
            displayTitle: "CodexReviewKit",
            kind: .linkedWorktree
        )
        let history = ReviewHistoryPersistenceProbe(records: [
            try historyRecord(
                id: "removed-worktree-review",
                cwd: "/removed/worktrees/73d5/CodexReviewKit",
                workspaceMetadata: metadata,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 100)
                ),
                output: .init(summary: "Interrupted by previous process.")
            ),
        ])
        let store = makeStore(history: history)

        await store.loadReviewHistoryIfNeeded()

        #expect(store.workspace(cwd: "/removed/worktrees/73d5/CodexReviewKit")?.metadata == metadata)
    }

    @Test func loadRejectsDuplicateApplicationWideReviewOrder() async throws {
        let records = try [
            historyRecord(
                id: "first",
                cwd: "/tmp/first",
                sortOrder: 0,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "first")
            ),
            historyRecord(
                id: "duplicate",
                cwd: "/tmp/duplicate",
                sortOrder: 0,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "duplicate")
            ),
        ]
        let history = ReviewHistoryPersistenceProbe(records: records)
        let store = makeStore(history: history)

        await store.loadReviewHistoryIfNeeded()

        #expect(store.historyAvailability == .failed(
            "Loaded review history contains duplicate application-wide order 0.0."
        ))
        #expect(store.jobs.isEmpty)
        #expect(store.workspaces.isEmpty)
    }

    @Test func startHeaderCompletesBeforeBackendDispatch() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            startedWriteEntered: entered,
            startedWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )

        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .commit(
                    sha: "abc123",
                    title: "Persist me"
                ))
            )
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")

        #expect(store.jobs.isEmpty)
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        } == false)

        await release.open()
        await backend.waitForStartReview()
        let startedRecord = try #require(await history.startedRecords().first)
        #expect(startedRecord.target == .commit(sha: "abc123", title: "Persist me"))
        #expect(try #require(startedRecord.startedAt).timeIntervalSince1970 > 0)

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        #expect(try await review.value.core.lifecycle.status == .succeeded)
        let terminalRecord = try #require(await history.terminalRecords().first)
        #expect(terminalRecord.canonicalReview == "No findings.")
        #expect(terminalRecord.parsedResult?.state == .noFindings)
        let job = try #require(store.job(id: "job-1"))
        let threadID = try #require(job.core.run.threadID)
        #expect(terminalRecord.threadID == threadID)
        #expect(terminalRecord.reviewThreadID == job.core.run.reviewThreadID)
    }

    @Test func liveProcessExitPersistsItsKnownEndWithoutDisablingHistory() async throws {
        let endedAt = Date(timeIntervalSince1970: 200)
        let history = ReviewHistoryPersistenceProbe()
        let initialRun = CodexReviewBackendModel.Review.Run(
            threadID: "thread-1",
            turnID: "turn-1",
            reviewThreadID: "review-thread-1",
            model: "gpt-5"
        )
        let backend = FakeCodexReviewBackend(nextRun: initialRun)
        let interruptGate = AsyncGate()
        await backend.holdInterruptReview(with: interruptGate)
        let networkMonitor = ManualCodexReviewNetworkMonitor()
        let storeBackend = TestingCodexReviewStoreBackend(reviewBackend: backend)
        let store = CodexReviewStore.makeTestingStore(
            backend: storeBackend,
            clock: .init(now: { endedAt }),
            idGenerator: .init(next: { "job-1" }),
            networkMonitor: networkMonitor,
            networkRecoveryPolicy: .init(sleep: { _ in }),
            historyPersistence: history
        )
        await store.start()
        let generation = ReviewRuntimeGeneration(rawValue: store.runtimeLifecycleAdmissionGeneration)
        try storeBackend.scriptReviewRecoveryRoute(
            sourceGeneration: generation,
            destinationGeneration: generation
        )
        async let review = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )

        try await backend.waitForStartReview(timeout: .seconds(2))
        networkMonitor.yield(.init(status: .unsatisfied))
        try await backend.waitForInterruptReview(timeout: .seconds(2))
        guard case .recovering(let receipt) = store.reviewAttemptOwnerships["job-1"] else {
            Issue.record("Review did not publish its exact recovery receipt.")
            return
        }
        await backend.finishEvents(
            throwing: ReviewAttemptStreamFailure.process(.process("Process exited.")),
            for: initialRun
        )
        try #require(await waitForHistoryTestCondition {
            if case .finishingRecovery = await receipt.source.admission.currentPhase() {
                true
            } else {
                false
            }
        })
        await interruptGate.open()
        let read = try await review

        #expect(read.core.lifecycle.terminal == .interrupted(.previousProcessExit))
        #expect(read.core.lifecycle.endedAt == endedAt)
        #expect(store.historyAvailability == .available)
        let terminal = try #require(await history.terminalRecords().first)
        #expect(terminal.terminal == .interrupted(.previousProcessExit))
        #expect(terminal.endedAt == endedAt)
        #expect(terminal.threadID == initialRun.threadID)
        #expect(terminal.reviewThreadID == initialRun.reviewThreadID)
    }

    @Test func reusedWorkspaceUpdatesMetadataInPlaceFromTheLatestAdmission() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexReviewWorkspaceReuse-\(UUID().uuidString)", isDirectory: true)
        let workspaceURL = rootURL.appendingPathComponent("CodexReviewKit", isDirectory: true)
        let initialGitURL = workspaceURL.appendingPathComponent(".git", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        try FileManager.default.createDirectory(at: initialGitURL, withIntermediateDirectories: true)

        let history = ReviewHistoryPersistenceProbe()
        let backend = FakeCodexReviewBackend()
        let ids = SequentialHistoryTestIDs(["job-primary", "job-worktree"])
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { ids.next() })
        )
        let firstReview = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: workspaceURL.path, target: .uncommittedChanges)
            )
        }
        await backend.waitForStartReview()
        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        _ = try await firstReview.value

        let workspace = try #require(store.workspace(cwd: workspaceURL.path))
        #expect(workspace.metadata?.kind == .primaryCheckout)
        let commonDirURL = rootURL
            .appendingPathComponent("Primary", isDirectory: true)
            .appendingPathComponent(".git", isDirectory: true)
        let gitDirURL = commonDirURL
            .appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent("reused", isDirectory: true)
        try FileManager.default.removeItem(at: initialGitURL)
        try FileManager.default.createDirectory(at: gitDirURL, withIntermediateDirectories: true)
        try "../..\n".write(
            to: gitDirURL.appendingPathComponent("commondir"),
            atomically: true,
            encoding: .utf8
        )
        try "gitdir: \(gitDirURL.path)\n".write(
            to: workspaceURL.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        let secondRun = CodexReviewBackendModel.Review.Run(
            threadID: "thread-2",
            turnID: "turn-2",
            reviewThreadID: "review-thread-2"
        )
        await backend.setNextRun(secondRun)

        let secondReview = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: workspaceURL.path, target: .baseBranch("main"))
            )
        }
        try #require(await waitForHistoryTestCondition {
            store.jobs.count == 2
        })

        #expect(store.workspace(cwd: workspaceURL.path) === workspace)
        #expect(workspace.metadata?.kind == .linkedWorktree)
        #expect(workspace.metadata?.repositoryIdentity == "git-common:\(commonDirURL.path)")

        await backend.yield(
            .completedReview(summary: "Done", text: "No findings."),
            for: secondRun
        )
        _ = try await secondReview.value
    }

    @Test func loadFailureKeepsRuntimeAvailableButBlocksReviewAdmission() async {
        let history = ReviewHistoryPersistenceProbe(loadFailure: "cannot open history")
        let backend = TestingCodexReviewStoreBackend(
            reviewBackend: FakeCodexReviewBackend()
        )
        let store = CodexReviewStore.makeTestingStore(
            backend: backend,
            historyPersistence: history
        )

        await store.start()

        #expect(store.serverState == .running)
        #expect(store.historyAvailability == .failed("cannot open history"))
        await #expect(throws: CodexReviewAPI.Error.self) {
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        await store.shutdown()
    }

    @Test func secondBlockedStartReservesDistinctOrderBeforeEitherDispatches() async throws {
        let historyEntered = AsyncGate()
        let historyRelease = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            startedWriteEntered: historyEntered,
            startedWriteRelease: historyRelease
        )
        let backend = FakeCodexReviewBackend()
        let ids = SequentialHistoryTestIDs(["job-1", "job-2"])
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { ids.next() })
        )

        let first = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
                waitTimeout: .zero
            )
        }
        var second: Task<CodexReviewAPI.Job.Snapshot, any Error>?
        let close: ReviewStoreSessionCloseReceipt
        do {
            try await historyEntered.wait(timeout: .seconds(2), operation: "first history start write")
            second = Task { @MainActor in
                try await store.startReview(
                    sessionID: "session-1",
                    request: .init(cwd: "/tmp/project-worktree", target: .baseBranch("main")),
                    waitTimeout: .zero
                )
            }
            try #require(await waitForHistoryTestCondition {
                store.historyStartReceipts.count == 2
            })
            #expect(store.jobs.isEmpty)
            #expect(store.hasRunningJobs)
            let reserved = store.historyStartReceipts.values
                .map(\.started)
                .sorted { $0.sortOrder < $1.sortOrder }
            #expect(reserved.map(\.id) == ["job-1", "job-2"])
            #expect(reserved.map(\.sortOrder) == [0, 1])
            #expect(Set(reserved.map(\.workspaceSortOrder)) == Set([0.0, 1.0]))

            close = try #require(await store.beginCloseSession("session-1"))
        } catch {
            first.cancel()
            second?.cancel()
            let cleanup = await store.beginCloseSession("session-1")
            await historyRelease.open()
            await cleanup?.waitUntilClosed()
            _ = await first.result
            _ = await second?.result
            throw error
        }

        await historyRelease.open()
        await close.waitUntilClosed()
        _ = await first.result
        _ = await second?.result
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        } == false)
    }

    @Test func startRejectsExhaustedApplicationWideReviewOrder() async throws {
        let existing = try historyRecord(
            id: "maximum-order",
            cwd: "/tmp/existing",
            sortOrder: .greatestFiniteMagnitude,
            lifecycle: .init(
                terminal: .interrupted(.previousProcessExit),
                startedAt: Date(timeIntervalSince1970: 1)
            ),
            output: .init(summary: "existing")
        )
        let history = ReviewHistoryPersistenceProbe(records: [existing])
        let backend = FakeCodexReviewBackend()
        let store = makeStore(history: history, backend: backend)
        await store.loadReviewHistoryIfNeeded()

        await #expect(throws: ReviewHistoryRecordError.self) {
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/new", target: .uncommittedChanges),
                waitTimeout: .zero
            )
        }

        #expect(await history.startedRecords().isEmpty)
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        } == false)
    }

    @Test func sessionCloseDuringStartWriteDurablyInterruptsWithoutDispatch() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            startedWriteEntered: entered,
            startedWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let start = Task { @MainActor in
            do {
                return Result<CodexReviewAPI.Job.Snapshot, any Error>.success(try await store.startReview(
                    sessionID: "session-1",
                    request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
                ))
            } catch {
                return Result<CodexReviewAPI.Job.Snapshot, any Error>.failure(error)
            }
        }
        let close: ReviewStoreSessionCloseReceipt
        do {
            try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
            close = try #require(await store.beginCloseSession("session-1"))
        } catch {
            start.cancel()
            let cleanup = await store.beginCloseSession("session-1")
            await release.open()
            await cleanup?.waitUntilClosed()
            _ = await start.value
            throw error
        }

        await release.open()
        await close.waitUntilClosed()
        #expect(await start.value.isFailure)
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        } == false)
        let terminal = try #require(await history.terminalRecords().first)
        guard case .interrupted(.requested(let cancellation)) = terminal.terminal else {
            Issue.record("Expected requested interruption")
            return
        }
        #expect(cancellation.source == .sessionClosed)
        #expect(store.job(id: "job-1")?.origin == .restoredHistory)
    }

    @Test func runtimeStopDuringStartWriteJoinsDurableInterruption() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            startedWriteEntered: entered,
            startedWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        await store.start()
        let start = Task { @MainActor in
            try? await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        var stop: Task<Void, Never>?
        do {
            try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
            stop = Task { @MainActor in await store.stop() }
            try #require(await waitForHistoryTestCondition {
                store.historyStartReceipts["job-1"]?.cancellation != nil
            })
        } catch {
            start.cancel()
            let cleanup = stop ?? Task { @MainActor in await store.stop() }
            await release.open()
            await cleanup.value
            _ = await start.value
            throw error
        }

        await release.open()
        await stop?.value
        _ = await start.value
        #expect(store.serverState == .stopped)
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        } == false)
        #expect(await history.terminalRecords().count == 1)
    }

    @Test func modelChangeDuringStartWriteDispatchesCapturedModel() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            startedWriteEntered: entered,
            startedWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let start = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
                waitTimeout: .zero
            )
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
        let startReceipt = try #require(store.historyStartReceipts["job-1"])
        let capturedModel = startReceipt.started.model
        await store.updateSettingsModel("changed-model")
        await release.open()
        let running = try await start.value
        await backend.waitForStartReview()

        let dispatchedRequests = await backend.recordedCommands().compactMap { command in
            if case .startReview(let request) = command {
                return request
            }
            return nil
        }
        #expect(dispatchedRequests.map(\.model) == [capturedModel])

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        _ = try await store.awaitReview(
            sessionID: "session-1",
            jobID: running.jobID
        )
    }

    @Test func startWriteFailureRejectsWithoutPublishingOrDispatching() async {
        let history = ReviewHistoryPersistenceProbe(startedWriteFailure: "disk full")
        let backend = FakeCodexReviewBackend()
        let store = makeStore(history: history, backend: backend)

        await #expect(throws: CodexReviewAPI.Error.self) {
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }

        #expect(store.jobs.isEmpty)
        #expect(store.workspaces.isEmpty)
        #expect(store.historyAvailability == .failed("disk full"))
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        } == false)

        await #expect(throws: CodexReviewAPI.Error.self) {
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        #expect(await history.startedRecords().count == 0)
    }

    @Test func unrelatedReorderAndDeleteDuringStartWriteDoNotCancelDispatch() async throws {
        let first = try historyRecord(
            id: "old-1",
            cwd: "/tmp/old-1",
            workspaceSortOrder: 0,
            sortOrder: 0,
            lifecycle: .init(
                terminal: .failed(message: "old"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "old")
        )
        let second = try historyRecord(
            id: "old-2",
            cwd: "/tmp/old-2",
            workspaceSortOrder: 1,
            sortOrder: 1,
            lifecycle: .init(
                terminal: .failed(message: "old"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "old")
        )
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            records: [first, second],
            startedWriteEntered: entered,
            startedWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        await store.loadReviewHistoryIfNeeded()
        let start = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/new", target: .uncommittedChanges),
                waitTimeout: .zero
            )
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
        let reorder = Task { @MainActor in
            await store.reorderWorkspaces(cwds: [first.cwd], toIndex: 0)
        }
        let deletion = Task { @MainActor in
            await store.deleteReviewHistory(withIDs: [second.id])
        }

        await release.open()
        let running = try await start.value
        _ = await reorder.value
        await deletion.value
        await backend.waitForStartReview()
        #expect(await backend.recordedCommands().contains {
            if case .startReview = $0 { true } else { false }
        })

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        _ = try await store.awaitReview(
            sessionID: "session-1",
            jobID: running.jobID
        )
    }

    @Test func terminalWriteSanitizesPartialOutputAndBlocksWorkerFinalization() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: entered,
            terminalWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )

        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        await backend.waitForStartReview()
        await backend.yield(.logEntry(kind: .agentMessage, text: "partial assistant output"))
        await backend.yield(.failed("review failed"))
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")

        let terminal = try #require(await history.terminalRecords().first)
        #expect(terminal.terminal == .failed(message: "review failed"))
        #expect(terminal.summary == "review failed")
        #expect(terminal.canonicalReview == nil)
        #expect(terminal.parsedResult == nil)
        #expect(store.reviewWorkerTasks["job-1"] != nil)

        await release.open()
        let result = try await review.value
        #expect(result.core.lifecycle.status == .failed)
        try #require(await waitForHistoryTestCondition {
            store.reviewWorkerTasks["job-1"] == nil
        })
    }

    @Test func terminalFailureKeepsRealResultAndBlocksLaterStarts() async throws {
        let history = ReviewHistoryPersistenceProbe(terminalWriteFailure: "write failed")
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )

        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        await backend.waitForStartReview()
        await backend.yield(.completedReview(summary: "Done", text: "No findings."))

        let result = try await review.value
        #expect(result.core.lifecycle.status == .succeeded)
        #expect(result.core.reviewText == "No findings.")
        #expect(store.historyAvailability == .failed("write failed"))
        await #expect(throws: CodexReviewAPI.Error.self) {
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
    }

    @Test func cancelResponseWaitsForTerminalHistoryReceipt() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let completion = HistoryTestCompletion()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: entered,
            terminalWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()

        let cancel = Task { @MainActor in
            let result = try await store.cancelReview(
                jobID: running.jobID,
                sessionID: "session-1",
                cancellation: .mcpClient(message: "Stop")
            )
            await completion.complete()
            return result
        }
        try await backend.waitForInterruptReview(timeout: .seconds(2))
        await backend.yield(.cancelled("Stop"))
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")

        #expect(await completion.isComplete() == false)
        await release.open()
        #expect(try await cancel.value.cancelled)
        #expect(await completion.isComplete())
    }

    @Test func earlyRepliesWithholdTerminalCancellationUntilHistoryIsSaved() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: entered,
            terminalWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(history: history, backend: backend, idGenerator: .init(next: { "job-1" }))
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        let (signal, requestSnapshot) = AsyncStream<Void>.makeStream()
        let received = AsyncGate()
        let request = Task { @MainActor in
            let cancel = try await store.cancelReview(
                jobID: running.jobID, sessionID: "session-1", cancellation: .mcpClient(message: "Stop"),
                waitTimeout: .seconds(30), endWait: signal
            )
            store.storeWorkRegistry.closeReviewAdmission()
            defer { store.storeWorkRegistry.openReviewAdmission() }
            let pending = try await store.awaitReview(
                sessionID: "session-1", jobID: running.jobID, timeout: .zero, endWait: AsyncStream { _ in }
            )
            await received.open()
            return (cancel, pending)
        }
        do {
            try await backend.waitForInterruptReview(timeout: .seconds(2))
            await backend.yield(.cancelled("Stop"))
            try await entered.wait(timeout: .seconds(2), operation: "history write")
            let read = try store.readReview(sessionID: "session-1", jobID: running.jobID)
            #expect(read.job.core.lifecycle.status == .running)
            #expect(!read.job.cancellable)
            #expect(store.listReviews(sessionID: "session-1", statuses: [.running]).items == [read.job])
            #expect(store.listReviews(sessionID: "session-1", statuses: [.cancelled]).items.isEmpty)
            #expect(try store.readReview(jobID: running.jobID).job.core.lifecycle.status == .cancelled)
            requestSnapshot.finish()
            try await received.wait(timeout: .seconds(2), operation: "nonterminal responses")
        } catch {
            await release.open()
            request.cancel()
            throw error
        }
        await release.open()
        let (cancel, pending) = try await request.value
        #expect(!cancel.cancelled)
        #expect(!cancel.core.isTerminal)
        #expect(!pending.core.isTerminal)
        let final = try await store.awaitReview(sessionID: "session-1", jobID: running.jobID)
        #expect(final.core.lifecycle.status == .cancelled)
    }

    @Test func awaitReviewWaitsForTerminalHistoryReceipt() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let completion = HistoryTestCompletion()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: entered,
            terminalWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        let awaiting = Task { @MainActor in
            let result = try await store.awaitReview(
                sessionID: "session-1",
                jobID: running.jobID
            )
            await completion.complete()
            return result
        }

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
        #expect(await completion.isComplete() == false)

        await release.open()
        #expect(try await awaiting.value.core.lifecycle.status == .succeeded)
        #expect(await completion.isComplete())
    }

    @Test func boundedAwaitKeepsTerminalResultBehindHistoryReceipt() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let completion = HistoryTestCompletion()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: entered,
            terminalWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")

        let awaiting = Task { @MainActor in
            let result = try await store.awaitReview(
                sessionID: "session-1",
                jobID: running.jobID,
                timeout: .zero
            )
            await completion.complete()
            return result
        }
        try #require(await waitForHistoryTestCondition {
            store.reviewTerminalWaiters[running.jobID]?.count == 1
        })
        let timeoutTask = try #require(
            store.reviewTerminalWaiters[running.jobID]?.first?.timeoutTask
        )
        await timeoutTask.value

        #expect(await completion.isComplete() == false)
        #expect(store.reviewTerminalWaiters[running.jobID]?.count == 1)
        await release.open()
        #expect(try await awaiting.value.core.lifecycle.status == .succeeded)
        #expect(await completion.isComplete())
    }

    @Test(arguments: [false, true])
    func startReturnsTerminalAfterHistoryReceiptWhileCleanupContinues(hasWaitTimeout: Bool) async throws {
        let terminalWriteEntered = AsyncGate()
        let terminalWriteRelease = AsyncGate()
        let cleanupRelease = AsyncGate()
        let completion = HistoryTestCompletion()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: terminalWriteEntered,
            terminalWriteRelease: terminalWriteRelease
        )
        let backend = FakeCodexReviewBackend()
        await backend.holdCleanupReview(with: cleanupRelease)
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let starting = Task { @MainActor in
            let request = CodexReviewAPI.Start.Request(cwd: "/tmp/project", target: .uncommittedChanges)
            let result: CodexReviewAPI.Job.Snapshot
            if hasWaitTimeout {
                result = try await store.startReview(
                    sessionID: "session-1", request: request, waitTimeout: .seconds(30)
                )
            } else {
                result = try await store.startReview(sessionID: "session-1", request: request)
            }
            await completion.complete()
            return result
        }
        await backend.waitForStartReview()

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        try await terminalWriteEntered.wait(
            timeout: .seconds(2),
            operation: "start terminal history write"
        )
        await backend.waitForCleanupReview()
        #expect(await completion.isComplete() == false)
        #expect(store.reviewWorkerTasks["job-1"] != nil)

        await terminalWriteRelease.open()
        do {
            try #require(await waitForHistoryTestCondition {
                await completion.isComplete()
            })
        } catch {
            await cleanupRelease.open()
            _ = try? await starting.value
            throw error
        }
        #expect(try await starting.value.core.lifecycle.status == .succeeded)
        #expect(store.historyResultLeaseIDs["job-1"] == nil)
        #expect(store.reviewWorkerTasks["job-1"] != nil)

        await cleanupRelease.open()
        try #require(await waitForHistoryTestCondition {
            store.reviewWorkerTasks["job-1"] == nil
        })
    }

    @Test func cancelledAwaitReturnsTerminalAfterHistoryFinalityWhileCleanupContinues() async throws {
        let terminalWriteEntered = AsyncGate()
        let terminalWriteRelease = AsyncGate()
        let cleanupRelease = AsyncGate()
        let completion = HistoryTestCompletion()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: terminalWriteEntered,
            terminalWriteRelease: terminalWriteRelease
        )
        let backend = FakeCodexReviewBackend()
        await backend.holdCleanupReview(with: cleanupRelease)
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()

        let awaiting = Task { @MainActor in
            let result = try await store.awaitReview(
                sessionID: "session-1",
                jobID: running.jobID,
                timeout: .seconds(30)
            )
            await completion.complete()
            return result
        }
        try #require(await waitForHistoryTestCondition {
            store.reviewTerminalWaiters[running.jobID]?.count == 1
        })
        let timeoutTask = try #require(
            store.reviewTerminalWaiters[running.jobID]?.first?.timeoutTask
        )

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        try await terminalWriteEntered.wait(
            timeout: .seconds(2),
            operation: "cancelled terminal history write"
        )
        await backend.waitForCleanupReview()
        awaiting.cancel()
        try #require(await waitForHistoryTestCondition {
            timeoutTask.isCancelled
        })

        await terminalWriteRelease.open()
        try #require(await waitForHistoryTestCondition {
            store.persistedTerminalReviewIDs.contains(running.jobID)
        })
        try #require(await waitForHistoryTestCondition {
            await completion.isComplete()
        })
        #expect(try await awaiting.value.core.lifecycle.status == .succeeded)
        #expect(store.reviewTerminalWaiters[running.jobID] == nil)
        #expect(store.historyResultLeaseIDs[running.jobID] == nil)
        #expect(store.reviewWorkerTasks[running.jobID] != nil)

        await cleanupRelease.open()
        try #require(await waitForHistoryTestCondition {
            store.reviewWorkerTasks[running.jobID] == nil
        })
    }

    @Test func cancelledAwaitStillReturnsANonterminalSnapshot() async throws {
        let history = ReviewHistoryPersistenceProbe()
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()

        let awaiting = Task { @MainActor in
            try await store.awaitReview(
                sessionID: "session-1",
                jobID: running.jobID,
                timeout: .seconds(30)
            )
        }
        try #require(await waitForHistoryTestCondition {
            store.reviewTerminalWaiters[running.jobID]?.count == 1
        })
        let timeoutTask = try #require(
            store.reviewTerminalWaiters[running.jobID]?.first?.timeoutTask
        )

        awaiting.cancel()
        let cancelledSnapshot = try await awaiting.value
        #expect(timeoutTask.isCancelled)
        #expect(cancelledSnapshot.core.lifecycle.status == .running)
        #expect(store.reviewTerminalWaiters[running.jobID] == nil)

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        _ = try await store.awaitReview(
            sessionID: "session-1",
            jobID: running.jobID
        )
    }

    @Test func runtimeDetachWaitsForTerminalHistoryReceipt() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            terminalWriteEntered: entered,
            terminalWriteRelease: release
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")

        let detach = Task { @MainActor in
            await store.cancelAndDetachReviewWorkersForRuntimeStop(
                jobIDs: [running.jobID],
                reason: .system(message: "Runtime stopped")
            )
        }
        await Task.yield()
        #expect(store.reviewWorkerTasks[running.jobID] != nil)

        await release.open()
        await detach.value
        #expect(store.reviewWorkerTasks[running.jobID] == nil)
    }

    @Test func retentionResultReconcilesStoreMembership() async throws {
        let old = try historyRecord(
            id: "old-review",
            cwd: "/tmp/project",
            lifecycle: .init(
                terminal: .completed,
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(
                summary: "Old",
                hasFinalReview: true,
                lastAgentMessage: "Old result",
                reviewResult: .parse(finalReviewText: "Old result")
            )
        )
        let history = ReviewHistoryPersistenceProbe(
            records: [old],
            terminalMutation: .init(removedReviewIDs: [old.id])
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "new-review" })
        )

        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        await backend.waitForStartReview()
        await backend.yield(.completedReview(summary: "New", text: "New result"))
        _ = try await review.value

        #expect(store.job(id: old.id) == nil)
        #expect(store.job(id: "new-review") != nil)
        #expect(store.jobs.count == 1)
    }

    @Test func retentionDefersLiveTerminalRemovalUntilWorkerFinishesAfterAwaitResponse() async throws {
        let cleanupRelease = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            terminalMutations: [
                .init(),
                .init(removedReviewIDs: ["job-1"]),
            ]
        )
        let backend = FakeCodexReviewBackend()
        await backend.holdCleanupReview(with: cleanupRelease)
        let ids = SequentialHistoryTestIDs(["job-1", "job-2"])
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { ids.next() })
        )

        let first = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/first", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        try #require(await waitForHistoryTestCondition { store.reviewAttemptOwnerships[first.jobID]?.run != nil })
        let firstRun = try #require(store.reviewAttemptOwnerships[first.jobID]?.run)
        await backend.yield(
            .completedReview(summary: "First", text: "First result"),
            for: firstRun
        )
        try #require(await waitForHistoryTestCondition {
            store.persistedTerminalReviewIDs.contains(first.jobID)
        })

        let firstAwaitCompletion = HistoryTestCompletion()
        let firstAwait = Task { @MainActor in
            let result = try await store.awaitReview(
                sessionID: "session-1",
                jobID: first.jobID
            )
            await firstAwaitCompletion.complete()
            return result
        }
        try #require(await waitForHistoryTestCondition {
            await firstAwaitCompletion.isComplete()
        })
        let firstResult = try await firstAwait.value
        #expect(firstResult.core.reviewText == "First result")
        #expect(store.reviewWorkerTasks[first.jobID] != nil)

        let secondRun = CodexReviewBackendModel.Review.Run(
            attemptID: "attempt-2",
            threadID: "thread-2",
            turnID: "turn-2",
            reviewThreadID: "review-thread-2"
        )
        await backend.setNextRun(secondRun)
        let second = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/second", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        try #require(await waitForHistoryTestCondition {
            store.reviewAttemptOwnerships[second.jobID]?.run == secondRun
        })
        await backend.yield(
            .completedReview(summary: "Second", text: "Second result"),
            for: secondRun
        )
        try #require(await waitForHistoryTestCondition {
            store.deferredHistoryRemovalIDs.contains(first.jobID)
        })

        #expect(try store.readReview(jobID: first.jobID).job.core.reviewText == "First result")
        #expect(store.job(id: first.jobID) != nil)
        #expect(await firstAwaitCompletion.isComplete())

        await cleanupRelease.open()
        try #require(await waitForHistoryTestCondition {
            store.job(id: first.jobID) == nil
        })
        _ = try await store.awaitReview(
            sessionID: "session-1",
            jobID: second.jobID
        )
    }

    @Test func retentionDefersLiveTerminalRemovalWhileResultLeaseExists() async throws {
        let history = ReviewHistoryPersistenceProbe(
            terminalMutations: [
                .init(),
                .init(removedReviewIDs: ["job-1"]),
            ]
        )
        let backend = FakeCodexReviewBackend()
        let ids = SequentialHistoryTestIDs(["job-1", "job-2"])
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { ids.next() })
        )

        let first = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/first", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        try #require(await waitForHistoryTestCondition { store.reviewAttemptOwnerships[first.jobID]?.run != nil })
        let firstRun = try #require(store.reviewAttemptOwnerships[first.jobID]?.run)
        await backend.yield(
            .completedReview(summary: "First", text: "First result"),
            for: firstRun
        )
        _ = try await store.awaitReview(sessionID: "session-1", jobID: first.jobID)
        try #require(await waitForHistoryTestCondition {
            store.reviewWorkerTasks[first.jobID] == nil
        })
        let resultLease = store.acquireHistoryResultLease(jobID: first.jobID)

        let secondRun = CodexReviewBackendModel.Review.Run(
            attemptID: "attempt-2",
            threadID: "thread-2",
            turnID: "turn-2",
            reviewThreadID: "review-thread-2"
        )
        await backend.setNextRun(secondRun)
        let second = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/second", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        try #require(await waitForHistoryTestCondition {
            store.reviewAttemptOwnerships[second.jobID]?.run == secondRun
        })
        await backend.yield(
            .completedReview(summary: "Second", text: "Second result"),
            for: secondRun
        )
        try #require(await waitForHistoryTestCondition {
            store.deferredHistoryRemovalIDs.contains(first.jobID)
        })

        #expect(store.reviewWorkerTasks[first.jobID] == nil)
        #expect(store.historyResultLeaseIDs[first.jobID] == [resultLease.id])
        #expect(try store.readReview(jobID: first.jobID).job.core.reviewText == "First result")

        store.releaseHistoryResultLease(resultLease)
        #expect(store.job(id: first.jobID) == nil)
        _ = try await store.awaitReview(sessionID: "session-1", jobID: second.jobID)
    }

    @Test func selectedDeleteRemovesExactTerminalSetInOneHistoryMutation() async throws {
        let selectedFirst = try historyRecord(
            id: "selected-first",
            cwd: "/tmp/selected",
            sortOrder: 0,
            lifecycle: .init(
                terminal: .failed(message: "failed"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "failed")
        )
        let selectedSecond = try historyRecord(
            id: "selected-second",
            cwd: "/tmp/selected",
            sortOrder: 1,
            lifecycle: .init(
                terminal: .failed(message: "failed"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "failed")
        )
        let retained = try historyRecord(
            id: "retained",
            cwd: "/tmp/retained",
            sortOrder: 2,
            lifecycle: .init(
                terminal: .completed,
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(
                summary: "done",
                hasFinalReview: true,
                lastAgentMessage: "No findings.",
                reviewResult: .parse(finalReviewText: "No findings.")
            )
        )
        let history = ReviewHistoryPersistenceProbe(records: [
            selectedFirst,
            selectedSecond,
            retained,
        ])
        let store = makeStore(history: history)
        await store.loadReviewHistoryIfNeeded()
        let selectedIDs: Set<String> = [selectedFirst.id, selectedSecond.id]

        #expect(store.canDeleteReviewHistory(withIDs: selectedIDs))
        #expect(store.canDeleteReviewHistory(withIDs: []) == false)

        await store.deleteReviewHistory(withIDs: selectedIDs)

        #expect(store.job(id: selectedFirst.id) == nil)
        #expect(store.job(id: selectedSecond.id) == nil)
        #expect(store.job(id: retained.id) != nil)
        #expect(await history.mutationOperations() == ["delete"])
        #expect(await history.durableTerminalIDs() == [retained.id])
    }

    @Test func selectedDeleteRejectsMixedTerminalAndActiveIDsAsOneNoOp() async throws {
        let terminal = try historyRecord(
            id: "terminal",
            cwd: "/tmp/terminal",
            lifecycle: .init(
                terminal: .failed(message: "failed"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "failed")
        )
        let history = ReviewHistoryPersistenceProbe(records: [terminal])
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "active" })
        )
        await store.loadReviewHistoryIfNeeded()
        let active = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/active", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        let selectedIDs: Set<String> = [terminal.id, active.jobID]

        #expect(store.canDeleteReviewHistory(withIDs: selectedIDs) == false)
        await store.deleteReviewHistory(withIDs: selectedIDs)

        #expect(store.job(id: terminal.id) != nil)
        #expect(store.job(id: active.jobID)?.isTerminal == false)
        #expect(await history.mutationOperations() == ["started"])

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        _ = try await store.awaitReview(sessionID: "session-1", jobID: active.jobID)
    }

    @Test func deleteAllRemovesTerminalHistoryButPreservesActiveLiveReview() async throws {
        let restored = try historyRecord(
            id: "old-review",
            cwd: "/tmp/old",
            lifecycle: .init(
                terminal: .failed(message: "failed"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "failed")
        )
        let history = ReviewHistoryPersistenceProbe(records: [restored])
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "live-review" })
        )
        await store.loadReviewHistoryIfNeeded()

        let running = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/live", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        await store.deleteAllReviewHistory()

        #expect(store.job(id: restored.id) == nil)
        #expect(store.job(id: running.jobID)?.isTerminal == false)
        #expect(await history.deleteAllCallCount() == 1)

        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        _ = try await store.awaitReview(
            sessionID: "session-1",
            jobID: running.jobID
        )
    }

    @Test func shutdownSavesOrderingAndClosesPersistenceExactlyOnce() async throws {
        let record = try historyRecord(
            id: "old-review",
            cwd: "/tmp/project",
            workspaceSortOrder: 3,
            sortOrder: 5,
            lifecycle: .init(
                terminal: .failed(message: "failed"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "failed")
        )
        let history = ReviewHistoryPersistenceProbe(records: [record])
        let store = makeStore(history: history)
        await store.loadReviewHistoryIfNeeded()

        await store.shutdown()
        await store.shutdown()

        #expect(store.historyAvailability == .closed)
        #expect(await history.orderings().count == 1)
        #expect(await history.closeCallCount() == 1)
    }

    @Test func shutdownSealsReviewAdmissionBeforeWaitingForHistoryLoad() async throws {
        let loadEntered = AsyncGate()
        let loadRelease = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            loadEntered: loadEntered,
            loadRelease: loadRelease
        )
        let store = makeStore(history: history)

        let load = Task { @MainActor in
            await store.loadReviewHistoryIfNeeded()
        }
        try await loadEntered.wait(
            timeout: .seconds(2),
            operation: "history load before shutdown"
        )
        let shutdown = Task { @MainActor in
            await store.shutdown()
        }
        try #require(await waitForHistoryTestCondition {
            store.applicationShutdownRequested
        })

        store.storeWorkRegistry.openReviewAdmission()
        #expect(store.storeWorkRegistry.register(.reviewMutation("late start")) == nil)

        await loadRelease.open()
        await load.value
        await shutdown.value
    }

    @Test func shutdownAbandonsDurableInvalidatedReviewWork() async throws {
        let startGate = AsyncGate()
        let history = ReviewHistoryPersistenceProbe()
        let backend = FakeCodexReviewBackend()
        await backend.holdStartReviewIgnoringCancellation(with: startGate)
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "job-1" })
        )
        await store.start()

        let reviewCompletion = HistoryTestCompletion()
        let review = Task { @MainActor in
            let result = try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
                waitTimeout: .seconds(30)
            )
            await reviewCompletion.complete()
            return result
        }
        try await backend.waitForStartReview(timeout: .seconds(2))

        let shutdownCompletion = HistoryTestCompletion()
        let shutdown = Task { @MainActor in
            await store.shutdown()
            await shutdownCompletion.complete()
        }
        let completedBeforeWorkerReleased = await waitForHistoryTestCondition(
            timeout: .seconds(1)
        ) {
            await shutdownCompletion.isComplete()
        }

        #expect(completedBeforeWorkerReleased)
        #expect(await reviewCompletion.isComplete() == false)
        #expect(store.historyAvailability == .closed)
        #expect(store.reviewWorkerTasks["job-1"] == nil)
        #expect(store.runtimeStopDetachedReviewWorkerTasks["job-1"] != nil)
        #expect(await history.closeCallCount() == 1)
        #expect(await history.terminalRecords().count == 1)
        #expect(await history.mutationOperations() == ["started", "terminal", "ordering"])

        await startGate.open()
        try await backend.waitForInterruptReview(timeout: .seconds(2))
        await backend.yield(.cancelled("Review runtime stopped."))
        await shutdown.value
        let result = try await review.value

        #expect(result.core.lifecycle.status == .cancelled)
        #expect(store.runtimeStopDetachedReviewWorkerTasks["job-1"] == nil)
        #expect(await history.closeCallCount() == 1)
        #expect(await history.terminalRecords().count == 1)
        #expect(await history.mutationOperations() == ["started", "terminal", "ordering"])
    }

    @Test func workspaceReorderPersistsBeforeApplyingMemoryOrder() async throws {
        let first = try historyRecord(
            id: "first",
            cwd: "/tmp/first",
            workspaceSortOrder: 0,
            sortOrder: 0,
            lifecycle: .init(
                terminal: .interrupted(.previousProcessExit),
                startedAt: Date(timeIntervalSince1970: 1)
            ),
            output: .init(summary: "first")
        )
        let second = try historyRecord(
            id: "second",
            cwd: "/tmp/second",
            workspaceSortOrder: 1,
            sortOrder: 1,
            lifecycle: .init(
                terminal: .interrupted(.previousProcessExit),
                startedAt: Date(timeIntervalSince1970: 1)
            ),
            output: .init(summary: "second")
        )
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            records: [first, second],
            orderingWriteEntered: entered,
            orderingWriteRelease: release
        )
        let store = makeStore(history: history)
        await store.loadReviewHistoryIfNeeded()

        let reorder = Task { @MainActor in
            await store.reorderWorkspaces(
                cwds: [first.cwd],
                toIndex: 0
            )
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
        #expect(store.orderedWorkspaces.map(\.cwd) == [second.cwd, first.cwd])

        await release.open()
        _ = await reorder.value
        #expect(store.orderedWorkspaces.map(\.cwd) == [first.cwd, second.cwd])
        #expect(await history.orderings().count == 1)
    }

    @Test func jobReorderFailureKeepsMemoryOrderAndPublishesFailure() async throws {
        let first = try historyRecord(
            id: "first",
            cwd: "/tmp/project",
            sortOrder: 0,
            lifecycle: .init(
                terminal: .interrupted(.previousProcessExit),
                startedAt: Date(timeIntervalSince1970: 1)
            ),
            output: .init(summary: "first")
        )
        let second = try historyRecord(
            id: "second",
            cwd: "/tmp/project",
            sortOrder: 1,
            lifecycle: .init(
                terminal: .interrupted(.previousProcessExit),
                startedAt: Date(timeIntervalSince1970: 1)
            ),
            output: .init(summary: "second")
        )
        let history = ReviewHistoryPersistenceProbe(
            records: [first, second],
            orderingWriteFailure: "ordering failed"
        )
        let store = makeStore(history: history)
        await store.loadReviewHistoryIfNeeded()

        #expect(await store.reorderJob(
            id: first.id,
            inWorkspaces: [first.cwd],
            before: second.id
        ) == false)

        #expect(store.orderedJobs(inWorkspace: first.cwd).map(\.id) == [second.id, first.id])
        #expect(store.historyAvailability == .failed("ordering failed"))
    }

    @Test func jobReorderAcrossWorkspacesPersistsBeforeApplyingMemoryOrder() async throws {
        let firstCWD = "/tmp/project-primary"
        let secondCWD = "/tmp/project-worktree"
        let unrelatedCWD = "/tmp/unrelated-project"
        let records = try [
            historyRecord(
                id: "primary-first",
                cwd: firstCWD,
                workspaceSortOrder: 1,
                sortOrder: 5,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "primary first")
            ),
            historyRecord(
                id: "primary-second",
                cwd: firstCWD,
                workspaceSortOrder: 1,
                sortOrder: 3,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "primary second")
            ),
            historyRecord(
                id: "worktree-first",
                cwd: secondCWD,
                workspaceSortOrder: 0,
                sortOrder: 2,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "worktree first")
            ),
            historyRecord(
                id: "worktree-second",
                cwd: secondCWD,
                workspaceSortOrder: 0,
                sortOrder: 0,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "worktree second")
            ),
            historyRecord(
                id: "unrelated-first",
                cwd: unrelatedCWD,
                workspaceSortOrder: -1,
                sortOrder: 4,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "unrelated first")
            ),
            historyRecord(
                id: "unrelated-second",
                cwd: unrelatedCWD,
                workspaceSortOrder: -1,
                sortOrder: 1,
                lifecycle: .init(
                    terminal: .interrupted(.previousProcessExit),
                    startedAt: Date(timeIntervalSince1970: 1)
                ),
                output: .init(summary: "unrelated second")
            ),
        ]
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            records: records,
            orderingWriteEntered: entered,
            orderingWriteRelease: release
        )
        let store = makeStore(history: history)
        await store.loadReviewHistoryIfNeeded()
        let sectionCWDs: Set<String> = [firstCWD, secondCWD]

        let reorder = Task { @MainActor in
            await store.reorderJob(
                id: "primary-first",
                inWorkspaces: sectionCWDs,
                before: "worktree-second"
            )
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
        #expect(store.orderedJobs(inWorkspaces: sectionCWDs).map(\.id) == [
            "primary-first",
            "primary-second",
            "worktree-first",
            "worktree-second",
        ])

        await release.open()
        #expect(await reorder.value)
        #expect(store.orderedJobs(inWorkspaces: sectionCWDs).map(\.id) == [
            "primary-second",
            "worktree-first",
            "primary-first",
            "worktree-second",
        ])
        #expect(store.job(id: "primary-first")?.cwd == firstCWD)

        let ordering = try #require(await history.orderings().last)
        let persistedOrder = ordering.reviews.sorted { $0.sortOrder > $1.sortOrder }.map(\.id)
        #expect(persistedOrder == [
            "primary-second",
            "unrelated-first",
            "worktree-first",
            "primary-first",
            "unrelated-second",
            "worktree-second",
        ])
    }

    @Test func mutationLaneOrdersReorderTerminalPruneAndDeleteApply() async throws {
        let old = try historyRecord(
            id: "old-review",
            cwd: "/tmp/old",
            workspaceSortOrder: 0,
            lifecycle: .init(
                terminal: .failed(message: "old"),
                startedAt: Date(timeIntervalSince1970: 1),
                endedAt: Date(timeIntervalSince1970: 2)
            ),
            output: .init(summary: "old")
        )
        let orderingEntered = AsyncGate()
        let orderingRelease = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            records: [old],
            orderingWriteEntered: orderingEntered,
            orderingWriteRelease: orderingRelease,
            terminalMutation: .init(removedReviewIDs: [old.id])
        )
        let backend = FakeCodexReviewBackend()
        let store = makeStore(
            history: history,
            backend: backend,
            idGenerator: .init(next: { "live-review" })
        )
        await store.loadReviewHistoryIfNeeded()
        let live = try await store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/live", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()

        let reorder = Task { @MainActor in
            await store.reorderWorkspaces(cwds: [old.cwd], toIndex: 0)
        }
        try await orderingEntered.wait(timeout: .seconds(2), operation: "history ordering write")
        await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        try #require(await waitForHistoryTestCondition {
            store.historyTerminalReceipts[live.jobID] != nil
        })
        let deletion = Task { @MainActor in
            await store.deleteReviewHistory(withIDs: [old.id])
        }

        await orderingRelease.open()
        _ = await reorder.value
        _ = try await store.awaitReview(sessionID: "session-1", jobID: live.jobID)
        await deletion.value

        let operations = await history.mutationOperations().filter {
            $0 != "started"
        }
        #expect(operations == ["ordering", "terminal"])
        #expect(store.jobs.map(\.id) == [live.jobID])
        #expect(await history.durableTerminalIDs() == Set([live.jobID]))
    }

    @Test func cancelledLaunchDoesNotStartRuntimeAfterHistoryLoadResumes() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let history = ReviewHistoryPersistenceProbe(
            loadEntered: entered,
            loadRelease: release
        )
        let backend = TestingCodexReviewStoreBackend(
            reviewBackend: FakeCodexReviewBackend()
        )
        let store = CodexReviewStore.makeTestingStore(
            backend: backend,
            historyPersistence: history
        )

        let launch = Task { @MainActor in
            await store.start(forceRestartIfNeeded: true)
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")
        launch.cancel()
        await release.open()
        await launch.value

        #expect(store.serverState == .stopped)
        #expect(backend.isActive == false)
        await store.shutdown()
    }

    @Test func shutdownIsTerminalAndConcurrentRestartCannotAcquireRuntime() async {
        let history = ReviewHistoryPersistenceProbe()
        let backend = TestingCodexReviewStoreBackend(
            reviewBackend: FakeCodexReviewBackend()
        )
        let store = CodexReviewStore.makeTestingStore(
            backend: backend,
            historyPersistence: history
        )
        await store.start()
        let initialHandle = backend.lastPreparedRuntimeHandle

        let shutdown = Task { @MainActor in await store.shutdown() }
        while store.applicationShutdownRequested == false {
            await Task.yield()
        }
        await store.restart()
        await shutdown.value
        await store.start(forceRestartIfNeeded: true)

        #expect(store.serverState == .stopped)
        #expect(backend.lastPreparedRuntimeHandle === initialHandle)
        #expect(await history.closeCallCount() == 1)
    }

    @Test func startAfterShutdownDoesNotLoadClosedPersistence() async {
        let history = ReviewHistoryPersistenceProbe()
        let store = makeStore(history: history)

        await store.shutdown()
        await store.start(forceRestartIfNeeded: true)

        #expect(await history.loadCallCount() == 0)
        #expect(await history.closeCallCount() == 1)
        #expect(store.serverState == .stopped)
    }

    @Test func suspendedMutationDoesNotRetainCoordinatorAndDeinitCancelsTask() async throws {
        let entered = AsyncGate()
        let release = AsyncGate()
        let cancellation = HistoryTestCompletion()
        var coordinator: ReviewHistoryMutationCoordinator? = .init()
        weak let weakCoordinator = coordinator
        guard let receipt = coordinator?.enqueue(
            intent: (),
            prepare: { $0 },
            operation: { _ in
                await entered.open()
                await release.wait()
                if Task.isCancelled {
                    await cancellation.complete()
                }
            },
            apply: { _, _ in }
        ) else {
            Issue.record("Expected mutation receipt")
            return
        }
        try await entered.wait(timeout: .seconds(2), operation: "history persistence operation")

        coordinator = nil

        #expect(weakCoordinator == nil)
        try #require(await waitForHistoryTestCondition {
            await cancellation.isComplete()
        })
        _ = await receipt.wait()
    }

    private func makeStore(
        history: ReviewHistoryPersistenceProbe,
        backend: FakeCodexReviewBackend = FakeCodexReviewBackend(),
        idGenerator: CodexReviewIDGenerator = .init()
    ) -> CodexReviewStore {
        CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: idGenerator,
            historyPersistence: history
        )
    }

    private func historyRecord(
        id: String,
        cwd: String,
        workspaceMetadata: ReviewWorkspaceMetadata? = nil,
        workspaceSortOrder: Double = 0,
        sortOrder: Double = 0,
        target: CodexReviewAPI.Target = .uncommittedChanges,
        lifecycle: ReviewJobCore.Lifecycle,
        output: ReviewJobCore.Output
    ) throws -> RestoredReviewRecord {
        guard let terminal = lifecycle.terminal,
              let startedAt = lifecycle.startedAt
        else {
            throw ReviewHistoryRecordError("History test fixture requires a terminal and start time.")
        }
        let started = try AcceptedReviewRecord(
            id: id,
            cwd: cwd,
            workspaceMetadata: workspaceMetadata,
            workspaceSortOrder: workspaceSortOrder,
            sortOrder: sortOrder,
            target: target,
            model: "gpt-5",
            acceptedAt: startedAt,
            startedAt: startedAt
        )
        let completed = terminal == .completed
        let terminalRecord = try TerminalReviewRecord(
            id: id,
            model: "gpt-5",
            terminal: terminal,
            endedAt: lifecycle.endedAt,
            summary: output.summary,
            canonicalReview: completed ? output.lastAgentMessage : nil,
            parsedResult: completed ? output.reviewResult.map(PersistedParsedReviewResult.init) : nil
        )
        return try RestoredReviewRecord(started: started, terminal: terminalRecord)
    }
}

private struct ReviewHistoryPersistenceProbeError: LocalizedError, Sendable {
    let message: String

    var errorDescription: String? {
        message
    }
}

private actor HistoryTestCompletion {
    private var completed = false

    func complete() { completed = true }
    func isComplete() -> Bool { completed }
}

@MainActor
private func waitForHistoryTestCondition(
    timeout: Duration = .seconds(2),
    condition: () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while await condition() == false {
        if clock.now >= deadline { return false }
        await Task.yield()
    }
    return true
}

private final class SequentialHistoryTestIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String]

    init(_ ids: [String]) {
        self.ids = ids
    }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return ids.removeFirst()
    }
}

private extension RestoredReviewRecord {
    var id: String { started.id }
    var cwd: String { started.cwd }
}

private extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

private actor ReviewHistoryPersistenceProbe: ReviewHistoryPersistence {
    private var records: [RestoredReviewRecord]
    private let loadEntered: AsyncGate?
    private let loadRelease: AsyncGate?
    private let startedWriteEntered: AsyncGate?
    private let startedWriteRelease: AsyncGate?
    private let terminalWriteEntered: AsyncGate?
    private let terminalWriteRelease: AsyncGate?
    private let orderingWriteEntered: AsyncGate?
    private let orderingWriteRelease: AsyncGate?
    private let loadFailure: String?
    private let startedWriteFailure: String?
    private let executionWriteFailure: String?
    private let terminalWriteFailure: String?
    private let orderingWriteFailure: String?
    private var terminalMutations: [ReviewHistoryMutationResult]
    private var loadCalls = 0
    private var started: [AcceptedReviewRecord] = []
    private var terminals: [TerminalReviewRecord] = []
    private var savedOrderings: [ReviewHistoryOrdering] = []
    private var mutationOperationLog: [String] = []
    private var deleteAllCalls = 0
    private var closeCalls = 0

    init(
        records: [RestoredReviewRecord] = [],
        loadEntered: AsyncGate? = nil,
        loadRelease: AsyncGate? = nil,
        startedWriteEntered: AsyncGate? = nil,
        startedWriteRelease: AsyncGate? = nil,
        terminalWriteEntered: AsyncGate? = nil,
        terminalWriteRelease: AsyncGate? = nil,
        orderingWriteEntered: AsyncGate? = nil,
        orderingWriteRelease: AsyncGate? = nil,
        loadFailure: String? = nil,
        startedWriteFailure: String? = nil,
        executionWriteFailure: String? = nil,
        terminalWriteFailure: String? = nil,
        orderingWriteFailure: String? = nil,
        terminalMutation: ReviewHistoryMutationResult = .init(),
        terminalMutations: [ReviewHistoryMutationResult]? = nil
    ) {
        self.records = records
        self.loadEntered = loadEntered
        self.loadRelease = loadRelease
        self.startedWriteEntered = startedWriteEntered
        self.startedWriteRelease = startedWriteRelease
        self.terminalWriteEntered = terminalWriteEntered
        self.terminalWriteRelease = terminalWriteRelease
        self.orderingWriteEntered = orderingWriteEntered
        self.orderingWriteRelease = orderingWriteRelease
        self.loadFailure = loadFailure
        self.startedWriteFailure = startedWriteFailure
        self.executionWriteFailure = executionWriteFailure
        self.terminalWriteFailure = terminalWriteFailure
        self.orderingWriteFailure = orderingWriteFailure
        self.terminalMutations = terminalMutations ?? [terminalMutation]
    }

    func load(
        retentionPolicy _: ReviewHistoryRetentionPolicy
    ) async throws -> [RestoredReviewRecord] {
        loadCalls += 1
        await loadEntered?.open()
        await loadRelease?.waitIgnoringCancellation()
        if let loadFailure {
            throw ReviewHistoryPersistenceProbeError(message: loadFailure)
        }
        return records
    }

    func recordAccepted(_ record: AcceptedReviewRecord) async throws {
        await startedWriteEntered?.open()
        await startedWriteRelease?.waitIgnoringCancellation()
        if let startedWriteFailure {
            throw ReviewHistoryPersistenceProbeError(message: startedWriteFailure)
        }
        mutationOperationLog.append("started")
        started.append(record)
    }

    func recordExecutionStarted(id: String, at date: Date) async throws {
        if let executionWriteFailure {
            throw ReviewHistoryPersistenceProbeError(message: executionWriteFailure)
        }
        if let index = started.firstIndex(where: { $0.id == id }) {
            started[index].startedAt = date
        }
    }

    func recordTerminal(
        _ record: TerminalReviewRecord,
        retentionPolicy _: ReviewHistoryRetentionPolicy
    ) async throws -> ReviewHistoryMutationResult {
        mutationOperationLog.append("terminal")
        terminals.append(record)
        await terminalWriteEntered?.open()
        await terminalWriteRelease?.waitIgnoringCancellation()
        if let terminalWriteFailure {
            throw ReviewHistoryPersistenceProbeError(message: terminalWriteFailure)
        }
        let mutation = terminalMutations.isEmpty
            ? ReviewHistoryMutationResult()
            : terminalMutations.removeFirst()
        records.removeAll { mutation.removedReviewIDs.contains($0.started.id) }
        terminals.removeAll {
            mutation.removedReviewIDs.contains($0.id) && $0.id != record.id
        }
        return mutation
    }

    func saveOrdering(_ ordering: ReviewHistoryOrdering) async throws {
        mutationOperationLog.append("ordering")
        await orderingWriteEntered?.open()
        await orderingWriteRelease?.waitIgnoringCancellation()
        if let orderingWriteFailure {
            throw ReviewHistoryPersistenceProbeError(message: orderingWriteFailure)
        }
        savedOrderings.append(ordering)
    }

    func deleteTerminalReviews(
        withIDs ids: Set<String>
    ) async throws -> ReviewHistoryMutationResult {
        mutationOperationLog.append("delete")
        let durableIDs = Set(records.map { $0.started.id } + terminals.map(\.id))
        let removedIDs = ids.intersection(durableIDs)
        records.removeAll { removedIDs.contains($0.started.id) }
        started.removeAll { removedIDs.contains($0.id) }
        terminals.removeAll { removedIDs.contains($0.id) }
        return .init(removedReviewIDs: removedIDs)
    }

    func deleteAllTerminalReviews() async throws -> ReviewHistoryMutationResult {
        mutationOperationLog.append("delete-all")
        deleteAllCalls += 1
        let ids = Set(records.map { $0.started.id } + terminals.map(\.id))
        records.removeAll()
        terminals.removeAll()
        return .init(removedReviewIDs: ids)
    }

    func close() async throws {
        closeCalls += 1
    }

    func loadCallCount() -> Int { loadCalls }
    func startedRecords() -> [AcceptedReviewRecord] { started }
    func terminalRecords() -> [TerminalReviewRecord] { terminals }
    func orderings() -> [ReviewHistoryOrdering] { savedOrderings }
    func deleteAllCallCount() -> Int { deleteAllCalls }
    func closeCallCount() -> Int { closeCalls }
    func mutationOperations() -> [String] { mutationOperationLog }
    func durableTerminalIDs() -> Set<String> {
        Set(records.map { $0.started.id } + terminals.map(\.id))
    }
}

@MainActor
private func waitUntil(condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while condition() == false {
        if clock.now >= deadline { return false }
        await Task.yield()
    }
    return true
}
