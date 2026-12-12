import Foundation

public struct ReviewJobCore: Codable, Sendable, Hashable {
    public struct Run: Codable, Sendable, Hashable {
        public internal(set) var reviewThreadID: String?
        public internal(set) var threadID: String?
        public internal(set) var turnID: String?
        public internal(set) var model: String?

        public init(
            reviewThreadID: String? = nil,
            threadID: String? = nil,
            turnID: String? = nil,
            model: String? = nil
        ) {
            self.reviewThreadID = reviewThreadID
            self.threadID = threadID
            self.turnID = turnID
            self.model = model
        }
    }

    public struct Lifecycle: Codable, Sendable, Hashable {
        private enum Phase: Hashable, Sendable {
            // The public status-only initializer and older payloads carry no terminal cause.
            case status(ReviewJobState)
            case finished(ReviewTerminalRecord)
        }

        private var phase: Phase
        public var status: ReviewJobState {
            switch phase {
            case .status(let status): status
            case .finished(let terminal): terminal.status
            }
        }

        public var terminal: ReviewTerminalRecord? {
            if case .finished(let terminal) = phase { terminal } else { nil }
        }

        public internal(set) var exitCode: Int?
        public internal(set) var startedAt: Date?
        public internal(set) var endedAt: Date?
        public internal(set) var cancellation: ReviewCancellation?
        public internal(set) var errorMessage: String?

        public init(
            status: ReviewJobState,
            exitCode: Int? = nil,
            startedAt: Date? = nil,
            endedAt: Date? = nil,
            cancellation: ReviewCancellation? = nil,
            errorMessage: String? = nil
        ) {
            phase = .status(status)
            self.exitCode = exitCode
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.cancellation = cancellation
            self.errorMessage = errorMessage
        }

        package init(
            terminal: ReviewTerminalRecord,
            startedAt: Date? = nil,
            endedAt: Date? = nil,
            exitCode: Int? = nil
        ) {
            phase = .finished(terminal)
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.exitCode = exitCode
            if case .interrupted(.requested(let request)) = terminal {
                cancellation = request
            }
            errorMessage = terminal.errorMessage
        }

        mutating func start(at date: Date) {
            phase = .status(.running)
            startedAt = date
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let status = try container.decode(ReviewJobState.self, forKey: .status)
            let terminal = try container.decodeIfPresent(
                ReviewTerminalRecord.self,
                forKey: .terminal
            )
            if let terminal, terminal.status != status {
                throw DecodingError.dataCorruptedError(
                    forKey: .terminal,
                    in: container,
                    debugDescription: "Lifecycle terminal does not agree with its legacy status."
                )
            }
            phase = terminal.map(Phase.finished) ?? .status(status)
            self.exitCode = try container.decodeIfPresent(Int.self, forKey: .exitCode)
            self.startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
            self.endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
            self.cancellation = try container.decodeIfPresent(
                ReviewCancellation.self,
                forKey: .cancellation
            )
            self.errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(status, forKey: .status)
            try container.encodeIfPresent(exitCode, forKey: .exitCode)
            try container.encodeIfPresent(startedAt, forKey: .startedAt)
            try container.encodeIfPresent(endedAt, forKey: .endedAt)
            try container.encodeIfPresent(cancellation, forKey: .cancellation)
            try container.encodeIfPresent(errorMessage, forKey: .errorMessage)
            try container.encodeIfPresent(terminal, forKey: .terminal)
        }

        private enum CodingKeys: String, CodingKey {
            case status
            case exitCode
            case startedAt
            case endedAt
            case cancellation
            case errorMessage
            case terminal
        }
    }

    public struct Output: Codable, Sendable, Hashable {
        public internal(set) var summary: String
        public internal(set) var hasFinalReview: Bool
        public internal(set) var lastAgentMessage: String?
        public internal(set) var reviewResult: ParsedReviewResult?

        public init(
            summary: String,
            hasFinalReview: Bool = false,
            lastAgentMessage: String? = nil,
            reviewResult: ParsedReviewResult? = nil
        ) {
            self.summary = summary
            self.hasFinalReview = hasFinalReview
            self.lastAgentMessage = lastAgentMessage
            self.reviewResult = reviewResult
        }
    }

    public internal(set) var run: Run
    public internal(set) var lifecycle: Lifecycle
    public internal(set) var output: Output

    public init(
        run: Run = .init(),
        lifecycle: Lifecycle,
        output: Output
    ) {
        self.run = run
        self.lifecycle = lifecycle
        self.output = output
    }

    public var isTerminal: Bool {
        lifecycle.status.isTerminal
    }

    public var reviewText: String {
        switch lifecycle.status {
        case .cancelled:
            if output.hasFinalReview,
               let lastAgentMessage = output.lastAgentMessage.flatMap(ReviewFinalResult.normalizedText)
            {
                return lastAgentMessage
            }
            if let errorMessage = lifecycle.errorMessage?.nilIfEmpty {
                return errorMessage
            }
            return output.summary
        case .failed:
            return lifecycle.errorMessage?.nilIfEmpty ?? output.summary
        case .succeeded:
            if output.hasFinalReview,
               let lastAgentMessage = output.lastAgentMessage.flatMap(ReviewFinalResult.normalizedText) {
                return lastAgentMessage
            }
            return output.summary
        case .queued, .running:
            return output.lastAgentMessage.flatMap(ReviewFinalResult.normalizedText)
                ?? lifecycle.errorMessage?.nilIfEmpty
                ?? output.summary
        }
    }
}
