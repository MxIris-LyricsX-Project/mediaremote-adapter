// Copyright (c) 2025 Jonas van den Berg
// This file is licensed under the BSD 3-Clause License.

#include <errno.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <unistd.h>

#import <CommonCrypto/CommonDigest.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

#import "MediaRemote.h"
#import "MediaRemoteAdapter.h"
#import "MediaRemoteAdapterKeys.h"

static CFRunLoopRef _runLoop = NULL;
static dispatch_queue_t _queue;
static NSArray<NSString *> *_targetBundleIdentifiers = NULL;
static BOOL _debugDumpEnabled = NO;
/// Reports only the elected application even with an allowlist, as on a
/// system without the per-player calls. For tests and diagnosis.
static BOOL _electedApplicationOnly = NO;
/// The digest of the cover the host named in its latest update request, which
/// is left out of the reports; nil in the `loop`, whose reports always carry
/// the cover. Only touched on `_queue`.
static NSString *_knownArtworkDigest = nil;

static void printOut(NSString *message) {
    fprintf(stdout, "%s\n", [message UTF8String]);
    fflush(stdout);
}

static void printErr(NSString *message) {
    fprintf(stderr, "%s\n", [message UTF8String]);
    fflush(stderr);
}

static NSString *formatError(NSError *error) {
    return
    [NSString stringWithFormat:@"%@ (%@:%ld)", [error localizedDescription],
     [error domain], (long)[error code]];
}

static NSString *serializeData(NSDictionary *data, NSString *notificationName) {
    NSError *error;
    NSDictionary *wrappedData = @{
        @"notificationName": notificationName,
        @"payload" : data != nil ? data : @{},
    };
    NSData *serialized = [NSJSONSerialization dataWithJSONObject:wrappedData
                                                         options:0
                                                           error:&error];
    if (!serialized) {
        printErr([NSString stringWithFormat:@"Failed for serialize data: %@",
                  formatError(error)]);
        return nil;
    }
    return [[NSString alloc] initWithData:serialized
                                 encoding:NSUTF8StringEncoding];
}

/// The SHA-256 of `data` in hexadecimal, or nil without data.
static NSString *digestOfData(NSData *data) {
    if (data == nil) {
        return nil;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hexadecimalDigest = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger byteIndex = 0; byteIndex < CC_SHA256_DIGEST_LENGTH; byteIndex++) {
        [hexadecimalDigest appendFormat:@"%02x", digest[byteIndex]];
    }
    return hexadecimalDigest;
}

static NSMutableDictionary * convertNowPlayingInformation(NSDictionary *information) {
    
    if (!information) {
        return nil;
    }
    
    NSMutableDictionary *data = [NSMutableDictionary dictionary];
    
    void (^setKey)(id, id) = ^(id key, id fromKey) {
        id value = [NSNull null];
        if (information != nil) {
            id result =
            information[fromKey];
            if (result != nil) {
                value = result;
            }
        }
        [data setObject:value forKey:key];
    };
    
    void (^setValue)(id, id (^)(void)) = ^(id key, id (^evaluate)(void)) {
        id value = nil;
        if (information != nil) {
            value = evaluate();
        }
        if (value != nil) {
            [data setObject:value forKey:key];
        } else {
            [data setObject:[NSNull null] forKey:key];
        }
    };
    
    setKey(kTitle, kMRMediaRemoteNowPlayingInfoTitle);
    setKey(kArtist, kMRMediaRemoteNowPlayingInfoArtist);
    setKey(kAlbum, kMRMediaRemoteNowPlayingInfoAlbum);
    setKey(@"uniqueIdentifier", kMRMediaRemoteNowPlayingInfoUniqueIdentifier);
    setValue(kDurationMicros, ^id {
        id duration =
        information[kMRMediaRemoteNowPlayingInfoDuration];
        if (duration != nil) {
            NSTimeInterval durationMicros = [duration doubleValue] * 1000 * 1000;
            if (isinf(durationMicros) || isnan(durationMicros)) {
                return nil;
            }
            return @(floor(durationMicros));
        }
        return nil;
    });
    setValue(kElapsedTimeMicros, ^id {
        id elapsedTimeValue =
        information[kMRMediaRemoteNowPlayingInfoElapsedTime];
        if (elapsedTimeValue != nil) {
            NSTimeInterval elapsedTimeMicros =
            [elapsedTimeValue doubleValue] * 1000 * 1000;
            if (isinf(elapsedTimeMicros) || isnan(elapsedTimeMicros)) {
                return nil;
            }
            return @(floor(elapsedTimeMicros));
        }
        return nil;
    });
    setValue(kTimestampEpochMicros, ^id {
        NSDate *timestampValue =
        information[kMRMediaRemoteNowPlayingInfoTimestamp];
        if (timestampValue != nil) {
            NSTimeInterval timestampEpoch = [timestampValue timeIntervalSince1970];
            NSTimeInterval timestampEpochMicro = timestampEpoch * 1000 * 1000;
            return @(floor(timestampEpochMicro));
        }
        return nil;
    });
    setKey(kArtworkMimeType, kMRMediaRemoteNowPlayingInfoArtworkMIMEType);
    NSData *artworkData = information[kMRMediaRemoteNowPlayingInfoArtworkData];
    NSString *artworkDigest = digestOfData(artworkData);
    setValue(kArtworkDigest, ^id {
        return artworkDigest;
    });
    setValue(kArtworkDataBase64, ^id {
        // The host holds this cover already; the digest tells it which.
        if (artworkDigest != nil && [artworkDigest isEqual:_knownArtworkDigest]) {
            return nil;
        }
        return [artworkData base64EncodedStringWithOptions:0];
    });

    if (_debugDumpEnabled) {
        // Surface every entry in the source dictionary so the Swift side can
        // see fields this adapter normally drops. Strings/numbers pass through;
        // dates become epoch seconds; NSData is replaced with a length marker;
        // everything else falls back to -description.
        NSMutableDictionary *fullDump = [NSMutableDictionary dictionary];
        [information enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            NSString *keyString = [key description];
            if ([value isKindOfClass:[NSString class]] ||
                [value isKindOfClass:[NSNumber class]]) {
                fullDump[keyString] = value;
            } else if ([value isKindOfClass:[NSDate class]]) {
                fullDump[keyString] = @([(NSDate *)value timeIntervalSince1970]);
            } else if ([value isKindOfClass:[NSData class]]) {
                fullDump[keyString] = [NSString stringWithFormat:@"<NSData length=%lu>",
                                       (unsigned long)[(NSData *)value length]];
            } else {
                fullDump[keyString] = [value description];
            }
        }];
        data[@"__debugFullDump"] = fullDump;
    }

    return data;
}


// Always sends the full data payload, except for a cover the host named in its
// update request. No more diffing.
static void printData(NSDictionary *data, NSString *notificationName) {
    NSString *serialized = serializeData(data, notificationName);
    if (serialized != nil) {
        printOut(serialized);
    }
}

#pragma mark - Clients

// The clients MediaRemote hands out are `MRClient` objects, or
// `_MRNowPlayingClientProtobuf` ones from older calls. Both have the
// properties read here, but only the protobuf has the `hasXxx` accessors, and
// calling one on an `MRClient` crashes — so ask the object before reading.
static id clientProperty(id client, NSString *propertyName) {
    if (client == nil || ![client respondsToSelector:NSSelectorFromString(propertyName)]) {
        return nil;
    }
    return [client valueForKey:propertyName];
}

static NSString *clientStringProperty(id client, NSString *propertyName) {
    id value = clientProperty(client, propertyName);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static int clientProcessIdentifier(id client) {
    id value = clientProperty(client, @"processIdentifier");
    return [value isKindOfClass:[NSNumber class]] ? [value intValue] : 0;
}

/// The identifier the allowlist is matched against: the parent application's
/// when the client is hosted by one, such as a browser's media helper.
static NSString *clientApplicationBundleIdentifier(id client) {
    return clientStringProperty(client, @"parentApplicationBundleIdentifier")
        ?: clientStringProperty(client, @"bundleIdentifier");
}

static BOOL hasAllowlist(void) {
    return _targetBundleIdentifiers.count > 0;
}

/// Whether the allowlist lets the client's reports through. A client whose
/// application cannot be told passes, as it always has: refusing it would
/// drop the state of an allowed application MediaRemote did not identify.
static BOOL allowlistPasses(id client) {
    NSString *applicationBundleIdentifier = clientApplicationBundleIdentifier(client);
    return !hasAllowlist() || applicationBundleIdentifier == nil ||
        [_targetBundleIdentifiers containsObject:applicationBundleIdentifier];
}

/// Whether the client is an application on the allowlist.
static BOOL isAllowedApplication(id client) {
    NSString *applicationBundleIdentifier = clientApplicationBundleIdentifier(client);
    return applicationBundleIdentifier != nil &&
        [_targetBundleIdentifiers containsObject:applicationBundleIdentifier];
}

static BOOL isSameClient(id client, id otherClient) {
    if (client == nil || otherClient == nil) {
        return NO;
    }
    int processIdentifier = clientProcessIdentifier(client);
    int otherProcessIdentifier = clientProcessIdentifier(otherClient);
    if (processIdentifier > 0 && otherProcessIdentifier > 0) {
        return processIdentifier == otherProcessIdentifier;
    }
    NSString *bundleIdentifier = clientStringProperty(client, @"bundleIdentifier");
    return bundleIdentifier != nil &&
        [bundleIdentifier isEqualToString:clientStringProperty(otherClient, @"bundleIdentifier")];
}

#pragma mark - Payloads

/// The JSON payload for one application's now playing state, or nil when it
/// has no title to show.
static NSMutableDictionary *payloadForNowPlayingInformation(NSDictionary *nowPlayingInformation, BOOL isPlaying, id client) {
    if (nowPlayingInformation == nil || [nowPlayingInformation count] == 0) {
        return nil;
    }
    id title = nowPlayingInformation[kMRMediaRemoteNowPlayingInfoTitle];
    if (title == nil || title == [NSNull null] || ([title isKindOfClass:[NSString class]] && [(NSString *)title length] == 0)) {
        return nil;
    }

    NSMutableDictionary *data = convertNowPlayingInformation(nowPlayingInformation);
    [data setObject:@(isPlaying) forKey:(NSString *)kIsPlaying];

    // Surface the now-playing client's identity in every payload so the host
    // can: (1) display the source app, (2) detect iOS-on-Mac apps that abuse
    // NowPlayingInfo fields (packing "song — artist" into one field, lyrics
    // into another) and apply field recovery only for those.
    NSString *bundleIdentifier = clientStringProperty(client, @"bundleIdentifier");
    if (bundleIdentifier) {
        [data setObject:bundleIdentifier forKey:@"bundleIdentifier"];
    }
    NSString *parentApplicationBundleIdentifier = clientStringProperty(client, @"parentApplicationBundleIdentifier");
    if (parentApplicationBundleIdentifier) {
        [data setObject:parentApplicationBundleIdentifier forKey:@"parentApplicationBundleIdentifier"];
    }
    int processIdentifier = clientProcessIdentifier(client);
    if (processIdentifier > 0) {
        [data setObject:@(processIdentifier) forKey:@"processIdentifier"];
    }
    NSString *displayName = clientStringProperty(client, @"displayName");
    if (displayName) {
        [data setObject:displayName forKey:@"applicationName"];
    }
    return data;
}

#pragma mark - The elected application

// Reports the application MediaRemote elected. With an allowlist this path
// only runs when the per-player calls are missing, and it can then only
// report the elected application while that one is allowed.

static void processNowPlayingInfo(NSDictionary *nowPlayingInformation, BOOL isPlaying, id client) {
    // Check the allowlist before anything is printed: an application outside
    // it must not clear an allowed one's state by reporting nothing.
    if (!allowlistPasses(client)) {
        return;
    }
    printData(payloadForNowPlayingInformation(nowPlayingInformation, isPlaying, client),
              kMRMediaRemoteNowPlayingInfoDidChangeNotification);
}

static void printPlaybackState(id playbackState) {
    if (playbackState) {
        printData(@{ @"playbackState": @([playbackState integerValue])}, kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification);
    } else {
        printData(nil, kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification);
    }
}

/// Passes on a playback state notification, unless an allowlist rules out
/// the application it is about: a browser tab pausing or closing must not
/// pause or clear an allowed player.
static void processPlaybackStateNotification(NSDictionary *userInfo) {
    id playbackState = userInfo[@"kMRMediaRemotePlaybackStateUserInfoKey"];
    if (!hasAllowlist()) {
        printPlaybackState(playbackState);
        return;
    }
    // The notification names its client; by the time this runs the elected
    // application may already be another one.
    id client = userInfo[kMRNowPlayingClientUserInfoKey];
    if (client != nil) {
        if (allowlistPasses(client)) {
            printPlaybackState(playbackState);
        }
        return;
    }
    MRMediaRemoteGetNowPlayingClient(_queue, ^(_MRNowPlayingClientProtobuf * _Nullable electedClient) {
        if (allowlistPasses(electedClient)) {
            printPlaybackState(playbackState);
        }
    });
}

// Reads the elected application's track, playing state and identity and
// passes them to the processing function.
static void fetchElectedApplication(void (^completion)(void)) {
    MRMediaRemoteGetNowPlayingClient(_queue, ^(_MRNowPlayingClientProtobuf * _Nullable client) {
        MRMediaRemoteGetNowPlayingInfo(_queue, ^(CFDictionaryRef information) {
            NSDictionary *nowPlayingInformation = information != NULL ? [(__bridge NSDictionary *)information copy] : nil;
            MRMediaRemoteGetNowPlayingApplicationIsPlaying(_queue, ^(Boolean isPlaying) {
                processNowPlayingInfo(nowPlayingInformation, isPlaying, client);
                if (completion) {
                    completion();
                }
            });
        });
    });
}

#pragma mark - Following allowed applications

// With an allowlist, the adapter reports the allowed applications' own state
// whichever application MediaRemote elected, so a browser tab playing on top
// of an allowed player neither hides the player's changes nor reaches the
// host. It reads every allowed application through its player path and
// reports one of them, as track information carrying `isPlaying`; it prints
// no playback state lines, and an empty payload when no allowed application
// has a track.

/// Whether this process follows the allowed applications rather than the
/// elected one.
static BOOL followsAllowedApplications(void) {
    return hasAllowlist() && !_electedApplicationOnly && MRMediaRemoteCanReadPlayers();
}

/// What one allowed application reported. Only touched on `_queue`.
@interface MRAdapterPlayerReading : NSObject
@property (nonatomic, strong) id client;
@property (nonatomic, copy, nullable) NSDictionary *information;
@property (nonatomic) unsigned int playbackState;
@property (nonatomic) BOOL isElected;
@end

@implementation MRAdapterPlayerReading
@end

static BOOL readingIsPlaying(MRAdapterPlayerReading *reading) {
    if (reading.playbackState == 1) {
        return YES;
    }
    // Unknown (0): go by the rate the player published.
    if (reading.playbackState == 0) {
        return [reading.information[kMRMediaRemoteNowPlayingInfoPlaybackRate] doubleValue] > 0;
    }
    return NO;
}

/// Whether the reading has something to show: a title from a player that has
/// not stopped (3).
static BOOL readingHasTrack(MRAdapterPlayerReading *reading) {
    if (reading.playbackState == 3) {
        return NO;
    }
    id title = reading.information[kMRMediaRemoteNowPlayingInfoTitle];
    return [title isKindOfClass:[NSString class]] && [(NSString *)title length] > 0;
}

static NSTimeInterval readingTimestamp(MRAdapterPlayerReading *reading) {
    id timestamp = reading.information[kMRMediaRemoteNowPlayingInfoTimestamp];
    return [timestamp isKindOfClass:[NSDate class]] ? [(NSDate *)timestamp timeIntervalSince1970] : 0;
}

/// The reading to report: the elected application when it is allowed and has
/// a track, then the most recently updated playing one, then the most
/// recently updated paused one. It depends only on what MediaRemote reports,
/// so the `loop` and `serve` processes pick the same application.
static MRAdapterPlayerReading *preferredReading(NSArray<MRAdapterPlayerReading *> *readings) {
    NSMutableArray<MRAdapterPlayerReading *> *readingsWithTrack = [NSMutableArray array];
    for (MRAdapterPlayerReading *reading in readings) {
        if (!readingHasTrack(reading)) {
            continue;
        }
        if (reading.isElected) {
            return reading;
        }
        [readingsWithTrack addObject:reading];
    }
    [readingsWithTrack sortUsingComparator:^NSComparisonResult(MRAdapterPlayerReading *reading, MRAdapterPlayerReading *otherReading) {
        BOOL isPlaying = readingIsPlaying(reading);
        if (isPlaying != readingIsPlaying(otherReading)) {
            return isPlaying ? NSOrderedAscending : NSOrderedDescending;
        }
        NSTimeInterval timestamp = readingTimestamp(reading);
        NSTimeInterval otherTimestamp = readingTimestamp(otherReading);
        if (timestamp == otherTimestamp) {
            return NSOrderedSame;
        }
        return timestamp > otherTimestamp ? NSOrderedAscending : NSOrderedDescending;
    }];
    return readingsWithTrack.firstObject;
}

/// Reads every allowed application. Completes with nil when the clients
/// cannot be listed, which leaves the elected application as the only source.
static void readAllowedApplications(void (^completion)(NSArray<MRAdapterPlayerReading *> * _Nullable readings)) {
    MRMediaRemoteGetNowPlayingClients(_queue, ^(NSArray * _Nullable clients, NSError * _Nullable error) {
        // No clients at all while something plays means the listing is not
        // available to this process.
        if (clients.count == 0) {
            completion(nil);
            return;
        }
        MRMediaRemoteGetNowPlayingClient(_queue, ^(_MRNowPlayingClientProtobuf * _Nullable electedClient) {
            NSMutableArray<MRAdapterPlayerReading *> *readings = [NSMutableArray array];
            dispatch_group_t group = dispatch_group_create();
            id origin = MRMediaRemoteGetLocalOrigin();
            for (id client in clients) {
                if (!isAllowedApplication(client)) {
                    continue;
                }
                id playerPath = (__bridge_transfer id)MRNowPlayingPlayerPathCreate(origin, client, nil);
                if (playerPath == nil) {
                    continue;
                }
                MRAdapterPlayerReading *reading = [MRAdapterPlayerReading new];
                reading.client = client;
                reading.isElected = isSameClient(client, electedClient);
                [readings addObject:reading];

                dispatch_group_enter(group);
                MRMediaRemoteGetNowPlayingInfoForPlayer(playerPath, true, _queue, ^(CFDictionaryRef _Nullable information, id _Nullable artwork) {
                    reading.information = information != NULL ? [(__bridge NSDictionary *)information copy] : nil;
                    dispatch_group_leave(group);
                });
                dispatch_group_enter(group);
                MRMediaRemoteGetPlaybackStateForPlayer(playerPath, _queue, ^(unsigned int playbackState) {
                    reading.playbackState = playbackState;
                    dispatch_group_leave(group);
                });
            }
            dispatch_group_notify(group, _queue, ^{
                completion(readings);
            });
        });
    });
}

/// The last line the loop printed while following. Notifications about other
/// applications also start a read, and their reads come back unchanged. Only
/// touched on `_queue`.
static NSString *_lastFollowingLine = nil;

/// Reads the allowed applications and prints the preferred one. The loop
/// skips a line that repeats the last one; a requested update always prints,
/// because the host pairs its request with the next line.
static void reportAllowedApplications(BOOL skipsRepeatedLine, void (^completion)(void)) {
    readAllowedApplications(^(NSArray<MRAdapterPlayerReading *> * _Nullable readings) {
        if (readings == nil) {
            // What the fallback prints is not recorded, so the next line read
            // the usual way is not taken for a repeat of the one before it:
            // after a clear printed here it would leave the host empty.
            _lastFollowingLine = nil;
            fetchElectedApplication(completion);
            return;
        }
        MRAdapterPlayerReading *reading = preferredReading(readings);
        NSDictionary *payload = reading != nil
            ? payloadForNowPlayingInformation(reading.information, readingIsPlaying(reading), reading.client)
            : nil;
        NSString *line = serializeData(payload, kMRMediaRemoteNowPlayingInfoDidChangeNotification);
        if (line != nil && !(skipsRepeatedLine && [line isEqualToString:_lastFollowingLine])) {
            printOut(line);
        }
        if (skipsRepeatedLine) {
            _lastFollowingLine = line;
        }
        if (completion) {
            completion();
        }
    });
}

/// The read scheduled by the latest notification. Only touched on `_queue`.
static dispatch_block_t _pendingReportBlock = NULL;

/// Coalesces a burst of notifications into one read, 0.1 s after the last.
static void scheduleAllowedApplicationsReport(void) {
    dispatch_async(_queue, ^{
        if (_pendingReportBlock != NULL) {
            dispatch_block_cancel(_pendingReportBlock);
        }
        dispatch_block_t reportBlock = dispatch_block_create(0, ^{
            reportAllowedApplications(YES, nil);
        });
        _pendingReportBlock = reportBlock;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), _queue, reportBlock);
    });
}

/// Prints the current state once: the preferred allowed application's when
/// following, the elected application's otherwise.
static void fetchAndProcess(void (^completion)(void)) {
    if (followsAllowedApplications()) {
        reportAllowedApplications(NO, completion);
    } else {
        fetchElectedApplication(completion);
    }
}

// C function implementations to be called from Perl
void bootstrap(void) {
    _queue = dispatch_queue_create("mediaremote-adapter", DISPATCH_QUEUE_SERIAL);

    // Read the target bundle identifier from the environment variable.
    // This is set by the Perl script based on the `--id` command-line argument.
    const char *bundleIdentifierValue = getenv("MEDIAREMOTEADAPTER_bundle_identifier");
    if (bundleIdentifierValue != NULL) {
        _targetBundleIdentifiers = [[NSString stringWithUTF8String:bundleIdentifierValue] componentsSeparatedByString:@"|"];
    }

    // Read the debug-dump toggle from the environment variable. The Perl
    // script sets it to "1" when --debug-dump is on the command line, which
    // makes convertNowPlayingInformation embed the full source dictionary
    // under the `__debugFullDump` key in the JSON payload.
    const char *debugDumpValue = getenv("MEDIAREMOTEADAPTER_debug_dump");

    if (debugDumpValue != NULL && strcmp(debugDumpValue, "1") == 0) {
        _debugDumpEnabled = YES;
    }

    // Set to "1" to report only the elected application even with an
    // allowlist, the way systems without the per-player calls do.
    const char *electedApplicationOnlyValue = getenv("MEDIAREMOTEADAPTER_elected_application_only");
    if (electedApplicationOnlyValue != NULL && strcmp(electedApplicationOnlyValue, "1") == 0) {
        _electedApplicationOnly = YES;
    }
}

static void observe(NSString *notificationName, void (^handler)(NSNotification *notification)) {
    [[NSNotificationCenter defaultCenter] addObserverForName:notificationName
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:handler];
}

void loop(void) {
    _runLoop = CFRunLoopGetCurrent();

    MRMediaRemoteRegisterForNowPlayingNotifications(_queue);

    // Observe before the first read, so a change between the two is not lost.
    if (followsAllowedApplications()) {
        // Per-player notifications arrive for every player; the ones about
        // an application outside the allowlist cannot change the report.
        void (^handlePlayerNotification)(NSNotification *) = ^(NSNotification *notification) {
            id client = notification.userInfo[kMRNowPlayingClientUserInfoKey];
            if (client != nil && !isAllowedApplication(client)) {
                return;
            }
            scheduleAllowedApplicationsReport();
        };
        observe(kMRMediaRemotePlayerNowPlayingInfoDidChangeNotification, handlePlayerNotification);
        observe(kMRMediaRemotePlayerIsPlayingDidChangeNotification, handlePlayerNotification);
        observe(kMRMediaRemotePlayerPlaybackStateDidChangeNotification, handlePlayerNotification);
        // The elected application decides which allowed one is preferred.
        // After mediaremoted restarts, the daemon has forgotten that this
        // process read the players' items, and reading them again resumes
        // their updates.
        void (^handleChange)(NSNotification *) = ^(NSNotification *notification) {
            scheduleAllowedApplicationsReport();
        };
        observe(kMRMediaRemoteNowPlayingApplicationDidChangeNotification, handleChange);
        observe(kMRMediaRemoteServiceClientDidRestoreConnectionNotification, handleChange);

        scheduleAllowedApplicationsReport();
    } else {
        void (^fetchAfterDelay)(NSNotification *) = ^(NSNotification *notification) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), _queue, ^{
                fetchAndProcess(nil);
            });
        };
        observe(kMRMediaRemoteNowPlayingInfoDidChangeNotification, fetchAfterDelay);
        // Some players, browser media sessions among them, do not always
        // post an information change when they pause or resume.
        observe(kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification, fetchAfterDelay);
        observe(kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification, ^(NSNotification *notification) {
            NSDictionary *userInfo = notification.userInfo;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), _queue, ^{
                processPlaybackStateNotification(userInfo);
            });
        });

        dispatch_async(_queue, ^{
            fetchAndProcess(nil);
        });
    }

    CFRunLoopRun();
}



void play(void) {
    MRMediaRemoteSendCommand(kMRPlay, nil);
}

void pause_command(void) {
    MRMediaRemoteSendCommand(kMRPause, nil);
}

void toggle_play_pause(void) {
    MRMediaRemoteSendCommand(kMRTogglePlayPause, nil);
}

void next_track(void) {
    MRMediaRemoteSendCommand(kMRNextTrack, nil);
}

void previous_track(void) {
    MRMediaRemoteSendCommand(kMRPreviousTrack, nil);
}

void stop_command(void) {
    MRMediaRemoteSendCommand(kMRStop, nil);
}

void update_player_state(void) {
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    
    // Set by the Perl script from the command's argument.
    const char *knownArtworkDigestValue = getenv("MEDIAREMOTEADAPTER_known_artwork_digest");
    NSString *knownArtworkDigest = knownArtworkDigestValue != NULL ? [NSString stringWithUTF8String:knownArtworkDigestValue] : nil;
    
    dispatch_async(_queue, ^{
        _knownArtworkDigest = knownArtworkDigest;
        fetchAndProcess(^{
            dispatch_semaphore_signal(semaphore);
        });
    });
    
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
}

void set_time_from_env(void) {
    const char *timeStr = getenv("MEDIAREMOTE_SET_TIME");
    if (timeStr == NULL) {
        return;
    }
    
    double time = atof(timeStr);
    MRMediaRemoteSetElapsedTime(time);
}
