import Foundation

package enum CodexReviewBackendModel {
    package enum Account {}
    package enum Login {}
    package enum Review {}
}

package extension CodexReviewBackendModel.Account {
enum Kind: String, Codable, Equatable, Sendable {
    case chatGPT = "chatgpt"
    case apiKey
    case amazonBedrock
}
}


package extension CodexReviewBackendModel.Account {
struct Capabilities: Codable, Equatable, Sendable {
    package var supportsRateLimitRefresh: Bool

    package init(supportsRateLimitRefresh: Bool = true) {
        self.supportsRateLimitRefresh = supportsRateLimitRefresh
    }

    package static var supportsCodexRateLimits: Self {
        .init(supportsRateLimitRefresh: true)
    }

    package static var noCodexRateLimits: Self {
        .init(supportsRateLimitRefresh: false)
    }
}
}


package extension CodexReviewBackendModel.Account.Kind {
    var capabilities: CodexReviewBackendModel.Account.Capabilities {
        switch self {
        case .chatGPT:
            .supportsCodexRateLimits
        case .apiKey, .amazonBedrock:
            .noCodexRateLimits
        }
    }
}


package extension CodexReviewBackendModel.Account {
    enum Snapshot: Equatable, Sendable, Identifiable {
        case chatGPT(email: String, planType: String)
        case apiKey
        case amazonBedrock

        package var id: String {
            switch self {
            case .chatGPT(let email, _): CodexAccount.normalizedEmail(email)
            case .apiKey: "api-key"
            case .amazonBedrock: "amazon-bedrock"
            }
        }

        package var label: String {
            switch self {
            case .chatGPT(let email, _): email
            case .apiKey: "API Key"
            case .amazonBedrock: "Amazon Bedrock"
            }
        }

        package var kind: Kind {
            switch self {
            case .chatGPT: .chatGPT
            case .apiKey: .apiKey
            case .amazonBedrock: .amazonBedrock
            }
        }

        package var planType: String? {
            if case .chatGPT(_, let plan) = self { plan } else { nil }
        }
    }
}

package extension CodexReviewBackendModel.Login {
    struct Request: Equatable, Sendable {
        package var nativeWebAuthenticationCallbackScheme: String?

        package init(nativeWebAuthenticationCallbackScheme: String? = nil) {
            self.nativeWebAuthenticationCallbackScheme = nativeWebAuthenticationCallbackScheme
        }
    }
}

package extension CodexReviewBackendModel.Login {
struct Challenge: Codable, Equatable, Sendable {
    package var id: String
    package var verificationURL: URL?
    package var userCode: String?
    package var nativeWebAuthenticationCallbackScheme: String?

    package init(
        id: String,
        verificationURL: URL? = nil,
        userCode: String? = nil,
        nativeWebAuthenticationCallbackScheme: String? = nil
    ) {
        self.id = id
        self.verificationURL = verificationURL
        self.userCode = userCode
        self.nativeWebAuthenticationCallbackScheme = nativeWebAuthenticationCallbackScheme
    }
}
}


package extension CodexReviewBackendModel.Login {
struct Response: Codable, Equatable, Sendable {
    package var challengeID: String
    package var callbackURL: String?

    package init(challengeID: String, callbackURL: String? = nil) {
        self.challengeID = challengeID
        self.callbackURL = callbackURL
    }
}
}


package extension CodexReviewBackendModel.Review {
struct Start: Equatable, Sendable {
    package var jobID: String
    package var sessionID: String
    package var request: CodexReviewAPI.Start.Request
    package var model: String?

    package init(jobID: String, sessionID: String, request: CodexReviewAPI.Start.Request) {
        self.init(jobID: jobID, sessionID: sessionID, request: request, model: nil)
    }

    package init(
        jobID: String,
        sessionID: String,
        request: CodexReviewAPI.Start.Request,
        model: String?
    ) {
        self.jobID = jobID
        self.sessionID = sessionID
        self.request = request
        self.model = model
    }
}
}


package extension CodexReviewBackendModel.Review {
struct Run: Codable, Equatable, Sendable {
    package var attemptID: String
    package var threadID: String
    package var turnID: String?
    package var reviewThreadID: String?
    package var model: String?

    enum CodingKeys: String, CodingKey {
        case attemptID
        case threadID
        case turnID
        case reviewThreadID
        case model
    }

    package init(
        attemptID: String = "attempt-1",
        threadID: String,
        turnID: String? = nil,
        reviewThreadID: String? = nil,
        model: String? = nil
    ) {
        self.attemptID = attemptID
        self.threadID = threadID
        self.turnID = turnID
        self.reviewThreadID = reviewThreadID
        self.model = model
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.attemptID = try container.decodeIfPresent(String.self, forKey: .attemptID) ?? "attempt-1"
        self.threadID = try container.decode(String.self, forKey: .threadID)
        self.turnID = try container.decodeIfPresent(String.self, forKey: .turnID)
        self.reviewThreadID = try container.decodeIfPresent(String.self, forKey: .reviewThreadID)
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
    }
}
}


package extension CodexReviewBackendModel.Review {
struct RecoveryToken: Equatable, Sendable {
    package var interruptedRun: CodexReviewBackendModel.Review.Run
    package var resumeThreadID: String

    package init(
        interruptedRun: CodexReviewBackendModel.Review.Run,
        resumeThreadID: String
    ) {
        self.interruptedRun = interruptedRun
        self.resumeThreadID = resumeThreadID
    }
}
}


package extension CodexReviewBackendModel.Review {
enum Event: Equatable, Sendable {
    case started(turnID: String, reviewThreadID: String?, model: String?)
    case agentMessageDelta(String, itemID: String, phase: ReviewAgentMessagePhase? = nil)
    case logEntry(
        kind: ReviewLogEntry.Kind,
        text: String,
        groupID: String? = nil,
        replacesGroup: Bool = false,
        metadata: ReviewLogEntry.Metadata? = nil,
        audience: ReviewLogEntry.Audience = .product
    )
    case completed(summary: String, result: ReviewFinalResult)
    case failed(String?)
    case cancelled(String?)

    package var terminal: ReviewTerminalRecord? {
        switch self {
        case .completed: .completed
        case .failed(let message): .failed(message: message)
        case .cancelled(let message): .interrupted(.server(message: message?.nilIfEmpty))
        case .started, .agentMessageDelta, .logEntry: nil
        }
    }
}
}


package extension CodexReviewBackendModel {
struct CancellationReason: Codable, Equatable, Sendable {
    package enum Purpose: String, Codable, Equatable, Sendable {
        case cancellation
        case recovery
    }

    package var message: String
    package var purpose: Purpose

    private enum CodingKeys: String, CodingKey {
        case message
        case purpose
    }

    package init(
        message: String = "Cancellation requested.",
        purpose: Purpose = .cancellation
    ) {
        self.message = message
        self.purpose = purpose
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.message = try container.decode(String.self, forKey: .message)
        self.purpose = try container.decodeIfPresent(Purpose.self, forKey: .purpose)
            ?? .cancellation
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(message, forKey: .message)
        try container.encode(purpose, forKey: .purpose)
    }
}
}
