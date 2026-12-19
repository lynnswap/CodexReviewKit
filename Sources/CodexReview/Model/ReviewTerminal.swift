import Foundation

public enum ReviewTerminalKind: String, Codable, Sendable, Hashable {
    case completed
    case interrupted
    case failed
}

public enum ReviewInterruptionCause: Codable, Sendable, Hashable {
    case requested(ReviewCancellation)
    case server(message: String?)
    case transport(message: String)
    case previousProcessExit
}

public enum ReviewTerminalRecord: Codable, Sendable, Hashable {
    case completed
    case interrupted(ReviewInterruptionCause)
    case failed(message: String?)

    package var status: ReviewJobState {
        switch self {
        case .completed: .succeeded
        case .interrupted(.requested): .cancelled
        case .interrupted, .failed: .failed
        }
    }

    package var errorMessage: String? {
        switch self {
        case .completed: nil
        case .interrupted(.requested(let request)): request.message.nilIfEmpty
        case .interrupted(.server(let message)), .failed(let message): message?.nilIfEmpty
        case .interrupted(.transport(let message)): message.nilIfEmpty
        case .interrupted(.previousProcessExit): "The previous review process exited before completion."
        }
    }

    public var kind: ReviewTerminalKind {
        switch self {
        case .completed:
            .completed
        case .interrupted:
            .interrupted
        case .failed:
            .failed
        }
    }
}

package struct ReviewFinalResult: Equatable, Sendable {
    package enum Source: Equatable, Sendable {
        case exitedReviewMode(itemID: String)
        case turnSummary(itemID: String)
        case backendProvided

        package var itemID: String? {
            switch self {
            case .exitedReviewMode(let itemID), .turnSummary(let itemID):
                itemID
            case .backendProvided:
                nil
            }
        }
    }

    package static let maximumUTF8Bytes = 256 * 1024

    package let text: String
    package let source: Source
    package let suppressedAgentMessageItemIDs: Set<String>

    var isBlocked: Bool {
        let marker = "Review blocked."
        guard let rendered = try? AttributedString(markdown: text),
              rendered.characters.starts(with: marker),
              let paragraph = rendered.runs.first?.presentationIntent,
              paragraph.components.count == 1, case .paragraph = paragraph.components.first?.kind else { return false }
        let end = rendered.characters.index(rendered.startIndex, offsetBy: marker.count)
        if end != rendered.endIndex, rendered[end...].runs.first?.presentationIntent == paragraph,
           !rendered.characters[end].isWhitespace { return false }
        return rendered[..<end].runs.allSatisfy { run in
            run.presentationIntent == paragraph && run.link == nil && run.imageURL == nil &&
                (run.inlinePresentationIntent ?? []).isSubset(of: [.stronglyEmphasized])
        }
    }

    package init(
        validating text: String,
        source: Source,
        suppressedAgentMessageItemIDs: Set<String> = []
    ) throws {
        guard let normalized = Self.normalizedText(text) else {
            throw ReviewIngestionError.missingFinalReview
        }
        let byteCount = normalized.utf8.count
        guard byteCount <= Self.maximumUTF8Bytes else {
            throw ReviewIngestionError.outputTooLarge(
                actualBytes: byteCount,
                limit: Self.maximumUTF8Bytes
            )
        }
        self.text = normalized
        self.source = source
        self.suppressedAgentMessageItemIDs = suppressedAgentMessageItemIDs
    }

    static func normalizedText(_ text: String) -> String? {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }),
              let last = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        // Indentation on the first content line can introduce a Markdown code block.
        let start = text[..<first].lastIndex(where: \.isNewline).map(text.index(after:)) ?? text.startIndex
        return String(text[start...last])
    }

}

package enum ReviewAttemptTerminal: Equatable, Sendable {
    case completed(ReviewFinalResult)
    case interrupted(message: String?)
    case failed(message: String?)
}

package enum ReviewIngestionError: LocalizedError, Equatable, Sendable {
    case malformedKnownEvent(method: String, message: String)
    case unsupportedItemType(method: String, type: String)
    case missingRoutingIdentity(method: String)
    case conflictingActiveRouting(threadID: String)
    case conflictingStableEvent(key: String)
    case invalidTerminalStatus(String)
    case missingFinalReview
    case outputTooLarge(actualBytes: Int, limit: Int)
    case streamEndedWithoutTerminal

    package var errorDescription: String? {
        switch self {
        case .malformedKnownEvent(let method, let message):
            "Malformed app-server notification \(method): \(message)"
        case .unsupportedItemType(let method, let type):
            "Unsupported app-server item type \(type) in \(method)."
        case .missingRoutingIdentity(let method):
            "App-server notification \(method) is missing mandatory routing identity."
        case .conflictingActiveRouting(let threadID):
            "App-server thread \(threadID) routes to conflicting active review attempts."
        case .conflictingStableEvent(let key):
            "App-server sent conflicting payloads for stable review event \(key)."
        case .invalidTerminalStatus(let status):
            "Review ended with invalid terminal status \(status)."
        case .missingFinalReview:
            "Review completed without a canonical final review."
        case .outputTooLarge(let actualBytes, let limit):
            "Review output is too large (\(actualBytes) UTF-8 bytes; limit \(limit))."
        case .streamEndedWithoutTerminal:
            "Review event stream ended before an authoritative terminal was received."
        }
    }
}
