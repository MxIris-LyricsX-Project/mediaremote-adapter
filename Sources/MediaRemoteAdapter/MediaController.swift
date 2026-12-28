import Foundation

#if os(macOS)
import AppKit
import MachO
#endif

public final class MediaController {
    private var listeningProcess: Process?
    private var listeningLineBuffer = ProcessLineBuffer()

    /// Long-lived `serve` process that executes transport commands. It replaces
    /// a per-command `Process`: every spawn used to pay for a fork, a
    /// `dl_load_file` of the dylib, a `bootstrap()` and a 10 ms settle sleep
    /// that the caller blocked a thread waiting on. Here that cost is paid once
    /// and each command is a single line written to stdin.
    ///
    /// Only ever touched on `commandQueue`.
    private var commandProcess: Process?
    private var commandInputHandle: FileHandle?
    private var commandLineBuffer = ProcessLineBuffer()

    /// Filled by both processes' reports, and named in every poll.
    private let reportedArtworkCache = ReportedArtworkCache()

    /// Serialises command sends, process startup and the teardown a terminated
    /// process triggers, so two commands cannot interleave a half-written line.
    private let commandQueue = DispatchQueue(label: "mediaremote-adapter.commands")

    /// `userInfo` to attach to the next payload the *command* process emits.
    ///
    /// The command stream is a separate pipe from the listener's, so a push
    /// from the listener cannot consume a `userInfo` meant for the result of
    /// `updatePlayerState(userInfo:)`.
    private var pendingCommandUserInfo: [String: Any]?
    private let pendingCommandUserInfoLock = NSLock()

    private var isPlaying = false
    private var seekTimer: Timer?

    public var onTrackInfoReceived: ((TrackInfo?, [String: Any]?) -> Void)?
    public var onPlaybackStateReceived: ((Int?) -> Void)?
    public var onDecodingError: ((Error, Data) -> Void)?
    public var onListenerTerminated: (() -> Void)?

    public var bundleIdentifiers: [String] {
        didSet {
            if listeningProcess != nil {
                stopListening()
                startListening()
            }
        }
    }

    /// When `true`, the Perl bridge is launched with `--debug-dump`, which
    /// makes the dylib embed the full source NowPlayingInfo dictionary in
    /// every payload under the `__debugFullDump` key. Incoming lines that
    /// carry that field are logged via `NSLog` and `print` so the raw fields
    /// (including ones the adapter normally drops, e.g. lyric/subtitle keys
    /// from iOS-on-Mac apps) show up in the host process's console output.
    /// Toggling this restarts the listening process if it was already running.
    public var debugDumpEnabled: Bool = false {
        didSet {
            guard debugDumpEnabled != oldValue else { return }
            if listeningProcess != nil {
                stopListening()
                startListening()
            }
        }
    }

    /// The library to load instead of the one this class is in.
    private let libraryPathOverride: String?

    public init(bundleIdentifiers: [String] = []) {
        self.bundleIdentifiers = bundleIdentifiers
        self.libraryPathOverride = nil
    }

    /// For tests: they link this class into the test bundle, which Perl
    /// cannot load.
    init(bundleIdentifiers: [String], libraryPath: String) {
        self.bundleIdentifiers = bundleIdentifiers
        self.libraryPathOverride = libraryPath
    }

    private var perlScriptPath: String? {
        guard let path = Bundle.module.path(forResource: "run", ofType: "pl") else {
            assertionFailure("run.pl script not found in bundle resources.")
            return nil
        }
        return path
    }

    private var libraryPath: String? {
        if let libraryPathOverride {
            return libraryPathOverride
        }
        let bundle = Bundle(for: MediaController.self)
        guard let path = bundle.executablePath else {
            assertionFailure("Could not locate the executable path for the MediaRemoteAdapter framework.")
            return nil
        }
        return path
    }

    /// Argument vector shared by both long-lived processes: the script, the
    /// filter and debug flags, the dylib path, then the mode to run.
    private func perlArguments(
        scriptPath: String,
        libraryPath: String,
        command: String
    ) -> [String] {
        var arguments = [scriptPath]
        if !bundleIdentifiers.isEmpty {
            arguments.append("--id")
            arguments.append(bundleIdentifiers.joined(separator: "|"))
        }
        if debugDumpEnabled {
            arguments.append("--debug-dump")
        }
        arguments.append(libraryPath)
        arguments.append(command)
        return arguments
    }

    private func takePendingCommandUserInfo() -> [String: Any]? {
        pendingCommandUserInfoLock.lock()
        defer { pendingCommandUserInfoLock.unlock() }

        let userInfo = pendingCommandUserInfo
        pendingCommandUserInfo = nil
        return userInfo
    }

    private func setPendingCommandUserInfo(_ userInfo: [String: Any]?) {
        pendingCommandUserInfoLock.lock()
        defer { pendingCommandUserInfoLock.unlock() }

        pendingCommandUserInfo = userInfo
    }

    /// Start the `serve` process if it is not already running. Must be called
    /// on `commandQueue`. Returns whether a usable process is available.
    private func startCommandProcessIfNeeded() -> Bool {
        if commandProcess != nil {
            return true
        }
        guard let scriptPath = perlScriptPath, let libraryPath else {
            return false
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = perlArguments(
            scriptPath: scriptPath,
            libraryPath: libraryPath,
            command: "serve"
        )

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] fileHandle in
            guard let self else { return }

            let incomingData = fileHandle.availableData
            // Empty means the process terminated and the pipe closed.
            guard !incomingData.isEmpty else { return }

            self.commandLineBuffer.append(incomingData) { lineData in
                self.processIncomingLine(lineData, userInfo: self.takePendingCommandUserInfo())
            }
        }

        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            // Clear the handles so the next command starts a fresh process
            // rather than writing into a closed pipe.
            self.commandQueue.async {
                outputPipe.fileHandleForReading.readabilityHandler = nil
                self.commandProcess = nil
                self.commandInputHandle = nil
            }
        }

        do {
            try process.run()
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            print("Failed to start command process: \(error)")
            return false
        }

        commandProcess = process
        commandInputHandle = inputPipe.fileHandleForWriting
        return true
    }

    /// Write one command to the `serve` process. Commands are dispatched on a
    /// serial queue, so they reach the process in the order they were issued
    /// and no two writes interleave.
    private func sendCommand(_ commandName: String, arguments: [String] = []) {
        commandQueue.async { [weak self] in
            guard let self else { return }
            self.writeCommand(commandName, arguments: arguments, allowsRestart: true)
        }
    }

    /// Must be called on `commandQueue`.
    private func writeCommand(
        _ commandName: String,
        arguments: [String],
        allowsRestart: Bool
    ) {
        guard startCommandProcessIfNeeded(), let commandInputHandle else {
            setPendingCommandUserInfo(nil)
            return
        }

        let commandLine = ([commandName] + arguments).joined(separator: "\t") + "\n"
        guard let commandData = commandLine.data(using: .utf8) else {
            setPendingCommandUserInfo(nil)
            return
        }

        do {
            try commandInputHandle.write(contentsOf: commandData)
        } catch {
            // The process died between the liveness check and the write — its
            // termination handler may not have run yet. Drop it and retry once
            // on a fresh process.
            self.commandProcess = nil
            self.commandInputHandle = nil

            guard allowsRestart else {
                setPendingCommandUserInfo(nil)
                print("Failed to send command '\(commandName)': \(error)")
                return
            }
            writeCommand(commandName, arguments: arguments, allowsRestart: false)
        }
    }

    private func stopCommandProcess() {
        commandQueue.async { [weak self] in
            guard let self else { return }
            self.commandProcess?.terminate()
            self.commandProcess = nil
            self.commandInputHandle = nil
            self.setPendingCommandUserInfo(nil)
        }
    }

    public func startListening() {
        guard listeningProcess == nil else {
            print("Listener process is already running.")
            return
        }

        guard let scriptPath = perlScriptPath else {
            return
        }
        guard let libraryPath = libraryPath else {
            return
        }

        listeningProcess = Process()
        listeningProcess?.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        listeningProcess?.arguments = perlArguments(
            scriptPath: scriptPath,
            libraryPath: libraryPath,
            command: "loop"
        )

        let outputPipe = Pipe()
        listeningProcess?.standardOutput = outputPipe

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] fileHandle in
            guard let self = self else { return }

            let incomingData = fileHandle.availableData
            if incomingData.isEmpty {
                // This can happen when the process terminates.
                return
            }

            self.listeningLineBuffer.append(incomingData) { lineData in
                self.processIncomingLine(lineData)
            }
        }

        listeningProcess?.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                self?.listeningProcess = nil
                self?.onListenerTerminated?()
            }
        }

        do {
            try listeningProcess?.run()
        } catch {
            print("Failed to start listening process: \(error)")
            listeningProcess = nil
        }
    }

    private func processIncomingLine(_ lineData: Data, userInfo: [String: Any]? = nil) {
        guard !lineData.isEmpty else { return }
        do {
            let rawInfo = try JSONSerialization.jsonObject(with: lineData) as? [AnyHashable: Any] ?? [:]
            let notificationName = rawInfo["notificationName"] as? String ?? ""
            let payload = rawInfo["payload"] as? [AnyHashable: Any] ?? [:]

            // Surface the raw NowPlayingInfo dictionary when --debug-dump is on.
            // The dylib embeds it under `__debugFullDump`. Printing via NSLog
            // (visible in Console.app) and print (visible in Xcode's debugger
            // console) so it shows up regardless of how the host app was
            // launched. We also print a one-line client-identity summary that
            // resolves the source process to its bundle URL and runs the same
            // iOS-on-Mac heuristic the consumer-side code uses, so problem
            // reports include all the information needed to triage abuse.
            if let debugDump = payload["__debugFullDump"] {
                let bundleId = (payload["bundleIdentifier"] as? String) ?? "<nil>"
                let parentBundleId = (payload["parentApplicationBundleIdentifier"] as? String) ?? "<nil>"
                let appName = (payload["applicationName"] as? String) ?? "<nil>"
                let pidString = (payload["processIdentifier"] as? Int).map(String.init) ?? "<nil>"

                #if os(macOS)
                var bundleURLPath = "<nil>"
                var executablePath = "<nil>"
                var execArch = "<nil>"
                var platformString = "<unread>"
                var iosAppOnMacString = "false"
                if let pidInt = payload["processIdentifier"] as? Int,
                   let runningApp = NSRunningApplication(processIdentifier: pid_t(pidInt)) {
                    bundleURLPath = runningApp.bundleURL?.path ?? "<nil>"
                    executablePath = runningApp.executableURL?.path ?? "<nil>"
                    execArch = MediaController.formatExecutableArchitecture(runningApp.executableArchitecture)
                    if let executableURL = runningApp.executableURL,
                       let platform = MachOPlatformProbe.readPlatform(at: executableURL) {
                        platformString = MachOPlatformProbe.name(of: platform)
                    }
                    iosAppOnMacString = MediaController.isiOSAppOnMac(runningApp: runningApp) ? "true" : "false"
                }
                let summary = "[MediaRemoteAdapter] Client: bundle=\(bundleId), parent=\(parentBundleId), pid=\(pidString), name=\(appName), bundleURL=\(bundleURLPath), executable=\(executablePath), arch=\(execArch), platform=\(platformString), iOSAppOnMac=\(iosAppOnMacString)"
                #else
                let summary = "[MediaRemoteAdapter] Client: bundle=\(bundleId), parent=\(parentBundleId), pid=\(pidString), name=\(appName)"
                #endif
                NSLog("%@", summary)
                print(summary)
                NSLog("[MediaRemoteAdapter] NowPlayingInfo full dump = %@", String(describing: debugDump))
                print("[MediaRemoteAdapter] NowPlayingInfo full dump = \(debugDump)")
            }

            if notificationName == "kMRMediaRemoteNowPlayingInfoDidChangeNotification" {
                logIncomingInfoChange(payload: payload)
                let trackInfo: TrackInfo?
                if payload.isEmpty {
                    trackInfo = nil
                } else {
                    trackInfo = reportedArtworkCache.completing(
                        try JSONDecoder().decode(TrackInfo.self, from: JSONSerialization.data(withJSONObject: payload))
                    )
                }
                DispatchQueue.main.async {
                    self.onTrackInfoReceived?(trackInfo, userInfo)
                }
            } else if notificationName == "kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification" {
                let playbackState = payload["playbackState"] as? Int
//                NSLog("[MediaRemoteAdapter][Flicker] PlaybackStateChange raw=%@ bundle=%@",
//                      playbackState.map(String.init) ?? "<nil>",
//                      (payload["bundleIdentifier"] as? String) ?? "<nil>")
                DispatchQueue.main.async {
                    self.onPlaybackStateReceived?(playbackState)
                }
            }
        } catch {
            DispatchQueue.main.async {
                self.onDecodingError?(error, lineData)
            }
        }
    }

    /// One-line summary of an incoming NowPlayingInfo notification. Logs every
    /// inbound payload — frequency itself is the diagnostic signal for
    /// iOS-on-Mac apps that abuse the dictionary as a per-lyric-line ticker.
    private func logIncomingInfoChange(payload: [AnyHashable: Any]) {
        guard let isDebugFullDump = payload["__debugFullDump"] as? Bool, isDebugFullDump else { return }
        let title = (payload["title"] as? String) ?? "<nil>"
        let artist = (payload["artist"] as? String) ?? "<nil>"
        let album = (payload["album"] as? String) ?? "<nil>"
        let uniqueId = (payload["uniqueIdentifier"] as? Int).map(String.init) ?? "<nil>"
        let bundleId = (payload["bundleIdentifier"] as? String) ?? "<nil>"
        let parentBundleId = (payload["parentApplicationBundleIdentifier"] as? String) ?? "<nil>"
        let elapsedString: String
        if let elapsed = payload["elapsedTimeMicros"] as? Double {
            elapsedString = String(format: "%.3f", elapsed / 1_000_000)
        } else {
            elapsedString = "<nil>"
        }
        let isPlayingString: String
        if let isPlayingBool = payload["isPlaying"] as? Bool {
            isPlayingString = String(isPlayingBool)
        } else if let isPlayingInt = payload["isPlaying"] as? Int {
            isPlayingString = String(isPlayingInt == 1)
        } else {
            isPlayingString = "<nil>"
        }
        NSLog("[MediaRemoteAdapter][Flicker] InfoChange uid=%@ isPlaying=%@ elapsed=%@s bundle=%@ parentBundle=%@ title=%@ artist=%@ album=%@",
              uniqueId, isPlayingString, elapsedString, bundleId, parentBundleId, title, artist, album)
    }

    /// Tear down both long-lived processes: the listener and the command
    /// process. Both carry `--id` and `--debug-dump`, so a change to either
    /// setting has to restart the pair, and neither should outlive this
    /// controller.
    public func stopListening() {
        listeningProcess?.terminate()
        listeningProcess = nil
        stopCommandProcess()
    }

    public func play() {
        sendCommand("play")
    }

    public func pause() {
        sendCommand("pause")
    }

    public func togglePlayPause() {
        sendCommand("toggle_play_pause")
    }

    public func nextTrack() {
        sendCommand("next_track")
    }

    public func previousTrack() {
        sendCommand("previous_track")
    }

    public func stop() {
        sendCommand("stop")
    }

    /// Ask for the current state. The result arrives asynchronously on the
    /// command process's stdout and is delivered through the same callbacks as
    /// the listener's own pushes, tagged with `userInfo`.
    ///
    /// Cheap enough to poll: the request names the cover reported last, and
    /// the adapter only sends a cover that is another one. The `TrackInfo`
    /// delivered has its cover either way.
    public func updatePlayerState(userInfo: [String: Any] = [:]) {
        setPendingCommandUserInfo(userInfo.isEmpty ? nil : userInfo)
        sendCommand("update_player_state", arguments: updatePlayerStateArguments)
    }

    var updatePlayerStateArguments: [String] {
        reportedArtworkCache.latestDigest.map { [$0] } ?? []
    }

    public func setTime(seconds: Double) {
        sendCommand("set_time", arguments: [String(seconds)])
    }

    #if os(macOS)
    /// Render a `cpu_type_t` value as a short human-readable name. Used only
    /// for debug logging — falls back to the raw integer for unknown types.
    static func formatExecutableArchitecture(_ arch: Int) -> String {
        switch arch {
        case 0x00000007: return "x86"
        case 0x0000000C: return "arm"
        case 0x01000007: return "x86_64"
        case 0x0100000C: return "arm64"
        default: return "raw=\(arch)"
        }
    }

    /// Detection of "iOS app running on Mac" by reading the
    /// `LC_BUILD_VERSION.platform` field of the app's Mach-O executable. iOS
    /// apps running on Apple Silicon Macs ship the original iOS-built binary,
    /// so platform = `PLATFORM_IOS` (2). Native macOS = `PLATFORM_MACOS` (1);
    /// Mac Catalyst = `PLATFORM_MACCATALYST` (6). The platform is set at link
    /// time and lives inside the Mach-O, so this reflects what the binary
    /// actually is regardless of bundle layout. Returns false if the binary
    /// can't be read or has no `LC_BUILD_VERSION` command.
    public static func isiOSAppOnMac(runningApp: NSRunningApplication?) -> Bool {
        guard let executableURL = runningApp?.executableURL,
              let platform = MachOPlatformProbe.readPlatform(at: executableURL) else {
            return false
        }
        return platform == MachOPlatformProbe.Platform.iOS
    }
    #endif
}

#if os(macOS)
/// Reads the `LC_BUILD_VERSION.platform` value from a Mach-O binary. We use
/// this to tell iOS-on-Mac apps (PLATFORM_IOS) apart from native macOS
/// (PLATFORM_MACOS) and Mac Catalyst (PLATFORM_MACCATALYST), since the host
/// can't always reach the wrapper bundle's Info.plist under sandboxing.
///
/// Fat-binary handling: we pick an arm64 slice when present (iOS-on-Mac is
/// Apple-Silicon-only, so this is the relevant slice), otherwise x86_64.
/// Endianness: fat headers are big-endian on disk; thin Mach-O headers and
/// load commands are written in their slice's native endianness.
enum MachOPlatformProbe {
    /// `LC_BUILD_VERSION.platform` constants (subset of `<mach-o/loader.h>`).
    enum Platform {
        static let macOS: UInt32 = 1
        static let iOS: UInt32 = 2
        static let tvOS: UInt32 = 3
        static let watchOS: UInt32 = 4
        static let bridgeOS: UInt32 = 5
        static let macCatalyst: UInt32 = 6
        static let iOSSimulator: UInt32 = 7
        static let tvOSSimulator: UInt32 = 8
        static let watchOSSimulator: UInt32 = 9
        static let driverKit: UInt32 = 10
    }

    static func name(of platform: UInt32) -> String {
        switch platform {
        case Platform.macOS:            return "macOS"
        case Platform.iOS:               return "iOS"
        case Platform.tvOS:              return "tvOS"
        case Platform.watchOS:           return "watchOS"
        case Platform.bridgeOS:          return "bridgeOS"
        case Platform.macCatalyst:       return "macCatalyst"
        case Platform.iOSSimulator:      return "iOSSimulator"
        case Platform.tvOSSimulator:     return "tvOSSimulator"
        case Platform.watchOSSimulator:  return "watchOSSimulator"
        case Platform.driverKit:         return "DriverKit"
        default:                         return "raw=\(platform)"
        }
    }

    static func readPlatform(at url: URL) -> UInt32? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        return data.withUnsafeBytes(readPlatform(buffer:))
    }

    private static func readPlatform(buffer: UnsafeRawBufferPointer) -> UInt32? {
        guard buffer.count >= 8 else { return nil }
        let magic = buffer.load(fromByteOffset: 0, as: UInt32.self)

        let sliceOffset: Int
        switch magic {
        case FAT_CIGAM:
            guard let off = pickFatSlice(buffer: buffer, is64: false) else { return nil }
            sliceOffset = off
        case FAT_CIGAM_64:
            guard let off = pickFatSlice(buffer: buffer, is64: true) else { return nil }
            sliceOffset = off
        case MH_MAGIC, MH_MAGIC_64:
            sliceOffset = 0
        default:
            return nil
        }
        return readBuildVersion(buffer: buffer, offset: sliceOffset)
    }

    private static func pickFatSlice(buffer: UnsafeRawBufferPointer, is64: Bool) -> Int? {
        guard buffer.count >= MemoryLayout<fat_header>.size else { return nil }
        let header = buffer.load(fromByteOffset: 0, as: fat_header.self)
        let archCount = header.nfat_arch.byteSwapped

        var armSliceOffset: UInt64?
        var x86SliceOffset: UInt64?
        for archIndex in 0..<Int(archCount) {
            if is64 {
                let entryOffset = MemoryLayout<fat_header>.size + archIndex * MemoryLayout<fat_arch_64>.size
                guard entryOffset + MemoryLayout<fat_arch_64>.size <= buffer.count else { return nil }
                let arch = buffer.load(fromByteOffset: entryOffset, as: fat_arch_64.self)
                let cpuType = Int32(bitPattern: UInt32(bitPattern: arch.cputype).byteSwapped)
                let fileOffset = arch.offset.byteSwapped
                if cpuType == CPU_TYPE_ARM64 { armSliceOffset = fileOffset; break }
                if cpuType == CPU_TYPE_X86_64 { x86SliceOffset = fileOffset }
            } else {
                let entryOffset = MemoryLayout<fat_header>.size + archIndex * MemoryLayout<fat_arch>.size
                guard entryOffset + MemoryLayout<fat_arch>.size <= buffer.count else { return nil }
                let arch = buffer.load(fromByteOffset: entryOffset, as: fat_arch.self)
                let cpuType = Int32(bitPattern: UInt32(bitPattern: arch.cputype).byteSwapped)
                let fileOffset = UInt64(arch.offset.byteSwapped)
                if cpuType == CPU_TYPE_ARM64 { armSliceOffset = fileOffset; break }
                if cpuType == CPU_TYPE_X86_64 { x86SliceOffset = fileOffset }
            }
        }
        return (armSliceOffset ?? x86SliceOffset).map(Int.init)
    }

    private static func readBuildVersion(buffer: UnsafeRawBufferPointer, offset: Int) -> UInt32? {
        guard offset + MemoryLayout<mach_header>.size <= buffer.count else { return nil }
        let mhMagic = buffer.load(fromByteOffset: offset, as: UInt32.self)
        let is64: Bool
        switch mhMagic {
        case MH_MAGIC_64: is64 = true
        case MH_MAGIC:    is64 = false
        default:          return nil
        }
        let headerSize = is64 ? MemoryLayout<mach_header_64>.size : MemoryLayout<mach_header>.size
        guard offset + headerSize <= buffer.count else { return nil }
        let ncmds: UInt32 = is64
            ? buffer.load(fromByteOffset: offset, as: mach_header_64.self).ncmds
            : buffer.load(fromByteOffset: offset, as: mach_header.self).ncmds

        var cursor = offset + headerSize
        let buildVersionCmd = UInt32(LC_BUILD_VERSION)
        for _ in 0..<Int(ncmds) {
            guard cursor + MemoryLayout<load_command>.size <= buffer.count else { return nil }
            let lc = buffer.load(fromByteOffset: cursor, as: load_command.self)
            if lc.cmd == buildVersionCmd {
                guard cursor + MemoryLayout<build_version_command>.size <= buffer.count else { return nil }
                let bvc = buffer.load(fromByteOffset: cursor, as: build_version_command.self)
                return bvc.platform
            }
            cursor += Int(lc.cmdsize)
        }
        return nil
    }
}
#endif
