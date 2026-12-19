import Foundation

package struct ReviewHistoryRecordError: LocalizedError, Sendable, Equatable {
    package var message: String

    package init(_ message: String) {
        self.message = message
    }

    package var errorDescription: String? {
        message
    }
}

package struct AcceptedReviewRecord: Sendable, Hashable {
    package var id: String
    package var recoveryOwnerID: String?
    package var cwd: String
    package var workspaceMetadata: ReviewWorkspaceMetadata?
    package var workspaceSortOrder: Double
    package var sortOrder: Double
    package var target: CodexReviewAPI.Target
    package var model: String?
    package var acceptedAt: Date
    package var startedAt: Date?

    package init(
        id: String,
        recoveryOwnerID: String? = nil,
        cwd: String,
        workspaceMetadata: ReviewWorkspaceMetadata? = nil,
        workspaceSortOrder: Double,
        sortOrder: Double,
        target: CodexReviewAPI.Target,
        model: String?,
        acceptedAt: Date,
        startedAt: Date? = nil
    ) throws {
        guard id.nilIfEmpty != nil else {
            throw ReviewHistoryRecordError("A persisted review requires a stable ID.")
        }
        guard cwd.nilIfEmpty != nil else {
            throw ReviewHistoryRecordError("A persisted review requires a workspace path.")
        }
        if let workspaceMetadata {
            guard workspaceMetadata.repositoryIdentity.nilIfEmpty != nil else {
                throw ReviewHistoryRecordError("Workspace metadata requires a repository identity.")
            }
            guard workspaceMetadata.displayTitle.nilIfEmpty != nil else {
                throw ReviewHistoryRecordError("Workspace metadata requires a display title.")
            }
        }
        guard workspaceSortOrder.isFinite, sortOrder.isFinite else {
            throw ReviewHistoryRecordError("Persisted review ordering must be finite.")
        }
        self.id = id
        self.recoveryOwnerID = recoveryOwnerID
        self.cwd = cwd
        self.workspaceMetadata = workspaceMetadata
        self.workspaceSortOrder = workspaceSortOrder
        self.sortOrder = sortOrder
        self.target = target
        self.model = model?.nilIfEmpty
        self.acceptedAt = acceptedAt
        self.startedAt = startedAt
    }
}

package struct PersistedParsedReviewResult: Sendable, Hashable {
    package struct Finding: Sendable, Hashable {
        package var ordinal: Int
        package var title: String
        package var body: String
        package var priority: Int?
        package var location: ParsedReviewResult.Finding.Location?

        package init(
            ordinal: Int,
            title: String,
            body: String,
            priority: Int?,
            location: ParsedReviewResult.Finding.Location?
        ) {
            self.ordinal = ordinal
            self.title = title
            self.body = body
            self.priority = priority
            self.location = location
        }
    }

    package var state: ParsedReviewResult.State
    package var findingCount: Int?
    package var findings: [Finding]
    package var source: ParsedReviewResult.Source
    package var parserVersion: Int

    package init(_ result: ParsedReviewResult) {
        state = result.state
        findingCount = result.findingCount
        findings = result.findings.enumerated().map { ordinal, finding in
            Finding(
                ordinal: ordinal,
                title: finding.title,
                body: finding.body,
                priority: finding.priority,
                location: finding.location
            )
        }
        source = result.source
        parserVersion = result.parserVersion
    }

    package init(
        state: ParsedReviewResult.State,
        findingCount: Int?,
        findings: [Finding],
        source: ParsedReviewResult.Source,
        parserVersion: Int
    ) throws {
        guard findings.map(\.ordinal) == Array(findings.indices) else {
            throw ReviewHistoryRecordError(
                "Persisted review findings require contiguous ordinal order."
            )
        }
        self.state = state
        self.findingCount = findingCount
        self.findings = findings
        self.source = source
        self.parserVersion = parserVersion
    }

    package func makeParsedResult() -> ParsedReviewResult {
        ParsedReviewResult(
            state: state,
            findingCount: findingCount,
            findings: findings.map { finding in
                ParsedReviewResult.Finding(
                    title: finding.title,
                    body: finding.body,
                    priority: finding.priority,
                    location: finding.location,
                    rawText: finding.rawText
                )
            },
            source: source,
            parserVersion: parserVersion
        )
    }
}

package struct TerminalReviewRecord: Sendable, Hashable {
    package var id: String
    package var model: String?
    package var reviewThreadID: String?
    package var threadID: String?
    package var terminal: ReviewTerminalRecord
    package var endedAt: Date?
    package var summary: String
    package var canonicalReview: String?
    package var parsedResult: PersistedParsedReviewResult?

    package init(
        id: String,
        model: String?,
        reviewThreadID: String? = nil,
        threadID: String? = nil,
        terminal: ReviewTerminalRecord,
        endedAt: Date?,
        summary: String,
        canonicalReview: String?,
        parsedResult: PersistedParsedReviewResult?
    ) throws {
        guard id.nilIfEmpty != nil else {
            throw ReviewHistoryRecordError("A terminal review requires a stable ID.")
        }
        let canonicalReview = canonicalReview.flatMap(ReviewFinalResult.normalizedText)
        switch terminal {
        case .completed:
            guard endedAt != nil else {
                throw ReviewHistoryRecordError("A completed review requires an end timestamp.")
            }
            guard let canonicalReview else {
                throw ReviewHistoryRecordError("A completed review requires its canonical result.")
            }
            guard canonicalReview.utf8.count <= ReviewFinalResult.maximumUTF8Bytes else {
                throw ReviewHistoryRecordError("A completed review exceeds the canonical result limit.")
            }
            guard parsedResult != nil else {
                throw ReviewHistoryRecordError("A completed review requires its parsed result projection.")
            }
        case .interrupted(.previousProcessExit):
            guard canonicalReview == nil, parsedResult == nil else {
                throw ReviewHistoryRecordError(
                    "A previous-process interruption cannot retain a final result."
                )
            }
        case .interrupted, .failed:
            guard endedAt != nil, canonicalReview == nil, parsedResult == nil else {
                throw ReviewHistoryRecordError(
                    "A non-completed terminal review cannot retain a canonical result."
                )
            }
        }
        self.id = id
        self.model = model?.nilIfEmpty
        self.reviewThreadID = reviewThreadID
        self.threadID = threadID
        self.terminal = terminal
        self.endedAt = endedAt
        self.summary = summary
        self.canonicalReview = canonicalReview
        self.parsedResult = parsedResult
    }
}

package struct RestoredReviewRecord: Sendable, Hashable {
    package var started: AcceptedReviewRecord
    package var terminal: TerminalReviewRecord

    package init(
        started: AcceptedReviewRecord,
        terminal: TerminalReviewRecord
    ) throws {
        guard started.id == terminal.id else {
            throw ReviewHistoryRecordError(
                "Restored review start and terminal identities do not match."
            )
        }
        self.started = started
        self.terminal = terminal
    }

    func recoveringMissedFindings() -> Self {
        guard let previous = terminal.parsedResult, previous.state == .unknown,
              previous.parserVersion < ParsedReviewResult.currentParserVersion else { return self }
        let result = ParsedReviewResult.parse(finalReviewText: terminal.canonicalReview)
        guard result.state == .hasFindings else { return self }
        var restored = self
        restored.terminal.parsedResult = PersistedParsedReviewResult(result)
        return restored
    }

    @MainActor
    package func makeRestoredJob() -> CodexReviewJob {
        let core = ReviewJobCore(
            run: .init(
                reviewThreadID: terminal.reviewThreadID,
                threadID: terminal.threadID,
                model: terminal.model ?? started.model
            ),
            lifecycle: .init(terminal: terminal.terminal, startedAt: started.startedAt, endedAt: terminal.endedAt),
            output: terminal.output
        )
        return CodexReviewJob(
            id: started.id,
            sessionID: "history:\(started.id)",
            cwd: started.cwd,
            acceptedAt: started.acceptedAt,
            sortOrder: started.sortOrder,
            targetSummary: started.target.displaySummary,
            target: started.target,
            origin: .restoredHistory,
            recoveryOwnerID: terminal.terminal == .interrupted(.previousProcessExit) ? started.recoveryOwnerID : nil,
            core: core,
            logEntries: terminal.compactLogEntries(startedAt: started.startedAt ?? started.acceptedAt)
        )
    }
}

private extension PersistedParsedReviewResult.Finding {
    var rawText: String {
        var firstLine = title
        if let location {
            firstLine += " — \(location.path):\(location.startLine)-\(location.endLine)"
        }
        guard body.isEmpty == false else {
            return firstLine
        }
        return ([firstLine] + body.split(separator: "\n", omittingEmptySubsequences: false).map {
            "  \($0)"
        }).joined(separator: "\n")
    }
}

private extension TerminalReviewRecord {
    var output: ReviewJobCore.Output {
        ReviewJobCore.Output(
            summary: summary,
            hasFinalReview: canonicalReview != nil,
            lastAgentMessage: canonicalReview,
            reviewResult: parsedResult?.makeParsedResult()
        )
    }

    func compactLogEntries(startedAt: Date) -> [ReviewLogEntry] {
        let timestamp = endedAt ?? startedAt
        if let canonicalReview {
            return [ReviewLogEntry(
                kind: .agentMessage,
                text: canonicalReview,
                metadata: .init(sourceType: "canonicalReviewResult"),
                timestamp: timestamp
            )]
        }
        if case .interrupted(.requested) = terminal { return [] }
        guard let text = terminal.errorMessage ?? summary.nilIfEmpty else { return [] }
        return [ReviewLogEntry(
            kind: .error,
            text: text,
            metadata: .init(sourceType: "persistedReviewTerminal"),
            timestamp: timestamp
        )]
    }
}
