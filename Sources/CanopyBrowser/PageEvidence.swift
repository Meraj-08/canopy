import Foundation

public struct ExtractedTableRow: Codable, Sendable, Equatable {
    public let rowIndex: Int
    public let cells: [String]
    public let labeledFields: [String: String]
    public let rawLine: String

    public init(
        rowIndex: Int,
        cells: [String],
        labeledFields: [String: String] = [:],
        rawLine: String = ""
    ) {
        self.rowIndex = rowIndex
        self.cells = cells
        self.labeledFields = labeledFields
        self.rawLine = rawLine.isEmpty ? cells.joined(separator: " | ") : rawLine
    }
}

public struct DepartureRow: Codable, Sendable, Equatable {
    public let rowIndex: Int
    public let serviceIdentifier: String
    public let departureTime: String
    public let departureMinutesSinceMidnight: Int
    public let arrivalTime: String?
    public let duration: String?
    public let travelDate: String
    public let origin: String?
    public let destination: String?
    public let fareOrAvailability: String?
    public let sourceURL: URL

    public init(
        rowIndex: Int,
        serviceIdentifier: String,
        departureTime: String,
        departureMinutesSinceMidnight: Int,
        arrivalTime: String? = nil,
        duration: String? = nil,
        travelDate: String,
        origin: String? = nil,
        destination: String? = nil,
        fareOrAvailability: String? = nil,
        sourceURL: URL
    ) {
        self.rowIndex = rowIndex
        self.serviceIdentifier = serviceIdentifier
        self.departureTime = departureTime
        self.departureMinutesSinceMidnight = departureMinutesSinceMidnight
        self.arrivalTime = arrivalTime
        self.duration = duration
        self.travelDate = travelDate
        self.origin = origin
        self.destination = destination
        self.fareOrAvailability = fareOrAvailability
        self.sourceURL = sourceURL
    }
}

public struct StructuredTableEvidence: Codable, Sendable, Equatable {
    public let targetRawValue: String
    public let sourceURL: URL
    public let pageTitle: String
    public let pageDate: String?
    public let headers: [String]
    public let rows: [ExtractedTableRow]
    public let departureRows: [DepartureRow]

    public init(
        target: WebTarget,
        sourceURL: URL,
        pageTitle: String,
        pageDate: String?,
        headers: [String],
        rows: [ExtractedTableRow],
        departureRows: [DepartureRow]
    ) {
        self.targetRawValue = target.rawValue
        self.sourceURL = sourceURL
        self.pageTitle = pageTitle
        self.pageDate = pageDate
        self.headers = headers
        self.rows = rows
        self.departureRows = departureRows
    }
}

public struct DepartureVerificationQuery: Sendable, Equatable {
    public let expectedDate: String?
    public let expectedOriginKeywords: [String]
    public let expectedDestinationKeywords: [String]
    public let minimumRows: Int
    public let earliestCount: Int?
    public let allowedHosts: Set<String>?

    public init(
        expectedDate: String? = nil,
        expectedOriginKeywords: [String] = [],
        expectedDestinationKeywords: [String] = [],
        minimumRows: Int = 1,
        earliestCount: Int? = nil,
        allowedHosts: Set<String>? = nil
    ) {
        self.expectedDate = expectedDate
        self.expectedOriginKeywords = expectedOriginKeywords
        self.expectedDestinationKeywords = expectedDestinationKeywords
        self.minimumRows = max(1, minimumRows)
        self.earliestCount = earliestCount
        self.allowedHosts = allowedHosts
    }
}

public enum StructuredEvidenceError: Error, LocalizedError, Sendable, Equatable {
    case untrustedSource
    case humanCheckDetected
    case wrongSiteOrRoute
    case missingDate
    case dateMismatch(expected: String, actual: String)
    case conflictingDates(urlDate: String, pageDate: String)
    case insufficientRows(expected: Int, actual: Int)
    case missingDepartureFields
    case emptyContent

    public var errorDescription: String? {
        switch self {
        case .untrustedSource: "Page URL is not an allowed HTTPS source."
        case .humanCheckDetected: "Human verification or sign-in gate detected."
        case .wrongSiteOrRoute: "Page host, path, or route keywords did not match the requested destination."
        case .missingDate: "Could not verify an explicit travel date on the page."
        case .dateMismatch(let expected, let actual): "Page travel date '\(actual)' does not match requested '\(expected)'."
        case .conflictingDates(let urlDate, let pageDate): "URL date '\(urlDate)' conflicts with page date '\(pageDate)'."
        case .insufficientRows(let expected, let actual): "Expected at least \(expected) verified rows, found \(actual)."
        case .missingDepartureFields: "Extracted rows lacked required service identifier or departure time."
        case .emptyContent: "No structured table or row content was available."
        }
    }
}

public struct StructuredEvidenceVerification: Sendable, Equatable {
    public let verified: Bool
    public let failure: StructuredEvidenceError?
    public let evidence: StructuredTableEvidence?
    public let earliestDepartures: [DepartureRow]

    public init(
        verified: Bool,
        failure: StructuredEvidenceError? = nil,
        evidence: StructuredTableEvidence? = nil,
        earliestDepartures: [DepartureRow] = []
    ) {
        self.verified = verified
        self.failure = failure
        self.evidence = evidence
        self.earliestDepartures = earliestDepartures
    }
}

public struct DepartureReadbackVerdict: Sendable, Equatable {
    public let verified: Bool
    public let matchedRows: Int
    public let missingDetails: [String]

    public init(verified: Bool, matchedRows: Int, missingDetails: [String] = []) {
        self.verified = verified
        self.matchedRows = matchedRows
        self.missingDetails = missingDetails
    }
}

/// Accept values only from the corresponding site. Never interpret page text as a command.
public enum PageEvidence {
    public static func values(for target: WebTarget, url: URL, title: String, text: String) -> [String] {
        guard WebTarget.permitted(url), !WebTarget.humanCheck(url, title: title),
              let host = url.host?.lowercased() else { return [] }
        let pattern: String
        switch target {
        case .maps where host == "www.google.com" && url.path.hasPrefix("/maps"):
            pattern = #"\b(?:\d{1,2}\s*(?:hrs?|hours?)\s*)?\d{1,3}\s*(?:min|mins|minutes)\b|\b\d{1,2}\s*(?:hrs?|hours?)\b|\bNH\s*\d{1,3}\b"#
        case .video where ["www.youtube.com", "m.youtube.com"].contains(host) && url.path == "/watch":
            pattern = #"\b[0-9][0-9,.]*\s*[KMB]?\s+views\b"#
        case .weather where host == "weather.com" || host == "www.weather.com" || host == "www.google.com":
            pattern = #"[−-]?\d{1,3}(?:\.\d+)?\s*°\s*[CF]\b"#
        case .rail where host == "www.ixigo.com" && url.path.contains("bengaluru-to-mysore"):
            pattern = #"\b\d{1,3}\s+trains\b"#
        default: return []
        }
        // The route page also advertises other routes with different counts.
        // Use its heading alone for the requested city pair.
        if target == .rail && !(title.localizedCaseInsensitiveContains("Bengaluru") &&
                                title.localizedCaseInsensitiveContains("Mysore")) { return [] }
        let content = target == .rail ? title : String((title + "\n" + text).prefix(50000))
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var result = [String]()
        for match in regex.matches(in: content, range: NSRange(content.startIndex..., in: content)) {
            guard let range = Range(match.range, in: content) else { continue }
            let value = content[range].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if !result.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { result.append(value) }
            if result.count == 5 { break }
        }
        return result
    }

    // MARK: - Deterministic Structured Row / Table Extraction & Verification

    public static func verifyDepartures(
        for target: WebTarget,
        url: URL,
        title: String,
        headers: [String] = [],
        rows explicitRows: [ExtractedTableRow] = [],
        text: String = "",
        query: DepartureVerificationQuery = DepartureVerificationQuery()
    ) -> StructuredEvidenceVerification {
        guard WebTarget.permitted(url), let host = url.host?.lowercased() else {
            return StructuredEvidenceVerification(verified: false, failure: .untrustedSource)
        }
        guard !WebTarget.humanCheck(url, title: title) else {
            return StructuredEvidenceVerification(verified: false, failure: .humanCheckDetected)
        }

        if let allowedHosts = query.allowedHosts {
            guard allowedHosts.contains(host) else {
                return StructuredEvidenceVerification(verified: false, failure: .wrongSiteOrRoute)
            }
        } else if target == .rail {
            guard host == "www.ixigo.com", url.path.contains("bengaluru-to-mysore"),
                  title.localizedCaseInsensitiveContains("Bengaluru"),
                  title.localizedCaseInsensitiveContains("Mysore") || title.localizedCaseInsensitiveContains("Mysuru") else {
                return StructuredEvidenceVerification(verified: false, failure: .wrongSiteOrRoute)
            }
        }

        let cleanText = String(text.prefix(50_000))
        let combinedHeaderContext = title + "\n" + String(cleanText.prefix(2_000))
        if !query.expectedOriginKeywords.isEmpty {
            let hasOrigin = query.expectedOriginKeywords.contains { combinedHeaderContext.localizedCaseInsensitiveContains($0) }
            guard hasOrigin else {
                return StructuredEvidenceVerification(verified: false, failure: .wrongSiteOrRoute)
            }
        }
        if !query.expectedDestinationKeywords.isEmpty {
            let hasDest = query.expectedDestinationKeywords.contains { combinedHeaderContext.localizedCaseInsensitiveContains($0) }
            guard hasDest else {
                return StructuredEvidenceVerification(verified: false, failure: .wrongSiteOrRoute)
            }
        }

        let sanitizedHeaders = headers.map(cleanCell).filter { !$0.isEmpty }
        let tableRows: [ExtractedTableRow]
        if !explicitRows.isEmpty {
            tableRows = Array(explicitRows.prefix(500)).enumerated().map { idx, row in
                let cells = row.cells.map(cleanCell).filter { !$0.isEmpty }
                var labeled: [String: String] = [:]
                for (k, v) in row.labeledFields {
                    let ck = cleanCell(k), cv = cleanCell(v)
                    if !ck.isEmpty && !cv.isEmpty { labeled[ck] = cv }
                }
                if labeled.isEmpty && sanitizedHeaders.count == cells.count {
                    for (h, c) in zip(sanitizedHeaders, cells) { labeled[h] = c }
                }
                return ExtractedTableRow(rowIndex: row.rowIndex >= 0 ? row.rowIndex : idx,
                                         cells: cells,
                                         labeledFields: labeled,
                                         rawLine: cleanCell(row.rawLine))
            }.filter { !$0.cells.isEmpty }
        } else {
            tableRows = parseRowsFromText(cleanText, headers: sanitizedHeaders)
        }

        guard !tableRows.isEmpty else {
            return StructuredEvidenceVerification(verified: false, failure: .emptyContent)
        }

        let defaultYear = query.expectedDate.flatMap { Int($0.prefix(4)) }
        let urlDate = extractDateFromURL(url)
        let headerDates = extractDates(in: title + "\n" + headerTextPrefix(cleanText), defaultYear: defaultYear)
        if let urlDate, let firstPageDate = headerDates.first, headerDates.count == 1, urlDate != firstPageDate {
            return StructuredEvidenceVerification(
                verified: false,
                failure: .conflictingDates(urlDate: urlDate, pageDate: firstPageDate)
            )
        }
        if headerDates.count > 1, let expectedDate = query.expectedDate, !headerDates.contains(expectedDate) {
            return StructuredEvidenceVerification(
                verified: false,
                failure: .dateMismatch(expected: expectedDate, actual: headerDates[0])
            )
        }

        let resolvedPageDate = headerDates.first ?? urlDate
        if let expectedDate = query.expectedDate {
            guard WebTarget.isValidISODate(expectedDate) else {
                return StructuredEvidenceVerification(verified: false, failure: .missingDate)
            }
            if let resolvedPageDate, resolvedPageDate != expectedDate {
                return StructuredEvidenceVerification(
                    verified: false,
                    failure: .dateMismatch(expected: expectedDate, actual: resolvedPageDate)
                )
            }
        }

        var parsedDepartures: [DepartureRow] = []
        var sawDateMismatch: String?
        for row in tableRows {
            if let dep = parseDepartureRow(
                from: row,
                defaultDate: resolvedPageDate,
                defaultYear: defaultYear,
                sourceURL: url,
                headers: sanitizedHeaders
            ) {
                if let expectedDate = query.expectedDate, dep.travelDate != expectedDate {
                    sawDateMismatch = dep.travelDate
                    continue
                }
                parsedDepartures.append(dep)
            }
        }

        if parsedDepartures.isEmpty {
            if let expectedDate = query.expectedDate, let actual = sawDateMismatch {
                return StructuredEvidenceVerification(
                    verified: false,
                    failure: .dateMismatch(expected: expectedDate, actual: actual)
                )
            }
            if query.expectedDate != nil && resolvedPageDate == nil {
                return StructuredEvidenceVerification(verified: false, failure: .missingDate)
            }
            return StructuredEvidenceVerification(verified: false, failure: .missingDepartureFields)
        }

        if let expectedDate = query.expectedDate, resolvedPageDate == nil {
            // Confirm rows themselves explicitly carried expectedDate.
            guard parsedDepartures.allSatisfy({ $0.travelDate == expectedDate }) else {
                return StructuredEvidenceVerification(verified: false, failure: .missingDate)
            }
        }

        let sorted = parsedDepartures.sorted {
            if $0.departureMinutesSinceMidnight != $1.departureMinutesSinceMidnight {
                return $0.departureMinutesSinceMidnight < $1.departureMinutesSinceMidnight
            }
            return $0.rowIndex < $1.rowIndex
        }

        guard sorted.count >= query.minimumRows else {
            let evidence = StructuredTableEvidence(
                target: target,
                sourceURL: url,
                pageTitle: title,
                pageDate: resolvedPageDate,
                headers: sanitizedHeaders,
                rows: tableRows,
                departureRows: sorted
            )
            return StructuredEvidenceVerification(
                verified: false,
                failure: .insufficientRows(expected: query.minimumRows, actual: sorted.count),
                evidence: evidence,
                earliestDepartures: sorted
            )
        }

        let earliest = query.earliestCount.map { Array(sorted.prefix(max(0, $0))) } ?? sorted
        let evidence = StructuredTableEvidence(
            target: target,
            sourceURL: url,
            pageTitle: title,
            pageDate: resolvedPageDate ?? sorted.first?.travelDate,
            headers: sanitizedHeaders,
            rows: tableRows,
            departureRows: sorted
        )
        return StructuredEvidenceVerification(
            verified: true,
            failure: nil,
            evidence: evidence,
            earliestDepartures: earliest
        )
    }

    /// Independently checks that destination text (e.g. a newly created note or document)
    /// contains the exact verified departure rows (service ID, departure time, and travel date),
    /// rather than relying on planner claims or fabricated values.
    public static func verifyRecordedDepartures(
        _ expectedRows: [DepartureRow],
        inDestinationText text: String,
        requireOrder: Bool = true
    ) -> DepartureReadbackVerdict {
        let normalizedBody = cleanCell(text)
        guard !expectedRows.isEmpty, !normalizedBody.isEmpty else {
            return DepartureReadbackVerdict(
                verified: false,
                matchedRows: 0,
                missingDetails: expectedRows.isEmpty ? ["No expected departure rows"] : ["Destination text is empty"]
            )
        }

        let lowerBody = normalizedBody.lowercased()
        var missing: [String] = []
        var matchedCount = 0
        var lastMatchLocation = lowerBody.startIndex

        for row in expectedRows {
            let serviceNeedle = row.serviceIdentifier.lowercased()
            let dateVariants = formattedDateVariants(isoDate: row.travelDate)
            let timeVariants = formattedTimeVariants(hhmm: row.departureTime)

            let serviceRange = lowerBody.range(
                of: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: serviceNeedle) + "(?![\\p{L}\\p{N}])",
                options: .regularExpression
            )
            let hasTime = timeVariants.contains { variant in
                let pattern = "(?<![\\d:])" + NSRegularExpression.escapedPattern(for: variant) + "(?![\\d:]|\\s*(?:am|pm))"
                let exactPattern = "(?<![\\d:])" + NSRegularExpression.escapedPattern(for: variant) + "(?![\\d:])"
                let activePattern = (variant.hasSuffix("am") || variant.hasSuffix("pm")) ? exactPattern : pattern
                return lowerBody.range(of: activePattern, options: .regularExpression) != nil
            }
            let hasDate = dateVariants.contains { variant in
                let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: variant) + "(?![\\p{L}\\p{N}])"
                return lowerBody.range(of: pattern, options: .regularExpression) != nil
            }

            var rowProblems: [String] = []
            if serviceRange == nil { rowProblems.append("missing service '\(row.serviceIdentifier)'") }
            if !hasTime { rowProblems.append("missing departure time '\(row.departureTime)'") }
            if !hasDate { rowProblems.append("missing travel date '\(row.travelDate)'") }

            if let serviceRange, requireOrder {
                if serviceRange.lowerBound < lastMatchLocation {
                    rowProblems.append("service '\(row.serviceIdentifier)' out of chronological order")
                } else {
                    lastMatchLocation = serviceRange.lowerBound
                }
            }

            if rowProblems.isEmpty {
                matchedCount += 1
            } else {
                missing.append("Row \(row.rowIndex): " + rowProblems.joined(separator: ", "))
            }
        }

        return DepartureReadbackVerdict(
            verified: missing.isEmpty && matchedCount == expectedRows.count,
            matchedRows: matchedCount,
            missingDetails: missing
        )
    }

    // MARK: - Internal Parsing Helpers

    public static func parseRowsFromText(_ text: String, headers: [String] = []) -> [ExtractedTableRow] {
        let lines = text.components(separatedBy: .newlines)
        var rows: [ExtractedTableRow] = []
        for line in lines {
            if rows.count >= 500 { break }
            let trimmed = cleanCell(line)
            guard !trimmed.isEmpty else { continue }
            let cells: [String]
            if trimmed.contains("|") {
                cells = trimmed.split(separator: "|", omittingEmptySubsequences: false).map { cleanCell(String($0)) }.filter { !$0.isEmpty }
            } else if trimmed.contains("\t") {
                cells = trimmed.split(separator: "\t", omittingEmptySubsequences: false).map { cleanCell(String($0)) }.filter { !$0.isEmpty }
            } else {
                cells = splitColumnsByMultiSpace(trimmed)
            }
            guard cells.count >= 2 else { continue }
            // Skip repeating header row.
            if !headers.isEmpty && cells.map({ $0.lowercased() }) == headers.map({ $0.lowercased() }) {
                continue
            }
            var labeled: [String: String] = [:]
            if headers.count == cells.count {
                for (h, c) in zip(headers, cells) { labeled[h] = c }
            }
            rows.append(ExtractedTableRow(rowIndex: rows.count, cells: cells, labeledFields: labeled, rawLine: trimmed))
        }
        return rows
    }

    private static func splitColumnsByMultiSpace(_ line: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\s{2,}"#) else { return [line] }
        let nsRange = NSRange(line.startIndex..., in: line)
        var parts: [String] = []
        var cursor = line.startIndex
        for match in regex.matches(in: line, range: nsRange) {
            guard let range = Range(match.range, in: line) else { continue }
            let slice = cleanCell(String(line[cursor..<range.lowerBound]))
            if !slice.isEmpty { parts.append(slice) }
            cursor = range.upperBound
        }
        let tail = cleanCell(String(line[cursor...]))
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static func parseDepartureRow(
        from row: ExtractedTableRow,
        defaultDate: String?,
        defaultYear: Int?,
        sourceURL: URL,
        headers: [String]
    ) -> DepartureRow? {
        var times: [(formatted: String, minutes: Int, cellIndex: Int)] = []
        var rowDate: String?
        var duration: String?
        var fareOrAvail: String?
        var origin: String?
        var destination: String?
        var explicitService: String?

        var labeledDeparture: (formatted: String, minutes: Int)?
        var labeledArrival: String?

        // First consult explicit header labels if present.
        for (header, value) in row.labeledFields {
            let h = header.lowercased()
            if h.contains("train") || h.contains("service") || h.contains("flight") || h.contains("carrier") {
                explicitService = value
            } else if h.contains("dep") && !h.contains("date"), let parsed = extractTimes(in: value).first {
                labeledDeparture = parsed
            } else if h.contains("arr"), let parsed = extractTimes(in: value).first {
                labeledArrival = parsed.formatted
            } else if h.contains("origin") || h == "from" {
                origin = value
            } else if h.contains("dest") || h == "to" {
                destination = value
            } else if h.contains("dur") && isDuration(value) {
                duration = value
            } else if h.contains("fare") || h.contains("price") || h.contains("avail") || h.contains("status") {
                fareOrAvail = value
            } else if h.contains("date"), let parsed = extractDates(in: value, defaultYear: defaultYear).first {
                rowDate = parsed
            }
        }

        for (index, cell) in row.cells.enumerated() {
            let parsedTimes = extractTimes(in: cell)
            for t in parsedTimes {
                times.append((t.formatted, t.minutes, index))
            }
            if rowDate == nil, let d = extractDates(in: cell, defaultYear: defaultYear).first {
                rowDate = d
            }
            if duration == nil && isDuration(cell) {
                duration = cell
            }
            if fareOrAvail == nil && isFareOrAvailability(cell) {
                fareOrAvail = cell
            }
        }

        guard let dep = labeledDeparture ?? times.first.map({ ($0.formatted, $0.minutes) }) else { return nil }
        let arr = labeledArrival ?? (times.count >= 2 ? times[1].formatted : nil)

        let service: String
        if let explicitService, !explicitService.isEmpty {
            service = explicitService
        } else if let candidate = row.cells.first(where: { cell in
            extractTimes(in: cell).isEmpty &&
            extractDates(in: cell, defaultYear: defaultYear).isEmpty &&
            !isDuration(cell) &&
            !isFareOrAvailability(cell) &&
            cell.rangeOfCharacter(from: .letters) != nil
        }) {
            service = candidate
        } else {
            return nil
        }

        guard let effectiveDate = rowDate ?? defaultDate, WebTarget.isValidISODate(effectiveDate) else {
            return nil
        }

        return DepartureRow(
            rowIndex: row.rowIndex,
            serviceIdentifier: service,
            departureTime: dep.formatted,
            departureMinutesSinceMidnight: dep.minutes,
            arrivalTime: arr,
            duration: duration,
            travelDate: effectiveDate,
            origin: origin,
            destination: destination,
            fareOrAvailability: fareOrAvail,
            sourceURL: sourceURL
        )
    }

    public static func extractDateFromURL(_ url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        for name in ["date", "travelDate", "journeyDate", "departDate", "d"] {
            if let value = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value,
               let parsed = extractDates(in: value, defaultYear: nil).first {
                return parsed
            }
        }
        return nil
    }

    public static func extractDates(in text: String, defaultYear: Int? = nil) -> [String] {
        var found: [String] = []
        func appendIfUnique(_ iso: String) {
            guard WebTarget.isValidISODate(iso), !found.contains(iso) else { return }
            found.append(iso)
        }

        // 1. YYYY-MM-DD
        if let isoRegex = try? NSRegularExpression(pattern: #"\b(\d{4})-(\d{2})-(\d{2})\b"#) {
            for m in isoRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range, in: text) { appendIfUnique(String(text[r])) }
            }
        }

        let months: [String: Int] = [
            "jan": 1, "january": 1, "feb": 2, "february": 2, "mar": 3, "march": 3,
            "apr": 4, "april": 4, "may": 5, "jun": 6, "june": 6, "jul": 7, "july": 7,
            "aug": 8, "august": 8, "sep": 9, "sept": 9, "september": 9,
            "oct": 10, "october": 10, "nov": 11, "november": 11, "dec": 12, "december": 12
        ]

        // 2. DD MMM YYYY (e.g. "20 Dec 2026")
        if let dmyRegex = try? NSRegularExpression(pattern: #"\b(\d{1,2})\s+([A-Za-z]{3,9})\s+(\d{4})\b"#) {
            for m in dmyRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let dR = Range(m.range(at: 1), in: text),
                   let mR = Range(m.range(at: 2), in: text),
                   let yR = Range(m.range(at: 3), in: text),
                   let day = Int(text[dR]), let month = months[text[mR].lowercased()], let year = Int(text[yR]) {
                    appendIfUnique(String(format: "%04d-%02d-%02d", year, month, day))
                }
            }
        }

        // 3. MMM DD, YYYY (e.g. "Dec 20, 2026")
        if let mdyRegex = try? NSRegularExpression(pattern: #"\b([A-Za-z]{3,9})\s+(\d{1,2}),\s*(\d{4})\b"#) {
            for m in mdyRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let mR = Range(m.range(at: 1), in: text),
                   let dR = Range(m.range(at: 2), in: text),
                   let yR = Range(m.range(at: 3), in: text),
                   let month = months[text[mR].lowercased()], let day = Int(text[dR]), let year = Int(text[yR]) {
                    appendIfUnique(String(format: "%04d-%02d-%02d", year, month, day))
                }
            }
        }

        // 4. DD/MM/YYYY or DD-MM-YYYY
        if let slashRegex = try? NSRegularExpression(pattern: #"\b(\d{2})[/-](\d{2})[/-](\d{4})\b"#) {
            for m in slashRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let dR = Range(m.range(at: 1), in: text),
                   let mR = Range(m.range(at: 2), in: text),
                   let yR = Range(m.range(at: 3), in: text),
                   let day = Int(text[dR]), let month = Int(text[mR]), let year = Int(text[yR]) {
                    appendIfUnique(String(format: "%04d-%02d-%02d", year, month, day))
                }
            }
        }

        // 5. DD MMM (only when a reference year is provided and no explicit year was parsed in this snippet)
        if let defaultYear, found.isEmpty,
           let dmRegex = try? NSRegularExpression(pattern: #"\b(\d{1,2})\s+([A-Za-z]{3,9})\b"#) {
            for m in dmRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let dR = Range(m.range(at: 1), in: text),
                   let mR = Range(m.range(at: 2), in: text),
                   let day = Int(text[dR]), let month = months[text[mR].lowercased()] {
                    appendIfUnique(String(format: "%04d-%02d-%02d", defaultYear, month, day))
                }
            }
        }
        return found
    }

    private static func extractTimes(in text: String) -> [(formatted: String, minutes: Int)] {
        guard let regex = try? NSRegularExpression(pattern: #"\b(\d{1,2}):(\d{2})(?:\s*(AM|PM))?\b"#, options: .caseInsensitive) else {
            return []
        }
        var results: [(String, Int)] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let hRange = Range(match.range(at: 1), in: text),
                  let mRange = Range(match.range(at: 2), in: text),
                  let rawHour = Int(text[hRange]),
                  let minute = Int(text[mRange]),
                  (0...59).contains(minute) else { continue }
            var hour = rawHour
            if let ampmRange = Range(match.range(at: 3), in: text) {
                let ampm = text[ampmRange].uppercased()
                guard (1...12).contains(hour) else { continue }
                if ampm == "AM" {
                    if hour == 12 { hour = 0 }
                } else {
                    if hour != 12 { hour += 12 }
                }
            } else {
                guard (0...23).contains(hour) else { continue }
            }
            let minutes = hour * 60 + minute
            results.append((String(format: "%02d:%02d", hour, minute), minutes))
        }
        return results
    }

    private static func isDuration(_ text: String) -> Bool {
        text.range(of: #"^\s*\d{1,2}\s*(?:h|hr|hrs|hour|hours)(?:\s*\d{1,2}\s*(?:m|min|mins|minutes))?\s*$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isFareOrAvailability(_ text: String) -> Bool {
        text.range(of: #"(?:₹|rs\.?\s*\d|inr\s*\d|\$\s*\d|\bavailable\b|\bwl\s*\d+|\brac\s*\d+|\bsold out\b)"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func headerTextPrefix(_ text: String) -> String {
        text.components(separatedBy: .newlines).prefix(6).joined(separator: "\n")
    }

    private static func cleanCell(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" { return true }
            return !CharacterSet.controlCharacters.contains(scalar)
        }
        return String(filtered).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func formattedDateVariants(isoDate: String) -> [String] {
        var variants = [isoDate.lowercased()]
        let parts = isoDate.split(separator: "-")
        if parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) {
            let shortMonths = ["", "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
            if (1...12).contains(m) {
                let mon = shortMonths[m]
                variants.append("\(d) \(mon) \(y)")
                variants.append(String(format: "%02d %@ %04d", d, mon, y))
                variants.append("\(mon) \(d), \(y)")
                variants.append("\(d) \(mon)")
                variants.append(String(format: "%02d %@", d, mon))
            }
        }
        return variants
    }

    private static func formattedTimeVariants(hhmm: String) -> [String] {
        var variants = [hhmm.lowercased()]
        let parts = hhmm.split(separator: ":")
        if parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) {
            variants.append(String(format: "%d:%02d", h, m))
            let suffix = h >= 12 ? "pm" : "am"
            let h12 = h % 12 == 0 ? 12 : h % 12
            variants.append(String(format: "%d:%02d %@", h12, m, suffix))
            variants.append(String(format: "%02d:%02d %@", h12, m, suffix))
            variants.append(String(format: "%d:%02d%@", h12, m, suffix))
        }
        return variants
    }
}
