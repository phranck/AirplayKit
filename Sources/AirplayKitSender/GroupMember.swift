//
//  GroupMember.swift
//  One receiver's control, event, and audio connections within a group.
//
//  Copyright © 2026 LAYERED. All rights reserved.
//

import Foundation

final class GroupMember {
    let id: String
    let connection: ReceiverConnection
    var session: Session
    let events: EventChannel
    let audio: BufferedAudioStream
    let streamID: Int?

    /// One step for the writer, in the order the receiver has to see them.
    private enum Item {
        case packet([Int16])
        case anchor(GroupTimeline.Anchor, clockIdentifier: Int64)
        case restart(GroupTimeline.Anchor, clockIdentifier: Int64, flushing: Bool)
    }

    /**
     How much audio waits for a receiver that is not taking it.

     As long as the socket itself waits for a stuck receiver, so a network that
     drops out and returns costs no speaker that it did not cost before. Blocks
     are never skipped, because the sequence, the timestamp and the nonce count
     them. A receiver further behind than this is lost.
     */
    static let mostHeldPackets = Int(30 / ALACFrame.packetDuration)

    /// How long leaving may take before the control connection is cut.
    static let goodbyeLimit: TimeInterval = 2

    private let heldLimit: Int
    private let state = NSCondition()
    private let volumeAccess = NSLock()
    private var closed = false
    private var volume: Float?
    private var held: [Item] = []
    private var failure: Error?
    private var writer: Thread?
    private var writerFinished = false

    init(id: String, host: String, port: UInt16, senderName: String,
         timing: Session.Timing, heldLimit: Int = GroupMember.mostHeldPackets) throws {
        self.id = id
        self.heldLimit = heldLimit
        let connection = try ReceiverConnection(host: host, port: port,
                                                senderName: senderName)
        self.connection = connection
        try connection.pair()
        guard let keys = connection.keys else { throw SRPError.receiverProofDidNotMatch }

        var session = Session(connection: connection, timing: timing)
        _ = try session.askWhatItIs()
        let eventPort = try session.open(senderName: senderName)
        volume = try? session.readVolume()
        let events = try EventChannel(host: host, port: eventPort, keys: keys)
        self.events = events
        session.record()
        do {
            let stream = try session.openStream(.buffered, audioKey: keys.audio)
            streamID = stream.streamID
            audio = try BufferedAudioStream(host: host, port: stream.dataPort,
                                            audioKey: keys.audio)
        } catch {
            // Its reading thread keeps the channel alive, so without this the
            // receiver would hold on to half a session after a failed attempt.
            events.close()
            try? session.teardown(streamID: nil)
            throw error
        }
        self.session = session
    }

    /// Places the stream at a position and forgets anything held for an earlier attempt.
    /// Only before ``release()``.
    func prepare(at timestamp: UInt32) {
        state.lock()
        defer { state.unlock() }
        precondition(writer == nil)
        held = []
        failure = nil
        audio.start(at: timestamp)
    }

    /// Asks the receiver to accept an anchor, and waits for its answer.
    func place(_ anchor: GroupTimeline.Anchor, clockIdentifier: Int64) throws {
        try session.setAnchor(rtpTime: anchor.rtpTime, seconds: anchor.seconds,
                              fraction: anchor.fraction, timelineIdentifier: clockIdentifier)
    }

    /// Lets the held audio go to the receiver, on a thread of this member's own.
    func release() {
        state.lock()
        defer { state.unlock() }
        guard writer == nil, !closed else { return }
        let worker = Thread { self.writeWhatIsHeld() }
        worker.name = "AirplayKit.groupWriter"
        writer = worker
        worker.start()
    }

    /// Sends a fresh anchor in its place between two blocks, without waiting for it.
    func reanchor(_ anchor: GroupTimeline.Anchor, clockIdentifier: Int64) {
        state.lock()
        defer { state.unlock() }
        guard !closed, failure == nil else { return }
        held.append(.anchor(anchor, clockIdentifier: clockIdentifier))
        state.signal()
    }

    /**
     Has the receiver drop what it holds and play these packets from an anchor on.

     They also take the place of everything it has not been sent yet, so what a
     slow receiver still had to come does not hold this up. Does not wait for it.
     Before ``release()`` it holds nothing yet, and there is nothing to drop.
     */
    func restart(at anchor: GroupTimeline.Anchor, clockIdentifier: Int64, with packets: [[Int16]]) {
        state.lock()
        defer { state.unlock() }
        guard !closed, failure == nil else { return }
        held = [.restart(anchor, clockIdentifier: clockIdentifier, flushing: writer != nil)] + packets.map(Item.packet)
        state.signal()
    }

    func start(timestamp: UInt32, seconds: Int64, fraction: Int64,
               clockIdentifier: Int64) throws {
        prepare(at: timestamp)
        try place(.init(rtpTime: timestamp, seconds: seconds, fraction: fraction),
                  clockIdentifier: clockIdentifier)
        release()
    }

    /**
     Hands over the next packet and never waits for the receiver.

     @throws What ended this member's writer, or `GroupFailure.memberFellBehind`
     where the receiver has not taken what is already held.
     */
    func write(_ samples: [Int16]) throws {
        state.lock()
        defer { state.unlock() }
        guard !closed else { return }
        if let failure { throw failure }
        guard held.count < heldLimit else {
            failure = GroupFailure.memberFellBehind
            throw GroupFailure.memberFellBehind
        }
        held.append(.packet(samples))
        state.signal()
    }

    /// Whether the audio held for this member is still complete.
    var isIntact: Bool {
        state.lock()
        defer { state.unlock() }
        return failure == nil
    }

    private func writeWhatIsHeld() {
        while let item = nextItem() {
            do {
                switch item {
                case .packet(let samples): try audio.write(samples)
                case .anchor(let anchor, let clock): try place(anchor, clockIdentifier: clock)
                case .restart(let anchor, let clock, let flushing):
                    audio.start(at: anchor.rtpTime)
                    if flushing { try flush(before: anchor.rtpTime) }
                    try place(anchor, clockIdentifier: clock)
                }
            } catch {
                state.lock()
                if failure == nil { failure = error }
                state.unlock()
                break
            }
        }
        state.lock()
        writerFinished = true
        state.broadcast()
        state.unlock()
    }

    /// Has the receiver drop everything sent so far. Only on the writer's thread.
    private func flush(before timestamp: UInt32) throws {
        do {
            try session.flushBuffered(untilSequence: audio.nextSequence, timestamp: timestamp)
        } catch RTSPFailure.receiverAnswered {
            // Not worth losing the receiver. The anchor that follows puts what it
            // still holds into the past.
        }
    }

    private func nextItem() -> Item? {
        state.lock()
        defer { state.unlock() }
        while held.isEmpty, !closed, failure == nil { state.wait() }
        guard !closed, failure == nil else { return nil }
        return held.removeFirst()
    }

    func setVolume(_ level: Float) throws {
        volumeAccess.lock()
        defer { volumeAccess.unlock() }
        try session.setVolume(level)
        state.lock()
        volume = level
        state.unlock()
    }

    /// Reads the receiver again and returns only a changed level.
    func refreshVolume() throws -> Float? {
        volumeAccess.lock()
        defer { volumeAccess.unlock() }
        let level = try session.readVolume()
        state.lock()
        let prior = volume
        volume = level
        state.unlock()
        guard prior == nil || abs(prior! - level) > 0.001 else { return nil }
        return level
    }

    var currentVolume: Float? {
        state.lock()
        defer { state.unlock() }
        return volume
    }

    var isClosed: Bool {
        state.lock()
        defer { state.unlock() }
        return closed
    }

    func close() {
        state.lock()
        guard !closed else { state.unlock(); return }
        closed = true
        held = []
        state.broadcast()
        state.unlock()

        // A receiver that no longer answers would hold up every request below
        // for the whole socket timeout.
        let connection = connection
        let limit = DispatchWorkItem { connection.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.goodbyeLimit, execute: limit)

        // The writer leaves the socket before the descriptor goes. Both of the
        // calls it can be inside come back: the audio one now, and an anchor
        // at the limit at the latest.
        audio.stop()
        state.lock()
        while writer != nil, !writerFinished { state.wait() }
        state.unlock()
        let sequence = audio.nextSequence
        let timestamp = audio.nextTimestamp
        audio.close()
        try? session.pause()
        try? session.flushBuffered(untilSequence: sequence, timestamp: timestamp)
        try? session.teardown(streamID: streamID)
        limit.cancel()
        events.close()
        connection.stop()
        connection.close()
    }
}
