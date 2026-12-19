import Foundation

extension CodexReviewStore {
    @MainActor
    final class CodexUpdatePlan {
        var timing: CodexUpdateTiming
        var install: (@MainActor @Sendable () async throws -> Void)?
        var installationStarted = false
        var endWait: AsyncStream<Void>.Continuation?

        init(timing: CodexUpdateTiming, install: (@MainActor @Sendable () async throws -> Void)?) {
            self.timing = timing
            self.install = install
        }
    }

    @_spi(ApplicationHostSupport) public enum CodexUpdateTiming: Sendable {
        case afterCurrentReviews
        case immediately
    }

    @_spi(ApplicationHostSupport) public enum CodexUpdateState: Equatable, Sendable {
        case idle
        case waitingForReviews
        case stoppingRuntime
        case installing
        case restarting
        case failed(String)
        case reloadFailed(String)
    }

    /// Retry a failed installation's restart without running the installer again.
    /// A newer installer can repair a failed external replacement.
    @_spi(ApplicationHostSupport) public func shouldRetryCodexRestart(updateAvailable: Bool) -> Bool {
        guard case .failed = serverState else { return false }
        switch codexUpdateState {
        case .failed: return true
        case .reloadFailed: return !updateAvailable
        default: return false
        }
    }

    /// Updates Codex and restarts its runtime, preserving MCP sessions and accepted jobs.
    ///
    /// Concurrent calls wait for the same update, using the first call's installation
    /// closure. Throws installation errors even if the runtime restarts and jobs resume.
    @_spi(ApplicationHostSupport) public func updateCodex(
        when timing: CodexUpdateTiming,
        install: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws {
        try await beginCodexUpdate(when: timing, install: install).value
    }

    func beginCodexUpdate(
        when timing: CodexUpdateTiming,
        install: (@MainActor @Sendable () async throws -> Void)?
    ) throws -> Task<Void, any Error> {
        if let update = currentUpdate {
            if update.plan.install == nil, let install {
                update.plan.install = install
                update.plan.timing = timing
                if timing == .immediately { update.plan.endWait?.finish() }
            }
            return update.task
        }
        guard applicationShutdownRequested == false, pendingRuntimeStopCount == 0 else { throw CancellationError() }
        let previousAccountOperations = Array(runtimeAccountOperations.values)
        let previousRuntimeTask: Task<Void, Never>? = switch runtimeState {
        case .acquiring(_, _, let task), .replacing(_, let task), .tearingDown(_, _, _, _, let task): task
        case .running, .stopped, .failed: nil
        }
        suspendReviewStarts()
        codexUpdate = .waitingForReviews
        let plan = CodexUpdatePlan(timing: timing, install: install)
        let task = Task { @MainActor [self] in
            defer {
                currentUpdate = nil
                if Task.isCancelled == false { resumeReviewsAfterCodexUpdateIfPossible() }
            }
            do {
                try await Self.waitForPrecedingRuntimeWork(
                    accountOperations: previousAccountOperations, runtimeTask: previousRuntimeTask
                )
                try await performCodexUpdate(plan)
                codexUpdate = .idle
            } catch {
                if error is CancellationError {
                    codexUpdate = .idle
                } else if !plan.installationStarted {
                    codexUpdate = .reloadFailed(error.localizedDescription)
                } else {
                    codexUpdate = .failed(error.localizedDescription)
                }
                throw error
            }
        }
        currentUpdate = (plan, task)
        return task
    }

    private static func waitForPrecedingRuntimeWork(
        accountOperations: [Task<Void, any Error>],
        runtimeTask: Task<Void, Never>?
    ) async throws {
        // Cancelling the update abandons its join, not the predecessor's lifecycle ownership.
        let (completion, continuation) = AsyncStream<Void>.makeStream()
        let waiter = Task {
            for operation in accountOperations {
                _ = try? await operation.value
                guard Task.isCancelled == false else { return }
            }
            await runtimeTask?.value
            continuation.yield(())
            continuation.finish()
        }
        defer {
            waiter.cancel()
            continuation.finish()
        }
        var iterator = completion.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    private func performCodexUpdate(_ plan: CodexUpdatePlan) async throws {
        try await backend.confirmFailedPreparationClosed()
        // A dispatcher already saving an execution start belongs to the current batch.
        await queuedReviewDispatchTask?.value
        try Task.checkCancellation()
        if plan.timing == .afterCurrentReviews {
            let executingIDs = jobs.filter {
                $0.isTerminal == false && queuedReviewStarts[$0.id] == nil
            }.map(\.id)
            for id in executingIDs {
                if plan.timing == .immediately { break }
                // Another completed review can be removed while we await this batch.
                guard job(id: id)?.isTerminal == false else { continue }
                let signal = plan.install == nil ? AsyncStream<Void>.makeStream() : nil
                plan.endWait = signal?.continuation
                defer { plan.endWait = nil }
                _ = try await awaitReview(sessionID: nil, jobID: id, endWait: signal?.stream)
                try Task.checkCancellation()
            }
            if plan.timing == .afterCurrentReviews {
                _ = await drainReviewWorkersForRuntimeStop(timeout: backend.shutdownCleanupTimeout)
                try Task.checkCancellation()
            }
        }
        guard applicationShutdownRequested == false else { throw CancellationError() }
        codexUpdate = .stoppingRuntime
        var installationFailure: String?
        let installation: @MainActor @Sendable () async -> Void = { [self] in
            if let install = plan.install {
                codexUpdate = .installing
                plan.installationStarted = true
                do { try await install() } catch { installationFailure = error.localizedDescription }
            }
            codexUpdate = .restarting
        }
        let operation: RuntimeStartOperation
        switch runtimeState {
        case .running(let generation, let runtime, let mcp):
            operation = admitRuntimeReplacement(
                sourceGeneration: generation, retiringRuntime: runtime, retainedMCP: mcp,
                preservingQueuedReviews: true,
                install: installation
            )
        case .failed(let generation, let mcp?, _):
            operation = admitRuntimeReplacement(
                sourceGeneration: generation, retiringRuntime: unclosedCodexUpdateRuntime, retainedMCP: mcp,
                preservingQueuedReviews: true,
                install: installation
            )
        case .stopped(let generation), .failed(let generation, nil, _):
            try await closeUnclosedCodexUpdateRuntimeIfNeeded()
            await installation()
            let preparation = try await backend.mcpServerLifecycle.prepare()
            let snapshot: MCPServerPublicationSnapshot
            do {
                snapshot = try await backend.mcpServerLifecycle.activate(preparation)
            } catch {
                var message = error.localizedDescription
                do { try await backend.mcpServerLifecycle.stop() }
                catch { message += "; MCP cleanup failed: \(error.localizedDescription)" }
                throw CodexReviewAPI.Error.io(message)
            }
            operation = admitRuntimeReplacement(
                sourceGeneration: generation, retiringRuntime: nil,
                retainedMCP: RetainedMCPServer(serverURL: snapshot.serverURL),
                preservingQueuedReviews: true
            )
        case .acquiring, .replacing, .tearingDown:
            throw CodexReviewAPI.Error.io("The Codex runtime changed while waiting to update.")
        }
        await operation.task.value
        // A manual request can arrive after the reload has launched its executable.
        // Its installer may repair a failed launch. Keep the queue suspended and
        // never retry an installer or proceed after a failed process cleanup.
        if !plan.installationStarted, plan.install != nil, codexUpdate == .restarting, unclosedCodexUpdateRuntime == nil {
            let reloadFailure = serverState.failureMessage
            do {
                try await performCodexUpdate(plan)
            } catch {
                guard let reloadFailure else { throw error }
                throw CodexReviewAPI.Error.io("\(reloadFailure); \(error.localizedDescription)")
            }
            return
        }
        let failures = [installationFailure, serverState.failureMessage].compactMap { $0 }
        if failures.isEmpty == false {
            throw CodexReviewAPI.Error.io(failures.joined(separator: "; "))
        }
        guard case .running = runtimeState else {
            throw CodexReviewAPI.Error.io("Codex update finished without an available runtime.")
        }
    }

    package func resumeReviewsAfterCodexUpdateIfPossible() {
        guard runtimeAccountOperations.isEmpty, applicationShutdownRequested == false,
              pendingRuntimeStopCount == 0,
              case .running = runtimeState else { return }
        resumeReviewStarts()
    }

    package func performRuntimeAuthentication(
        _ operation: @escaping @MainActor @Sendable (CodexReviewStore) async -> Void
    ) async {
        do { try await performRuntimeAccountChange { store in await operation(store) } }
        catch is CancellationError { }
        catch { auth.updatePhase(.failed(message: error.localizedDescription)) }
    }

    package func performRuntimeAccountChange(
        _ operation: @escaping @MainActor @Sendable (CodexReviewStore) async throws -> Void
    ) async throws {
        let update = codexUpdateTask
        let id = UUID()
        let task = Task { @MainActor [self] in
            _ = try? await update?.value
            defer {
                runtimeAccountOperations.removeValue(forKey: id)
                if codexUpdateTask == nil { resumeReviewsAfterCodexUpdateIfPossible() }
            }
            try Task.checkCancellation()
            guard applicationShutdownRequested == false else { throw CancellationError() }
            try await operation(self)
        }
        runtimeAccountOperations[id] = task
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    package var hasQueuedCodexUpdateRecovery: Bool {
        switch codexUpdateState {
        case .failed, .reloadFailed: reviewStartsAreSuspended
        default: false
        }
    }
}
