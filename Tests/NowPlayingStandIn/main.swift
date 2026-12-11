// A stand-in media player for the adapter's probe tests.
//
// It registers with MediaRemote through MPNowPlayingInfoCenter, exactly as a
// real player does, and takes its commands from stdin so a test can decide
// which application holds the system's now playing slot and when. It plays
// no audio. The tests wrap this executable in an application bundle per
// bundle identifier they need, so MediaRemote sees each copy as a separate
// application.
//
// Protocol, one line each way:
//   stdin   play<TAB><title>   publish <title> as playing, with a cover
//           pause              keep the title, report it paused
//           pause-state        report paused without touching the
//                              information, as browser media sessions do
//           stop               clear the now playing information
//   stdout  ready<TAB><pid>    once, after the remote commands are registered
//           done<TAB><command> after each command has been applied

import AppKit
import MediaPlayer

let bundleIdentifier = Bundle.main.bundleIdentifier ?? "unknown"
let nowPlayingInfoCenter = MPNowPlayingInfoCenter.default()
let remoteCommandCenter = MPRemoteCommandCenter.shared()

// MediaRemote only treats a process as a player once it handles commands.
for remoteCommand in [
    remoteCommandCenter.playCommand,
    remoteCommandCenter.pauseCommand,
    remoteCommandCenter.togglePlayPauseCommand,
    remoteCommandCenter.nextTrackCommand,
    remoteCommandCenter.previousTrackCommand,
] {
    remoteCommand.isEnabled = true
    remoteCommand.addTarget { _ in .success }
}

/// A plain 64-pixel square, drawn without a window server connection.
let coverArtwork: MPMediaItemArtwork = {
    let side = 64
    let context = CGContext(
        data: nil,
        width: side,
        height: side,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    let image = NSImage(cgImage: context.makeImage()!, size: NSSize(width: side, height: side))
    return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
}()

func writeLine(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func apply(commandLine: String) {
    let fields = commandLine.components(separatedBy: "\t")
    guard let commandName = fields.first, !commandName.isEmpty else { return }

    switch commandName {
    case "play":
        let title = fields.count > 1 ? fields[1] : "Untitled"
        nowPlayingInfoCenter.nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "\(bundleIdentifier) Artist",
            MPMediaItemPropertyAlbumTitle: "\(bundleIdentifier) Album",
            MPMediaItemPropertyPlaybackDuration: 240.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPMediaItemPropertyArtwork: coverArtwork,
        ]
        nowPlayingInfoCenter.playbackState = .playing
    case "pause":
        var nowPlayingInformation = nowPlayingInfoCenter.nowPlayingInfo ?? [:]
        nowPlayingInformation[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
        nowPlayingInfoCenter.nowPlayingInfo = nowPlayingInformation
        nowPlayingInfoCenter.playbackState = .paused
    case "pause-state":
        nowPlayingInfoCenter.playbackState = .paused
    case "stop":
        nowPlayingInfoCenter.playbackState = .stopped
        nowPlayingInfoCenter.nowPlayingInfo = nil
    default:
        writeLine("unknown\t\(commandName)")
        return
    }
    writeLine("done\t\(commandName)")
}

let commandReader = Thread {
    while let commandLine = readLine() {
        DispatchQueue.main.async { apply(commandLine: commandLine) }
    }
    // The test closed stdin, or died: leave the now playing slot to others.
    DispatchQueue.main.async {
        nowPlayingInfoCenter.playbackState = .stopped
        nowPlayingInfoCenter.nowPlayingInfo = nil
        exit(0)
    }
}
commandReader.start()

writeLine("ready\t\(ProcessInfo.processInfo.processIdentifier)")
RunLoop.main.run()
