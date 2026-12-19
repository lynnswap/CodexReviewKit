import Foundation
import Observation

package enum CodexReviewJobOrigin: Sendable, Hashable {
    case live(sessionID: String)
    case restoredHistory
}

@MainActor
@Observable
public final class CodexReviewJob: Identifiable, Hashable {
    package enum TruncationDirection {
        case prefix
        case suffix
    }

    public nonisolated let id: String
    public let sessionID: String
    public let cwd: String
    package let acceptedAt: Date
    package let origin: CodexReviewJobOrigin
    private let recoveryOwnerID: String?
    package let target: CodexReviewAPI.Target
    /// This review's unique position in the app's manual order. Higher values sort first.
    ///
    /// Reordering can change this value; use `id` to identify the review.
    public internal(set) var sortOrder: Double
    public internal(set) var targetSummary: String
    public internal(set) var core: ReviewJobCore
    public var cancellationRequested: Bool { pendingCancellationRequest != nil }
    package var pendingCancellationRequest: ReviewCancellationRequestReceipt?
    @ObservationIgnored
    package var agentMessagesByItemID: [String: String]
    @ObservationIgnored
    package var completedAgentMessageItemIDs: Set<String>
    // A replacement can be followed by appends before the next observation is delivered.
    @ObservationIgnored
    package private(set) var logReplacementCount: UInt64 = 0
    public private(set) var logEntries: [ReviewLogEntry]

    /// Renders the retained product transcript on demand.
    public var logText: String {
        Self.renderedText(logEntries, kinds: Self.displayedLogKinds, includeEmptyDiagnostic: true)
    }

    public var rawLogText: String {
        logEntries.lazy.filter { $0.kind == .diagnostic }.map(\.text).joined(separator: "\n")
    }

    public var reviewOutputText: String {
        Self.renderedText(logEntries, kinds: Self.reviewOutputKinds)
    }

    public var activityLogText: String {
        Self.renderedText(logEntries, kinds: Self.activityKinds)
    }

    public var diagnosticText: String {
        Self.joinSectionsPreservingWhitespace([
            Self.renderedText(logEntries, kinds: [.error]), rawLogText
        ].filter { !$0.isEmpty })
    }

    package var cappedLogBytes: Int {
        Self.cappedBytes(in: logEntries)
    }

    public var isTerminal: Bool {
        core.isTerminal
    }

    public var displayTitle: String {
        targetSummary
    }

    public var reviewText: String {
        core.reviewText
    }

    package init(
        id: String,
        sessionID: String,
        cwd: String,
        acceptedAt: Date,
        sortOrder: Double = 0,
        targetSummary: String,
        target: CodexReviewAPI.Target = .uncommittedChanges,
        origin: CodexReviewJobOrigin? = nil,
        recoveryOwnerID: String? = nil,
        core: ReviewJobCore,
        pendingCancellationRequest: ReviewCancellationRequestReceipt? = nil,
        logEntries: [ReviewLogEntry]
    ) {
        self.id = id
        self.sessionID = sessionID
        self.cwd = cwd
        self.acceptedAt = acceptedAt
        self.origin = origin ?? .live(sessionID: sessionID)
        self.recoveryOwnerID = recoveryOwnerID
        self.target = target
        self.sortOrder = sortOrder
        self.targetSummary = targetSummary
        self.core = core
        self.pendingCancellationRequest = pendingCancellationRequest
        self.agentMessagesByItemID = [:]
        self.completedAgentMessageItemIDs = []
        self.logEntries = Self.trimmedEntries(logEntries)
    }

    func finish(_ terminal: ReviewTerminalRecord, at date: Date) {
        pendingCancellationRequest = nil
        core.lifecycle = .init(
            terminal: terminal,
            startedAt: core.lifecycle.startedAt,
            endedAt: date,
            exitCode: core.lifecycle.exitCode
        )
    }

    package func isVisible(to sessionID: String) -> Bool {
        belongs(toLiveSession: sessionID) || recoveryOwnerID == sessionID
    }

    package func belongs(toLiveSession sessionID: String) -> Bool {
        guard case .live(let ownedSessionID) = origin else {
            return false
        }
        return ownedSessionID == sessionID
    }

    public nonisolated static func == (lhs: CodexReviewJob, rhs: CodexReviewJob) -> Bool {
        lhs.id == rhs.id
    }

    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    package func replaceLogEntries(_ entries: [ReviewLogEntry]) {
        setRetainedLog(Self.trimmedEntries(entries))
    }

    package func appendLogEntry(_ entry: ReviewLogEntry) {
        logEntries.append(entry)
        if isTerminal {
            applyReviewLogLimit()
        }
    }

    package func closeActiveCommandLogEntries(status: String, completedAt: Date) {
        let replacements = Self.activeCommandClosingEntries(
            entries: logEntries,
            status: status,
            completedAt: completedAt
        )
        for replacement in replacements {
            appendLogEntry(replacement)
        }
    }

    @discardableResult
    package func applyReviewLogLimit() -> Bool {
        let trimmed = Self.trimmedEntries(logEntries)
        guard trimmed != logEntries else { return false }
        setRetainedLog(trimmed)
        return true
    }

    private func setRetainedLog(_ entries: [ReviewLogEntry]) {
        logReplacementCount &+= 1
        logEntries = entries
    }

    private nonisolated static func cappedBytes(in entries: [ReviewLogEntry]) -> Int {
        renderedText(entries, kinds: cappedLogKinds, includeDeveloper: true).utf8.count
    }

    private nonisolated static func trimmedEntries(_ initial: [ReviewLogEntry]) -> [ReviewLogEntry] {
        var entries = initial
        while true {
            let overflow = cappedBytes(in: entries) - logLimitBytes
            guard overflow > 0, let trimmed = trimOnce(entries: entries, overflowBytes: overflow) else {
                return entries
            }
            entries = trimmed
        }
    }

    private nonisolated static func trimOnce(
        entries: [ReviewLogEntry],
        overflowBytes: Int
    ) -> [ReviewLogEntry]? {
        if let index = entries.firstIndex(where: { $0.kind == .diagnostic }) {
            return trimWholeEntryPreferringNewest(
                entries: entries,
                at: index,
                kind: .diagnostic,
                overflowBytes: overflowBytes
            )
        }

        if let index = entries.firstIndex(where: { $0.kind == .rawReasoning }) {
            return trimEntry(
                entries: entries,
                at: index,
                overflowBytes: overflowBytes,
                direction: .suffix
            )
        }

        if let index = entries.firstIndex(where: { prefixTrimmableCappedKinds.contains($0.kind) }) {
            return trimEntry(
                entries: entries,
                at: index,
                overflowBytes: overflowBytes,
                direction: .suffix
            )
        }

        if let index = entries.firstIndex(where: { $0.kind == .error }) {
            return trimEntry(
                entries: entries,
                at: index,
                overflowBytes: overflowBytes,
                direction: .suffix
            )
        }

        return nil
    }

    private nonisolated static func trimWholeEntryPreferringNewest(
        entries: [ReviewLogEntry],
        at index: Int,
        kind: ReviewLogEntry.Kind,
        overflowBytes: Int
    ) -> [ReviewLogEntry] {
        let entry = entries[index]
        let hasNewerEntryOfSameKind = entries.dropFirst(index + 1).contains { $0.kind == kind }
        let hasOtherCappedEntries = entries.contains {
            $0.id != entry.id && cappedLogKinds.contains($0.kind)
        }

        if hasNewerEntryOfSameKind || hasOtherCappedEntries {
            var trimmedEntries = entries
            trimmedEntries.remove(at: index)
            return trimmedEntries
        }

        return trimEntry(
            entries: entries,
            at: index,
            overflowBytes: overflowBytes,
            direction: .prefix
        )
    }

    private nonisolated static func trimEntry(
        entries: [ReviewLogEntry],
        at index: Int,
        overflowBytes: Int,
        direction: TruncationDirection
    ) -> [ReviewLogEntry] {
        var trimmedEntries = entries
        let entry = trimmedEntries[index]

        if entry.text.utf8.count <= overflowBytes {
            trimmedEntries.remove(at: index)
            return trimmedEntries
        }

        let retainedBytes = max(0, entry.text.utf8.count - overflowBytes)
        let truncatedText = switch direction {
        case .prefix:
            truncateTextKeepingUTF8Prefix(entry.text, bytes: retainedBytes)
        case .suffix:
            truncateTextKeepingUTF8Suffix(entry.text, bytes: retainedBytes)
        }

        if truncatedText.isEmpty {
            trimmedEntries.remove(at: index)
            return trimmedEntries
        }

        trimmedEntries[index] = entry.retainingText(truncatedText, keeping: direction)
        return trimmedEntries
    }

    private nonisolated static func truncateTextKeepingUTF8Prefix(_ text: String, bytes maxBytes: Int) -> String {
        guard maxBytes > 0 else {
            return ""
        }

        var result = ""
        var usedBytes = 0
        for character in text {
            let characterBytes = String(character).utf8.count
            if usedBytes + characterBytes > maxBytes {
                break
            }
            result.append(character)
            usedBytes += characterBytes
        }
        return result
    }

    private nonisolated static func truncateTextKeepingUTF8Suffix(_ text: String, bytes maxBytes: Int) -> String {
        guard maxBytes > 0 else {
            return ""
        }

        var reversedCharacters: [Character] = []
        var usedBytes = 0
        for character in text.reversed() {
            let characterBytes = String(character).utf8.count
            if usedBytes + characterBytes > maxBytes {
                break
            }
            reversedCharacters.append(character)
            usedBytes += characterBytes
        }
        return String(reversedCharacters.reversed())
    }

    private nonisolated static func renderedText(
        _ entries: [ReviewLogEntry],
        kinds: Set<ReviewLogEntry.Kind>,
        includeEmptyDiagnostic: Bool = false,
        includeDeveloper: Bool = false
    ) -> String {
        var sections: [(kind: ReviewLogEntry.Kind, text: String)] = []
        var indexByGroup: [ReviewLogEntry.GroupKey: Int] = [:]
        for entry in entries where kinds.contains(entry.kind) && (includeDeveloper || entry.audience == .product) {
            if let key = entry.mergeKey {
                if let index = indexByGroup[key] {
                    if entry.replacesGroup {
                        sections[index].text = entry.text
                    } else {
                        sections[index].text.append(entry.text)
                    }
                    continue
                }
                indexByGroup[key] = sections.count
            }
            sections.append((entry.kind, entry.text))
        }
        return joinSectionsPreservingWhitespace(sections.compactMap { section in
            if section.kind == .diagnostic && includeEmptyDiagnostic { return section.text }
            return section.text.isEmpty ? nil : section.text
        })
    }

    private nonisolated static func activeCommandClosingEntries(
        entries: [ReviewLogEntry],
        status: String,
        completedAt: Date
    ) -> [ReviewLogEntry] {
        var latestCommandByKey: [ReviewLogEntry.GroupKey: ReviewLogEntry] = [:]
        var orderedKeys: [ReviewLogEntry.GroupKey] = []

        for entry in entries where entry.kind == .command {
            guard let key = entry.mergeKey else {
                continue
            }
            if latestCommandByKey[key] == nil {
                orderedKeys.append(key)
            }
            latestCommandByKey[key] = entry
        }

        return orderedKeys.compactMap { key in
            guard let entry = latestCommandByKey[key],
                  entry.isActiveCommandEntry
            else {
                return nil
            }
            return entry.closingActiveCommandEntry(status: status, completedAt: completedAt)
        }
    }

    private nonisolated static func joinSectionsPreservingWhitespace(_ sections: [String]) -> String {
        var iterator = sections.makeIterator()
        guard var result = iterator.next() else {
            return ""
        }

        while let next = iterator.next() {
            if next.isEmpty {
                result += "\n\n"
                continue
            }
            if result.hasSuffix("\n\n") {
                result += next
                continue
            }
            if result.hasSuffix("\n") || next.hasPrefix("\n") {
                result += "\n"
            } else {
                result += "\n\n"
            }
            result += next
        }

        return result
    }

    private nonisolated static let displayedLogKinds: Set<ReviewLogEntry.Kind> = [
        .agentMessage,
        .command,
        .commandOutput,
        .plan,
        .todoList,
        .reasoning,
        .reasoningSummary,
        .rawReasoning,
        .toolCall,
        .diagnostic,
        .error,
        .progress,
        .event,
        .contextCompaction,
    ]

    private nonisolated static let reviewOutputKinds: Set<ReviewLogEntry.Kind> = [
        .agentMessage,
        .plan,
        .reasoningSummary,
        .reasoning,
        .rawReasoning,
    ]

    private nonisolated static let activityKinds: Set<ReviewLogEntry.Kind> = [
        .command,
        .commandOutput,
        .toolCall,
        .progress,
        .event,
        .contextCompaction,
    ]

    private nonisolated static let cappedLogKinds: Set<ReviewLogEntry.Kind> = [
        .agentMessage,
        .commandOutput,
        .toolCall,
        .plan,
        .reasoningSummary,
        .rawReasoning,
        .diagnostic,
        .error,
    ]

    private nonisolated static let prefixTrimmableCappedKinds = cappedLogKinds.subtracting([.rawReasoning, .diagnostic, .error])

    private nonisolated static let logLimitBytes = 256 * 1024
}

private extension ReviewLogEntry {
    var isActiveCommandEntry: Bool {
        guard kind == .command else {
            return false
        }
        let status = metadata?.commandStatus ?? metadata?.status
        return status == "inProgress" || status == "running" || status == "started"
    }

    func closingActiveCommandEntry(status: String, completedAt: Date) -> ReviewLogEntry {
        let startedAt = metadata?.startedAt
        let durationMs = Self.durationMs(startedAt: startedAt, completedAt: completedAt)
            ?? metadata?.durationMs
        return ReviewLogEntry(
            kind: kind,
            groupID: groupID,
            replacesGroup: true,
            text: text,
            metadata: .init(
                sourceType: metadata?.sourceType ?? "commandExecution",
                title: metadata?.title,
                status: status,
                detail: metadata?.detail,
                itemID: metadata?.itemID ?? groupID,
                command: metadata?.command ?? Self.commandText(from: text),
                cwd: metadata?.cwd,
                exitCode: metadata?.exitCode,
                startedAt: startedAt,
                completedAt: completedAt,
                durationMs: durationMs,
                commandActions: metadata?.commandActions,
                commandStatus: status,
                namespace: metadata?.namespace,
                server: metadata?.server,
                tool: metadata?.tool,
                query: metadata?.query,
                path: metadata?.path,
                resultText: metadata?.resultText,
                errorText: metadata?.errorText
            ),
            audience: audience,
            timestamp: completedAt
        )
    }

    private static func durationMs(startedAt: Date?, completedAt: Date) -> Int? {
        guard let startedAt else {
            return nil
        }
        let milliseconds = completedAt.timeIntervalSince(startedAt) * 1000
        guard milliseconds.isFinite else {
            return nil
        }
        return max(0, Int(milliseconds.rounded()))
    }

    private static func commandText(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$ ") else {
            return trimmed.nilIfEmpty
        }
        return String(trimmed.dropFirst(2)).nilIfEmpty
    }
}
