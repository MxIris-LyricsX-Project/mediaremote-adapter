# Changelog

All notable changes to MediaRemoteAdapter will be documented in this file.

## [Unreleased]

### Changed

- **The minimum supported system is now macOS 11.** The `serve`-mode rewrite writes each command with `FileHandle.write(contentsOf:)`, which is only available from macOS 10.15.4, so the package no longer compiled at the `.macOS(.v10_15)` it declared. The throwing write is what lets a dead long-lived process be detected and restarted — the old non-throwing `write(_:)` raises an Objective-C exception on a broken pipe that Swift cannot catch — so the deployment target moves instead of the code.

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
