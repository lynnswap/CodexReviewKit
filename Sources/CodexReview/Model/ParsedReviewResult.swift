import Foundation

public struct ParsedReviewResult: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable, Hashable {
        case hasFindings
        case noFindings
        case unknown
    }

    public enum Source: String, Codable, Sendable, Hashable {
        case parsedFinalReviewText
        case unrecognizedFindingBlock
        case notAvailable
    }

    public struct Finding: Codable, Sendable, Hashable {
        public struct Location: Codable, Sendable, Hashable {
            public var path: String
            public var startLine: Int
            public var endLine: Int

            public init(path: String, startLine: Int, endLine: Int) {
                self.path = path
                self.startLine = startLine
                self.endLine = endLine
            }
        }

        public var title: String
        public var body: String
        public var priority: Int?
        public var location: Location?
        public var rawText: String

        public init(
            title: String,
            body: String,
            priority: Int? = nil,
            location: Location? = nil,
            rawText: String
        ) {
            self.title = title
            self.body = body
            self.priority = priority
            self.location = location
            self.rawText = rawText
        }
    }

    public static let currentParserVersion = 6

    public var state: State
    public var findingCount: Int?
    public var findings: [Finding]
    public var source: Source
    public var parserVersion: Int

    public init(
        state: State,
        findingCount: Int?,
        findings: [Finding],
        source: Source,
        parserVersion: Int = Self.currentParserVersion
    ) {
        self.state = state
        self.findingCount = findingCount
        self.findings = findings
        self.source = source
        self.parserVersion = parserVersion
    }

    public static func notAvailable() -> ParsedReviewResult {
        ParsedReviewResult(
            state: .unknown,
            findingCount: nil,
            findings: [],
            source: .notAvailable
        )
    }

    public static func parse(finalReviewText text: String?) -> ParsedReviewResult {
        guard let text = text.flatMap(ReviewFinalResult.normalizedText) else {
            return notAvailable()
        }

        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let (formatted, codeLines, headings) = markdownFindingLines(lines)
        let legacyHeaderIndex = lines.indices.first {
            !codeLines.contains($0) && isLegacyFindingHeader(in: lines, at: $0)
        }
        var currentFindingLines: [Int] = []
        for index in lines.indices where !codeLines.contains(index) {
            if formatted[index] != nil || isCurrentFindingCandidate(
                in: lines, at: index, acceptsCompleteTitle: currentFindingLines.isEmpty || currentFindingLines.last == index - 1
            ) {
                currentFindingLines.append(index)
            }
        }
        if let headerIndex = legacyHeaderIndex,
           currentFindingLines.first.map({ headerIndex < $0 }) != false
        {
            return parseLegacyFindings(in: lines.dropFirst(headerIndex + 1))
        }

        if currentFindingLines.isEmpty == false {
            return parseCurrentFindings(in: lines, at: currentFindingLines, formatted: formatted, headings: headings)
        }

        if isExplicitNoFindings(lines) {
            return ParsedReviewResult(
                state: .noFindings,
                findingCount: 0,
                findings: [],
                source: .parsedFinalReviewText
            )
        }

        return unrecognizedResult()
    }

    private static func parseLegacyFindings(
        in lines: ArraySlice<String>
    ) -> ParsedReviewResult {
        var findings: [ParsedReviewResult.Finding] = []
        var current: FindingBuilder?
        var malformed = false

        for line in lines {
            if let finding = parseFindingLine(
                line,
                requiresBullet: true,
                requiresPriority: false
            ) {
                if let built = current?.build() {
                    findings.append(built)
                }
                current = FindingBuilder(
                    findingLine: line,
                    finding: finding,
                    bodyStyle: .indented
                )
                continue
            }

            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }

            guard line.hasPrefix("  "), current != nil else {
                malformed = true
                continue
            }

            current?.appendBodyLine(String(line.dropFirst(2)))
        }

        if let built = current?.build() {
            findings.append(built)
        }

        guard malformed == false, findings.isEmpty == false else {
            return unrecognizedResult()
        }

        return findingsResult(findings)
    }

    private static func parseCurrentFindings(
        in lines: [String],
        at findingLineIndices: [Int],
        formatted: [Int: String],
        headings: IndexSet
    ) -> ParsedReviewResult {
        let parsedLines = findingLineIndices.map { index in
            (
                index: index,
                line: lines[index],
                finding: parseFindingLine(
                    formatted[index] ?? lines[index],
                    requiresBullet: false,
                    requiresPriority: true
                )
            )
        }
        guard parsedLines.allSatisfy({ $0.finding != nil }) else {
            return unrecognizedResult()
        }

        var findings: [ParsedReviewResult.Finding] = []
        for (offset, parsedLine) in parsedLines.enumerated() {
            guard let finding = parsedLine.finding else {
                return unrecognizedResult()
            }
            let nextFinding = parsedLines.dropFirst(offset + 1).first?.index ?? lines.endIndex
            let endIndex = min(nextFinding, headings.integerGreaterThan(parsedLine.index) ?? lines.endIndex)
            var builder = FindingBuilder(
                findingLine: parsedLine.line.trimmingCharacters(in: .whitespaces),
                finding: finding,
                bodyStyle: .plain
            )
            for line in currentFindingBodyParagraph(
                lines[(parsedLine.index + 1)..<endIndex]
            ) {
                builder.appendBodyLine(line)
            }
            findings.append(builder.build())
        }

        return findingsResult(findings)
    }

    private static func currentFindingBodyParagraph(
        _ lines: ArraySlice<String>
    ) -> [String] {
        var bodyLines: [String] = []
        var started = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if started {
                    break
                }
                continue
            }
            started = true
            bodyLines.append(trimmed)
        }
        return bodyLines
    }

    private static func findingsResult(
        _ findings: [ParsedReviewResult.Finding]
    ) -> ParsedReviewResult {
        return ParsedReviewResult(
            state: .hasFindings,
            findingCount: findings.count,
            findings: findings,
            source: .parsedFinalReviewText
        )
    }

    private static func isFindingHeader(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "Review comment:" || trimmed == "Full review comments:"
    }

    private static func isLegacyFindingHeader(
        in lines: [String],
        at index: Int
    ) -> Bool {
        guard isFindingHeader(lines[index]) else {
            return false
        }
        return lines[(index + 1)...].first { line in
            line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }.flatMap {
            parseFindingLine($0, requiresBullet: true, requiresPriority: false)
        } != nil
    }

    private static func isExplicitNoFindings(_ lines: [String]) -> Bool {
        guard let firstLine = lines.lazy
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { $0.isEmpty == false })
        else {
            return false
        }
        return [
            "No findings.",
            "No findings",
            "No correctness issues found.",
            "No correctness issues found in the touched files.",
        ].contains(firstLine)
    }

    /// Use Markdown block and emphasis boundaries to distinguish finding titles from examples.
    /// Keep the original link syntax for the same destination checks used by plain findings.
    private static func markdownFindingLines(_ lines: [String]) -> ([Int: String], IndexSet, IndexSet) {
        guard lines.contains(where: { $0.contains("[P") }) else { return ([:], [], []) }
        let markdown = lines.joined(separator: "\n")
        let starts = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(\.startIndex)
        // Inline source line numbers can lag after escaped hard breaks. The source range
        // still points to the original characters, including inside nested code blocks.
        func lineIndex(containing index: String.Index) -> Int {
            var lower = 0
            var upper = starts.count
            while lower + 1 < upper {
                let middle = lower + (upper - lower) / 2
                if starts[middle] <= index { lower = middle } else { upper = middle }
            }
            return lower
        }
        guard let document = try? AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .full, appliesSourcePositionAttributes: true
        )) else { return ([:], [], []) }
        var findings: [Int: String] = [:]
        var hardBreakLines = IndexSet()
        var lastTextLine: Int?
        for run in document.runs {
            if run.inlinePresentationIntent?.contains(.lineBreak) == true, let lastTextLine {
                hardBreakLines.insert(lastTextLine)
            } else if let position = run.markdownSourcePosition,
                      let range = Range<String.Index>(position, in: markdown), !range.isEmpty {
                lastTextLine = lineIndex(containing: markdown.index(before: range.upperBound))
            }
        }
        var codeLines = IndexSet()
        var previousBlock: Int?
        var headings = IndexSet()
        for run in document.runs {
            guard let components = run.presentationIntent?.components, let block = components.first,
                  let position = run.markdownSourcePosition,
                  let range = Range<String.Index>(position, in: markdown), !range.isEmpty else { continue }
            let index = lineIndex(containing: range.lowerBound)
            let end = lineIndex(containing: markdown.index(before: range.upperBound))
            if components.count == 1, case .header = block.kind { headings.insert(index) }
            if run.inlinePresentationIntent?.contains(.code) == true, index < end {
                codeLines.insert(integersIn: (index + 1)...end)
            }
            if case .codeBlock = block.kind {
                codeLines.insert(integersIn: index...end)
                continue
            }
            defer { previousBlock = block.identity }
            guard parsePriority(String(document[run.range].characters.prefix(4))) != nil else { continue }
            var raw = lines[index].trimmingCharacters(in: .whitespaces)
            if hardBreakLines.contains(index), hasBackslashBreak(lines[index]) { raw.removeLast() }
            if components.count != 1 {
                guard components.count == 3, case .listItem = components[1].kind,
                      case .paragraph = block.kind, let space = raw.firstIndex(where: \.isWhitespace)
                else { continue }
                raw = raw[space...].trimmingCharacters(in: .whitespaces)
                guard raw.hasPrefix("**[P") || raw.hasPrefix("__[P") else { continue }
            }
            switch block.kind {
            case .header:
                guard raw.first == "#" else { continue }
            case .paragraph:
                guard previousBlock != block.identity || findings[index - 1] != nil else { continue }
                if lines[index].hasPrefix("[P") {
                    if previousBlock == block.identity,
                       parseFindingLine(raw, requiresBullet: false, requiresPriority: true) == nil { continue }
                    findings[index] = raw
                    continue
                }
                guard (raw.hasPrefix("**[P") || raw.hasPrefix("__[P")), run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
                else { continue }
            default:
                continue
            }
            // Formatted priority labels also appear in explanations. A validated location
            // is what distinguishes a formatted finding from that prose.
            guard let content = renderedFindingLine(raw),
                  parseFindingLine(content, requiresBullet: false, requiresPriority: true) != nil
            else { continue }
            findings[index] = content
        }
        return (findings, codeLines, headings)
    }

    private static func hasBackslashBreak(_ line: String) -> Bool {
        !line.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2)
    }

    private static func renderedFindingLine(_ raw: String) -> String? {
        guard let rendered = try? AttributedString(markdown: raw) else { return nil }
        let text = String(rendered.characters)
        guard let separator = text.range(of: " — ", options: .backwards) else { return nil }
        let title = text[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
        guard parsePriority(String(title)) != nil,
              let dash = raw.range(of: " — ", options: .backwards) else { return nil }
        var source = raw[dash.upperBound...].trimmingCharacters(in: .whitespaces)
        if raw.hasPrefix("#") {
            let hashes = source.reversed().prefix(while: { $0 == "#" })
            if !hashes.isEmpty, source.dropLast(hashes.count).last?.isWhitespace == true {
                source = source.dropLast(hashes.count).trimmingCharacters(in: .whitespaces)
            }
        }
        // The location is a literal protocol token. Only unwrap the emphasis at its
        // boundaries, as filenames may themselves contain Markdown punctuation.
        let titleOpensStrong = rendered.range(of: " — ", options: .backwards).map {
            rendered[$0].runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        } ?? false
        let headingContent = raw.drop(while: { $0 == "#" }).drop(while: \.isWhitespace)
        if titleOpensStrong, let delimiter = ["**", "__"].first(where: { headingContent.hasPrefix($0) }) {
            source = removingClosingEmphasis(from: source[...], delimiter: delimiter) ?? source
        }
        return title + " — " + source
    }

    private static func removingClosingEmphasis(from token: Substring, delimiter: String) -> String? {
        guard let close = token.range(of: delimiter, options: .backwards) else { return nil }
        let suffix = token[close.upperBound...]
        guard suffix.isEmpty || (suffix.first == ":" && !suffix.dropFirst().contains(":")) else { return nil }
        return String(token[..<close.lowerBound] + suffix)
    }

    private static func isCurrentFindingCandidate(
        in lines: [String],
        at index: Int,
        acceptsCompleteTitle: Bool
    ) -> Bool {
        let line = index == lines.startIndex ? lines[index].trimmingCharacters(in: .whitespaces) : lines[index]
        guard line.first?.isWhitespace != true else {
            return false
        }
        if index > lines.startIndex,
           lines[index - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        {
            return acceptsCompleteTitle && parseFindingLine(line, requiresBullet: false, requiresPriority: true) != nil
        }
        let content = line.hasPrefix("- ") ? String(line.dropFirst(2)) : line
        return parsePriority(content) != nil
    }

    private static func parseFindingLine(
        _ line: String,
        requiresBullet: Bool,
        requiresPriority: Bool
    ) -> ParsedFindingLine? {
        let content: String
        if requiresBullet {
            guard line.hasPrefix("- ") else {
                return nil
            }
            content = String(line.dropFirst(2))
        } else {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            content = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
        }
        let delimiter = " \u{2014} "
        guard let delimiterRange = content.range(of: delimiter, options: .backwards) else {
            return nil
        }

        let title = String(content[..<delimiterRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let locationText = String(content[delimiterRange.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let priority = parsePriority(title)
        guard title.isEmpty == false,
              requiresPriority == false || priority != nil,
              let location = parseLocation(locationText)
        else {
            return nil
        }

        return ParsedFindingLine(
            title: title,
            priority: priority,
            location: location
        )
    }

    private static func parseLocation(_ text: String) -> ParsedReviewResult.Finding.Location? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let delimiter = ["**", "__"].first(where: { text.hasPrefix($0) }) {
            let token = text.dropFirst(delimiter.count)
            if token.hasSuffix(delimiter) || !hasMarkedPathComponent(text, delimiter: delimiter) {
                text = removingClosingEmphasis(from: token, delimiter: delimiter) ?? text
            }
        }
        if hasCompleteMarkdownLinkShape(text) {
            return parseMarkdownLinkLocation(text)
        }

        guard let text = inlineCodeOrPlainLocationText(from: text) else {
            return nil
        }
        return parseBareLocation(text)
    }

    // Do not pair delimiters across directories when one pair already belongs
    // to a single component, as in __generated/src/__init__:3. The contents
    // of a wrapped path (including __init__.py) are literal filename data.
    private static func hasMarkedPathComponent(_ text: String, delimiter: String) -> Bool {
        guard let colon = text.lastIndex(of: ":") else { return false }
        let path = text[..<colon]
        guard let firstSlash = path.firstIndex(of: "/"), let lastSlash = path.lastIndex(of: "/") else {
            // A bare __name__ is also a valid filename. Keep it literal unless
            // the emphasis includes the line number.
            return delimiter == "__"
        }
        let first = path[..<firstSlash].dropFirst(delimiter.count)
        let last = path[path.index(after: lastSlash)...].dropLast(delimiter.count)
        return (first.hasSuffix(delimiter) && !first.dropLast(delimiter.count).contains(delimiter))
            || (last.hasPrefix(delimiter) && !last.dropFirst(delimiter.count).contains(delimiter))
    }

    private static func parseBareLocation(
        _ text: String
    ) -> ParsedReviewResult.Finding.Location? {
        guard let colonIndex = text.lastIndex(of: ":")
        else {
            return nil
        }
        let path = String(text[..<colonIndex])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rangeText = String(text[text.index(after: colonIndex)...])
        let parts = rangeText.split(maxSplits: 1, omittingEmptySubsequences: false) {
            $0 == "-" || $0 == "–"
        }
        guard let startText = parts.first,
              let startLine = Int(startText),
              let endLine = parts.count == 1 ? startLine : Int(parts[1]),
              path.isEmpty == false,
              startLine > 0,
              endLine >= startLine
        else {
            return nil
        }

        return ParsedReviewResult.Finding.Location(
            path: path,
            startLine: startLine,
            endLine: endLine
        )
    }

    private static func inlineCodeOrPlainLocationText(from text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let startsWithBacktick = text.first == "`"
        let endsWithBacktick = text.last == "`"
        switch (startsWithBacktick, endsWithBacktick) {
        case (false, false):
            return text.contains("`") ? nil : text
        case (true, true):
            let content = text.dropFirst().dropLast()
            guard content.isEmpty == false, content.contains("`") == false else {
                return nil
            }
            return String(content)
        case (true, false), (false, true):
            return nil
        }
    }

    private static func hasCompleteMarkdownLinkShape(_ text: String) -> Bool {
        text.first == "[" && text.last == ")" && text.contains("](")
    }

    private static func parseMarkdownLinkLocation(
        _ text: String
    ) -> ParsedReviewResult.Finding.Location? {
        guard let link = parseSimpleMarkdownLink(text),
              let destinationLocation = parseLinkDestination(link.destination),
              let destinationPath = parseLocalFilePath(destinationLocation.path),
              hasURIScheme(destinationPath) == false,
              markdownLinkLabel(
                link.label,
                matchesDestinationPath: destinationPath,
                location: destinationLocation
              )
        else {
            return nil
        }

        return ParsedReviewResult.Finding.Location(
            path: destinationPath,
            startLine: destinationLocation.startLine,
            endLine: destinationLocation.endLine
        )
    }

    private static func parseLinkDestination(_ destination: String) -> Finding.Location? {
        guard let fragment = destination.firstIndex(of: "#") else {
            return parseBareLocation(destination)
        }
        let anchor = destination[fragment...]
        guard let match = anchor.wholeMatch(of: /#L([0-9]+)(?:-L([0-9]+))?/),
              let first = Int(match.1),
              let last = Int(match.2 ?? match.1),
              first > 0, last >= first else { return nil }
        let path = String(destination[..<fragment])
        guard !path.isEmpty else { return nil }
        return .init(path: path, startLine: first, endLine: last)
    }

    private static func markdownLinkLabel(
        _ label: String,
        matchesDestinationPath destinationPath: String,
        location destinationLocation: ParsedReviewResult.Finding.Location
    ) -> Bool {
        if labelPathMatchesDestination(label, destinationPath: destinationPath) {
            return true
        }
        guard let labelLocation = parseBareLocation(label),
              labelLocation.startLine == destinationLocation.startLine,
              labelLocation.endLine == destinationLocation.endLine
        else {
            return false
        }
        return labelPathMatchesDestination(
            labelLocation.path,
            destinationPath: destinationPath
        )
    }

    private static func labelPathMatchesDestination(
        _ labelPath: String,
        destinationPath: String
    ) -> Bool {
        destinationPath == labelPath || destinationPath.hasSuffix("/\(labelPath)")
    }

    private static func parseSimpleMarkdownLink(
        _ text: String
    ) -> (label: String, destination: String)? {
        guard text.first == "[",
              text.last == ")",
              let delimiterRange = text.range(of: "]("),
              text[delimiterRange.upperBound..<text.index(before: text.endIndex)]
                .contains("](") == false
        else {
            return nil
        }

        let labelStart = text.index(after: text.startIndex)
        let label = String(text[labelStart..<delimiterRange.lowerBound])
        let destination = String(
            text[delimiterRange.upperBound..<text.index(before: text.endIndex)]
        )
        let unsupportedLabelSyntax = CharacterSet(charactersIn: "[]`\\<>")
        let unsupportedDestinationSyntax = CharacterSet(charactersIn: "[]()`\\<>\"'")
        guard label.isEmpty == false,
              label == label.trimmingCharacters(in: .whitespacesAndNewlines),
              containsASCIIControl(label) == false,
              label.rangeOfCharacter(from: unsupportedLabelSyntax) == nil,
              markdownChangesVisibleText(label) == false,
              destination.isEmpty == false,
              destination.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              containsASCIIControl(destination) == false,
              destination.rangeOfCharacter(from: unsupportedDestinationSyntax) == nil,
              containsMarkdownEntityReference(destination) == false
        else {
            return nil
        }
        return (label, destination)
    }

    private static func markdownChangesVisibleText(_ text: String) -> Bool {
        guard let rendered = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return true
        }
        return String(rendered.characters) != text
    }

    private static func containsMarkdownEntityReference(_ text: String) -> Bool {
        var searchStart = text.startIndex
        while let ampersandIndex = text[searchStart...].firstIndex(of: "&"),
              let semicolonIndex = text[ampersandIndex...].firstIndex(of: ";")
        {
            let candidate = text[ampersandIndex...semicolonIndex]
            if candidate.dropFirst().contains("&") {
                searchStart = text.index(after: ampersandIndex)
                continue
            }

            let body = candidate.dropFirst().dropLast()
            let hasEntityLexicalShape = body.isEmpty == false
                && body.unicodeScalars.allSatisfy { scalar in
                    isASCIILetter(scalar)
                        || (48...57).contains(scalar.value)
                        || scalar.value == 35
                }
            if hasEntityLexicalShape,
               markdownChangesVisibleText(String(candidate))
            {
                return true
            }
            searchStart = text.index(after: semicolonIndex)
        }
        return false
    }

    private static func parseLocalFilePath(_ encodedPath: String) -> String? {
        // Keep default URLComponents parsing for raw Unicode. The wrapper grammar and
        // removingPercentEncoding reject the invalid input that default parsing repairs.
        guard let decodedPath = encodedPath.removingPercentEncoding,
              let components = URLComponents(string: encodedPath),
              components.scheme == nil,
              components.user == nil,
              components.password == nil,
              components.host == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.path == decodedPath,
              decodedPath.isEmpty == false,
              decodedPath.hasPrefix("//") == false,
              containsASCIIControl(decodedPath) == false
        else {
            return nil
        }
        return decodedPath
    }

    private static func containsASCIIControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.value < 32 || scalar.value == 127
        }
    }

    private static func hasURIScheme(_ path: String) -> Bool {
        guard let colonIndex = path.firstIndex(of: ":") else {
            return false
        }
        let scheme = path[..<colonIndex].unicodeScalars
        guard let first = scheme.first, isASCIILetter(first) else {
            return false
        }
        return scheme.dropFirst().allSatisfy { scalar in
            isASCIILetter(scalar)
                || (48...57).contains(scalar.value)
                || scalar.value == 43
                || scalar.value == 45
                || scalar.value == 46
        }
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }

    private static func parsePriority(_ title: String) -> Int? {
        guard title.count >= 4,
              title.first == "[",
              title[title.index(after: title.startIndex)] == "P",
              title[title.index(title.startIndex, offsetBy: 3)] == "]"
        else {
            return nil
        }

        let digitIndex = title.index(title.startIndex, offsetBy: 2)
        guard let priority = Int(String(title[digitIndex])),
              (0...3).contains(priority)
        else {
            return nil
        }
        return priority
    }

    private static func unrecognizedResult() -> ParsedReviewResult {
        ParsedReviewResult(
            state: .unknown,
            findingCount: nil,
            findings: [],
            source: .unrecognizedFindingBlock
        )
    }
}

private struct ParsedFindingLine {
    var title: String
    var priority: Int?
    var location: ParsedReviewResult.Finding.Location
}

private struct FindingBuilder {
    enum BodyStyle {
        case indented
        case plain
    }

    var findingLine: String
    var finding: ParsedFindingLine
    var bodyStyle: BodyStyle
    var bodyLines: [String] = []

    mutating func appendBodyLine(_ line: String) {
        bodyLines.append(line)
    }

    func build() -> ParsedReviewResult.Finding {
        let body = bodyLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLines = [findingLine] + bodyLines.map { line in
            switch bodyStyle {
            case .indented: "  \(line)"
            case .plain: line
            }
        }
        return ParsedReviewResult.Finding(
            title: finding.title,
            body: body,
            priority: finding.priority,
            location: finding.location,
            rawText: rawLines.joined(separator: "\n")
        )
    }
}
