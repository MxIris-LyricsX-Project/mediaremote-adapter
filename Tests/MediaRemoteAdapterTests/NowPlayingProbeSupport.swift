import Foundation

/// Where the probes find what `swift test` built and the sources they run.
struct ProbeEnvironment {
    let productsDirectory: URL
    let temporaryDirectory: URL

    init() throws {
        productsDirectory = Bundle(for: ProductsDirectoryMarker.self).bundleURL.deletingLastPathComponent()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaRemoteAdapterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    var standInExecutable: URL {
        productsDirectory.appendingPathComponent("NowPlayingStandIn")
    }

    /// The adapter's dynamic library, built because it is a product of the
    /// root package.
    var adapterLibrary: URL {
        productsDirectory.appendingPathComponent("libMediaRemoteAdapter.dylib")
    }

    var perlScript: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MediaRemoteAdapter/Resources/run.pl")
    }

    func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }
}

private final class ProductsDirectoryMarker {}

/// Splits a pipe's output into lines and hands each one to `consumeLine`.
final class LineReader {
    private let lock = NSLock()
    private var pendingData = Data()
    private let consumeLine: (String) -> Void

    init(pipe: Pipe, consumeLine: @escaping (String) -> Void) {
        self.consumeLine = consumeLine
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fileHandle in
            let incomingData = fileHandle.availableData
            guard !incomingData.isEmpty else {
                fileHandle.readabilityHandler = nil
                return
            }
            self?.append(incomingData)
        }
    }

    private func append(_ incomingData: Data) {
        lock.lock()
        pendingData.append(incomingData)
        var completeLines: [String] = []
        while let newlineIndex = pendingData.firstIndex(of: 0x0A) {
            let lineData = pendingData[pendingData.startIndex ..< newlineIndex]
            pendingData.removeSubrange(pendingData.startIndex ... newlineIndex)
            completeLines.append(String(decoding: lineData, as: UTF8.self))
        }
        lock.unlock()
        completeLines.forEach(consumeLine)
    }
}

/// Lines collected from a process, readable while it keeps writing.
final class CollectedLines<Element> {
    private let lock = NSLock()
    private var elements: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        elements.append(element)
        lock.unlock()
    }

    var snapshot: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return elements
    }

    /// Waits for the element at `startIndex`.
    func waitForNextElement(after startIndex: Int, timeout: TimeInterval) async -> Element? {
        await waitForElement(after: startIndex, timeout: timeout) { _ in true }
    }

    /// Waits until an element after `startIndex` satisfies `predicate`.
    func waitForElement(
        after startIndex: Int = 0,
        timeout: TimeInterval,
        where predicate: (Element) -> Bool
    ) async -> Element? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let currentElements = snapshot
            if startIndex < currentElements.count,
               let match = currentElements[startIndex...].first(where: predicate) {
                return match
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }
}

enum ProbeError: Error, CustomStringConvertible {
    case missingBuildProduct(URL)
    case commandFailed(String)
    case timedOut(String)

    var description: String {
        switch self {
        case .missingBuildProduct(let url): "Missing build product: \(url.path)"
        case .commandFailed(let detail): "Command failed: \(detail)"
        case .timedOut(let detail): "Timed out: \(detail)"
        }
    }
}

/// One copy of `NowPlayingStandIn`, wrapped in an application bundle with its
/// own bundle identifier so MediaRemote sees it as a separate player.
final class StandInPlayer {
    let bundleIdentifier: String
    private let process = Process()
    private let inputPipe = Pipe()
    private let outputPipe = Pipe()
    private let outputLines = CollectedLines<String>()
    private var lineReader: LineReader?

    init(bundleIdentifier: String, environment: ProbeEnvironment) async throws {
        self.bundleIdentifier = bundleIdentifier
        guard FileManager.default.fileExists(atPath: environment.standInExecutable.path) else {
            throw ProbeError.missingBuildProduct(environment.standInExecutable)
        }

        let applicationName = bundleIdentifier.components(separatedBy: ".").last ?? "StandIn"
        let applicationBundle = environment.temporaryDirectory
            .appendingPathComponent("\(applicationName).app", isDirectory: true)
        let macOSDirectory = applicationBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDirectory, withIntermediateDirectories: true)
        let executable = macOSDirectory.appendingPathComponent("NowPlayingStandIn")
        try FileManager.default.copyItem(at: environment.standInExecutable, to: executable)

        let informationPropertyList: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": applicationName,
            "CFBundleDisplayName": applicationName,
            "CFBundleExecutable": "NowPlayingStandIn",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSUIElement": true,
        ]
        let propertyListData = try PropertyListSerialization.data(
            fromPropertyList: informationPropertyList,
            format: .xml,
            options: 0
        )
        try propertyListData.write(to: applicationBundle.appendingPathComponent("Contents/Info.plist"))
        try Self.run("/usr/bin/codesign", arguments: ["--force", "--sign", "-", applicationBundle.path])

        process.executableURL = executable
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        lineReader = LineReader(pipe: outputPipe) { [outputLines] line in
            outputLines.append(line)
        }
        try process.run()

        guard await outputLines.waitForElement(timeout: 10, where: { $0.hasPrefix("ready\t") }) != nil else {
            throw ProbeError.timedOut("\(bundleIdentifier) did not report ready")
        }
    }

    func play(title: String) async throws {
        try await send("play\t\(title)", expecting: "done\tplay")
    }

    func pause() async throws {
        try await send("pause", expecting: "done\tpause")
    }

    /// Pauses without touching the now playing information, as browser
    /// media sessions do.
    func pauseStateOnly() async throws {
        try await send("pause-state", expecting: "done\tpause-state")
    }

    func stop() async throws {
        try await send("stop", expecting: "done\tstop")
    }

    /// Closes stdin, which makes the stand-in clear its information and exit.
    func terminate() {
        try? inputPipe.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        endProcess(process)
    }

    private func send(_ commandLine: String, expecting acknowledgement: String) async throws {
        let startIndex = outputLines.snapshot.count
        try inputPipe.fileHandleForWriting.write(contentsOf: Data((commandLine + "\n").utf8))
        guard await outputLines.waitForElement(after: startIndex, timeout: 5, where: { $0 == acknowledgement }) != nil else {
            throw ProbeError.timedOut("\(bundleIdentifier) did not acknowledge \(commandLine)")
        }
    }

    private static func run(_ executablePath: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ProbeError.commandFailed("\(executablePath) \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
    }
}

/// One line the adapter's `loop` printed.
struct AdapterEvent: CustomStringConvertible {
    let notificationName: String
    let payload: [String: Any]

    var isTrackInformation: Bool {
        notificationName == "kMRMediaRemoteNowPlayingInfoDidChangeNotification"
    }

    var title: String? { payload["title"] as? String }
    var hasArtwork: Bool { (payload["artworkDataBase64"] as? String)?.isEmpty == false }
    var artworkDigest: String? { payload["artworkDigest"] as? String }
    var bundleIdentifier: String? { payload["bundleIdentifier"] as? String }

    var isPlaying: Bool? {
        if let boolValue = payload["isPlaying"] as? Bool { return boolValue }
        if let numberValue = payload["isPlaying"] as? NSNumber { return numberValue.boolValue }
        return nil
    }

    /// An event the host reads as "nothing is playing": empty track
    /// information, or a playback state other than playing (1) or paused (2).
    var clearsPlayback: Bool {
        if isTrackInformation {
            return payload.isEmpty
        }
        let playbackState = payload["playbackState"] as? Int
        return playbackState != 1 && playbackState != 2
    }

    var description: String {
        let state = isPlaying.map { $0 ? "playing" : "paused" } ?? "-"
        if isTrackInformation {
            return payload.isEmpty ? "info(empty)" : "info(\(title ?? "nil"), \(state), \(bundleIdentifier ?? "nil")\(hasArtwork ? ", cover" : ""))"
        }
        return "state(\(payload["playbackState"].map { "\($0)" } ?? "nil"))"
    }
}

/// The adapter running under `/usr/bin/perl`, the way the host app runs it:
/// `loop` prints changes as they happen, `serve` answers the commands written
/// to it, such as the host's periodic request for the current state.
final class AdapterProcess {
    enum Mode: String {
        case loop
        case serve
    }

    private let process = Process()
    private let inputPipe = Pipe()
    private let outputPipe = Pipe()
    private var lineReader: LineReader?
    let events = CollectedLines<AdapterEvent>()

    /// `environmentVariables` are added to the test's own environment.
    init(
        mode: Mode,
        allowedBundleIdentifiers: [String],
        environmentVariables: [String: String] = [:],
        environment: ProbeEnvironment
    ) throws {
        guard FileManager.default.fileExists(atPath: environment.adapterLibrary.path) else {
            throw ProbeError.missingBuildProduct(environment.adapterLibrary)
        }
        var arguments = [environment.perlScript.path]
        if !allowedBundleIdentifiers.isEmpty {
            arguments += ["--id", allowedBundleIdentifiers.joined(separator: "|")]
        }
        arguments += [environment.adapterLibrary.path, mode.rawValue]

        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environmentVariables) { _, added in added }
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        lineReader = LineReader(pipe: outputPipe) { [events] line in
            guard let lineData = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { return }
            events.append(AdapterEvent(
                notificationName: object["notificationName"] as? String ?? "",
                payload: object["payload"] as? [String: Any] ?? [:]
            ))
        }
        try process.run()
    }

    /// Asks a `serve` process for the current state, as the host's poll does.
    /// With `knownArtworkDigest`, the request names the cover the host already
    /// holds.
    func requestUpdate(knownArtworkDigest: String? = nil) throws {
        let fields = ["update_player_state"] + (knownArtworkDigest.map { [$0] } ?? [])
        try inputPipe.fileHandleForWriting.write(contentsOf: Data((fields.joined(separator: "\t") + "\n").utf8))
    }

    /// Asks the process to exit and kills it if it does not within two
    /// seconds: the loop does not always exit on SIGTERM.
    func terminate() {
        endProcess(process)
    }
}

/// Sends SIGTERM, waits up to two seconds, then sends SIGKILL.
func endProcess(_ process: Process) {
    guard process.isRunning else { return }
    process.terminate()
    let deadline = Date().addingTimeInterval(2)
    while process.isRunning, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
    }
    if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
    }
}
