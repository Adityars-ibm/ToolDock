import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

@Suite("LogRingBufferTests")
struct LogRingBufferTests {
    @Test("Truncates ASCII and multi-byte UTF-8 lines safely at maxBytes")
    func utf8SafeTruncation() {
        let short = "hello world"
        #expect(LogRingBuffer.truncateUTF8(short, maxBytes: 100) == short)

        let emojiLong = String(repeating: "🚀", count: 5_000) // 20,000 UTF-8 bytes
        let truncated = LogRingBuffer.truncateUTF8(emojiLong, maxBytes: ToolDockDefaults.maxLogLineBytes)
        #expect(truncated.utf8.count <= ToolDockDefaults.maxLogLineBytes)
        #expect(truncated.hasSuffix(LogRingBuffer.truncationSuffix))
        // Ensure round-trip UTF-8 validity with no replacement chars.
        let roundTrip = String(decoding: Data(truncated.utf8), as: UTF8.self)
        #expect(roundTrip == truncated)
        #expect(!truncated.contains("\u{FFFD}"))

        let cjkLong = String(repeating: "漢字テスト", count: 2_000) // 30,000 bytes
        let truncatedCJK = LogRingBuffer.truncateUTF8(cjkLong, maxBytes: 100)
        #expect(truncatedCJK.utf8.count <= 100)
        #expect(truncatedCJK.hasSuffix(LogRingBuffer.truncationSuffix))
        #expect(!truncatedCJK.contains("\u{FFFD}"))

        // Edge case: maxBytes smaller than suffix
        let tiny = LogRingBuffer.truncateUTF8("🚀abcdef", maxBytes: 5)
        #expect(tiny.utf8.count <= 5)
        #expect(tiny == "🚀a")
    }

    @Test("Evicts oldest entries past 500-line cap")
    func lineCountEviction() async {
        let buffer = LogRingBuffer(serviceId: "svc", maxLines: 500, maxLineBytes: 16_384, maxTotalBytes: 4_194_304)
        for i in 0..<550 {
            await buffer.append(stream: .stdout, text: "line-\(i)")
        }
        let entries = await buffer.snapshot()
        #expect(entries.count == 500)
        #expect(entries.first?.text == "line-50")
        #expect(entries.last?.text == "line-549")
    }

    @Test("Evicts oldest entries past 4 MB total byte cap")
    func byteCapEviction() async {
        let buffer = LogRingBuffer(serviceId: "svc")
        let chunk = String(repeating: "x", count: ToolDockDefaults.maxLogLineBytes) // 16 KB each
        // 300 * 16 KB = 4.8 MB > 4 MB cap (and < 500 lines so byte cap triggers first)
        for _ in 0..<300 {
            await buffer.append(stream: .stderr, text: chunk)
        }
        let total = await buffer.currentTotalBytes()
        let count = await buffer.currentLineCount()
        #expect(total <= ToolDockDefaults.maxLogBufferBytes)
        #expect(count == 256) // 4_194_304 / 16_384 = 256
    }

    @Test("Fans out live entries to subscribers and cleans up on unsubscribe")
    func subscriberFanOutAndTeardown() async {
        let buffer = LogRingBuffer(serviceId: "svc")
        await buffer.append(stream: .stdout, text: "history-1")

        let sub1 = UUID()
        let sub2 = UUID()
        let (snap1, stream1) = await buffer.subscribe(id: sub1)
        let (snap2, stream2) = await buffer.subscribe(id: sub2)

        #expect(snap1.map(\.text) == ["history-1"])
        #expect(snap2.map(\.text) == ["history-1"])
        #expect(await buffer.subscriberCount() == 2)

        let task1 = Task<[String], Never> {
            var collected: [String] = []
            for await entry in stream1 {
                collected.append(entry.text)
            }
            return collected
        }
        let task2 = Task<[String], Never> {
            var collected: [String] = []
            for await entry in stream2 {
                collected.append(entry.text)
            }
            return collected
        }

        // Yield briefly so stream tasks register.
        try? await Task.sleep(nanoseconds: 20_000_000)

        await buffer.append(stream: .stdout, text: "live-1")
        let remaining = await buffer.unsubscribe(id: sub1)
        #expect(remaining == 1)
        await buffer.append(stream: .stderr, text: "live-2")
        await buffer.removeAllSubscribers()
        #expect(await buffer.subscriberCount() == 0)

        let received1 = await task1.value
        let received2 = await task2.value
        #expect(received1 == ["live-1"])
        #expect(received2 == ["live-1", "live-2"])
    }

    @Test("StreamLineSplitter handles partial chunks, CRLF, oversized lines, and flush")
    func lineSplitterBehavior() {
        var splitter = StreamLineSplitter(maxLineBytes: 32)
        #expect(splitter.consume(Data("hel".utf8)).isEmpty)
        #expect(splitter.consume(Data("lo\r\nwor".utf8)) == ["hello"])
        #expect(splitter.consume(Data("ld\n".utf8)) == ["world"])

        let huge = Data(String(repeating: "A", count: 100).utf8) + Data([0x0A])
        let oversized = splitter.consume(huge)
        #expect(oversized.count == 1)
        #expect(oversized[0].utf8.count <= 32)
        #expect(oversized[0].hasSuffix(LogRingBuffer.truncationSuffix))

        #expect(splitter.consume(Data("tail".utf8)).isEmpty)
        #expect(splitter.flush() == "tail")
        #expect(splitter.flush() == nil)
    }

    @Test("Re-subscribing with the same UUID does not let the old stream termination evict the new subscriber")
    func resubscribeSameIDPreservesNewSubscriber() async {
        let buffer = LogRingBuffer(serviceId: "resub")
        let id = UUID()

        let (_, firstStream) = await buffer.subscribe(id: id)
        let (_, secondStream) = await buffer.subscribe(id: id)

        let firstTask = Task { () -> [String] in
            var out: [String] = []
            for await entry in firstStream { out.append(entry.text) }
            return out
        }
        let secondTask = Task { () -> [String] in
            var out: [String] = []
            for await entry in secondStream { out.append(entry.text) }
            return out
        }

        // Let the first stream's async `onTermination` task run before appending live lines.
        try? await Task.sleep(nanoseconds: 50_000_000)
        await buffer.append(stream: .stdout, text: "after-resub")
        await buffer.removeAllSubscribers()

        let firstReceived = await firstTask.value
        let secondReceived = await secondTask.value
        #expect(firstReceived.isEmpty)
        #expect(secondReceived == ["after-resub"])
    }
}
