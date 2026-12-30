import Darwin
import Foundation

public enum DotEnvError: Error, Sendable, Equatable, LocalizedError {
    case fileNotFound(displayPath: String)
    case notARegularFile(displayPath: String)
    case permissionDenied(displayPath: String)
    case fileTooLarge(displayPath: String, maxBytes: Int)
    case unreadable(displayPath: String, reason: String)
    case invalidUTF8(displayPath: String)
    case containsNulByte(sourceLabel: String, line: Int?)
    case syntaxError(sourceLabel: String, line: Int, reason: String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let displayPath):
            return ".env file not found: \(displayPath)"
        case .notARegularFile(let displayPath):
            return ".env path is not a regular file: \(displayPath)"
        case .permissionDenied(let displayPath):
            return "Permission denied reading .env file '\(displayPath)'. Move the project outside ~/Desktop, ~/Documents, or ~/Downloads, or grant tooldockd folder access."
        case .fileTooLarge(let displayPath, let maxBytes):
            return ".env file '\(displayPath)' exceeds the \(maxBytes)-byte limit"
        case .unreadable(let displayPath, let reason):
            return "Unable to read .env file '\(displayPath)': \(reason)"
        case .invalidUTF8(let displayPath):
            return ".env file '\(displayPath)' is not valid UTF-8"
        case .containsNulByte(let sourceLabel, let line):
            if let line {
                return "\(sourceLabel) line \(line): contains NUL byte"
            }
            return "\(sourceLabel): contains NUL byte"
        case .syntaxError(let sourceLabel, let line, let reason):
            return "\(sourceLabel) line \(line): \(reason)"
        }
    }
}

public enum DotEnvLoader {
    public static let maxFileBytes = 1_048_576

    /// Reads a regular `.env` file non-blockingly with a strict size cap, NUL-byte check, and UTF-8 validation.
    public static func load(
        path: String,
        displayPath: String? = nil,
        maxBytes: Int = maxFileBytes
    ) throws -> String {
        let label = displayPath ?? path

        if path.utf8.contains(0) {
            throw DotEnvError.containsNulByte(sourceLabel: label, line: nil)
        }

        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            switch err {
            case ENOENT, ENOTDIR:
                throw DotEnvError.fileNotFound(displayPath: label)
            case EPERM, EACCES:
                throw DotEnvError.permissionDenied(displayPath: label)
            case EISDIR, ENXIO:
                throw DotEnvError.notARegularFile(displayPath: label)
            default:
                throw DotEnvError.unreadable(
                    displayPath: label,
                    reason: String(cString: strerror(err))
                )
            }
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            throw DotEnvError.unreadable(
                displayPath: label,
                reason: String(cString: strerror(err))
            )
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DotEnvError.notARegularFile(displayPath: label)
        }

        let effectiveMaxBytes = max(0, maxBytes)
        if st.st_size > Int64(effectiveMaxBytes) {
            throw DotEnvError.fileTooLarge(displayPath: label, maxBytes: effectiveMaxBytes)
        }

        var data = Data()
        let chunkSize = 8_192
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let remainingAllowance = (effectiveMaxBytes + 1) - data.count
            if remainingAllowance <= 0 {
                throw DotEnvError.fileTooLarge(displayPath: label, maxBytes: effectiveMaxBytes)
            }

            let toRead = min(chunkSize, remainingAllowance)
            let bytesRead = Darwin.read(fd, &buffer, toRead)
            if bytesRead > 0 {
                data.append(contentsOf: buffer[0..<bytesRead])
                if data.count > effectiveMaxBytes {
                    throw DotEnvError.fileTooLarge(displayPath: label, maxBytes: effectiveMaxBytes)
                }
            } else if bytesRead == 0 {
                break
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw DotEnvError.unreadable(
                        displayPath: label,
                        reason: "Non-blocking read returned EAGAIN"
                    )
                }
                if err == EPERM || err == EACCES {
                    throw DotEnvError.permissionDenied(displayPath: label)
                }
                throw DotEnvError.unreadable(
                    displayPath: label,
                    reason: String(cString: strerror(err))
                )
            }
        }

        if data.contains(0x00) {
            throw DotEnvError.containsNulByte(sourceLabel: label, line: nil)
        }

        guard let string = String(data: data, encoding: .utf8) else {
            throw DotEnvError.invalidUTF8(displayPath: label)
        }
        return string
    }

    /// Loads and parses a `.env` file into a dictionary using last-wins semantics for duplicate keys.
    public static func loadAndParse(
        path: String,
        displayPath: String? = nil,
        maxBytes: Int = maxFileBytes
    ) throws -> [String: String] {
        let label = displayPath ?? path
        let contents = try load(path: path, displayPath: label, maxBytes: maxBytes)
        return try DotEnvParser.parse(contents, sourceLabel: label)
    }
}

public struct DotEnvEntry: Sendable, Equatable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public enum DotEnvParser {
    /// Returns true if `key` is non-empty and contains no `=`, whitespace, newlines, or NUL bytes.
    public static func isValidKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        for scalar in key.unicodeScalars {
            if scalar == "=" || scalar == "\0" {
                return false
            }
            if scalar.properties.isWhitespace || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
        }
        return true
    }

    /// Parses single-line `.env` entries without echoing raw line text or secret values in errors.
    public static func parseEntries(_ contents: String, sourceLabel: String) throws -> [DotEnvEntry] {
        let rawScalars = contents.unicodeScalars
        var startIndex = rawScalars.startIndex

        // Reject NUL bytes anywhere in input, reporting 1-based line number.
        var scanLine = 1
        var scanIdx = startIndex
        while scanIdx < rawScalars.endIndex {
            let scalar = rawScalars[scanIdx]
            if scalar == "\0" {
                throw DotEnvError.containsNulByte(sourceLabel: sourceLabel, line: scanLine)
            }
            if scalar == "\n" {
                scanLine += 1
            }
            scanIdx = rawScalars.index(after: scanIdx)
        }

        // Strip optional leading UTF-8 BOM.
        if startIndex < rawScalars.endIndex && rawScalars[startIndex] == "\u{FEFF}" {
            startIndex = rawScalars.index(after: startIndex)
        }

        var entries: [DotEnvEntry] = []
        var lineNumber = 1
        var lineStart = startIndex
        var cursor = startIndex

        while true {
            let atEnd = cursor == rawScalars.endIndex
            let isLineFeed = !atEnd && rawScalars[cursor] == "\n"

            if atEnd || isLineFeed {
                var lineEnd = cursor
                if isLineFeed && lineEnd > lineStart {
                    let prev = rawScalars.index(before: lineEnd)
                    if rawScalars[prev] == "\r" {
                        lineEnd = prev
                    }
                }

                if let entry = try parseLine(
                    rawScalars[lineStart..<lineEnd],
                    sourceLabel: sourceLabel,
                    lineNumber: lineNumber
                ) {
                    entries.append(entry)
                }

                if atEnd {
                    break
                }
                lineNumber += 1
                cursor = rawScalars.index(after: cursor)
                lineStart = cursor
            } else {
                cursor = rawScalars.index(after: cursor)
            }
        }

        return entries
    }

    /// Parses `.env` content into a dictionary with last-wins semantics for duplicate keys.
    public static func parse(_ contents: String, sourceLabel: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for entry in try parseEntries(contents, sourceLabel: sourceLabel) {
            result[entry.key] = entry.value
        }
        return result
    }

    private static func parseLine(
        _ lineSlice: String.UnicodeScalarView.SubSequence,
        sourceLabel: String,
        lineNumber: Int
    ) throws -> DotEnvEntry? {
        var idx = trimLeadingHorizontalWhitespace(lineSlice, from: lineSlice.startIndex)
        if idx == lineSlice.endIndex {
            return nil
        }

        // Full-line comment.
        if lineSlice[idx] == "#" {
            return nil
        }

        // Optional leading `export` followed by one or more horizontal whitespace characters.
        if let afterExport = stripLeadingExport(lineSlice, from: idx) {
            idx = trimLeadingHorizontalWhitespace(lineSlice, from: afterExport)
            if idx == lineSlice.endIndex {
                throw DotEnvError.syntaxError(
                    sourceLabel: sourceLabel,
                    line: lineNumber,
                    reason: "Missing '=' separator"
                )
            }
        }

        // Split on the first `=`.
        guard let equalsIdx = lineSlice[idx...].firstIndex(of: "=") else {
            throw DotEnvError.syntaxError(
                sourceLabel: sourceLabel,
                line: lineNumber,
                reason: "Missing '=' separator"
            )
        }

        let keyEnd = trimTrailingHorizontalWhitespace(lineSlice, from: idx, to: equalsIdx)
        let key = String(lineSlice[idx..<keyEnd])
        guard isValidKey(key) else {
            throw DotEnvError.syntaxError(
                sourceLabel: sourceLabel,
                line: lineNumber,
                reason: "Invalid key name"
            )
        }

        let afterEquals = lineSlice.index(after: equalsIdx)
        let valueStart = trimLeadingHorizontalWhitespace(lineSlice, from: afterEquals)
        if valueStart == lineSlice.endIndex {
            return DotEnvEntry(key: key, value: "")
        }

        let firstScalar = lineSlice[valueStart]
        let value: String
        if firstScalar == "'" {
            value = try parseSingleQuotedValue(
                lineSlice,
                from: valueStart,
                sourceLabel: sourceLabel,
                lineNumber: lineNumber
            )
        } else if firstScalar == "\"" {
            value = try parseDoubleQuotedValue(
                lineSlice,
                from: valueStart,
                sourceLabel: sourceLabel,
                lineNumber: lineNumber
            )
        } else {
            let valueEnd = trimTrailingHorizontalWhitespace(
                lineSlice,
                from: valueStart,
                to: lineSlice.endIndex
            )
            value = String(lineSlice[valueStart..<valueEnd])
        }

        return DotEnvEntry(key: key, value: value)
    }

    private static func parseSingleQuotedValue(
        _ lineSlice: String.UnicodeScalarView.SubSequence,
        from openingQuoteIdx: String.UnicodeScalarView.Index,
        sourceLabel: String,
        lineNumber: Int
    ) throws -> String {
        let contentStart = lineSlice.index(after: openingQuoteIdx)
        guard let closingQuoteIdx = lineSlice[contentStart...].firstIndex(of: "'") else {
            throw DotEnvError.syntaxError(
                sourceLabel: sourceLabel,
                line: lineNumber,
                reason: "Unclosed single-quoted value (multiline values are not supported)"
            )
        }

        let trailingStart = trimLeadingHorizontalWhitespace(
            lineSlice,
            from: lineSlice.index(after: closingQuoteIdx)
        )
        if trailingStart != lineSlice.endIndex {
            throw DotEnvError.syntaxError(
                sourceLabel: sourceLabel,
                line: lineNumber,
                reason: "Unexpected trailing characters after closing single quote"
            )
        }

        return String(lineSlice[contentStart..<closingQuoteIdx])
    }

    private static func parseDoubleQuotedValue(
        _ lineSlice: String.UnicodeScalarView.SubSequence,
        from openingQuoteIdx: String.UnicodeScalarView.Index,
        sourceLabel: String,
        lineNumber: Int
    ) throws -> String {
        var output = String.UnicodeScalarView()
        var idx = lineSlice.index(after: openingQuoteIdx)
        var closed = false

        while idx < lineSlice.endIndex {
            let scalar = lineSlice[idx]
            if scalar == "\\" {
                let nextIdx = lineSlice.index(after: idx)
                if nextIdx < lineSlice.endIndex {
                    let escaped = lineSlice[nextIdx]
                    if escaped == "\"" {
                        output.append("\"")
                    } else if escaped == "\\" {
                        output.append("\\")
                    } else {
                        output.append("\\")
                        output.append(escaped)
                    }
                    idx = lineSlice.index(after: nextIdx)
                } else {
                    output.append("\\")
                    idx = nextIdx
                }
            } else if scalar == "\"" {
                let trailingStart = trimLeadingHorizontalWhitespace(
                    lineSlice,
                    from: lineSlice.index(after: idx)
                )
                if trailingStart != lineSlice.endIndex {
                    throw DotEnvError.syntaxError(
                        sourceLabel: sourceLabel,
                        line: lineNumber,
                        reason: "Unexpected trailing characters after closing double quote"
                    )
                }
                closed = true
                break
            } else {
                output.append(scalar)
                idx = lineSlice.index(after: idx)
            }
        }

        guard closed else {
            throw DotEnvError.syntaxError(
                sourceLabel: sourceLabel,
                line: lineNumber,
                reason: "Unclosed double-quoted value (multiline values are not supported)"
            )
        }

        return String(output)
    }

    private static func stripLeadingExport(
        _ lineSlice: String.UnicodeScalarView.SubSequence,
        from start: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index? {
        let keyword = "export".unicodeScalars
        var idx = start
        var kwIdx = keyword.startIndex
        while kwIdx < keyword.endIndex {
            guard idx < lineSlice.endIndex, lineSlice[idx] == keyword[kwIdx] else {
                return nil
            }
            idx = lineSlice.index(after: idx)
            kwIdx = keyword.index(after: kwIdx)
        }
        guard idx < lineSlice.endIndex, isHorizontalWhitespace(lineSlice[idx]) else {
            return nil
        }
        return idx
    }

    private static func isHorizontalWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t"
    }

    private static func trimLeadingHorizontalWhitespace(
        _ lineSlice: String.UnicodeScalarView.SubSequence,
        from start: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index {
        var idx = start
        while idx < lineSlice.endIndex && isHorizontalWhitespace(lineSlice[idx]) {
            idx = lineSlice.index(after: idx)
        }
        return idx
    }

    private static func trimTrailingHorizontalWhitespace(
        _ lineSlice: String.UnicodeScalarView.SubSequence,
        from start: String.UnicodeScalarView.Index,
        to end: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index {
        var idx = end
        while idx > start {
            let prev = lineSlice.index(before: idx)
            if isHorizontalWhitespace(lineSlice[prev]) {
                idx = prev
            } else {
                break
            }
        }
        return idx
    }
}
