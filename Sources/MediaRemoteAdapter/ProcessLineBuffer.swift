import Foundation

/// Accumulates one process's stdout and hands complete lines to a consumer.
///
/// Every stream owns one. The listener and the command process both emit JSON
/// lines and their reads land on separate file-handle queues, so sharing a
/// buffer between them would interleave two half-read lines into one unparsable
/// fragment.
///
/// A line that carries a cover is larger than one read, so only the bytes a
/// read brings are searched for the end of the line, never the line so far.
final class ProcessLineBuffer {
    private static let newline: Int32 = 0x0A

    /// The line that has not ended yet.
    private var unfinishedLine = Data()

    func append(_ incomingData: Data, consumeLine: (Data) -> Void) {
        var unreadData = incomingData[...]
        while let newlineIndex = Self.firstNewlineIndex(in: unreadData) {
            unfinishedLine.append(unreadData[..<newlineIndex])
            unreadData = unreadData[(newlineIndex + 1)...]

            let lineData = unfinishedLine
            unfinishedLine = Data()
            if !lineData.isEmpty {
                consumeLine(lineData)
            }
        }
        unfinishedLine.append(unreadData)
    }

    /// `memchr` rather than `firstRange(of:)` or `firstIndex(of:)`, which go
    /// through `Data` one byte at a time.
    private static func firstNewlineIndex(in data: Data) -> Data.Index? {
        data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress,
                  let newlineAddress = memchr(baseAddress, newline, bytes.count)
            else { return nil }
            return data.startIndex + (UnsafeRawPointer(newlineAddress) - baseAddress)
        }
    }
}
