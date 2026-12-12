import Testing
@testable import CodexReview

@Suite("backend review event mailbox")
struct BackendReviewEventMailboxTests {
    @Test func appendReportsWhetherTheMailboxAcceptedTheEvent() async throws {
        let mailbox = BackendReviewEventMailbox()
        let accepted = CodexReviewBackendModel.Review.Event.logEntry(kind: .agentMessage, text: "accepted")

        #expect(await mailbox.append(accepted))
        #expect(await mailbox.append(.cancelled("Stop")))
        #expect(await mailbox.append(.logEntry(kind: .agentMessage, text: "late")) == false)

        #expect(try await mailbox.next() == accepted)
        #expect(try await mailbox.next() == .cancelled("Stop"))
        #expect(try await mailbox.next() == nil)
    }

    @Test func batchAppendReportsAcceptedPrefixAndPreservesOrder() async throws {
        let mailbox = BackendReviewEventMailbox()
        let first = CodexReviewBackendModel.Review.Event.logEntry(kind: .agentMessage, text: "first")
        let terminal = CodexReviewBackendModel.Review.Event.cancelled("Stop")

        #expect(await mailbox.append(contentsOf: [first, terminal, .logEntry(kind: .agentMessage, text: "late")]) == 2)

        #expect(try await mailbox.next() == first)
        #expect(try await mailbox.next() == terminal)
        #expect(try await mailbox.next() == nil)
    }
}
