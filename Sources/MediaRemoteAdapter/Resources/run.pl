#!/usr/bin/perl

# Copyright (c) 2025 Jonas van den Berg
# This file is licensed under the BSD 3-Clause License.

use strict;
use warnings;
use Getopt::Long;
use DynaLoader;

# --- Autoflush STDOUT ---
# This is critical. It prevents Perl from buffering output and ensures
# that data is sent to the parent Swift process immediately.
$| = 1;

# --- Command-Line Argument Parsing ---
my $bundle_identifier;
my $debug_dump;
GetOptions(
    'id=s'       => \$bundle_identifier,
    'debug-dump' => \$debug_dump,
);

# If a bundle ID is provided, set it as an environment variable.
# This allows the Objective-C code to see the filter.
if (defined $bundle_identifier) {
    $ENV{'MEDIAREMOTEADAPTER_bundle_identifier'} = $bundle_identifier;
}

# When --debug-dump is on, ask the Objective-C side to embed the full source
# NowPlayingInfo dictionary in every payload as `__debugFullDump`. The Swift
# side decides what to do with it (typically log to console).
if ($debug_dump) {
    $ENV{'MEDIAREMOTEADAPTER_debug_dump'} = '1';
}

# --- Script Setup ---
# This script dynamically loads the MediaRemoteAdapter dylib and executes
# a command. It's designed to be called by a parent process that provides
# the full path to the dylib.

my $usage = "Usage: $0 [--id <bundle_id>] [--debug-dump] <path_to_dylib> <loop|play|pause|...>";
die $usage unless @ARGV >= 2;

my $dylib_path = shift @ARGV;
my $command = shift @ARGV;

unless (-e $dylib_path) {
    die "Dynamic library not found at $dylib_path\n";
}

# --- Manual DynaLoader Invocation ---

# 1. Load the library file directly.
my $libref = DynaLoader::dl_load_file($dylib_path)
    or die "Can't load '$dylib_path': " . DynaLoader::dl_error();

# 2. Find and install each C function as a Perl subroutine.
# This avoids any high-level magic and gives us direct control.
sub install_xsub {
    my ($perl_name, $lib) = @_;
    # C functions are usually prefixed with an underscore by the compiler.
    my $c_name = "_" . $perl_name;

    my $symref = DynaLoader::dl_find_symbol($lib, $c_name);
    
    # If the mangled name isn't found, try the plain name as a fallback.
    unless ($symref) {
        $symref = DynaLoader::dl_find_symbol($lib, $perl_name);
    }

    die "Can't find symbol '$perl_name' or '$c_name' in '$dylib_path'" unless $symref;
    
    # Install the C function into the main:: namespace so we can call it.
    DynaLoader::dl_install_xsub("main::" . $perl_name, $symref);
}

# 3. Install all the functions we need from the library.
install_xsub("bootstrap", $libref);
install_xsub("loop", $libref);
install_xsub("play", $libref);
install_xsub("pause_command", $libref);
install_xsub("toggle_play_pause", $libref);
install_xsub("next_track", $libref);
install_xsub("previous_track", $libref);
install_xsub("stop_command", $libref);
install_xsub("set_time_from_env", $libref);
install_xsub("update_player_state", $libref);
# 4. Call the bootstrap function to initialize the C code.
bootstrap();

# 5. Dispatch a single command to the newly installed subroutines. Returns a
# false value for an unrecognised name so each caller can report it its own
# way: the one-shot path dies, the serve loop keeps running.
sub dispatch_command {
    my ($command_name, @command_arguments) = @_;

    if ($command_name eq 'play') {
        play();
    } elsif ($command_name eq 'pause') {
        pause_command();
    } elsif ($command_name eq 'toggle_play_pause') {
        toggle_play_pause();
    } elsif ($command_name eq 'next_track') {
        next_track();
    } elsif ($command_name eq 'previous_track') {
        previous_track();
    } elsif ($command_name eq 'stop') {
        stop_command();
    } elsif ($command_name eq 'update_player_state') {
        # The digest of the cover the host already holds, if it holds one: the
        # answer then leaves that cover out.
        $ENV{'MEDIAREMOTEADAPTER_known_artwork_digest'} = $command_arguments[0] // '';
        update_player_state();
    } elsif ($command_name eq 'set_time') {
        my $elapsed_time = $command_arguments[0];
        return 0 unless defined $elapsed_time;
        $ENV{'MEDIAREMOTE_SET_TIME'} = $elapsed_time;
        set_time_from_env();
    } else {
        return 0;
    }

    return 1;
}

# Read commands from stdin, one per line, until the host closes the pipe.
#
# This exists so a host does not have to spawn a process per command: every
# spawn pays for a fork, a `dl_load_file` of the dylib and a `bootstrap()`,
# all of which are already done by the time this loop starts. `bootstrap()`
# only creates a dispatch queue and reads the environment, so — unlike `loop`
# — no run loop is needed here; each command either completes synchronously
# or waits on its own semaphore.
#
# A line is the command name followed by its arguments, separated by tabs.
# Results are printed by the dylib, which flushes stdout after every line, so
# the host reads each one as it arrives.
sub serve {
    while (my $command_line = <STDIN>) {
        chomp $command_line;
        next if $command_line eq '';

        my ($command_name, @command_arguments) = split(/\t/, $command_line, -1);
        unless (dispatch_command($command_name, @command_arguments)) {
            print STDERR "Unknown or malformed command: $command_line\n";
        }
    }
}

# 6. Execute the requested command.
if ($command eq 'loop') {
    loop();
} elsif ($command eq 'serve') {
    serve();
} else {
    dispatch_command($command, @ARGV)
        or die "Unknown or malformed command: $command\n";

    # For single commands, add a tiny sleep. This gives the command time to be
    # processed by the system before this script exits and the pipe closes.
    # `serve` needs no such wait: its pipe stays open for the next command.
    select(undef, undef, undef, 0.01); # Sleep for 10ms
}
