import Foundation

/// Accumulates one process's stdout and hands complete lines to a consumer.
///
/// Every stream owns one. The listener and the command process both emit JSON
/// lines and their reads land on separate file-handle queues, so sharing a
/// buffer between them would interleave two half-read lines into one unparsable
/// fragment.
final class ProcessLineBuffer {
    private static let newline = Data([0x0A])
    private var pendingData = Data()

    func append(_ incomingData: Data, consumeLine: (Data) -> Void) {
        pendingData.append(incomingData)

        while let newlineRange = pendingData.firstRange(of: Self.newline) {
            let lineData = pendingData.subdata(in: 0 ..< newlineRange.lowerBound)
            pendingData.removeSubrange(0 ..< newlineRange.upperBound)
            if !lineData.isEmpty {
                consumeLine(lineData)
            }
        }
    }
}
