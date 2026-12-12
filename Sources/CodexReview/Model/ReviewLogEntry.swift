import Foundation

public struct ReviewLogEntry: Codable, Identifiable, Sendable, Hashable {
    struct GroupKey: Hashable {
        let kind: Kind
        let audience: Audience
        let groupID: String
    }

    var mergeKey: GroupKey? {
        guard let groupID, !groupID.isEmpty, acceptsGroupDeltas else { return nil }
        return GroupKey(kind: kind, audience: audience, groupID: groupID)
    }

    var acceptsGroupDeltas: Bool {
        switch kind {
        case .agentMessage, .command, .commandOutput, .plan, .reasoning, .reasoningSummary, .rawReasoning, .contextCompaction:
            true
        case .todoList, .toolCall, .diagnostic, .error, .progress, .event:
            false
        }
    }

    package enum Audience: String, Codable, Sendable, Hashable {
        case product
        case developer
    }

    @propertyWrapper
    package struct AudienceMetadata: Codable, Sendable, Hashable {
        package var wrappedValue: Audience

        package init(wrappedValue: Audience) {
            self.wrappedValue = wrappedValue
        }

        package init(from decoder: Decoder) throws {
            wrappedValue = try Audience(from: decoder)
        }

        package func encode(to encoder: Encoder) throws {
            try wrappedValue.encode(to: encoder)
        }
    }

    public struct Metadata: Codable, Sendable, Hashable {
        public struct CommandAction: Codable, Sendable, Hashable {
            public enum Kind: String, Codable, Sendable, Hashable {
                case read
                case listFiles
                case search
                case unknown
            }

            public let kind: Kind
            public let command: String?
            public let name: String?
            public let path: String?
            public let query: String?

            public init(
                kind: Kind,
                command: String? = nil,
                name: String? = nil,
                path: String? = nil,
                query: String? = nil
            ) {
                self.kind = kind
                self.command = command
                self.name = name
                self.path = path
                self.query = query
            }
        }

        public let sourceType: String
        public let title: String?
        public let status: String?
        public let detail: String?
        public let itemID: String?
        public let command: String?
        public let cwd: String?
        public let exitCode: Int?
        public let startedAt: Date?
        public let completedAt: Date?
        public let durationMs: Int?
        public let commandActions: [CommandAction]?
        public let commandStatus: String?
        public let namespace: String?
        public let server: String?
        public let tool: String?
        public let query: String?
        public let path: String?
        public fileprivate(set) var resultText: String?
        public fileprivate(set) var errorText: String?

        public init(
            sourceType: String,
            title: String? = nil,
            status: String? = nil,
            detail: String? = nil,
            itemID: String? = nil,
            command: String? = nil,
            cwd: String? = nil,
            exitCode: Int? = nil,
            startedAt: Date? = nil,
            completedAt: Date? = nil,
            durationMs: Int? = nil,
            commandActions: [CommandAction]? = nil,
            commandStatus: String? = nil,
            namespace: String? = nil,
            server: String? = nil,
            tool: String? = nil,
            query: String? = nil,
            path: String? = nil,
            resultText: String? = nil,
            errorText: String? = nil
        ) {
            self.sourceType = sourceType
            self.title = title
            self.status = status
            self.detail = detail
            self.itemID = itemID
            self.command = command
            self.cwd = cwd
            self.exitCode = exitCode
            self.startedAt = startedAt
            self.completedAt = completedAt
            self.durationMs = durationMs
            self.commandActions = commandActions
            self.commandStatus = commandStatus
            self.namespace = namespace
            self.server = server
            self.tool = tool
            self.query = query
            self.path = path
            self.resultText = resultText
            self.errorText = errorText
        }
    }

    public enum Kind: String, Codable, Sendable, Hashable {
        case agentMessage
        case command
        case commandOutput
        case plan
        case todoList
        case reasoning
        case reasoningSummary
        case rawReasoning
        case toolCall
        case diagnostic
        case error
        case progress
        case event
        case contextCompaction
    }

    public let id: UUID
    public let kind: Kind
    public let groupID: String?
    public let replacesGroup: Bool
    public let text: String
    public let metadata: Metadata?
    @AudienceMetadata package var audience: Audience
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        kind: Kind,
        groupID: String? = nil,
        replacesGroup: Bool = false,
        text: String,
        metadata: Metadata? = nil,
        timestamp: Date = Date()
    ) {
        self.init(
            id: id,
            kind: kind,
            groupID: groupID,
            replacesGroup: replacesGroup,
            text: text,
            metadata: metadata,
            audience: .product,
            timestamp: timestamp
        )
    }

    package init(
        id: UUID = UUID(),
        kind: Kind,
        groupID: String? = nil,
        replacesGroup: Bool = false,
        text: String,
        metadata: Metadata? = nil,
        audience: Audience,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.groupID = groupID
        self.replacesGroup = replacesGroup
        self.text = text
        self.metadata = metadata
        self.audience = audience
        self.timestamp = timestamp
    }

}

package enum ReviewAgentMessagePhase: String, Codable, Sendable, Hashable {
    case commentary
    case finalAnswer = "final_answer"
}

package extension ReviewLogEntry.Metadata {
    var toolOutput: String? {
        switch sourceType {
        case "mcpToolCall", "dynamicToolCall", "functionCallOutput":
            errorText ?? resultText
        default:
            nil
        }
    }

    var agentMessagePhase: ReviewAgentMessagePhase? {
        guard sourceType == "agentMessage" || sourceType == "canonicalReviewResult" else {
            return nil
        }
        return detail.flatMap(ReviewAgentMessagePhase.init(rawValue:))
    }
}

extension ReviewLogEntry {
    func retainingText(_ retained: String, keeping direction: CodexReviewJob.TruncationDirection) -> Self {
        var metadata = metadata
        if kind == .toolCall, metadata?.toolOutput != nil {
            let original = text as NSString
            let length = retained.utf16.count
            let start = direction == .prefix ? 0 : original.length - length
            let retainedRange = NSRange(location: start, length: length)
            func retainedOutput(_ value: String?) -> String? {
                guard let value else { return nil }
                let range = original.range(of: value, options: [.anchored, .backwards, .literal])
                guard range.location != NSNotFound else { return nil }
                let overlap = NSIntersectionRange(range, retainedRange)
                if overlap == retainedRange { return retained }
                return overlap.length > 0 ? original.substring(with: overlap) : nil
            }
            metadata?.resultText = retainedOutput(self.metadata?.resultText)
            metadata?.errorText = retainedOutput(self.metadata?.errorText)
        }
        return .init(
            id: id,
            kind: kind,
            groupID: groupID,
            replacesGroup: replacesGroup,
            text: retained,
            metadata: metadata,
            audience: audience,
            timestamp: timestamp
        )
    }
}

package extension KeyedDecodingContainer {
    func decode(
        _ type: ReviewLogEntry.AudienceMetadata.Type,
        forKey key: Key
    ) throws -> ReviewLogEntry.AudienceMetadata {
        let audience = try decodeIfPresent(ReviewLogEntry.Audience.self, forKey: key)
            ?? .product
        return .init(wrappedValue: audience)
    }
}

package extension KeyedEncodingContainer {
    mutating func encode(
        _ value: ReviewLogEntry.AudienceMetadata,
        forKey key: Key
    ) throws {
        guard value.wrappedValue == .developer else {
            return
        }
        try encode(value.wrappedValue, forKey: key)
    }
}
