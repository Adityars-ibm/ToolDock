import Foundation
import ToolDockCore

/// Bounded in-memory log ring buffer with UTF-8-safe per-line truncation,
/// line/byte eviction caps, and subscriber fan-out.
public actor LogRingBuffer {
    public static let truncationSuffix = "...[truncated]"

    public let serviceId: String
    public let maxLines: Int
    public let maxLineBytes: Int
    public let maxTotalBytes: Int

    private struct StoredEntry {
        let entry: LogEntry
        let byteCount: Int
    }

    private struct SubscriberEntry {
        let token: UUID
        let continuation: AsyncStream<LogEntry>.Continuation
    }

    private var entries: [StoredEntry] = []
    private var totalBytes: Int = 0
    private var subscribers: [UUID: SubscriberEntry] = [:]

    public init(
        serviceId: String,
        maxLines: Int = ToolDockDefaults.logBufferLines,
        maxLineBytes: Int = ToolDockDefaults.maxLogLineBytes,
        maxTotalBytes: Int = ToolDockDefaults.maxLogBufferBytes
    ) {
        self.serviceId = serviceId
        self.maxLines = max(1, maxLines)
        self.maxLineBytes = max(1, maxLineBytes)
        self.maxTotalBytes = max(1, maxTotalBytes)
    }

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes without splitting multi-byte scalars.
    /// Appends `...[truncated]` when truncation occurs.
    public static func truncateUTF8(_ text: String, maxBytes: Int = ToolDockDefaults.maxLogLineBytes) -> String {
        if text.utf8.count <= maxBytes {
            return text
        }

        let suffix = truncationSuffix
        let suffixBytes = suffix.utf8.count

        guard maxBytes >= suffixBytes else {
            return prefixUTF8Safe(text, maxBytes: maxBytes)
        }

        let budget = maxBytes - suffixBytes
        return prefixUTF8Safe(text, maxBytes: budget) + suffix
    }

    private static func prefixUTF8Safe(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        result.reserveCapacity(min(maxBytes, text.utf8.count))
        var used = 0
        for scalar in text.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if used + scalarBytes > maxBytes {
                break
            }
            result.unicodeScalars.append(scalar)
            used += scalarBytes
        }
        return result
    }

    @discardableResult
    public func append(
        stream: LogStream,
        text: String,
        timestamp: String = ISO8601Timestamp.now()
    ) -> LogEntry {
        let truncated = Self.truncateUTF8(text, maxBytes: maxLineBytes)
        let entry = LogEntry(
            serviceId: serviceId,
            timestamp: timestamp,
            stream: stream,
            text: truncated
        )
        let byteCount = truncated.utf8.count

        entries.append(StoredEntry(entry: entry, byteCount: byteCount))
        totalBytes += byteCount

        while !entries.isEmpty && (entries.count > maxLines || totalBytes > maxTotalBytes) {
            let removed = entries.removeFirst()
            totalBytes -= removed.byteCount
        }

        for subscriber in subscribers.values {
            subscriber.continuation.yield(entry)
        }
        return entry
    }

    public func snapshot() -> [LogEntry] {
        entries.map(\.entry)
    }

    public func currentTotalBytes() -> Int {
        totalBytes
    }

    public func currentLineCount() -> Int {
        entries.count
    }

    public func clear() {
        entries.removeAll(keepingCapacity: true)
        totalBytes = 0
    }

    /// Registers a subscriber and returns `(snapshot, liveStream)`.
    /// Replacing an existing subscriber with the same `id` finishes the previous stream cleanly
    /// without letting the old stream's async `onTermination` evict the new subscriber.
    public func subscribe(id: UUID) -> (snapshot: [LogEntry], stream: AsyncStream<LogEntry>) {
        if let existing = subscribers.removeValue(forKey: id) {
            existing.continuation.finish()
        }

        let token = UUID()
        let currentSnapshot = snapshot()
        let stream = AsyncStream<LogEntry> { continuation in
            subscribers[id] = SubscriberEntry(token: token, continuation: continuation)
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.handleStreamTermination(id: id, token: token)
                }
            }
        }
        return (currentSnapshot, stream)
    }

    /// Unsubscribes `id` and returns the remaining subscriber count.
    @discardableResult
    public func unsubscribe(id: UUID) -> Int {
        if let existing = subscribers.removeValue(forKey: id) {
            existing.continuation.finish()
        }
        return subscribers.count
    }

    public func subscriberCount() -> Int {
        subscribers.count
    }

    public func removeAllSubscribers() {
        let all = subscribers.values
        subscribers.removeAll()
        for subscriber in all {
            subscriber.continuation.finish()
        }
    }

    private func handleStreamTermination(id: UUID, token: UUID) {
        if subscribers[id]?.token == token {
            subscribers.removeValue(forKey: id)
        }
    }
}

// MARK: - Incremental Pipe Line Splitter

/// Splits arbitrary byte chunks from stdout/stderr pipes into newline-delimited UTF-8 strings
/// while bounding in-flight partial-line memory to `maxLineBytes + 1` bytes.
public struct StreamLineSplitter: Sendable {
    private let maxLineBytes: Int
    private var buffer = Data()
    private var discardingUntilNewline = false

    public init(maxLineBytes: Int = ToolDockDefaults.maxLogLineBytes) {
        self.maxLineBytes = max(1, maxLineBytes)
    }

    public mutating func consume(_ chunk: Data) -> [String] {
        var lines: [String] = []
        var cursor = chunk.startIndex

        while cursor < chunk.endIndex {
            if let newlineIdx = chunk[cursor...].firstIndex(of: 0x0A) {
                let slice = chunk[cursor..<newlineIdx]
                if discardingUntilNewline {
                    let line = decodeLine(buffer)
                    lines.append(LogRingBuffer.truncateUTF8(line, maxBytes: maxLineBytes))
                    buffer.removeAll(keepingCapacity: true)
                    discardingUntilNewline = false
                } else {
                    let needed = (maxLineBytes + 4) - buffer.count
                    if needed > 0 {
                        let takeCount = min(needed, slice.count)
                        let endIdx = chunk.index(cursor, offsetBy: takeCount)
                        buffer.append(contentsOf: chunk[cursor..<endIdx])
                    }
                    let line = decodeLine(buffer)
                    if slice.count > needed || buffer.count > maxLineBytes {
                        lines.append(LogRingBuffer.truncateUTF8(line, maxBytes: maxLineBytes))
                    } else {
                        lines.append(line)
                    }
                    buffer.removeAll(keepingCapacity: true)
                }
                cursor = chunk.index(after: newlineIdx)
            } else {
                let remaining = chunk[cursor...]
                if !discardingUntilNewline {
                    let needed = (maxLineBytes + 4) - buffer.count
                    if needed > 0 {
                        let takeCount = min(needed, remaining.count)
                        let endIdx = chunk.index(cursor, offsetBy: takeCount)
                        buffer.append(contentsOf: chunk[cursor..<endIdx])
                    }
                    if buffer.count > maxLineBytes {
                        discardingUntilNewline = true
                    }
                }
                break
            }
        }
        return lines
    }

    public mutating func flush() -> String? {
        guard !buffer.isEmpty else {
            discardingUntilNewline = false
            return nil
        }
        let line = decodeLine(buffer)
        buffer.removeAll(keepingCapacity: false)
        let wasOversized = discardingUntilNewline
        discardingUntilNewline = false
        return wasOversized ? LogRingBuffer.truncateUTF8(line, maxBytes: maxLineBytes) : line
    }

    private func decodeLine(_ data: Data) -> String {
        var trimmed = data
        if trimmed.last == 0x0D {
            trimmed.removeLast()
        }
        return String(decoding: trimmed, as: UTF8.self)
    }
}
