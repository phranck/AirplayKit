//
//  AirplayKit.h
//  A C interface for finding AirPlay 2 receivers and sending audio to them.
//
//  Copyright © 2026 LAYERED. All rights reserved.
//

#ifndef AIRPLAYKIT_H
#define AIRPLAYKIT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 Why this interface is C rather than C++ or Objective-C.

 Swift imports a C header directly, on macOS and on Linux alike, with no
 bridging layer and no C++ interoperability. Everything below is therefore
 plain C: no classes across the boundary, no exceptions, no ownership rules
 that a caller in another language has to learn.

 Nothing here touches AVFoundation, CoreAudio or AppKit. The audio arrives as
 interleaved signed 16-bit frames and leaves as an encrypted stream, and what
 produced those frames is the caller's business.
 */

/*
 Who reads this header, and what proves a change to it.

 podlive-macos calls the session, the discovery and the naming functions below,
 from Objective-C. Its project file takes this package as a remote reference
 pinned to one exact version, so it compiles against a published tag rather than
 against this checkout, and a change here reaches it when somebody raises that
 version there.

 That is what makes `Scripts/check-callers.sh` worth running by hand rather than
 trusting: it runs that application's own gate against whatever its project file
 currently resolves, so it says the caller still builds, and it says nothing about
 declarations changed here since the version it is pinned to. Anything that
 changes a declaration below therefore needs that version raised in the caller as
 its own piece of work. It cannot run in CI either, because the runner has no copy
 of that application.
 */

/** How large a name or address may be, including its terminator. */
#define PA_MAX_NAME  128
#define PA_MAX_HOST  256
#define PA_MAX_ID     64
#define PA_MAX_MODEL  64

/**
 How large a group identity may be.

 Wider than an identifier, because a receiver in a group of several publishes
 every member's identifier joined with `+` rather than one value. A stereo pair
 measured on one network published two, at 73 characters together.
 */
#define PA_MAX_GROUP 256

/**
 The audio the sender takes. Fixed, because this is what AirPlay carries.

 Written out here because a C header cannot read a Swift constant, and the one
 that decides what goes on the wire is `ALACFrame` in the Swift sender. These
 two are therefore one fact in two places, which is the shape that drifts: a
 caller sizes its buffers from these and the stream is built from the others,
 and nothing in either would report the difference.

 What keeps them together is a test, `ProtocolConstantsTests`, which compares
 them. Change one and it fails naming the other.
 */
#define PA_SAMPLE_RATE 44100
#define PA_CHANNELS        2

/**
 The bits of a receiver's status field that move with the state of a session.

 Named for what they were measured to indicate rather than for what the
 published tables call them, because those tables disagree and none of them was
 checked against a device. The two connection bits are only ever seen together.
 */
#define PA_STATE_SENDER_CONNECTED 0x20800u
#define PA_STATE_PLAYING          0x100000u

/** What went wrong, where anything did. */
typedef enum PAResult {
    PAResultOK = 0,
    /** The receiver could not be reached at all. */
    PAResultUnreachable,
    /** The receiver answered and refused the pairing. */
    PAResultPairingRefused,
    /** The session was set up and the receiver ended it. */
    PAResultSessionEnded,
    /** The caller passed something this interface cannot use. */
    PAResultInvalidArgument,
    /** Something failed that the caller can do nothing about. */
    PAResultInternal,
} PAResult;

/** One receiver, as discovery found it. */
typedef struct PAReceiver {
    /** Stable across sightings, taken from the service instance name. */
    char id[PA_MAX_ID];
    /** What a person calls it, such as "Dining Room". */
    char name[PA_MAX_NAME];
    /** Where to reach it, as a host name rather than an address, since addresses move. */
    char host[PA_MAX_HOST];
    /**
     What it says it is, taken from the `am` field it announces, or `model` on
     the AirPlay service, which carry the same value.

     Apple's receivers give a model identifier, such as `AudioAccessory5,1` for a
     HomePod mini or `AppleTV11,1` for an Apple TV, which is the same code the
     machine answers to elsewhere. Everybody else gives whatever they like: Sonos
     announces product names such as `Arc` or `One`. Empty where a receiver
     announced nothing, so a caller treats it as a hint rather than a fact.
     */
    char model[PA_MAX_MODEL];
    /**
     Who built it, from the `manufacturer` field, such as `Sonos`.

     The other half of a product name: with `model` it reads as "Sonos One"
     without asking the device anything.

     Empty for Apple's receivers, which publish no such field, and that is what
     tells the two cases apart. A record carrying a manufacturer is named by
     joining the two; one carrying none is Apple's, and its `model` is an
     identifier to be turned into a name.

     That reading holds only where `isFullyDescribed` is true. Until then an
     empty value means nobody has said yet, because the service that carries
     this field has not been seen, and the two cases are not the same thing.

     The brand on the box is not always this. A SYMFONISK Bookshelf says Sonos
     here, because Sonos builds it, and only its UPnP description says SYMFONISK.
     */
    char manufacturer[PA_MAX_MODEL];
    /**
     Which group of receivers it says it belongs to, from the `gid` field.

     Published on the AirPlay service and on no RAOP record, so this is empty
     for a receiver found only through the older service and for one that
     announced nothing. Empty means unknown rather than alone, and
     `isFullyDescribed` is what separates those two cases.

     Measured on one network of eight receivers. Every Sonos published its own
     `pi` value here. Apple's devices published a different value from their
     `pi`, and a HomePod mini published two identifiers joined by `+`.

     What two receivers sharing a value means is not established, and for a
     Sonos it is known not to mean grouping: three of them playing together as
     one group each published a different value, and each was its own. Comparing
     the value is the obvious thing to do with it and it is not a tested one.
     */
    char groupID[PA_MAX_GROUP];
    /** The port its RTSP service listens on. */
    uint16_t port;
    /** Whether it announced the AirPlay 2 pairing key. A receiver without one needs the older path. */
    bool supportsAirPlay2;
    /**
     Whether the service that carries the whole description has been seen.

     A receiver is announced twice, and only the AirPlay service publishes
     `manufacturer` and `gid`. A receiver reported from the RAOP service alone
     therefore arrives with both empty, and false says that this is what
     happened rather than that the device published nothing.

     The difference matters because an empty `manufacturer` is what says a
     receiver is Apple's. Whilst this is false it says nothing of the kind, and
     a Sonos seen over the older service alone would otherwise be read as one of
     Apple's, named `One` rather than `Sonos One`, and drawn accordingly.

     It is not a promise that the rest is coming. Measured on one network on
     2026-09-24: five Sonos published both services, and across thirty callbacks
     in one run not a single AirPlay sighting arrived, whilst the next run of the
     same binary had them all. So a caller that holds a receiver back until this
     is true can hold it back for ever, and what this is for is to say which
     answer it is being given rather than to promise a better one.
     */
    bool isFullyDescribed;
    /**
     Whether a sender currently holds a session with it.

     Read from the status field the receiver advertises, which changes as its
     state changes, so this arrives with an ordinary Bonjour update and costs no
     request. Measured on a HomePod mini: two bits appear together when a sender
     connects and clear again when it disconnects.

     False for a receiver that does not report its state, which is every receiver
     that is not Apple's. Treat it as a receiver saying it is busy rather than as
     a receiver saying it is free.
     */
    bool hasSender;
    /**
     Whether audio is flowing to it at this moment.

     A third bit of that same field, which appears whilst something is playing
     and clears when it stops whilst the sender stays connected. So a receiver
     can have a sender and not be playing.

     False for a receiver that does not report its state, exactly as above.
     */
    bool isPlaying;
} PAReceiver;

/**
 Why a browse is finding nothing.

 An empty list has several causes that look identical from outside, and they
 want opposite answers. A network with nothing on it is not a problem at all; a
 machine that refused the application access to the local network is one only a
 person can clear.
 */
typedef enum PADiscoveryProblem {
    /** Nothing is wrong. The browse is running and the network is as it is. */
    PADiscoveryProblemNone = 0,
    /** The responder said in as many words that this application may not look. */
    PADiscoveryProblemRefused,
    /**
     No mDNS responder this application can reach.

     Two things arrive here and the responder does not separate them: a machine
     with none at all, and a machine with one that this application is not
     allowed to reach. Measured: a sandboxed application denied the network gets
     exactly the same code as a machine running nothing.
     */
    PADiscoveryProblemNoResponder,
    /** Something else failed, and the code says what the system called it. */
    PADiscoveryProblemFailed,
} PADiscoveryProblem;

/** Finds receivers on the network and reports them as they come and go. */
typedef struct PADiscovery PADiscovery;

/**
 Why this discovery is finding nothing, or PADiscoveryProblemNone.

 A browse can start and be refused afterwards, which is what a machine that
 withholds local network access does, so this is worth reading whenever the set
 of receivers arrives rather than only once at the start.

 @param discovery  The discovery, or NULL, which has no problem to report.
 @param code       Where the system's own error number is written, for a log. May be NULL.
 @return What is wrong.
 */
PADiscoveryProblem pa_discovery_problem(PADiscovery *discovery, int32_t *code);

/**
 What one of the responder's error numbers means.

 Exposed because it is the only part of reporting a problem that can be checked
 without a network, a responder, or a sandbox to be refused by. Discovery reads
 every error through it.

 @param error  The number the responder returned.
 @return What to tell somebody holding an empty list.
 */
PADiscoveryProblem pa_discovery_problem_for_error(int32_t error);

/**
 Called whenever the set of receivers changes.

 The array belongs to the discovery and is valid only for the duration of the
 call, so a caller that keeps it copies it.

 @param context    Whatever was handed to pa_discovery_start.
 @param receivers  Every receiver currently visible, ordered by name.
 @param count      How many there are.
 */
typedef void (*PADiscoveryHandler)(void *context, const PAReceiver *receivers, size_t count);

/**
 Starts looking for receivers.

 @param handler  Called on a thread of the discovery's own, whenever the set changes.
 @param context  Passed back to the handler untouched.
 @param problem  Where the reason is written when nothing could be started. May be NULL.
 @param code     Where the system's own error number is written alongside it. May be NULL.
 @return The discovery, or NULL when it could not be started.
 */
PADiscovery *pa_discovery_start(PADiscoveryHandler handler, void *context,
                                PADiscoveryProblem *problem, int32_t *code);

/**
 Stops looking and releases the discovery. The handler is not called again, and
 the call returns once the thread carrying it has finished. Safe to call with NULL.

 Also safe to call from inside the handler, which runs on that same thread. It
 cannot wait for a thread it is on, so from there it asks for the stop and
 returns at once, and the discovery is released when the handler has returned
 and the loop behind it has finished. Either way the pointer is to be treated as
 dead the moment this returns, and the handler is not called again.
 */
void pa_discovery_stop(PADiscovery *discovery);

/*
 What to call a receiver and what to draw it as.

 About a PAReceiver rather than about a session, and kept here beside the
 discovery that produces one. They take the two fields rather than the whole
 receiver, so they also answer for a machine that was never found by browsing.

 All three write into a buffer the caller owns and all three return how many
 bytes the whole answer needed, not counting the terminator. Where that is
 `capacity` or more, what was written is cut short at a character boundary
 rather than abandoned, so a short buffer gives a short name. A caller that
 wants the whole of it makes room for the returned length plus one and asks
 again, and one that does not mind a short one can ignore the result.

 An empty buffer therefore means the device published nothing, and only that.
 */

/**
 What to call a receiver on screen, under the name its owner gave it.

 "Sonos One" for a receiver that publishes a manufacturer, which is the two
 fields joined, and "HomePod mini" for one of Apple's, whose identifier is
 turned into a name from a table the library carries.

 Also answers for a machine that is not a receiver at all, such as the one this
 is running on: pass an empty manufacturer and the identifier from
 `sysctlbyname("hw.model", ...)`.

 @param manufacturer  What the receiver published, or NULL or empty for Apple's.
 @param model         The model or identifier.
 @param out           Where to write the name, or NULL to ask only how long it
                      is. Left empty where the device published none.
 @param capacity      How many bytes `out` holds, including the terminator.
 @return How many bytes the whole name needs, not counting the terminator.
 */
size_t pa_product_name(const char *manufacturer, const char *model, char *out, size_t capacity);

/**
 Reads standard UPnP device metadata, then AirPlay `/info`, to obtain the best
 product name this receiver publishes. Falls back to pa_product_name when those
 endpoints provide nothing. No manufacturer-specific model table is used.

 The call returns immediately. `handler` is called once on a background thread;
 `name` is valid only until the callback returns. The caller must keep `context`
 valid until that callback. NULL `handler` does nothing.
 */
typedef void (*PAProductNameHandler)(void *context, const char *name);
void pa_resolve_product_name(const char *host, const char *manufacturer,
                             const char *model, PAProductNameHandler handler,
                             void *context);

/**
 The SF Symbol that draws a receiver, such as `hifispeaker` or `homepod.mini`.

 Apple's hardware is drawn as itself, because the symbol catalogue has one
 shaped like each of them. Everybody else's is drawn as a speaker, because the
 catalogue has nothing shaped like a Sonos and no soundbar at all.

 Takes the same two fields as pa_product_name, answers for a machine that is not
 a receiver in the same way, and reports its length the same way.
 */
size_t pa_symbol_name(const char *manufacturer, const char *model, char *out, size_t capacity);

/**
 The SF Symbol for two of these playing as one, such as a stereo set.

 For a caller that knows two receivers are bonded. Nothing in a service record
 says a pair is a pair, so this is offered rather than chosen by the library.
 */
size_t pa_pair_symbol_name(const char *manufacturer, const char *model, char *out, size_t capacity);

/** A connection to one receiver, carrying audio. */
typedef struct PASession PASession;

/** Optional application-owned volume memory, shared by sessions and groups. */
typedef struct PAVolumeMemory PAVolumeMemory;

/**
 Opens a JSON store at an application-chosen path. No file is created until a
 confirmed level is recorded. Disabled stores neither restore nor write.
 An invalid or unreadable existing file returns NULL without replacing it.
 */
PAVolumeMemory *pa_volume_memory_open(const char *path, bool enabled, PAResult *result);

/** Changes the feature for existing and future sessions using this store. */
void pa_volume_memory_set_enabled(PAVolumeMemory *memory, bool enabled);
bool pa_volume_memory_is_enabled(PAVolumeMemory *memory);

/** Copies the latest persistence write error, or an empty string. Returns bytes required. */
size_t pa_volume_memory_last_error(PAVolumeMemory *memory, char *out, size_t capacity);

/** Releases the caller's handle. Open sessions retain the store themselves. */
void pa_volume_memory_close(PAVolumeMemory *memory);

/**
 Opens a session with a receiver and pairs with it.

 Blocks until the receiver has accepted or refused, which takes a moment.

 @param host        The receiver's host name, from a PAReceiver.
 @param port        Its port.
 @param senderName  What the receiver shows as the source, such as "Podlive".
                    NULL or empty, it shows "AirplayKit", because something has
                    to stand on the speaker and the library is what is sending.
 @param result      Where the outcome is written. May be NULL.
 @return The session, or NULL when it could not be opened.
 */
PASession *pa_session_open(const char *host, uint16_t port, const char *senderName, PAResult *result);

/** Like pa_session_open, restoring and recording volume by stable PAReceiver.id. */
PASession *pa_session_open_with_volume_memory(const char *identifier, const char *host,
                                              uint16_t port, const char *senderName,
                                              PAVolumeMemory *memory, PAResult *result);

/**
 Hands the session the next audio to play.

 Interleaved, signed 16-bit, two channels, 44100 Hz. The call copies what it
 needs and returns without waiting, because the thread producing live audio is
 one that must not block.

 A false result means the frames were not taken, and there are two reasons for
 that. Either the session has ended, in which case the next call says so too and
 the caller closes it, or the buffer is full because the sender is still working
 through four seconds of audio. The second is back pressure rather than a
 failure: a live source drops the frames and carries on, and a source reading
 faster than real time waits and offers them again.

 @param session     The open session.
 @param frames      Interleaved samples, two per frame.
 @param frameCount  How many frames, not samples.
 @return Whether the frames were taken.
 */
bool pa_session_write(PASession *session, const int16_t *frames, size_t frameCount);

/**
 Whether the session is still carrying audio.

 This is what separates the two reasons pa_session_write refuses frames: a
 session that is still running refused them because its buffer is full, and one
 that is not has ended and wants closing.

 @param session  The session, or NULL, which is not running.
 @return Whether the receiver is still taking audio.
 */
bool pa_session_is_running(PASession *session);

/**
 Throws away the audio this session is holding and has not sent.

 For a caller that changes source, such as one podcast to the next. Without this
 the old source's tail goes on leaving at real time whilst the new one has not
 started, and a source trickling to a stop leaves the buffer repeatedly almost
 empty, so what is heard is crackle rather than an ending.

 Afterwards the session sends silence, which is quiet, until the new source
 produces. The session stays up, so nothing is paired again.

 What it cannot do is take back what the receiver already has. A couple of
 seconds of audio is already at the speaker, so the cut is heard about that much
 later.

 @param session  The open session, or NULL, which holds nothing.
 @return How many frames were thrown away.
 */
size_t pa_session_discard_held_audio(PASession *session);

/**
 How many frames are waiting to be sent.

 How far ahead of the speaker the source has run, which is the latency a
 listener would notice on a change of source.

 @param session  The open session, or NULL, which holds nothing.
 @return The frame count.
 */
size_t pa_session_held_frames(PASession *session);

/*
 What a session is doing, and what it did.

 The four functions below answer whilst the session is open. They read through
 the pointer, so none of them may be called after pa_session_close, which
 releases what that pointer names. Asking how a session went is something a
 caller does once it has stopped, though, so pa_session_close hands the same
 four figures back as a PASessionReport at the moment it ends the session.
 */

/**
 How many packets the session has sent as silence because no audio arrived in
 time.

 A hole in the audio is heard as crackle rather than as a gap, so it gets blamed
 on the speaker or the network. Nothing else reports it: a caller whose writes
 are never refused concludes its audio arrived whole, and it did, just not in
 time.

 Counted from the start of the session and never reset, so two readings a few
 seconds apart say what happened in between.

 @param session  The open session, or NULL, which has invented nothing.
 @return The packet count.
 */
size_t pa_session_invented_packets(PASession *session);

/// The same, as a length of audio in seconds.
double pa_session_invented_seconds(PASession *session);

/**
 How many times the sender fell further behind than the anchor's lead could
 absorb, and told the receiver when the next block would sound.

 Worse than an invented packet, and worth watching for separately. A padded
 packet is a hole in the audio; this is the whole stream having slipped past the
 moment the anchor promised, which a receiver answers by discarding audio that
 is already late. Nothing else reports it, because the session stays connected
 and keeps taking frames whilst the speaker is silent.

 Any of these in a run is worth looking at, and several in a row mean the
 machine is not keeping up with real time.

 @param session  The open session, or NULL, which has not fallen behind.
 @return How many times it happened.
 */
size_t pa_session_fell_behind(PASession *session);

/**
 How long the session has spent waiting for audio, in seconds.

 Including the waits that ended in audio, because a sender that keeps almost
 running out is about to, and that shows here before anything is audible.

 @param session  The open session, or NULL, which has waited for nothing.
 @return The total wait.
 */
double pa_session_waited_seconds(PASession *session);

/**
 Sets the receiver's own volume.

 This is the device's volume rather than a gain applied to the samples, so it
 moves the receiver's control and survives a track change.

 @param session  The open session.
 @param volume   From 0 for silent to 1 for full.
 */
void pa_session_set_volume(PASession *session, float volume);

/**
 Reads the receiver's volume for this session, from 0 for silent to 1 for full.

 The level is read from the receiver when the session opens. If its reply does
 not contain a usable level, no level is invented. The last level successfully
 set through this session is available afterwards. This cannot read a receiver
 without a session.

 @param session  The open session, or NULL.
 @param volume   Where to write the level, unchanged if no level is known.
 @return Whether a level is known.
 */
bool pa_session_get_volume(PASession *session, float *volume);

/** A changed receiver volume, from this caller or another control on the device. */
typedef void (*PAVolumeHandler)(void *context, float level);

/** Installs or removes the per-session volume callback. Passing NULL removes it. */
void pa_session_set_volume_handler(PASession *session, PAVolumeHandler handler,
                                   void *context);

/**
 A request pushed by the receiver on an open session.

 The method, path and body belong to the callback and must be copied to retain
 them. The callback runs on the event connection's thread, after its RTSP reply
 was sent. The body may be a binary property list. Commands sent before a
 handler is installed cannot be replayed.
 */
typedef void (*PAEventHandler)(void *context, const char *method, const char *path,
                               const uint8_t *body, size_t bodyLength);

/** Installs or removes the event handler. Passing NULL removes it. */
void pa_session_set_event_handler(PASession *session, PAEventHandler handler, void *context);

/**
 What a session did, for reading once it has ended.

 The same four figures the functions above answer whilst a session is open, so
 a caller that wants them afterwards does not have to keep polling for them
 whilst it plays.
 */
typedef struct PASessionReport {
    /** Packets sent as silence because the ring had nothing in time. */
    size_t inventedPackets;
    /** Those packets as a length of audio, in seconds. */
    double inventedSeconds;
    /** How long the sender waited for frames in total, including the waits that ended in frames. */
    double waitedSeconds;
    /** How many times the sender slipped past the anchor and placed a fresh one. */
    size_t fellBehind;
} PASessionReport;

/**
 Ends the session, says how it went, and releases it. Safe to call with NULL.

 The figures come back here rather than being left to be fetched, because this
 releases what `session` names: reading through that pointer afterwards is a
 read of memory that has gone. This is the last moment they exist, and a caller
 that asks how a session went asks once it has stopped.

 @param session  The session, or NULL.
 @param report   Where to write what the session did, or NULL to discard it.
 */
void pa_session_close(PASession *session, PASessionReport *report);

/** One AirPlay 2 group with a shared PTP clock and media timeline. */
typedef struct PAGroup PAGroup;

/**
 Opens a group of one or more receivers. The three arrays have `count` entries
 at matching indices. Identifiers are the stable `PAReceiver.id` values and
 hosts and ports come from the same discovery records. The group copies them.
 */
PAGroup *pa_group_open(const char *const *identifiers,
                       const char *const *hosts,
                       const uint16_t *ports,
                       size_t count,
                       const char *senderName,
                       PAResult *result);

/** Like pa_group_open, restoring each member's saved volume before playback. */
PAGroup *pa_group_open_with_volume_memory(const char *const *identifiers,
                                          const char *const *hosts,
                                          const uint16_t *ports,
                                          size_t count,
                                          const char *senderName,
                                          PAVolumeMemory *memory,
                                          PAResult *result);

/** Adds one receiver while the existing members keep playing. */
PAResult pa_group_add(PAGroup *group, const char *identifier,
                      const char *host, uint16_t port);

/** Removes one receiver while the other members keep playing. */
PAResult pa_group_remove(PAGroup *group, const char *identifier);

/** The number of receivers currently in the group. */
size_t pa_group_member_count(PAGroup *group);

/**
 Copies one member's stable identifier into `out`, including a terminator where
 capacity is nonzero. Returns the bytes the full identifier needs, excluding
 its terminator. An index outside the group returns zero and writes an empty
 string where possible.
 */
size_t pa_group_member_id(PAGroup *group, size_t index, char *out, size_t capacity);

/**
 Copies why the last `pa_group_add` failed or why the group ended into `out`,
 for a log rather than for a person. It names the request a receiver refused and
 its status. Sized and terminated like `pa_group_member_id`, and empty where
 nothing has failed.
 */
size_t pa_group_failure(PAGroup *group, char *out, size_t capacity);

/** Copies interleaved signed 16-bit stereo PCM without waiting for the network. */
bool pa_group_write(PAGroup *group, const int16_t *frames, size_t frameCount);

/** Whether this group still accepts audio. */
bool pa_group_is_running(PAGroup *group);

/** Frames accepted but not yet sent to the receivers. */
size_t pa_group_held_frames(PAGroup *group);

/**
 Reads how many seconds from now a frame written now is heard.

 For a caller that also plays on the computer itself and has to delay that by as
 much. It takes in everything the group buffers and changes with it, so ask
 again whilst playing. It holds as long as writing goes on without a gap that
 uses up what is buffered. After a longer gap the group starts a fresh timeline,
 about two seconds ahead, so that nothing is sent too late to be heard. The answer
 is never in the past. Safe to call from any thread. It takes the same lock as
 `pa_group_write` and waits for no receiver.

 @param group    The group.
 @param seconds  Where to write the seconds. Left alone where there is no answer.
 @return Whether there is an answer. There is none before enough audio was
         written for it to start going out, at the start and after a discard, for
         the moment before a fresh
         timeline starts, nor once the group has ended.
 */
bool pa_group_get_latency(PAGroup *group, double *seconds);

/**
 Discards frames still buffered for the group and returns their count.

 As at the start, half a second of audio has to be written before it goes out
 again. Until then the group sends silence and has no latency to tell. Audio the
 receivers already hold is still heard, unless the group is muted: then it does
 not come back when the group is unmuted.
 */
size_t pa_group_discard_held_audio(PAGroup *group);

/**
 Silences every receiver of the group at once, or lets it be heard again.

 The receivers drop the seconds of audio they already hold and play silence in
 their place, or the audio again. Keep writing whilst muted: the programme goes
 on, every frame keeps the moment it is heard at, and `pa_group_get_latency` does
 not change. Sound returns after about three quarters of a second, which is the lead a
 receiver is given. These times were measured with simulated receivers. How
 quickly a real speaker follows is not tested yet.

 No receiver's volume is changed, so none stays silent once it has left the
 group. A receiver that joins a muted group starts silent. Safe to call from any
 thread, and as quickly as wanted. The last call counts. It takes the same lock
 as `pa_group_write` and waits for no receiver.

 @param group  The group.
 @param muted  Whether it is to be silent. Asking for the present state does nothing.
 @return PAResultOK, PAResultSessionEnded once the group has ended, or
         PAResultInvalidArgument without a group.
 */
PAResult pa_group_set_muted(PAGroup *group, bool muted);

/** Whether the group is muted. A new group is not. */
bool pa_group_is_muted(PAGroup *group);

/** Reads one member's last known volume, from 0 to 1. */
bool pa_group_get_volume(PAGroup *group, const char *identifier, float *volume);

/** Sets one member's own volume, from 0 to 1. */
PAResult pa_group_set_volume(PAGroup *group, const char *identifier, float volume);

/** Sets every current member's own volume, from 0 to 1. */
PAResult pa_group_set_volume_all(PAGroup *group, float volume);

/** Reads the mean member volume. Returns false if any member's level is unknown. */
bool pa_group_get_average_volume(PAGroup *group, float *volume);

/** Moves the mean member volume while preserving relative levels where possible.
    Returns PAResultInvalidArgument if any member's level is unknown. */
PAResult pa_group_set_average_volume(PAGroup *group, float volume);

/** Group lifecycle and membership changes made through this sender. */
typedef enum PAGroupChange {
    PAGroupChangeCreated = 0,
    PAGroupChangeJoined,
    PAGroupChangeLeft,
    PAGroupChangeDissolved,
    PAGroupChangeEnded,
    PAGroupChangeLost,
} PAGroupChange;

/**
 Called when group membership changes. `identifier` names a joining or leaving
 receiver and is NULL for creation, dissolution and an unexpected group end. A
 lost member is reported with PAGroupChangeLost while the others keep playing. On
 creation, query `pa_group_member_count` and `pa_group_member_id` for the
 initial set. Strings belong to the callback.
 */
typedef void (*PAGroupMembershipHandler)(void *context, PAGroupChange change,
                                          const char *groupID,
                                          const char *identifier);

/** Installs a membership callback and immediately reports the current group. */
void pa_group_set_membership_handler(PAGroup *group,
                                     PAGroupMembershipHandler handler,
                                     void *context);

/** A changed volume on one group member, from either this caller or elsewhere. */
typedef void (*PAGroupVolumeHandler)(void *context, const char *identifier, float level);

/** Installs or removes a volume change callback. Passing NULL removes it. */
void pa_group_set_volume_handler(PAGroup *group, PAGroupVolumeHandler handler,
                                 void *context);

/**
 A receiver-pushed request, identified by its stable group member ID. Strings
 and body are valid only during the callback. The receiver has already received
 the RTSP reply when this runs.
 */
typedef void (*PAGroupEventHandler)(void *context, const char *identifier,
                                    const char *method, const char *path,
                                    const uint8_t *body, size_t bodyLength);

/** Installs or removes the event handler. Passing NULL removes it. */
void pa_group_set_event_handler(PAGroup *group, PAGroupEventHandler handler,
                                void *context);

/** Stops all members and reports PAGroupChangeDissolved. The handle remains valid. */
void pa_group_dissolve(PAGroup *group);

/** Stops every member and releases the group. Safe to call with NULL. */
void pa_group_close(PAGroup *group);

/** An English result description, including a conditional Home app hint for pairing refusals. */
const char *pa_result_description(PAResult result);

#ifdef __cplusplus
}
#endif

#endif /* AIRPLAYKIT_H */
