import CodexReview

package enum CodexReviewMCP {
    package enum Tool: String, CaseIterable, Sendable {
        case reviewStart = "review_start"
        case reviewAwait = "review_await"
        case reviewRead = "review_read"
        case reviewList = "review_list"
        case reviewCancel = "review_cancel"

        var description: String {
            switch self {
            case .reviewStart: "Start a Codex review."
            case .reviewAwait: "Wait for a running Codex review job."
            case .reviewRead: "Read a Codex review job."
            case .reviewList: "List Codex review jobs."
            case .reviewCancel: "Cancel a Codex review job."
            }
        }
    }

    package enum Request: Equatable, Sendable {
        case reviewStart(sessionID: String, request: CodexReviewAPI.Start.Request, waitTimeout: Duration?)
        case reviewAwait(sessionID: String, jobID: String, waitTimeout: Duration)
        case reviewRead(
            sessionID: String, jobID: String, logFilter: CodexReviewAPI.Log.Filter, logPage: CodexReviewAPI.Log.PageRequest
        )
        case reviewList(sessionID: String, cwd: String?, statuses: [ReviewJobState]?, limit: Int?)
        case reviewCancel(
            sessionID: String, selector: CodexReviewAPI.Job.Selector, reason: ReviewCancellation, waitTimeout: Duration
        )
    }

    package enum Response: Equatable, Sendable {
        case reviewSnapshot(CodexReviewAPI.Job.Snapshot)
        case reviewRead(CodexReviewAPI.Read.Result)
        case reviewList(CodexReviewAPI.List.Result)
        case reviewCancel(CodexReviewAPI.Cancel.Outcome)
    }
}

@MainActor
package final class CodexReviewMCPServer {
    private let store: CodexReviewStore

    package init(store: CodexReviewStore) {
        self.store = store
    }

    package func handle(
        _ request: CodexReviewMCP.Request,
        endWait: AsyncStream<Void>? = nil
    ) async throws -> CodexReviewMCP.Response {
        switch request {
        case .reviewStart(let sessionID, let reviewRequest, let waitTimeout):
            return .reviewSnapshot(try await store.startReview(
                sessionID: sessionID, request: reviewRequest, waitTimeout: waitTimeout, endWait: endWait
            ))
        case .reviewAwait(let sessionID, let jobID, let waitTimeout):
            return .reviewSnapshot(try await store.awaitReview(
                sessionID: sessionID,
                jobID: jobID,
                timeout: waitTimeout,
                endWait: endWait
            ))
        case .reviewRead(let sessionID, let jobID, let logFilter, let logPage):
            return .reviewRead(try store.readReview(
                sessionID: sessionID,
                jobID: jobID,
                logFilter: logFilter,
                logPage: logPage
            ))
        case .reviewList(let sessionID, let cwd, let statuses, let limit):
            return .reviewList(store.listReviews(
                sessionID: sessionID,
                cwd: cwd,
                statuses: statuses,
                limit: limit
            ))
        case .reviewCancel(let sessionID, let selector, let reason, let waitTimeout):
            let job = try store.resolveJob(
                sessionID: sessionID,
                selector: selector.defaultingToActiveStatusesForCancellation()
            )
            return .reviewCancel(try await store.cancelReview(
                jobID: job.id,
                sessionID: sessionID,
                cancellation: reason,
                waitTimeout: waitTimeout,
                endWait: endWait
            ))
        }
    }
}

private extension CodexReviewAPI.Job.Selector {
    func defaultingToActiveStatusesForCancellation() -> CodexReviewAPI.Job.Selector {
        guard jobID == nil, statuses == nil else {
            return self
        }
        return .init(jobID: jobID, cwd: cwd, statuses: [.queued, .running])
    }
}
