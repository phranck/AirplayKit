# Managing speaker groups

Play one PCM source through several AirPlay 2 receivers with a shared timeline.

## Open and feed a group

``AirPlayGroup`` needs one or more distinct receivers reported by discovery as AirPlay 2 capable. Start with one when another receiver may be added later without interrupting playback. Opening pairs with each receiver and waits until each receiver shows that it follows the sender's shared PTP clock, for at least three and usually no more than ten seconds. A receiver that shows nothing is started after five. If a receiver refuses its start time because it does not follow the clock yet, the sender asks again with a fresh one for up to fifteen seconds. Joining waits the same way. Call it away from an audio callback or the main queue.

```swift
let group = try AirPlayGroup(receivers: [office, diningRoom], senderName: "My App")

switch group.write(frames) {
case .taken: break
case .bufferFull: break // Retry later or drop live audio.
case .ended: group.dissolve()
}
```

Frames are interleaved signed 16 bit stereo PCM at 44100 Hz. All members receive the same samples at positions on one media timeline. The group has one bounded input buffer; ``AirPlayGroup/heldFrames`` reports what remains in it.

To play on the computer itself at the same time, delay its output until the speakers play the same frame. ``AirPlayGroup/latency`` says how many seconds from now a frame written now is heard, from the shared timeline and everything still buffered. It is `nil` until half a second of audio has been written and starts to go out. It changes with what is buffered and when the group starts a fresh timeline, so read it again whilst playing. It holds as long as writing goes on without a gap that uses up what is buffered. When a longer gap leaves less than three quarters of a second before the next frame is heard, the group starts a fresh timeline about two seconds ahead, so the answer is never in the past. It is `nil` for the moment before that. It describes the time the receivers are told to play a frame, not a measurement of the sound in the room.

When changing audio sources, ``AirPlayGroup/discardHeldAudio()`` drops frames still buffered for the old source. The group then sends silence until half a second of the new source has been written, as at the start. It does not recall audio already sent to receivers. Whilst the group is muted, that audio does not come back on unmuting either, so a source can be changed silently.

## Mute the group

```swift
try group.setMuted(true)
try group.setMuted(false)
```

``AirPlayGroup/setMuted(_:)`` silences all receivers without waiting for the two seconds of audio they already hold. They drop it and play silence in its place, or the audio again when unmuted. Keep writing whilst muted: the programme goes on, every frame keeps the moment it is heard at, and ``AirPlayGroup/latency`` does not change. Sound returns after about three quarters of a second, the lead a receiver is given.

No receiver's volume is changed, so none stays silent after it leaves, the group is dissolved or the application ends unexpectedly. A receiver that joins a muted group starts silent. If a receiver refuses to drop its audio, it stays in the group, and the new anchor puts that audio into the past. The timing is tested against simulated receivers and still needs a test on real speakers. <doc:Protocol-Audio> describes the requests.

## Change membership

```swift
try group.add(bathroom)
try group.remove(diningRoom.id)
let current = group.memberIDs
group.dissolve()
```

Adding or removing a receiver keeps the remaining members connected and playing. Removing the last member ends the group. A member that hangs up, refuses a group request or falls 30 seconds behind is lost while the remaining members continue; `.lost` distinguishes that from an explicit `.left`. Each member has its own audio queue, so a slow one does not hold up the others. Losing the last member ends the group with a reason. After a failed join, ``AirPlayGroup/endedBecause`` names the request the receiver refused and its status. ``AirPlayGroup/observeMembership(deliveringOn:_:)`` reports creation, joins, departures, loss, dissolution and unexpected ends for this sender's group. ``AirPlayGroup/observeChanges(deliveringOn:_:)`` reports the same operations as ``AirPlayEvent`` values. Single-member failure handling is tested against simulated receivers and still needs a physical disconnection test.

## Control volume

```swift
let officeLevel = try group.volume(of: office.id)
try group.setVolume(0.6, for: office.id)
try group.setVolume(0.5) // Set each current member to the same level.
if let mean = group.averageVolume {
    try group.setAverageVolume(mean + 0.1) // Keep relative levels where possible.
}
```

Both group-wide setters change each receiver's own volume; AirPlay has no separate group volume command. ``AirPlayGroup/setVolume(_:)`` makes all members equal. ``AirPlayGroup/setAverageVolume(_:)`` shifts the group mean and keeps level differences until a receiver reaches 0 or 1. It requires a known level for every current member, which ``AirPlayGroup/averageVolume`` indicates. A network failure partway through either setter can leave some receivers changed. ``AirPlayGroup/observeVolume(deliveringOn:_:)`` reports changed member levels, including changes made at a receiver while the group is connected.

The shared-clock sender was heard on two and three Sonos receivers and on a mixed Sonos and HomePod mini pair in one local network. The listener reported simultaneous playback, but exact inter-speaker delay has not been instrumented. The HomePod test required temporarily changing Home speaker access to "Anyone On the Same Network"; with the original home-members-only rule restored, the HomePod again rejected fresh transient pairing. Authorized pairing under that rule and Linux group playback still need validation. Single-receiver WAVE playback from Ubuntu 26.04 to a Sonos receiver was heard separately.

## Remember a receiver's volume

``AirPlayVolumeMemory`` is optional and starts disabled. The application chooses a file path and retains the object. When enabled, a group records confirmed volume changes by stable receiver ID. On reconnect or group join, it restores a saved level before audio starts. Without a saved level, it leaves the receiver's current level alone. Changes made while a receiver is disconnected may be overwritten when it reconnects.

```swift
let memory = try AirPlayVolumeMemory(fileURL: applicationSupportURL.appendingPathComponent("airplay-volumes.json"))
memory.isEnabled = userPreference
let group = try AirPlayGroup(receivers: [office, diningRoom], senderName: "My App",
                             volumeMemory: memory)
```

Turning memory off stops restores and writes but retains the saved file. A corrupt or unreadable file makes initialization throw without replacing it. Check ``AirPlayVolumeMemory/lastStorageError`` for later write failures. The same object can be passed to ``AirPlaySession``.
