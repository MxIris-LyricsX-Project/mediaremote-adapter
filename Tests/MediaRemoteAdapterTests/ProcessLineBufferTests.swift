import Foundation
import Testing
@testable import MediaRemoteAdapter

/// The host reads each process's stdout in pieces of at most 64 KB, while a
/// line that carries a cover is larger than that.
struct ProcessLineBufferTests {
    @Test func aLineSplitAcrossReadsArrivesWhole() {
        #expect(lines(from: ["{\"title\":", "\"One\"", "}\n"]) == ["{\"title\":\"One\"}"])
    }

    @Test func severalLinesInOneReadArriveInOrder() {
        #expect(lines(from: ["one\ntwo\nthr", "ee\nfour"]) == ["one", "two", "three"])
    }

    @Test func emptyLinesAreSkipped() {
        #expect(lines(from: ["\n\none\n", "\n", "two\n\n"]) == ["one", "two"])
    }

    @Test func aReadThatIsASliceOfLargerDataArrivesWhole() {
        let buffer = ProcessLineBuffer()
        var receivedLines: [String] = []
        let data = Data("skipped|one\ntwo\n".utf8)
        buffer.append(data[8...]) { receivedLines.append(String(decoding: $0, as: UTF8.self)) }
        #expect(receivedLines == ["one", "two"])
    }

    /// Each read used to search the whole unfinished line again, through a
    /// generic byte-by-byte collection search: the poll's cover alone cost
    /// about 15 ms a second. Processor time of this thread, so a busy machine
    /// does not fail it; the old search needs seconds for this line.
    @Test func aLongLineIsSearchedOnce() {
        let buffer = ProcessLineBuffer()
        let read = Data(repeating: UInt8(ascii: "A"), count: 64 * 1024)
        var receivedByteCounts: [Int] = []

        let startTime = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0 ..< 32 {
            buffer.append(read) { receivedByteCounts.append($0.count) }
        }
        buffer.append(Data("\n".utf8)) { receivedByteCounts.append($0.count) }
        let elapsedMilliseconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startTime) / 1_000_000

        #expect(receivedByteCounts == [32 * 64 * 1024])
        #expect(elapsedMilliseconds < 100, "Reading a 2 MB line took \(elapsedMilliseconds) ms of processor time")
    }

    private func lines(from reads: [String]) -> [String] {
        let buffer = ProcessLineBuffer()
        var receivedLines: [String] = []
        for read in reads {
            buffer.append(Data(read.utf8)) { receivedLines.append(String(decoding: $0, as: UTF8.self)) }
        }
        return receivedLines
    }
}
