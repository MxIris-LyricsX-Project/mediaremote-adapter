# Changelog

All notable changes to MediaRemoteAdapter will be documented in this file.

## [0.1.9] - 2026-12-28

### Changed

- **A poll no longer sends a cover the host already holds.** Every answer to `updatePlayerState()` carried the whole cover as base64, about 100 KB, once a second in a host that polls. The adapter now names each cover by its SHA-256 (`artworkDigest`); the host's request passes the digest of the cover it holds (`update_player_state<TAB><digest>`), and the answer leaves that cover out. `MediaController` puts it back in, so `TrackInfo` still always has its artwork and the public API is unchanged. A request without a digest gets the cover, as before.

- Reading a long line searches each read for the end of the line once, with `memchr`. The whole unfinished line used to be searched again on every read, byte by byte through a generic collection search, which was most of what the adapter cost its host.

## [0.1.8] - 2026-12-13

### Fixed

- **With an allowlist, the adapter follows the allowed applications instead of the elected one.** It used to read only the application MediaRemote elected and drop it when it was not allowed. While a browser tab held the now playing slot, an allowed player's track changes, pauses and stops therefore never arrived, so the host kept showing the old track, or kept counting time after a pause. Meanwhile the elected application's playback state went through unfiltered, and its empty track information cleared the host: the tab pausing or closing paused or cleared the allowed player. The adapter now listens to MediaRemote's per-player notifications and reads each allowed application through its player path, in both the `loop` and the host's `update_player_state` poll; reports from other applications no longer reach the host. Where the per-player calls are missing it falls back to the elected application, filtered before anything is printed.

- Without an allowlist, the listener also reads the elected application again when its playing state changes, since browser media sessions do not always post an information change on pause and resume (from [ejbills/mediaremote-adapter](https://github.com/ejbills/mediaremote-adapter) `b0884cf`).

- After mediaremoted restarts, the listener reads the allowed applications again, which resumes their updates.

### Added

- Probe tests (`swift test`) that drive two stand-in players against the real MediaRemote; see the README's Testing section.

- `MEDIAREMOTEADAPTER_elected_application_only=1` makes a Perl process report only the elected application even with an allowlist, as on systems without the per-player calls.

## [0.1.7] - 2026-09-18

### Changed

- **The minimum supported system is now macOS 11.** The `serve`-mode rewrite writes each command with `FileHandle.write(contentsOf:)`, which is only available from macOS 10.15.4, so the package no longer compiled at the `.macOS(.v10_15)` it declared. The throwing write is what lets a dead long-lived process be detected and restarted — the old non-throwing `write(_:)` raises an Objective-C exception on a broken pipe that Swift cannot catch — so the deployment target moves instead of the code.

## [0.1.6] - 2026-09-18

### Changed

- **Playback commands no longer spawn a process each.** A second long-lived process now runs the Perl script in a new `serve` mode, which reads commands from stdin one line at a time (name and arguments, tab-separated). `MediaController` writes to that pipe instead of launching `/usr/bin/perl` per command.

  Every command used to pay for a `fork`, a `dl_load_file` of the adapter dylib, a `bootstrap()` and a 10 ms settle sleep — and the caller blocked a GCD thread in `waitUntilExit()` for the whole of it. A host that calls `updatePlayerState()` on every playback-state change pays that on every change, which is the usual wiring, because the listener's state pushes carry only a state code and no track info. Now that cost is paid once at startup and each command is a single line written to a pipe.

  This is the same code path as the 1.0.1 deadlock fix. That fix drained the pipe asynchronously so a large payload could no longer wedge the child process, but it left the per-command process model in place; this removes the model itself.

  `serve` needs no run loop: `bootstrap()` only creates a dispatch queue and reads the environment, and each command either completes synchronously or waits on its own semaphore.

- The public API is unchanged. `stopListening()` now terminates both long-lived processes, and the command process restarts itself on the next command if it dies.

### Fixed

- Reading a command's output no longer takes two paths at once. The old code set `readabilityHandler` to `nil` and then called `readDataToEndOfFile()` on the same handle — setting the handler to `nil` does not wait for one that is already running, so both could append to the output buffer. It also left file-handle monitoring dispatch sources behind: a sampled host had ten of them alive at the same time.

## [1.0.1] - 2026-01-20

### Fixed

- **Critical: Fixed pipe deadlock in `runPerlCommand`** that caused the application to become unresponsive.

  **Root Cause:** When executing synchronous Perl commands (e.g., `updatePlayerState`, `play`, `pause`), the method called `waitUntilExit()` before reading from the output pipe. If the child process wrote more data than the pipe buffer could hold (~64KB), the write would block, preventing the process from exiting. This created a deadlock where:
  1. The parent waited for the child to exit
  2. The child waited for the parent to read the pipe

  **Impact:** Each deadlocked call consumed a GCD thread. After ~64 calls, the dispatch thread pool was exhausted, causing the entire application to freeze (windows couldn't close, UI unresponsive).

  **Solution:** Implemented asynchronous pipe reading using `readabilityHandler` to continuously drain the pipe buffer while waiting for the process to exit.

## [1.0.0] - Initial Release

- Initial implementation of MediaRemoteAdapter
- Swift interface for macOS media control via private MediaRemote.framework
- Perl-based sandboxing bridge for entitlement bypass
- Support for track info, playback state, and media commands
