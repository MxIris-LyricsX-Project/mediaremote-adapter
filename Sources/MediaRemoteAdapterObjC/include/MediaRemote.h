/*
 * Media remote framework header.
 *
 * Copyright (c) 2013-2014 Cykey (David Murray)
 * All rights reserved.
 */

#ifndef MEDIAREMOTE_H_
#define MEDIAREMOTE_H_

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <objc/objc.h>
#include "_MRNowPlayingClientProtobuf.h"

#if __cplusplus
extern "C" {
#endif
    
#pragma mark - Notifications and Keys
#define MR_NSSTRING(name) extern NSString * _Nonnull name;
#include "MediaRemoteConstants.def"
#undef MR_NSSTRING

    NS_HEADER_AUDIT_BEGIN(nullability, sendability)
    
#pragma mark - API
    typedef enum {
        kMRPlay = 0,
        kMRPause = 1,
        kMRTogglePlayPause = 2,
        kMRStop = 3,
        kMRNextTrack = 4,
        kMRPreviousTrack = 5,
        kMRToggleShuffle = 6,
        kMRToggleRepeat = 7,
        kMRStartForwardSeek = 8,
        kMREndForwardSeek = 9,
        kMRStartBackwardSeek = 10,
        kMREndBackwardSeek = 11,
        kMRGoBackFifteenSeconds = 12,
        kMRSkipFifteenSeconds = 13,
        kMRLikeTrack = 0x6A,
        kMRBanTrack = 0x6B,
        kMRAddTrackToWishList = 0x6C,
        kMRRemoveTrackFromWishList = 0x6D
    } MRCommand;
    
    Boolean MRMediaRemoteSendCommand(MRCommand command, id _Nullable userInfo);
    void MRMediaRemoteSetElapsedTime(double elapsedTime);
    void MRMediaRemoteRegisterForNowPlayingNotifications(dispatch_queue_t queue);
    void MRMediaRemoteUnregisterForNowPlayingNotifications();
    
    typedef void (^MRMediaRemoteGetNowPlayingInfoCompletion)(CFDictionaryRef information);
    typedef void (^MRMediaRemoteGetNowPlayingApplicationPIDCompletion)(int PID);
    typedef void (^MRMediaRemoteGetNowPlayingApplicationIsPlayingCompletion)(Boolean isPlaying);
    typedef void (^MRMediaRemoteGetNowPlayingClientCompletion)(_MRNowPlayingClientProtobuf * _Nullable client);
    
    void MRMediaRemoteGetNowPlayingApplicationPID(dispatch_queue_t queue, MRMediaRemoteGetNowPlayingApplicationPIDCompletion completion);
    void MRMediaRemoteGetNowPlayingInfo(dispatch_queue_t queue, MRMediaRemoteGetNowPlayingInfoCompletion completion);
    void MRMediaRemoteGetNowPlayingApplicationIsPlaying(dispatch_queue_t queue, MRMediaRemoteGetNowPlayingApplicationIsPlayingCompletion completion);
    void MRMediaRemoteGetNowPlayingClient(dispatch_queue_t queue, MRMediaRemoteGetNowPlayingClientCompletion completion);

#pragma mark - Per-player API
    // MediaRemote elects one now playing application, and the calls above
    // only ever describe that one. Every application that registered with
    // MediaRemote keeps its own state though, readable through a player path
    // built from the local origin and that application's client. The clients
    // are `MRClient` objects; the player path is an `MRPlayerPath`.

    typedef void (^MRMediaRemoteGetNowPlayingClientsCompletion)(NSArray * _Nullable clients, NSError * _Nullable error);
    typedef void (^MRMediaRemoteGetNowPlayingInfoForPlayerCompletion)(CFDictionaryRef _Nullable information, id _Nullable artwork);
    typedef void (^MRMediaRemoteGetPlaybackStateForPlayerCompletion)(unsigned int playbackState);

    /// Every registered now playing client, elected or not.
    void MRMediaRemoteGetNowPlayingClients(dispatch_queue_t queue, MRMediaRemoteGetNowPlayingClientsCompletion completion);
    /// The local device's origin. Not retained.
    id _Nullable MRMediaRemoteGetLocalOrigin(void);
    /// A player path for the client's default player when `player` is nil.
    CFTypeRef _Nullable MRNowPlayingPlayerPathCreate(id _Nullable origin, id _Nullable client, id _Nullable player) CF_RETURNS_RETAINED;
    /// With `includeArtwork` the request also asks for the artwork.
    void MRMediaRemoteGetNowPlayingInfoForPlayer(id playerPath, Boolean includeArtwork, dispatch_queue_t queue, MRMediaRemoteGetNowPlayingInfoForPlayerCompletion completion);
    /// `MRPlaybackState`: 0 unknown, 1 playing, 2 paused, 3 stopped, 4 interrupted.
    void MRMediaRemoteGetPlaybackStateForPlayer(id playerPath, dispatch_queue_t queue, MRMediaRemoteGetPlaybackStateForPlayerCompletion completion);

    /// Whether every per-player function above could be loaded.
    BOOL MRMediaRemoteCanReadPlayers(void);

    NS_HEADER_AUDIT_END(nullability, sendability)


#if __cplusplus
}
#endif


#endif /* MEDIAREMOTE_H_ */
