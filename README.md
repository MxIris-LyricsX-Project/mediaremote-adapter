# MediaRemoteAdapter

A Swift package for macOS that provides a robust, modern interface for controlling media playback and receiving track information, designed to work around the sandboxing and entitlement restrictions of the private `MediaRemote.framework`.

## How It Works
This package uses a unique architecture to gain the necessary permissions for media control:

1.  **Swift `MediaController`:** The public API you interact with in your app. It's a simple, modern Swift class.
2.  **Objective-C Bridge:** An internal library containing the code that calls the private `MediaRemote.framework` functions.
3.  **Perl Interpreter:** The `MediaController` does not call the Objective-C code directly. Instead, it executes a bundled Perl script using the system's `/usr/bin/perl`, which has the necessary entitlements to access the media service.
4.  **Dynamic Loading:** At runtime, the Perl script dynamically loads the compiled Objective-C library, acting as a sandboxed bridge. It passes commands in from your app and streams track data back out over a pipe.
5.  **Two long-lived processes:** One runs the script in `loop` mode and pushes media events as they happen. The other runs it in `serve` mode and executes playback commands read line by line from its stdin. Both are started once and reused, so issuing a command costs a single line written to a pipe — not a process spawn, a dynamic-library load and a `bootstrap()`. A host may poll with `updatePlayerState()`: the request names the cover the controller already holds, and the answer leaves that cover out unless it changed.

This approach provides the power of the private framework with the safety and convenience of a modern Swift Package.

<img src="https://github.com/user-attachments/assets/ddb17380-37fd-4b63-803e-b82f616db48d" alt="drawing" width="400"/>

## Installation

You can add `MediaRemoteAdapter` to your project using the Swift Package Manager.

1.  In Xcode, open your project and navigate to **File > Add Packages...**
2.  Enter the repository URL: `https://github.com/ejbills/mediaremote-adapter.git`
3.  Choose the `MediaRemoteAdapter` product and add it to your application's target.

### Important: Embedding the Framework

After adding the package, you must ensure the framework is correctly embedded and signed.

1.  In the Project Navigator, select your project, then select your main application target.
2.  Go to the **General** tab.
3.  Find the **"Frameworks, Libraries, and Embedded Content"** section.
4.  `MediaRemoteAdapter.framework` should be listed. Change its setting from "Do Not Embed" to **"Embed & Sign"**.

This crucial step copies the framework into your app and signs it with your developer identity, as required by macOS.

## Usage

### Basic Example

Here is a basic example of how to use `MediaController`.

```swift
import MediaRemoteAdapter
import Foundation
import AppKit

class YourAppController {
    let mediaController = MediaController()
    var currentTrackDuration: TimeInterval = 0

    init() {
        // Handle incoming track data
        mediaController.onTrackInfoReceived = { trackInfo in
            print("Now Playing: \(trackInfo.payload.title ?? "N/A")")
            self.currentTrackDuration = (trackInfo.payload.durationMicros ?? 0) / 1_000_000
            
            if let artworkImage = trackInfo.payload.artwork {
                // Use your image here...
            }
        }
        
        // Handle playback time updates for your UI
        // WARNING: This handler is for demonstration only. It uses a polling
        // mechanism that can lead to high CPU usage and is not recommended for
        // production environments. The timer is an estimate.
        mediaController.onPlaybackTimeUpdate = { elapsedTime in
            let percentage = self.currentTrackDuration > 0 ? (elapsedTime / self.currentTrackDuration) * 100 : 0
            print(String(format: "Progress: %.2f%%", percentage))
            // Update your progress bar here
        }

        // Optionally handle cases where JSON decoding fails
        mediaController.onDecodingError = { error, data in
            print("Failed to decode JSON: \(error)")
        }

        // Handle listener termination
        mediaController.onListenerTerminated = {
            print("MediaRemoteAdapter listener process was terminated.")
        }
    }

    func setupAndStart() {
        // Start listening for media events in the background.
        mediaController.startListening()
    }

    // All playback commands are asynchronous.
    func play() { mediaController.play() }
    func pause() { mediaController.pause() }
    func togglePlayPause() { mediaController.togglePlayPause() }
    func nextTrack() { mediaController.nextTrack() }
    func previousTrack() { mediaController.previousTrack() }
    func stop() { mediaController.stop() }
    
    func seek(to seconds: Double) {
        mediaController.setTime(seconds: seconds)
    }
}
```

### Filtering by Application

Pass bundle identifiers to hear only about those applications:

```swift
let controller = MediaController(bundleIdentifiers: ["com.apple.Music", "com.spotify.client"])
controller.onTrackInfoReceived = { trackInfo, userInfo in
    // Only ever Music or Spotify, even while another application plays.
}
controller.startListening()
```

MediaRemote elects a single now playing application, and without an allowlist the adapter reports that one. With an allowlist it follows the allowed applications themselves, whichever application is elected: a browser tab playing over Music neither hides Music's track changes and pauses from the controller nor reaches it. It reads them through MediaRemote's per-player notifications and calls (`MRMediaRemoteGetNowPlayingClients`, `MRMediaRemoteGetNowPlayingInfoForPlayer`, `MRMediaRemoteGetPlaybackStateForPlayer`).

- Every report is track information carrying `isPlaying`; `onPlaybackStateReceived` is not called. A report with no track (`nil`) means no allowed application has one.
- When several allowed applications have a track, the elected one wins if it is allowed, then the most recently updated playing one, then the most recently updated paused one.
- An application that plays through a helper, such as a browser, matches by its parent application's bundle identifier.
- Where the per-player calls are missing, the adapter falls back to the elected application and reports it only while it is allowed. Setting `MEDIAREMOTEADAPTER_elected_application_only=1` in the environment of the Perl process forces this fallback, for tests and diagnosis.

### Controlling Specific Applications

The `MediaRemote` framework sends playback commands to whichever application the system currently considers the "Now Playing" app. **You cannot target a command to a specific background application.**

To control a specific app (e.g., Spotify), you must first make it the active media source. This is typically done through user interaction (like pressing play in the app's window) or programmatically via AppleScript.

For example, you can use `osascript` from the command line to tell an app to play, which brings it to the forefront of media control:
```sh
osascript -e 'tell application "Music" to play'
```
After this, any calls like `mediaController.pause()` will be directed to Music.

## API Overview

### `MediaController(bundleIdentifier: String? = nil)`
Initializes a new controller. If `bundleIdentifier` is provided, the controller will only receive notifications from the application with that ID.

### `var bundleIdentifier: String?`
The bundle identifier of the application to filter events from. This can be set after initialization, but will only take effect the next time `startListening()` is called.

### `var onTrackInfoReceived: ((TrackInfo) -> Void)?`
A closure that is called whenever new track information is available. It provides a decoded `TrackInfo` object, which contains all track metadata and a computed `artwork` property of type `NSImage?`.

### `var onPlaybackTimeUpdate: ((_ elapsedTime: TimeInterval) -> Void)?`
A closure that provides a continuous stream of the current track's elapsed time in seconds. It fires multiple times per second while a track is playing and provides a final update when it's paused. This is ideal for updating UI elements like a progress bar.

> **Note:** The playback timer is an estimate and not guaranteed to be perfectly accurate. Due to its reliance on frequent polling, this feature can cause high CPU usage and is therefore not recommended for prolonged use in production environments where performance is critical.

### `var onDecodingError: ((Error, Data) -> Void)?`
An optional closure that is called if the incoming JSON data from the listener process cannot be decoded into a `TrackInfo` object. This can be useful for debugging or handling unexpected data structures.

### `var onListenerTerminated: (() -> Void)?`
A closure that is called if the background listener process terminates unexpectedly. You may want to restart it here.

### `startListening()`
Spawns the background Perl process to begin listening for media events.

### `stopListening()`
Terminates both background processes: the event listener and the command process.

### Playback Commands
These functions write an asynchronous command to the long-lived command process, which is started on first use.
- `play()`
- `pause()`
- `togglePlayPause()`
- `nextTrack()`
- `previousTrack()`
- `stop()`
- `setTime(seconds: Double)`

## Testing

`swift test` runs probe tests against the real MediaRemote of the Mac it runs on; they skip themselves before macOS 15.4, where hosts do not use the adapter. They launch two hidden stand-in players (`Tests/NowPlayingStandIn`), each wrapped in a throwaway application bundle with its own bundle identifier, and run the adapter under `/usr/bin/perl` the way a host does. One player is allowed and the other plays on top of it, and the probes check that the allowed player's track changes, pauses, stops and cover still arrive, that the host's poll reports it and leaves out a cover the host already holds, and that nothing from the other player gets through, on the fallback to the elected application as well. Without an allowlist they check that a pause reported only as a playing-state change still arrives as track information.

Each probe holds the system's now playing slot for a few seconds, so Control Center shows the stand-ins while they run. They play no audio, and a player you are listening to keeps playing.

## Acknowledgements

This project is a Swift-based implementation heavily inspired by the original Objective-C project, [ungive/mediaremote-adapter](https://github.com/ungive/mediaremote-adapter). The core technique of using a Perl script to bypass framework restrictions was pioneered in that repository.

## License

This project is licensed under the BSD 3-Clause License. See the [LICENSE](LICENSE) file for details.
